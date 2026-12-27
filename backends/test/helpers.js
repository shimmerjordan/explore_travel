'use strict';

// Test helpers: spawn the server on a free port with a temp data dir, a
// minimal RFC 6455 *client* (for relay tests), and an Ed25519 signer that
// mirrors the app's producer so tests can mint fresh valid entries.

const { spawn } = require('node:child_process');
const crypto = require('node:crypto');
const http = require('node:http');
const os = require('node:os');
const fs = require('node:fs');
const path = require('node:path');
const readline = require('node:readline');

const { sortedJson, canonicalOf } = require('../server/lib/canonical');

// 有的用例停掉以后还要拿同一份数据再开一次，所以等整个文件跑完才删。
const dataDirs = [];
process.on('exit', () => {
  for (const d of dataDirs) fs.rmSync(d, { recursive: true, force: true });
});

async function startServer(env = {}) {
  const dataDir = fs.mkdtempSync(path.join(os.tmpdir(), 'ejbe-test-'));
  dataDirs.push(dataDir);
  const child = spawn(
    process.execPath,
    [path.join(__dirname, '..', 'server', 'server.js')],
    {
      env: {
        ...process.env,
        PORT: '0',
        HOST: '127.0.0.1',
        DATA_DIR: dataDir,
        LOG_LEVEL: 'info',
        ...env,
      },
      stdio: ['ignore', 'pipe', 'pipe'],
    },
  );
  child.stderr.on('data', (d) => process.stderr.write(d));
  // 端口让系统挑，看它自己报的是几。先挑好一个再告诉它的话，可能正好有人在用。
  const logs = [];
  const port = await new Promise((resolve, reject) => {
    readline.createInterface({ input: child.stdout }).on('line', (line) => {
      logs.push(line);
      const at = /listening on \S+:(\d+) /.exec(line);
      if (at) resolve(Number(at[1]));
    });
    child.once('exit', (code) => reject(new Error(`server exited early (${code})`)));
    setTimeout(() => reject(new Error('server did not start')), 20000).unref();
  });
  return {
    base: `http://127.0.0.1:${port}`,
    port,
    dataDir,
    logs,
    stop: () =>
      new Promise((resolve) => {
        if (child.exitCode !== null) return resolve();
        child.on('exit', resolve);
        child.kill('SIGTERM');
        setTimeout(() => child.kill('SIGKILL'), 2000).unref();
      }),
  };
}

// ── entry factory ─────────────────────────────────────────────────────

function makeKeyPair() {
  const { publicKey, privateKey } = crypto.generateKeyPairSync('ed25519');
  const raw = publicKey.export({ format: 'der', type: 'spki' }).subarray(-32);
  return { privateKey, publicKeyB64: raw.toString('base64') };
}

function makeEntry(kp, overrides = {}) {
  const entry = {
    peerId: 'peer-a',
    publicKey: kp.publicKeyB64,
    displayName: 'Tester A',
    avatarBase64: '',
    globalKm2: 42.5,
    globalPercent: 0.0000000833,
    monthKm2: { '2026-07': 42.5 },
    statsAt: '2026-07-10T00:00:00.000Z',
    ...overrides,
  };
  const bytes = Buffer.from(sortedJson(canonicalOf(entry)), 'utf8');
  entry.signature = crypto.sign(null, bytes, kp.privateKey).toString('base64');
  return entry;
}

// ── minimal WebSocket client ──────────────────────────────────────────

/** 只收发二进制消息的最小客户端，另外记下服务端给的关闭码。 */
class WsTestClient {
  constructor(socket, head = Buffer.alloc(0)) {
    this.socket = socket;
    this.messages = [];
    this.waiters = [];
    this.closeCode = null;
    this.closed = new Promise((r) => socket.on('close', () => r(this.closeCode)));
    socket.on('error', () => {});
    let buf = head;
    const parse = () => {
      while (buf.length >= 2) {
        const op = buf[0] & 0x0f;
        let len = buf[1] & 0x7f;
        let off = 2;
        if (len === 126) {
          if (buf.length < 4) return;
          len = buf.readUInt16BE(2);
          off = 4;
        } else if (len === 127) {
          if (buf.length < 10) return;
          len = Number(buf.readBigUInt64BE(2));
          off = 10;
        }
        if (buf.length < off + len) return;
        const payload = Buffer.from(buf.subarray(off, off + len));
        buf = buf.subarray(off + len);
        if (op === 0x2) {
          this.messages.push(payload);
          for (const w of this.waiters.splice(0)) w();
        } else if (op === 0x8) {
          this.closeCode = payload.readUInt16BE(0);
        }
      }
    };
    socket.on('data', (d) => {
      buf = Buffer.concat([buf, d]);
      parse();
    });
    parse();
  }

  frame(op, payload, { fin = true } = {}) {
    const mask = crypto.randomBytes(4);
    const masked = Buffer.from(payload);
    for (let i = 0; i < masked.length; i++) masked[i] ^= mask[i & 3];
    let header;
    if (payload.length < 126) {
      header = Buffer.from([0, 0x80 | payload.length]);
    } else if (payload.length < 65536) {
      header = Buffer.alloc(4);
      header[1] = 0x80 | 126;
      header.writeUInt16BE(payload.length, 2);
    } else {
      header = Buffer.alloc(10);
      header[1] = 0x80 | 127;
      header.writeBigUInt64BE(BigInt(payload.length), 2);
    }
    header[0] = (fin ? 0x80 : 0) | op;
    return Buffer.concat([header, mask, masked]);
  }

