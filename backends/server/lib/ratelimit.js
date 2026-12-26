'use strict';

const { BlockList, isIP } = require('node:net');

// Token-bucket rate limiter keyed by an arbitrary string (usually IP).
// Buckets are pruned lazily so a scan of the whole map never happens on
// the hot path.

class RateLimiter {
  /**
   * @param {number} ratePerMin sustained tokens per minute
   * @param {number} [burst] bucket capacity (default = ratePerMin)
   */
  constructor(ratePerMin, burst) {
    this.rate = ratePerMin / 60000; // tokens per ms
    this.burst = burst ?? ratePerMin;
    /** @type {Map<string, {tokens:number, at:number}>} */
    this.buckets = new Map();
    this._lastPrune = Date.now();
  }

  /** Take one token for `key`; returns true when allowed. */
  allow(key) {
    const now = Date.now();
    let b = this.buckets.get(key);
    if (!b) {
      b = { tokens: this.burst, at: now };
      this.buckets.set(key, b);
    }
    b.tokens = Math.min(this.burst, b.tokens + (now - b.at) * this.rate);
    b.at = now;
    if (b.tokens < 1) return false;
    b.tokens -= 1;
    this._maybePrune(now);
    return true;
  }

  _maybePrune(now) {
    if (now - this._lastPrune < 60000) return;
    this._lastPrune = now;
    for (const [k, b] of this.buckets) {
      // 早就攒满的桶和新桶没有区别，忘掉它。tokens 只在 allow 时才更新，这里得
      // 现算，直接比会永远删不掉。
      if (b.tokens + (now - b.at) * this.rate >= this.burst) this.buckets.delete(k);
    }
  }
}

// 反向代理（cloudflared、frpc、nginx）总是从本机或内网连过来；公网直连进来的
// 人可以随便伪造请求头，所以只有前一种情况才看转发头。
const LOCAL_NETS = new BlockList();
for (const [net, bits] of [
  ['127.0.0.0', 8],
  ['10.0.0.0', 8],
  ['172.16.0.0', 12],
  ['192.168.0.0', 16],
  ['169.254.0.0', 16],
]) {
  LOCAL_NETS.addSubnet(net, bits, 'ipv4');
}
LOCAL_NETS.addAddress('::1', 'ipv6');
LOCAL_NETS.addSubnet('fc00::', 7, 'ipv6');
LOCAL_NETS.addSubnet('fe80::', 10, 'ipv6');

function isLocal(ip) {
  const family = isIP(ip);
  return family !== 0 && LOCAL_NETS.check(ip, family === 6 ? 'ipv6' : 'ipv4');
}

/**
 * 限流用的客户端 IP。经 Cloudflare Tunnel 或 frp 进来的连接，对端地址全是同一个
 * 内网 IP，直接拿来用会把所有人算成一个人，所以优先看转发头。
 *
 * 每过一层代理就在 x-forwarded-for 后面添上它看到的来源，最前面的是来访者自己写的，可以
 * 随便编；所以从后往前找第一个公网地址。cf-connecting-ip 排在它后面：Cloudflare 两个头都
 * 会写、说的是同一个人，而自己的 Nginx/Caddy 不会擦掉来访者自带的那个。只有代理在内网
 * 看不到真来源时（Cloudflare 后面再套一层自己的反代）才用得上它。
 *
 * 代理在公网上（比如另一台机器的 nginx）时，用 TRUST_PROXY=1 明说要信它的头。
 */
function clientIp(req, trustProxy) {
  // 双栈监听时 IPv4 来访者写作 ::ffff:1.2.3.4，对端地址和转发头里都会出现。
  const plain = (ip) => ip.trim().replace(/^::ffff:(?=\d+\.)/i, '');
  const remote = plain(req.socket.remoteAddress || '');
  if (trustProxy || isLocal(remote)) {
    const told = (name) => String(req.headers[name] || '').split(',').map(plain).filter(isIP);
    const hops = told('x-forwarded-for');
    const real = hops.findLast((h) => !isLocal(h)) ?? told('cf-connecting-ip')[0] ?? hops[0];
    if (real) return household(real);
  }
  return household(remote) || 'unknown';
}

/**
 * IPv6 只看前 64 位：一户人家、一台云主机手里就是整个 /64，按完整地址分桶等于每个人想要
 * 多少份配额就有多少份。
 */
function household(ip) {
  if (isIP(ip) !== 6) return ip;
  const [left, right] = ip.split('%')[0].split('::').map((p) => (p ? p.split(':') : []));
  const zeros = right ? Array(Math.max(0, 8 - left.length - right.length)).fill('0') : [];
  const groups = [...left, ...zeros, ...(right ?? [])].slice(0, 4);
  return `${groups.map((g) => parseInt(g, 16).toString(16)).join(':')}::/64`;
}

module.exports = { RateLimiter, clientIp };
