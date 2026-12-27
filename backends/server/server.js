'use strict';

// explore_journal backend — single-port, zero-dependency Node server.
//
//   ┌────────────┐   HTTP    ┌───────────────────────────────┐
//   │  frpc / CF │ ────────▶ │ server.js (router + upgrade)  │
//   │   tunnel   │   WS      │  ├─ modules/leaderboard  (HTTP)│
//   └────────────┘           │  └─ modules/group        (WS)  │
//                            └───────────────────────────────┘
//
// Extending: drop a file in `modules/` exporting
//   (cfg) => ({ name, routes?, onUpgrade?, status?, shutdown? })
// and add it to MODULES below. Routes and upgrade paths are namespaced by
// convention (`/<module>/v<N>/…`); the leaderboard keeps its doc-mandated
// root paths (`/entries`, `/avatars`).
//
// Everything is configured via environment variables — see README.md.

const crypto = require('node:crypto');
const http = require('node:http');
const { parse: parseUrl } = require('node:url');
const { Router, sendJson } = require('./lib/router');
const log = require('./lib/log');

const cfg = {
  port: Number(process.env.PORT || 48081),
  host: process.env.HOST || '0.0.0.0',
  dataDir: process.env.DATA_DIR || '/data',
  trustProxy: process.env.TRUST_PROXY === '1',
  // 同一个容器里的管理页 (web-front) 做整机导出导入时用的口令，entrypoint 每次启动随机生成。
  // 单独部署没有它，/internal/data 就不存在。
  internalToken: process.env.EJ_INTERNAL_TOKEN || '',
  // leaderboard
  lbWriteToken: process.env.LB_WRITE_TOKEN || '',
  lbReadsPerMin: Number(process.env.LB_READS_PER_MIN || 60),
  lbWritesPerMin: Number(process.env.LB_WRITES_PER_MIN || 10),
  lbAvatarsPerMin: Number(process.env.LB_AVATARS_PER_MIN || 600),
  lbMaxEntryBytes: Number(process.env.LB_MAX_ENTRY_BYTES || 96 * 1024),
  lbMaxMb: Number(process.env.LB_MAX_MB || 16),
  // group relay
  groupToken: process.env.GROUP_TOKEN || '',
  groupMaxRoomSize: Number(process.env.GROUP_MAX_ROOM_SIZE || 32),
  groupMaxClients: Number(process.env.GROUP_MAX_CLIENTS || 200),
  groupMaxMemoryMb: Number(process.env.GROUP_MAX_MEMORY_MB || 64),
  groupBytesPerSec: Number(process.env.GROUP_BYTES_PER_SEC || 128 * 1024),
  groupConnectsPerMin: Number(process.env.GROUP_CONNECTS_PER_MIN || 30),
  // 新版本检查（lib/update.js），默认开。两个 _MS 是给测试缩短等待用的。
  updateCheck: !['0', 'false', 'no', 'off'].includes(
    (process.env.EJ_UPDATE_CHECK || '').trim().toLowerCase(),
  ),
  updateUrl: process.env.EJ_UPDATE_URL || '',
  selfManifest: process.env.EJ_SELF_MANIFEST || '',
  updateDelayMs: Number(process.env.EJ_UPDATE_DELAY_MS || NaN),
  updateIntervalMs: Number(process.env.EJ_UPDATE_INTERVAL_MS || NaN),
};

// Which modules to run. Both default ON, and an unrecognised value keeps the
// module ON rather than quietly disabling it: the two failure directions are
// "a service you wanted is silently missing" and "a service you tried to turn
// off is still running", and only the first is hard to notice. Unrecognised
// values do warn, so a typo is discoverable in the log.
function moduleEnabled(name) {
  const raw = process.env[`EJ_MODULE_${name.toUpperCase()}`];
  if (raw === undefined || raw === '') return true;
  const v = raw.trim().toLowerCase();
  if (['0', 'false', 'no', 'off'].includes(v)) return false;
  if (['1', 'true', 'yes', 'on'].includes(v)) return true;
  log.warn(
    'main',
    `EJ_MODULE_${name.toUpperCase()}="${raw}" is not a boolean; leaving ${name} enabled`,
  );
  return true;
}

cfg.modules = {
  leaderboard: moduleEnabled('leaderboard'),
  group: moduleEnabled('group'),
};

// A module that is off is not merely unrouted -- it is never constructed, so
// it opens no files, starts no timers, and cannot answer anything. That is the
// point of the switch: running only the leaderboard on a box should not leave
// the relay's state machine resident.
const MODULES = [
  cfg.modules.leaderboard && require('./modules/leaderboard')(cfg),
  cfg.modules.group && require('./modules/group')(cfg),
].filter(Boolean);

if (MODULES.length === 0) {
  // Refusing to start beats listening on a port with nothing behind it: the
  // latter passes every health check while serving 404 to everything real,
  // which is the hardest kind of outage to diagnose.
  log.error(
    'main',
    'every module is disabled (EJ_MODULE_LEADERBOARD and EJ_MODULE_GROUP are both off); ' +
      'nothing would be served, so refusing to start -- enable at least one',
  );
  process.exit(2);
}

const update = require('./lib/update')(cfg);

const router = new Router();
for (const m of MODULES) {
  for (const r of m.routes || []) {
    router.add(r.method, r.pattern, r.handler, { maxBody: r.maxBody, before: r.before });
  }
}

