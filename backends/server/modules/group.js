'use strict';

// 组队中继：按房间转发，内容一律看不懂也不去看。
//
// 协议里只有两样东西：
//   状态 —— 只关心最新值（个人资料、位置、正在放的歌、排行榜条目），每人每种
//           只存一份，新的盖掉旧的；
//   消息 —— 必须送到、按序、只到一次（聊天、语音分块），进房间的环形缓冲。
//
// 环就是队列，连接只有两个游标（stateSeq、msgSeq）。`pump` 按游标把没给过的东西
// 发出去，只在这条连接的发送缓冲快空了才接着发。慢的人只是游标落后，不会在这里
// 攒内存；位置不会排在一大段语音后面；断线重连带着游标回来就能接上。
// 没有第二套补发机制。
//
// 端点 GET /group/v2/ws?group=&peer=&since=<boot>.<stateSeq>.<msgSeq>，
// 口令放 `authorization: Bearer`。帧格式见 backends/README.md。

const crypto = require('node:crypto');

const { sendJson } = require('../lib/router');
const { acceptUpgrade, binaryFrame, isUpgrade } = require('../lib/ws');
const { RateLimiter, clientIp } = require('../lib/ratelimit');
const log = require('../lib/log');

const C_STATE = 0x01;
const C_MSG = 0x02;
const C_RATE = 0x03;
const S_WELCOME = 0x10;
const S_PEER = 0x11;
const S_STATES = 0x12;
const S_MSG = 0x13;
const S_ACK = 0x14;

const TO_ALL = 0xff;
/** 唯一受 RATE 限制的状态：别的状态变得少，来了就发。 */
const KEY_POSITION = 1;
const MAX_KEYS = 8;

const MAX_MSG = 8 * 1024;
/** 一个人全部状态的上限，也就保证了单条装得进帧里的 u16 长度。 */
const MAX_PEER_STATE = 0xffff;
/** 发送缓冲低于这么多才接着发。越小，新位置插到排队的语音前面就越快。 */
const LOW_WATER = 16 * 1024;
const RING_ITEMS = 500;
const RING_BYTES = 8 * 1024 * 1024;
/** 房间里的席位，含暂时离线的人（他们回来还要收消息）。 */
const MAX_SLOTS = 64;
const MAX_ROOMS = 1000;
/** 每条状态、每条消息除内容外的大致开销，计入内存账。 */
const ITEM_COST = 200;

const HTTP_REASON = {
  400: 'Bad Request',
  401: 'Unauthorized',
  409: 'Conflict',
  426: 'Upgrade Required',
  429: 'Too Many Requests',
  503: 'Service Unavailable',
};

/** 升级请求没被接受时的 HTTP 回应。 */
function refuse(socket, status, message) {
  const body = JSON.stringify({ error: message });
  socket.end(
    `HTTP/1.1 ${status} ${HTTP_REASON[status]}\r\n` +
      (status === 426 ? 'Upgrade: websocket\r\n' : '') +
      'Content-Type: application/json; charset=utf-8\r\n' +
      `Content-Length: ${Buffer.byteLength(body)}\r\n` +
      `Connection: close\r\n\r\n${body}`,
    () => socket.destroy(),
  );
}

function parseSince(raw) {
  const m = /^(\d{1,10})\.(\d{1,10})\.(\d{1,10})$/.exec(String(raw || ''));
  return m && { boot: Number(m[1]), stateSeq: Number(m[2]), msgSeq: Number(m[3]) };
}

