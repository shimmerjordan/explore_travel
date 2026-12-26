'use strict';

// 社区排行榜，接口说明见 docs/leaderboard-server-api.md。
//
//   GET  /entries                 全部成绩，头像写在每条里（旧 App 这么取）
//   GET  /entries?top=100&me=ID   前 100 名加自己，头像只给编号
//   GET  /entries/:peerId         一个人的
//   GET  /avatars/:id.jpg         一张头像，内容永远不变
//   POST /entries                 交一份签过名的成绩
//
// 收成绩时守的规矩（App 拿到之后还会自己再验一遍）：
//   * 签名不对的不收
//   * 一个 peerId 认准第一次见到的公钥，换了的不收
//   * 每人只留签名时间最新的一份。比的是时间，不是大小：重算之后变小了也照样换上
//   * 时间比现在晚 24 小时以上的不收，不然它会一直压着后来的
//   * 总共占的地方有上限，满了不收新人，已经在榜上的照样更新

const fs = require('node:fs');
const path = require('node:path');
const crypto = require('node:crypto');
const { sendJson, sendCached } = require('../lib/router');
const { JsonStore } = require('../lib/store');
const { RateLimiter, clientIp } = require('../lib/ratelimit');
const { verifyEntry } = require('../lib/canonical');
const log = require('../lib/log');

const YM_RE = /^\d{4}-\d{2}$/;
const MAX_TOP = 500;

/** 只留认识的字段：别的既不在签名里，也没人读，留着只是占地方。 */
const FIELDS = [
  'avatarBase64', 'displayName', 'globalKm2', 'globalPercent', 'monthKm2',
  'peerId', 'publicKey', 'signature', 'statsAt',
];

function validate(e) {
  if (!e || typeof e !== 'object') return 'not an object';
  if (typeof e.peerId !== 'string' || !e.peerId || e.peerId.length > 128) {
    return 'peerId missing/invalid';
  }
  if (typeof e.publicKey !== 'string' || !e.publicKey) return 'publicKey missing';
  if (typeof e.signature !== 'string' || !e.signature) return 'signature missing';
  if (typeof e.statsAt !== 'string' || Number.isNaN(Date.parse(e.statsAt))) {
    return 'statsAt missing/unparseable';
  }
  if (typeof e.globalKm2 !== 'number' || !Number.isFinite(e.globalKm2) || e.globalKm2 < 0) {
    return 'globalKm2 invalid';
  }
  if (
    typeof e.globalPercent !== 'number' ||
    !Number.isFinite(e.globalPercent) ||
    e.globalPercent < 0 ||
    e.globalPercent > 1
  ) {
    return 'globalPercent invalid';
  }
  if (typeof e.displayName !== 'string' || e.displayName.length > 200) {
    return 'displayName invalid';
  }
  if (typeof (e.avatarBase64 ?? '') !== 'string' || (e.avatarBase64 || '').length > 48 * 1024) {
    return 'avatarBase64 too large';
  }
  // 按月的面积只有旧 App 还在算，它盖在签名里，得原样留着。
  const m = e.monthKm2;
  if (m !== undefined) {
    if (typeof m !== 'object' || Array.isArray(m) || m === null) return 'monthKm2 invalid';
    const keys = Object.keys(m);
    if (keys.length > 40) return 'monthKm2 too many months';
    for (const k of keys) {
      if (!YM_RE.test(k)) return `monthKm2 key ${k} invalid`;
      if (typeof m[k] !== 'number' || !Number.isFinite(m[k]) || m[k] < 0) {
        return `monthKm2[${k}] invalid`;
      }
    }
  }
  return null;
}

// 头像的编号，条目收下之后不会再改，算一次就记住。base64 写得不规范、拆开再拼对不上的
// 不给编号：签名盖着的是原来那串字，差一个字符都验不过，只能照原样带着。
const avatarIds = new WeakMap();
function avatarId(entry) {
  let id = avatarIds.get(entry);
  if (id === undefined) {
    const b64 = entry.avatarBase64 || '';
    const bytes = Buffer.from(b64, 'base64');
    id = b64 && bytes.toString('base64') === b64
      ? crypto.createHash('sha256').update(bytes).digest('hex').slice(0, 32)
      : '';
    avatarIds.set(entry, id);
  }
  return id;
}

