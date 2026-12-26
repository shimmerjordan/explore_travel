'use strict';

// 极简服务端 WebSocket（RFC 6455），刚好够组队中继用：二进制消息、分片、
// ping/pong、关闭。不做 permessage-deflate（载荷是密文，压不动）、不做客户端
// 模式，省掉一个依赖。

const crypto = require('node:crypto');
const { EventEmitter } = require('node:events');

const GUID = '258EAFA5-E914-47DA-95CA-C5AB0DC85B11';

const OP_CONT = 0x0;
const OP_BIN = 0x2;
const OP_CLOSE = 0x8;
const OP_PING = 0x9;
const OP_PONG = 0xa;

// 每帧按「载荷 + 这么多」计费：只数载荷的话，一秒几万个空帧几乎不占额度，
// 却能把 CPU 占满。
const FRAME_COST = 64;

// 一条消息最多分成几片。只看总字节的话，空的续帧可以一直发下去，每片占的那点内存
// 却越积越多。
const MAX_FRAGMENTS = 256;

// 保险丝。正常发送由上层看着 writableLength 走，够不到这里；只有对端猛发
// ping 或消息、又从不读我们的回应时才会触发。
const MAX_BUFFERED = 256 * 1024;

/** 是不是一个合法的 WebSocket 升级请求。 */
function isUpgrade({ headers }) {
  return Boolean(
    headers['sec-websocket-key'] &&
      headers['sec-websocket-version'] === '13' &&
      /upgrade/i.test(String(headers.connection || '')) &&
      String(headers.upgrade || '').toLowerCase() === 'websocket',
  );
}

/** 完成握手并包好 socket。先用 [isUpgrade] 确认过再调。 */
function acceptUpgrade(req, socket, opts = {}) {
  const accept = crypto
    .createHash('sha1')
    .update(req.headers['sec-websocket-key'] + GUID)
    .digest('base64');
  socket.write(
    'HTTP/1.1 101 Switching Protocols\r\n' +
      'Upgrade: websocket\r\n' +
      'Connection: Upgrade\r\n' +
      `Sec-WebSocket-Accept: ${accept}\r\n\r\n`,
  );
  return new WsConn(socket, opts);
}

/**
 * 把若干段拼成一帧（服务端发出的帧不掩码）。拼好的帧可以原样发给很多人，
 * 所以单独占一块内存：从公共池里切的小块会把整个 8 KB 池页一起留住。
 */
function encodeFrame(op, ...parts) {
  let len = 0;
  for (const p of parts) len += p.length;
  const head = len < 126 ? 2 : len < 65536 ? 4 : 10;
  const out = Buffer.allocUnsafeSlow(head + len);
  out[0] = 0x80 | op;
  if (head === 2) {
    out[1] = len;
  } else if (head === 4) {
    out[1] = 126;
    out.writeUInt16BE(len, 2);
  } else {
    out[1] = 127;
    out.writeBigUInt64BE(BigInt(len), 2);
  }
  let off = head;
  for (const p of parts) {
    out.set(p, off);
    off += p.length;
  }
  return out;
}

/** 一条二进制消息对应的完整帧。 */
const binaryFrame = (...parts) => encodeFrame(OP_BIN, ...parts);

class WsConn extends EventEmitter {
  /**
   * 事件：'message'(Buffer)、'close'()，都只在连接还活着时发，'close' 只发一次。
   *
   * @param {import('node:net').Socket} socket
   * @param {{maxMessage?: number, bytesPerSec?: number}} opts
   */
  constructor(socket, opts = {}) {
    super();
    this.socket = socket;
    this.maxMessage = opts.maxMessage ?? 64 * 1024;
    this.bytesPerSec = opts.bytesPerSec ?? Infinity;
    this.closed = false;
    /** 最近一次收到任何字节的时间。socket.setTimeout 会被我们自己的写操作
     *  重置，看不出「对面早就没了」，所以自己记。 */
    this.lastRx = Date.now();
    this._buf = Buffer.alloc(0);
    this._frags = null;
    this._fragLen = 0;
    this._credit = this.bytesPerSec * 2;
    this._creditAt = this.lastRx;

    socket.setNoDelay(true);
    socket.setKeepAlive(true, 60000);
    socket.on('data', (d) => this._onData(d));
    // http 服务的 socket 允许半开，对端直接断开时只有 'end'，得自己收尾。
    socket.on('end', () => this.destroy());
    socket.on('error', () => this.destroy());
    socket.on('close', () => this._closed());
  }

  /** 还排在用户态、没交给内核的字节数。 */
  get writableLength() {
    return this.socket.writableLength;
  }