module.exports = function groupModule(cfg) {
  const maxRoomSize = cfg.groupMaxRoomSize ?? 32;
  const maxClients = cfg.groupMaxClients ?? 200;
  const maxMemory = (cfg.groupMaxMemoryMb ?? 64) * 1024 * 1024;
  const bytesPerSec = cfg.groupBytesPerSec ?? 128 * 1024;
  const idleMs = cfg.groupIdleMs ?? 120 * 1000;
  const ttlMs = cfg.groupTtlMs ?? 24 * 3600 * 1000;
  const connectLimit = new RateLimiter(cfg.groupConnectsPerMin ?? 30);

  /** 房间，按最近活跃排序（最久没动静的在最前）。 */
  const rooms = new Map();
  let clients = 0;
  let memory = 0;
  const stats = { messages: 0, bytesIn: 0, bytesOut: 0 };

  // ── 房间 ────────────────────────────────────────────────────────────

  function openRoom(id) {
    let room = rooms.get(id);
    if (!room) {
      for (const old of rooms.values()) {
        if (rooms.size < MAX_ROOMS) break;
        if (!old.online) dropRoom(old);
      }
      room = {
        id,
        // 每个房间自己的随机号。服务器重启、房间被回收再建，都会让它变，客户端
        // 据此知道「这边什么都不记得了」。
        boot: crypto.randomInt(1, 2 ** 32),
        slots: new Map(), // peerId → slot
        online: 0,
        stateSeq: 0,
        msgSeq: 0,
        ring: [], // {seq, at, from, to, key, frame}
        ringBytes: 0,
        seen: new Set(), // 环里每条消息的 key，挡住重发
        lastSeen: Date.now(),
      };
      rooms.set(id, room);
    }
    return room;
  }

  function touch(room) {
    room.lastSeen = Date.now();
    rooms.delete(room.id);
    rooms.set(room.id, room);
  }

  function dropRoom(room) {
    trimRing(room, room.ring.length);
    for (const slot of [...room.slots.values()]) dropSlot(room, slot);
    rooms.delete(room.id);
  }

  /** 丢掉环里最旧的 n 条。 */
  function trimRing(room, n) {
    for (const m of room.ring.splice(0, n)) forget(room, m);
  }

  function forget(room, m) {
    room.seen.delete(m.key);
    room.ringBytes -= m.frame.length;
    memory -= m.frame.length + ITEM_COST;
  }

  function dropSlot(room, slot) {
    // 席位号会给下一个人用，环里留着他的消息就会算到别人头上。
    room.ring = room.ring.filter((m) => {
      if (m.from !== slot.index && m.to !== slot.index) return true;
      forget(room, m);
      return false;
    });
    memory -= slot.stateBytes;
    room.slots.delete(slot.peerId);
  }

  /** 给 peerId 一个席位；回来的人拿回原来那个。房间实在满了返回 null。 */
  function takeSlot(room, peerId) {
    const had = room.slots.get(peerId);
    if (had) return had;
    if (room.slots.size >= MAX_SLOTS) {
      let oldest = null;
      for (const s of room.slots.values()) {
        if (!s.client && (!oldest || s.lastSeen < oldest.lastSeen)) oldest = s;
      }
      if (!oldest) return null;
      dropSlot(room, oldest);
    }
    const used = new Set([...room.slots.values()].map((s) => s.index));
    let index = 0;
    while (used.has(index)) index++;
    const slot = {
      index,
      peerId,
      client: null,
      states: new Map(), // key → {rev, data}
      stateBytes: 0,
      lastSeen: Date.now(),
    };
    room.slots.set(peerId, slot);
    return slot;
  }

  /** 超出总内存时从最久没动静的房间开始丢，但不丢 [active] 刚收到的那条。 */
  function fitMemory(active) {
    for (const room of rooms.values()) {
      if (memory <= maxMemory) return;
      if (!room.online) dropRoom(room);
      const keep = room === active ? 1 : 0;
      while (memory > maxMemory && room.ring.length > keep) trimRing(room, 1);
      for (const slot of [...room.slots.values()]) {
        if (memory > maxMemory && !slot.client) dropSlot(room, slot);
      }
    }
  }

  // ── 发送 ────────────────────────────────────────────────────────────

  function send(c, frame) {
    stats.bytesOut += frame.length;
    c.conn.sendFrame(frame, c.onFlushed);
  }

  /**
   * 把这条连接还没收到的东西往外发：先状态，后消息。发送缓冲里还有一截就停手，
   * 等它交给内核后再从头判断一遍——所以新来的位置总能排到剩下的语音前面。
   */
  function pump(c) {
    while (!c.conn.closed && c.conn.writableLength < LOW_WATER) {
      const frame = nextStates(c) || nextMessage(c);
      if (!frame) return;
      send(c, frame);
    }
  }

  function pumpAll(room) {
    for (const s of room.slots.values()) if (s.client) pump(s.client);
  }

  /** 下一帧 STATES；没有该发的（或只有位置、还没到点）返回 null。 */
  function nextStates(c) {
    const { room } = c;
    if (c.stateSeq === room.stateSeq) return null;
    const due = [];
    let urgent = false;
    for (const slot of room.slots.values()) {
      if (slot === c.slot) continue;
      for (const [key, st] of slot.states) {
        if (st.rev <= c.stateSeq) continue;
        due.push({ slot, key, rev: st.rev, data: st.data });
        if (key !== KEY_POSITION) urgent = true;
      }
    }
    if (due.length === 0) {
      c.stateSeq = room.stateSeq;
      return null;
    }
    const now = Date.now();
    const wait = c.positionAt + c.rateMs - now;
    if (!urgent && wait > 0) {
      c.timer ??= setTimeout(() => {
        c.timer = null;
        pump(c);
      }, wait).unref();
      return null;
    }
    // 只有一个游标，所以按版本号从小到大发，压着的位置也跟着一起走；太长就分几帧，
    // 每帧的游标是它带到的最后一条。
    due.sort((a, b) => a.rev - b.rev);
    const parts = [];
    let size = 0;
    let seq = room.stateSeq;
    for (const [i, s] of due.entries()) {
      if (size > 0 && size + s.data.length > LOW_WATER) {
        seq = due[i - 1].rev;
        break;
      }
      const head = Buffer.alloc(4);
      head[0] = s.slot.index;
      head[1] = s.key;
      head.writeUInt16BE(s.data.length, 2);
      parts.push(head, s.data);
      size += 4 + s.data.length;
      if (s.key === KEY_POSITION) c.positionAt = now;
    }
    c.stateSeq = seq;
    const head = Buffer.alloc(5);
    head[0] = S_STATES;
    head.writeUInt32BE(seq, 1);
    return binaryFrame(head, ...parts);
  }

  /** 环里下一条给这个人的消息。 */
  function nextMessage(c) {
    const { room } = c;
    if (c.msgSeq === room.msgSeq) return null;
    const { ring } = room;
    let lo = 0;
    let hi = ring.length;
    while (lo < hi) {
      const mid = (lo + hi) >> 1;
      if (ring[mid].seq > c.msgSeq) hi = mid;
      else lo = mid + 1;
    }
    for (; lo < ring.length; lo++) {
      const m = ring[lo];
      c.msgSeq = m.seq;
      if (m.from !== c.slot.index && (m.to === TO_ALL || m.to === c.slot.index)) {
        return m.frame;
      }
    }
    c.msgSeq = room.msgSeq;
    return null;
  }

  // ── 收到的帧 ─────────────────────────────────────────────────────────

  function onFrame(c, buf) {
    stats.bytesIn += buf.length;
    if (buf[0] === C_STATE && buf.length >= 2) {
      onState(c, buf[1], buf.subarray(2));
    } else if (buf[0] === C_MSG && buf.length >= 6 && buf.length <= 6 + MAX_MSG) {
      onMessage(c, buf[1], buf.readUInt32BE(2), buf.subarray(6));
    } else if (buf[0] === C_RATE && buf.length === 2) {
      c.rateMs = buf[1] * 1000;
      clearTimeout(c.timer);
      c.timer = null;
      pump(c);
    } else {
      c.conn.close(1002, 'bad frame');
    }
  }

  function onState(c, key, data) {
    const { room, slot } = c;
    const old = slot.states.get(key);
    const grow = old ? data.length - old.data.length : data.length + ITEM_COST;
    if (key >= MAX_KEYS || slot.stateBytes + grow > MAX_PEER_STATE) return;
    // 另拷一份：收到的帧可能是公共池里的一小块，存着它会把整页一起留住。
    const copy = Buffer.allocUnsafeSlow(data.length);
    copy.set(data);
    slot.states.set(key, { rev: ++room.stateSeq, data: copy });
    slot.stateBytes += grow;
    memory += grow;
    touch(room);
    fitMemory(room);
    pumpAll(room);
  }

  function onMessage(c, to, cid, payload) {
    const { room, slot } = c;
    const key = slot.index * 2 ** 32 + cid;
    if (!room.seen.has(key)) {
      const head = Buffer.alloc(10);
      head[0] = S_MSG;
      head.writeUInt32BE(++room.msgSeq, 1);
      head[5] = slot.index;
      head.writeUInt32BE(cid, 6);
      const frame = binaryFrame(head, payload);
      room.seen.add(key);
      room.ring.push({ seq: room.msgSeq, at: Date.now(), from: slot.index, to, key, frame });
      room.ringBytes += frame.length;
      memory += frame.length + ITEM_COST;
      stats.messages++;
      while (room.ring.length > RING_ITEMS || room.ringBytes > RING_BYTES) trimRing(room, 1);
      touch(room);
      fitMemory(room);
    }
    const ack = Buffer.alloc(5);
    ack[0] = S_ACK;
    ack.writeUInt32BE(cid, 1);
    send(c, binaryFrame(ack));
    pumpAll(room);
  }

  // ── 进出 ────────────────────────────────────────────────────────────

  function peerEntry(slot) {
    const id = Buffer.from(slot.peerId);
    return Buffer.concat([Buffer.from([slot.index, slot.client ? 1 : 0, id.length]), id]);
  }

  function announce(room, slot) {
    const frame = binaryFrame(Buffer.from([S_PEER]), peerEntry(slot));
    for (const s of room.slots.values()) {
      if (s !== slot && s.client) send(s.client, frame);
    }
  }

  function join(room, slot, conn, since) {
    const old = slot.client;
    const c = {
      room,
      slot,
      conn,
      stateSeq: 0,
      msgSeq: 0,
      rateMs: 2000,
      positionAt: 0,
      timer: null,
      onFlushed: () => pump(c),
    };
    if (!since) {
      // 第一次来：要所有人的最新状态，不补聊天记录。
      c.msgSeq = room.msgSeq;
    } else if (
      since.boot === room.boot &&
      since.stateSeq <= room.stateSeq &&
      since.msgSeq <= room.msgSeq
    ) {
      c.stateSeq = since.stateSeq;
      c.msgSeq = since.msgSeq;
    }
    // 其余情况（他记得的是上一个房间）从头给，已经收过的由他自己去重。

    slot.client = c;
    clients++;
    if (old) {
      old.conn.close(4001, 'replaced');
    } else {
      room.online++;
      announce(room, slot);
    }
    touch(room);
    const who = `${slot.peerId.slice(0, 8)} @ ${room.id.slice(0, 8)}`;
    log.info('group', `join ${who} (${room.online} online)`);

    const head = Buffer.alloc(14);
    head[0] = S_WELCOME;
    head.writeUInt32BE(room.boot, 1);
    head.writeUInt32BE(c.stateSeq, 5);
    head.writeUInt32BE(c.msgSeq, 9);
    head[13] = slot.index;
    const others = [...room.slots.values()].filter((s) => s !== slot);
    send(c, binaryFrame(head, ...others.map(peerEntry)));

    conn.on('message', (buf) => {
      try {
        onFrame(c, buf);
      } catch (e) {
        // 一条连接的坏数据不能带倒整个服务。
        log.error('group', `${who}: ${e.stack || e}`);
        conn.destroy();
      }
    });
    conn.on('close', () => {
      clients--;
      clearTimeout(c.timer);
      if (slot.client !== c) return; // 已经被同一个人的新连接顶掉
      slot.client = null;
      slot.lastSeen = Date.now();
      room.online--;
      touch(room);
      announce(room, slot);
      log.info('group', `leave ${who} (${room.online} online)`);
    });
    pump(c);
  }

  function authorized(req) {
    if (!cfg.groupToken) return true;
    const m = /^Bearer (.*)$/i.exec(String(req.headers.authorization || ''));
    if (!m) return false;
    // 请求头里放不下中文，App 会先做百分号编码；手工用 curl 的人写原文也认。
    const given = [m[1]];
    try {
      given.push(decodeURIComponent(m[1]));
    } catch {
      /* 本来就不是编码过的 */
    }
    const digest = (s) => crypto.createHash('sha256').update(s).digest();
    const want = digest(cfg.groupToken);
    return given.some((s) => crypto.timingSafeEqual(digest(s), want));
  }

  const sweeper = setInterval(() => {
    const now = Date.now();
    for (const room of [...rooms.values()]) {
      for (const slot of [...room.slots.values()]) {
        if (slot.client) {
          if (now - slot.client.conn.lastRx > idleMs) slot.client.conn.destroy();
        } else if (now - slot.lastSeen > ttlMs) {
          dropSlot(room, slot);
        }
      }
      const fresh = room.ring.findIndex((m) => now - m.at <= ttlMs);
      trimRing(room, fresh < 0 ? room.ring.length : fresh);
      if (!room.online && now - room.lastSeen > ttlMs) dropRoom(room);
    }
  }, Math.min(20000, idleMs / 4, ttlMs / 4));
  sweeper.unref();

  const needUpgrade = (error) => (req, res) => {
    res.setHeader('upgrade', 'websocket');
    sendJson(res, 426, { error });
  };

  return {
    name: 'group',
    routes: [
      { method: 'GET', pattern: '/group/v1/ws', handler: needUpgrade('请升级 App') },
      { method: 'GET', pattern: '/group/v1/info', handler: needUpgrade('请升级 App') },
      {
        // 走到这里说明「升级」被前面的反向代理去掉了。回 404 会让 App 以为服务端
        // 太旧。
        method: 'GET',
        pattern: '/group/v2/ws',
        handler: needUpgrade('这里只接受 WebSocket，请让反向代理转发 Upgrade'),
      },
      {
        method: 'GET',
        pattern: '/group/v2/info',
        handler: (req, res) => {
          sendJson(res, 200, {
            service: 'explore_journal-group-relay',
            v: 2,
            auth: Boolean(cfg.groupToken),
          });
        },
      },
    ],
    /** @returns 这个升级请求归不归本模块管。 */
    onUpgrade(req, socket, pathname, query) {
      if (pathname.startsWith('/group/v1/')) {
        refuse(socket, 426, '请升级 App');
        return true;
      }
      // /info 也接受升级：App 的「测试连接」要连 WebSocket 这一段一起试（反向代理
      // 没开升级是最常见的错），又不该为此在房间里占一个席位。
      const probe = pathname === '/group/v2/info';
      if (!probe && pathname !== '/group/v2/ws') return false;
      if (!connectLimit.allow(clientIp(req, cfg.trustProxy))) {
        refuse(socket, 429, '连接太频繁');
        return true;
      }
      if (!authorized(req)) {
        refuse(socket, 401, '访问口令不对');
        return true;
      }
      if (!isUpgrade(req)) {
        refuse(socket, 400, '不是合法的 WebSocket 请求');
        return true;
      }
      if (probe) {
        acceptUpgrade(req, socket).close(1000);
        return true;
      }
      const group = String(query.group || '');
      const peer = String(query.peer || '');
      if (!/^[a-z0-9]{1,64}$/.test(group) || !/^[\x21-\x7e]{1,128}$/.test(peer)) {
        refuse(socket, 400, 'group 或 peer 不合法');
        return true;
      }
      // 旧连接还挂着的人是来接替自己的，人数不变，满了也让他进：手机换个网，旧连接
      // 其实已经断了，只是这边要等到没动静的期限才知道。
      const back = rooms.get(group)?.slots.get(peer)?.client;
      if (!back && clients >= maxClients) {
        refuse(socket, 503, '服务器连接数已满');
        return true;
      }
      const room = openRoom(group);
      const slot = back || room.online < maxRoomSize ? takeSlot(room, peer) : null;
      if (!slot) {
        refuse(socket, 409, '房间已满');
        return true;
      }
      const conn = acceptUpgrade(req, socket, {
        maxMessage: MAX_PEER_STATE + 16,
        bytesPerSec,
      });
      join(room, slot, conn, parseSince(query.since));
      return true;
    },
    status: () => ({ rooms: rooms.size, clients, memoryBytes: memory, ...stats }),
    shutdown: () => {
      clearInterval(sweeper);
      for (const room of rooms.values()) {
        for (const slot of room.slots.values()) slot.client?.conn.close(1001, 'shutdown');
      }
    },
  };
};