module.exports = function leaderboardModule(cfg) {
  const store = new JsonStore(
    path.join(cfg.dataDir, 'leaderboard.json'),
    { entries: {}, pins: {} },
  );
  // 键是别人交上来的，不能碰到对象自带的 __proto__ 那些。
  const own = (o) => Object.assign(Object.create(null), o);
  /** peerId → 成绩 */
  const entries = (store.data.entries = own(store.data.entries));
  /** peerId → 第一次见到的公钥 */
  const pins = (store.data.pins = own(store.data.pins));

  const readLimit = new RateLimiter(cfg.lbReadsPerMin ?? 60);
  const writeLimit = new RateLimiter(cfg.lbWritesPerMin ?? 10);
  // 第一次看榜单要一人取一张。
  const avatarLimit = new RateLimiter(cfg.lbAvatarsPerMin ?? 600);

  // 整份榜单都在内存里，和组队是同一个进程。谁都能换着身份一份一份地交，没有上限的话
  // 迟早把内存占光，组队也跟着断。
  const maxBytes = (cfg.lbMaxMb ?? 16) * 1048576;
  const sizeOf = (e) => JSON.stringify(e).length;
  let bytes = Object.values(entries).reduce((n, e) => n + sizeOf(e), 0);

  const stats = { accepted: 0, rejected: 0, reads: 0 };

  // 榜单变一次才重新排一次、压一次，其余时候发现成的。
  let ranked = null;
  let byAvatar = null;
  const bodies = new Map();
  function changed() {
    ranked = byAvatar = null;
    bodies.clear();
    store.save();
  }
  function ranking() {
    return (ranked ??= Object.values(entries).sort((a, b) => b.globalKm2 - a.globalKm2));
  }
  function withAvatar(id) {
    byAvatar ??= new Map(ranking().map((e) => [avatarId(e), e]));
    return id ? byAvatar.get(id) : undefined;
  }

  /** 前 `top` 名；`me` 在后面的话单独带上。每条附上名次，头像换成编号。 */
  function short(top, me) {
    const all = ranking();
    const out = all.slice(0, top).map((e, i) => light(e, i + 1));
    const mine = all.findIndex((e) => e.peerId === me);
    if (mine >= top) out.push(light(all[mine], mine + 1));
    return out;
  }
  function light(e, rank) {
    const { avatarBase64, ...rest } = e;
    const id = avatarId(e);
    return { ...rest, rank, ...(id ? { avatar: id } : { avatarBase64: avatarBase64 ?? '' }) };
  }

  function allowed(limit, req, res) {
    if (limit.allow(clientIp(req, cfg.trustProxy))) return true;
    sendJson(res, 429, { error: 'rate limited' });
    return false;
  }

  const routes = [
    {
      method: 'GET',
      pattern: '/entries',
      handler: (req, res, { query }) => {
        if (!allowed(readLimit, req, res)) return;
        stats.reads++;
        const top = Math.min(Number.parseInt(query.top, 10) || 0, MAX_TOP);
        const me = top > 0 ? String(query.me ?? '') : '';
        const key = `${top}|${me}`;
        let body = bodies.get(key);
        if (!body) {
          // 每个来看的人各有一份（带着他自己），攒多了就从头来。
          if (bodies.size >= 64) bodies.clear();
          body = { json: Buffer.from(JSON.stringify(top > 0 ? short(top, me) : ranking())) };
          bodies.set(key, body);
        }
        return sendCached(req, res, body, {
          'cache-control': 'max-age=15',
          'x-total-count': ranking().length,
        });
      },
    },
    {
      method: 'GET',
      pattern: '/entries/:peerId',
      handler: (req, res, { params }) => {
        if (!allowed(readLimit, req, res)) return;
        stats.reads++;
        const e = entries[params.peerId];
        if (!e) return sendJson(res, 404, { error: 'unknown peer' });
        sendJson(res, 200, e);
      },
    },
    {
      // 名字带 .jpg 是给前面的 CDN 看的：它们默认按后缀决定存不存。
      method: 'GET',
      pattern: '/avatars/:file',
      handler: (req, res, { params }) => {
        if (!allowed(avatarLimit, req, res)) return;
        const id = /^([0-9a-f]{32})\.jpg$/.exec(params.file)?.[1];
        const e = withAvatar(id);
        if (!e) return sendJson(res, 404, { error: 'unknown avatar' });
        const headers = {
          etag: `"${id}"`,
          'cache-control': 'public, max-age=31536000, immutable',
          // 别人传上来的东西，浏览器不能自作主张当成网页打开。
          'x-content-type-options': 'nosniff',
        };
        if (req.headers['if-none-match'] === headers.etag) {
          res.writeHead(304, headers);
          return res.end();
        }
        const bytes = Buffer.from(e.avatarBase64, 'base64');
        res.writeHead(200, {
          ...headers, 'content-type': 'image/jpeg', 'content-length': bytes.length,
        });
        res.end(bytes);
      },
    },
    {
      method: 'POST',
      pattern: '/entries',
      maxBody: cfg.lbMaxEntryBytes ?? 96 * 1024,
      // 口令不对、交得太勤的，正文一个字节都不收。
      before: (req, res) => {
        if (cfg.lbWriteToken && req.headers.authorization !== `Bearer ${cfg.lbWriteToken}`) {
          sendJson(res, 401, { error: 'token required for POST' });
          return false;
        }
        return allowed(writeLimit, req, res);
      },
      handler: (req, res, { body }) => {
        let e;
        try {
          e = JSON.parse(body.toString('utf8'));
        } catch {
          return sendJson(res, 400, { error: 'malformed JSON' });
        }
        // 头像没换过的，只报编号就行，不用每次把十几 KB 再传一遍。
        if (e && typeof e.avatar === 'string' && e.avatarBase64 === undefined) {
          const known = withAvatar(e.avatar);
          if (!known) return sendJson(res, 409, { error: 'unknown avatar, send it in full' });
          e.avatarBase64 = known.avatarBase64;
        }
        const bad = validate(e);
        if (bad) return sendJson(res, 400, { error: bad });

        if (!verifyEntry(e)) {
          stats.rejected++;
          return sendJson(res, 422, { error: 'signature verification failed' });
        }

        const refuse = (reason) => {
          stats.rejected++;
          sendJson(res, 200, { accepted: false, reason });
        };
        const pinned = pins[e.peerId];
        if (pinned && pinned !== e.publicKey) {
          return refuse('publicKey differs from first-seen key (TOFU); use a new peerId to rotate');
        }
        const at = Date.parse(e.statsAt);
        if (at > Date.now() + 24 * 3600 * 1000) return refuse('statsAt more than 24h in the future');

        const prev = entries[e.peerId];
        const prevAt = prev ? Date.parse(prev.statsAt) : -Infinity;
        if (at < prevAt) return refuse('stale (older statsAt)');
        if (at === prevAt) {
          // 同一份再交一遍算成功；同一时刻的另一份，留着原来的。
          if (prev.signature !== e.signature) return refuse('conflicting entry at same statsAt');
        } else {
          const kept = Object.fromEntries(
            FIELDS.filter((k) => e[k] !== undefined).map((k) => [k, e[k]]),
          );
          const grow = sizeOf(kept) - (prev ? sizeOf(prev) : 0);
          // 给已经在榜上的多留四分之一：满了以后他们多走几公里、数字长一位，不能被拒。
          if (grow > 0 && bytes + grow > maxBytes * (prev ? 1.25 : 1)) {
            return refuse('leaderboard is full');
          }
          bytes += grow;
          entries[e.peerId] = kept;
          pins[e.peerId] = e.publicKey;
          changed();
          stats.accepted++;
          log.info('lb', `accepted ${e.peerId.slice(0, 8)}…`);
        }
        sendJson(res, 200, {
          accepted: true,
          reason: '',
          rank: ranking().findIndex((x) => x.peerId === e.peerId) + 1,
          total: ranking().length,
        });
      },
    },
  ];

  const plain = (o) => o !== null && typeof o === 'object' && !Array.isArray(o);

  return {
    name: 'leaderboard',
    routes,
    // 换服务器用（见 server.js 的 /internal/data）：整份带走，整份换上。
    exportData: () => store.data,
    checkData: (d) => {
      if (!plain(d) || !plain(d.entries) || !plain(d.pins)) return 'entries / pins missing';
      for (const [id, e] of Object.entries(d.entries)) {
        const bad = validate(e) ?? (e.peerId === id ? null : 'peerId does not match its key');
        if (bad) return `entry ${id.slice(0, 8)}: ${bad}`;
      }
      if (Object.values(d.pins).some((k) => typeof k !== 'string' || !k)) return 'pins invalid';
      return null;
    },
    importData: async (d) => {
      // 换之前的榜单原样留一份在旁边。
      await store.flush();
      const stamp = new Date().toISOString().replace(/[-:]/g, '').slice(0, 15);
      await fs.promises.copyFile(store.file, `${store.file}.pre-import-${stamp}`).catch((e) => {
        if (e.code !== 'ENOENT') throw e;
      });
      for (const [to, from] of [[entries, d.entries], [pins, d.pins]]) {
        for (const k of Object.keys(to)) delete to[k];
        Object.assign(to, from);
      }
      bytes = Object.values(entries).reduce((n, e) => n + sizeOf(e), 0);
      changed();
      if (!(await store.flush())) throw new Error('could not write leaderboard.json');
      log.info('lb', `imported ${Object.keys(entries).length} entries`);
    },
    status: () => ({
      peers: Object.keys(entries).length,
      memoryMb: +(bytes / 1048576).toFixed(1),
      ...stats,
    }),
    shutdown: () => store.flush(),
  };
};