// Built-ins.
router.add('GET', '/healthz', (req, res) => {
  res.writeHead(200, { 'content-type': 'text/plain' });
  res.end('ok');
});
router.add('GET', '/api/status', (req, res) => {
  const mem = process.memoryUsage();
  sendJson(res, 200, {
    uptimeSec: Math.round(process.uptime()),
    rssMb: Math.round(mem.rss / 1048576),
    version: update.version,
    update: update.status(),
    modules: Object.fromEntries(
      MODULES.map((m) => [m.name, m.status ? m.status() : {}]),
    ),
  });
});

// 整机导出 / 导入：所有模块的数据一次拿走、一次换上。端口是对外开的，所以只认本机来的、
// 带着这次启动的口令的；别的一律当成没有这个地址。
if (cfg.internalToken) {
  const secret = Buffer.from(`Bearer ${cfg.internalToken}`);
  const local = (req, res) => {
    const given = Buffer.from(req.headers.authorization || '');
    const from = req.socket.remoteAddress;
    if (
      ['127.0.0.1', '::1', '::ffff:127.0.0.1'].includes(from) &&
      given.length === secret.length &&
      crypto.timingSafeEqual(given, secret)
    ) {
      return true;
    }
    sendJson(res, 404, { error: 'not found' });
    return false;
  };
  const movable = MODULES.filter((m) => m.exportData);
  router.add(
    'GET',
    '/internal/data',
    (req, res) => sendJson(res, 200, Object.fromEntries(movable.map((m) => [m.name, m.exportData()]))),
    { before: local },
  );
  router.add(
    'PUT',
    '/internal/data',
    async (req, res, { body }) => {
      let data;
      try {
        data = JSON.parse(body.toString('utf8'));
      } catch {
        return sendJson(res, 400, { error: 'malformed JSON' });
      }
      const parts = movable.filter((m) => data?.[m.name] !== undefined);
      // 先全部看过一遍，有一样不对就什么都不动。
      for (const m of parts) {
        const bad = m.checkData(data[m.name]);
        if (bad) return sendJson(res, 400, { error: `${m.name}: ${bad}` });
      }
      for (const m of parts) await m.importData(data[m.name]);
      sendJson(res, 200, { imported: parts.map((m) => m.name) });
    },
    { before: local, maxBody: 48 * 1048576 },
  );
}

const server = http.createServer(async (req, res) => {
  if (plain.delete(req.socket)) plain.add(req.socket);
  try {
    const handled = await router.dispatch(req, res);
    if (!handled) sendJson(res, 404, { error: 'not found' });
  } catch (e) {
    log.error('http', `${req.method} ${req.url} → ${e.stack || e}`);
    if (!res.headersSent) sendJson(res, 500, { error: 'internal error' });
    else res.destroy();
  }
});

// 半死不活的连接不能一直占着，但也要给丢包厉害的手机留够重传的时间：一份带头像的成绩
// 有二十几 KB，每秒只走几百字节也得传完。组队的长连接升级之后不受这些限制。
server.headersTimeout = 30000;
server.requestTimeout = 120000;
server.timeout = 120000; // 响应发了一半，对方不收了
// 要比前面的反代留得久（cloudflared 90 秒，Caddy 2 分钟）：由这边先关的话，正好赶上反代
// 拿这条连接发下一个请求，那个请求就丢了。
server.keepAliveTimeout = 125000;

// 普通连接按最近一次来请求的先后排着，太多了就请走最久没动静的那条。光有总数上限的话，
// 谁开上一千条不说话的连接，别人就都进不来了。组队的长连接另有自己的上限，不在这里排。
const MAX_PLAIN = 800;
const plain = new Set();
server.on('connection', (socket) => {
  plain.add(socket);
  socket.on('close', () => plain.delete(socket));
  if (plain.size > MAX_PLAIN) plain.values().next().value.destroy();
});
server.maxConnections = MAX_PLAIN + cfg.groupMaxClients + 100;

server.on('upgrade', (req, socket) => {
  plain.delete(socket);
  // Node hands the socket over without its own error listener; an RST while we
  // are still writing a refusal would otherwise take the whole process down.
  socket.on('error', () => socket.destroy());
  try {
    socket.setTimeout(0);
    const u = parseUrl(req.url, true);
    for (const m of MODULES) {
      if (m.onUpgrade && m.onUpgrade(req, socket, u.pathname, u.query)) return;
    }
    socket.write('HTTP/1.1 404 Not Found\r\nConnection: close\r\n\r\n');
    socket.destroy();
  } catch (e) {
    log.error('ws', `upgrade failed: ${e.stack || e}`);
    socket.destroy();
  }
});

server.listen(cfg.port, cfg.host, () => {
  log.info(
    'main',
    `listening on ${cfg.host}:${server.address().port} data=${cfg.dataDir} ` +
      `modules=${MODULES.map((m) => m.name).join('+')} ` +
      `lbAuth=${cfg.lbWriteToken ? 'on' : 'off'} groupAuth=${cfg.groupToken ? 'on' : 'off'}`,
  );
});

let shuttingDown = false;
function shutdown(sig) {
  if (shuttingDown) return;
  shuttingDown = true;
  log.info('main', `${sig} — shutting down`);
  server.close();
  update.stop();
  const bye = MODULES.map(async (m) => {
    try {
      await m.shutdown?.();
    } catch (e) {
      log.error('main', `${m.name} shutdown: ${e}`);
    }
  });
  // 给组队的告别消息一点时间发出去，榜单要等它写完。盘卡住了也不能一直不退。
  const moment = new Promise((done) => setTimeout(done, 500));
  Promise.all([...bye, moment]).then(() => process.exit(0));
  setTimeout(() => process.exit(0), 5000).unref();
}
process.on('SIGTERM', () => shutdown('SIGTERM'));
process.on('SIGINT', () => shutdown('SIGINT'));

module.exports = { server, cfg };