  send(payload) {
    this.socket.write(this.frame(0x2, payload));
  }

  /** 取出第一条满足 [want] 的消息；还没到就等。 */
  async next(want = () => true, timeoutMs = 3000) {
    const deadline = Date.now() + timeoutMs;
    while (true) {
      const i = this.messages.findIndex(want);
      if (i >= 0) return this.messages.splice(i, 1)[0];
      const left = deadline - Date.now();
      if (left <= 0) throw new Error('ws message timeout');
      await new Promise((resolve) => {
        const t = setTimeout(resolve, left);
        this.waiters.push(() => {
          clearTimeout(t);
          resolve();
        });
      });
    }
  }

  close() {
    this.socket.destroy();
  }
}

function wsConnect(port, path_, headers = {}) {
  return new Promise((resolve, reject) => {
    const req = http.request({
      host: '127.0.0.1',
      port,
      path: path_,
      headers: {
        Connection: 'Upgrade',
        Upgrade: 'websocket',
        'Sec-WebSocket-Key': crypto.randomBytes(16).toString('base64'),
        'Sec-WebSocket-Version': '13',
        ...headers,
      },
    });
    req.on('upgrade', (res, socket, head) => resolve(new WsTestClient(socket, head)));
    req.on('response', (res) => {
      let body = '';
      res.on('data', (d) => (body += d));
      res.on('end', () => reject(new Error(`upgrade refused: HTTP ${res.statusCode} ${body}`)));
    });
    req.on('error', reject);
    req.end();
  });
}

// ── group protocol v2 client ──────────────────────────────────────────

const ALL = 0xff;

function readPeers(buf, off) {
  const out = [];
  while (off < buf.length) {
    const len = buf[off + 2];
    out.push({
      slot: buf[off],
      online: buf[off + 1] === 1,
      id: buf.toString('utf8', off + 3, off + 3 + len),
    });
    off += 3 + len;
  }
  return out;
}

function decodeGroupFrame(b) {
  switch (b[0]) {
    case 0x10:
      return {
        type: 'welcome',
        boot: b.readUInt32BE(1),
        stateSeq: b.readUInt32BE(5),
        msgSeq: b.readUInt32BE(9),
        me: b[13],
        peers: readPeers(b, 14),
      };
    case 0x11:
      return { type: 'peer', ...readPeers(b, 1)[0] };
    case 0x12: {
      const states = [];
      let off = 5;
      while (off < b.length) {
        const len = b.readUInt16BE(off + 2);
        states.push({
          slot: b[off],
          key: b[off + 1],
          data: b.toString('utf8', off + 4, off + 4 + len),
        });
        off += 4 + len;
      }
      return { type: 'states', seq: b.readUInt32BE(1), states };
    }
    case 0x13:
      return {
        type: 'msg',
        seq: b.readUInt32BE(1),
        from: b[5],
        cid: b.readUInt32BE(6),
        data: b.toString('utf8', 10),
      };
    case 0x14:
      return { type: 'ack', cid: b.readUInt32BE(1) };
    default:
      throw new Error(`unknown frame 0x${b[0].toString(16)}`);
  }
}

/** 一个说协议 v2 的成员。载荷在测试里都用普通字符串。 */
class GroupClient {
  constructor(ws, welcome) {
    this.ws = ws;
    this.welcome = welcome;
  }

  static async join(port, group, peer, { since, token } = {}) {
    const ws = await wsConnect(
      port,
      `/group/v2/ws?group=${group}&peer=${peer}${since ? `&since=${since}` : ''}`,
      token ? { authorization: `Bearer ${token}` } : {},
    );
    const c = new GroupClient(ws, null);
    c.welcome = await c.next('welcome');
    return c;
  }

  state(key, data) {
    this.ws.send(Buffer.concat([Buffer.from([0x01, key]), Buffer.from(data)]));
  }

  msg(to, cid, data) {
    const head = Buffer.alloc(6);
    head[0] = 0x02;
    head[1] = to;
    head.writeUInt32BE(cid, 2);
    this.ws.send(Buffer.concat([head, Buffer.from(data)]));
  }

  rate(seconds) {
    this.ws.send(Buffer.from([0x03, seconds]));
  }

  /** 下一个指定类型的帧（跳过其它类型的，留给别的断言）。 */
  async next(type, timeoutMs) {
    const code = { welcome: 0x10, peer: 0x11, states: 0x12, msg: 0x13, ack: 0x14 }[type];
    return decodeGroupFrame(await this.ws.next((b) => b[0] === code, timeoutMs));
  }

  /** 断言 [ms] 内没有这种帧。 */
  async none(type, ms = 150) {
    let got;
    try {
      got = await this.next(type, ms);
    } catch {
      return;
    }
    throw new Error(`unexpected ${type}: ${JSON.stringify(got)}`);
  }

  close() {
    this.ws.close();
  }
}

module.exports = { ALL, GroupClient, startServer, makeKeyPair, makeEntry, wsConnect };