  /**
   * 发一个拼好的帧。[onFlushed] 在它交给内核之后调用——上层靠它接着往下发。
   * 用它而不是 'drain'：drain 只在超过高水位（64 KB）之后才会有，而我们在远低于
   * 那里的地方就停手了。
   */
  sendFrame(frame, onFlushed) {
    if (this.closed || this.socket.destroyed) return;
    if (this.socket.writableLength > MAX_BUFFERED) {
      this.destroy();
      return;
    }
    this.socket.write(frame, onFlushed);
  }

  close(code = 1000, reason = '') {
    if (this.closed) return;
    const payload = Buffer.alloc(2 + Buffer.byteLength(reason));
    payload.writeUInt16BE(code, 0);
    payload.write(reason, 2);
    this.sendFrame(encodeFrame(OP_CLOSE, payload));
    this._closed();
    // 留一点时间让关闭帧发出去，再硬断。
    setTimeout(() => this.socket.destroy(), 250).unref();
  }

  destroy() {
    this.socket.destroy();
    this._closed();
  }

  _closed() {
    if (this.closed) return;
    this.closed = true;
    this.emit('close');
  }

  _onData(d) {
    if (this.closed) return;
    this.lastRx = Date.now();
    this._buf = this._buf.length ? Buffer.concat([this._buf, d]) : d;
    while (!this.closed) {
      const frame = this._parseFrame();
      if (!frame) break;
      this._credit -= frame.payload.length + FRAME_COST;
      this._onFrame(frame);
    }
    this._throttle();
  }

  /** 超速就停读一会儿：TCP 窗口满了对端自然慢下来，一个字节都不丢。 */
  _throttle() {
    if (this.bytesPerSec === Infinity || this.closed) return;
    const now = Date.now();
    this._credit = Math.min(
      this.bytesPerSec * 2,
      this._credit + ((now - this._creditAt) * this.bytesPerSec) / 1000,
    );
    this._creditAt = now;
    if (this._credit >= 0 || this.socket.isPaused()) return;
    this.socket.pause();
    setTimeout(
      () => this.socket.resume(),
      Math.ceil((-this._credit * 1000) / this.bytesPerSec),
    ).unref();
  }

  /** 取出一个完整的帧；字节还不够、或因违反协议断开时返回 null。 */
  _parseFrame() {
    const b = this._buf;
    if (b.length < 2) return null;
    const fin = (b[0] & 0x80) !== 0;
    const op = b[0] & 0x0f;
    let len = b[1] & 0x7f;
    let off = 2;
    // 没协商过扩展，保留位必须为 0；客户端的帧必须掩码；控制帧不许分片、
    // 不许超过 125 字节。
    if ((b[0] & 0x70) !== 0 || (b[1] & 0x80) === 0 || (op >= 8 && (!fin || len > 125))) {
      this.destroy();
      return null;
    }
    if (len === 126) {
      if (b.length < 4) return null;
      len = b.readUInt16BE(2);
      off = 4;
    } else if (len === 127) {
      if (b.length < 10) return null;
      len = Number(b.readBigUInt64BE(2));
      off = 10;
    }
    if (op < 8 && this._fragLen + len > this.maxMessage) {
      this.close(1009);
      return null;
    }
    if (b.length < off + 4 + len) return null;
    const mask = b.subarray(off, off + 4);
    off += 4;
    const payload = Buffer.allocUnsafe(len);
    for (let i = 0; i < len; i++) payload[i] = b[off + i] ^ mask[i & 3];
    this._buf = b.subarray(off + len);
    return { fin, op, payload };
  }

  _onFrame({ fin, op, payload }) {
    switch (op) {
      case OP_BIN:
        if (this._frags) return this.close(1002);
        if (fin) {
          this.emit('message', payload);
        } else {
          this._frags = [payload];
          this._fragLen = payload.length;
        }
        break;
      case OP_CONT: {
        if (!this._frags) return this.close(1002);
        if (this._frags.length >= MAX_FRAGMENTS) return this.close(1009);
        this._frags.push(payload);
        this._fragLen += payload.length;
        if (fin) {
          const whole = Buffer.concat(this._frags, this._fragLen);
          this._frags = null;
          this._fragLen = 0;
          this.emit('message', whole);
        }
        break;
      }
      case OP_PING:
        this.sendFrame(encodeFrame(OP_PONG, payload));
        break;
      case OP_PONG:
        break;
      case OP_CLOSE:
        this.close(1000);
        break;
      default:
        // 文本帧和保留的操作码：协议里没有。
        this.close(1003);
    }
  }
}

module.exports = { acceptUpgrade, binaryFrame, isUpgrade, WsConn };
