'use strict';

// Minimal path router. Patterns are literal segments or `:param`.
// Matching is exact on segment count; the handler receives
// (req, res, { params, query, body }) where body is only populated for
// requests the router was asked to buffer (see maxBody option per route).

const crypto = require('node:crypto');
const { promisify } = require('node:util');
const { parse: parseUrl } = require('node:url');
const zlib = require('node:zlib');

const gzip = promisify(zlib.gzip);

class Router {
  constructor() {
    /** @type {{method:string,segs:string[],handler:Function,maxBody:number,before?:Function}[]} */
    this.routes = [];
  }

  /**
   * @param {string} method GET/POST/...
   * @param {string} pattern e.g. `/entries/:peerId`
   * @param {Function} handler async (req, res, ctx) => void
   * @param {{maxBody?: number, before?: Function}} [opts] buffer request body up
   *   to N bytes; `before(req, res)` runs first and may answer and return false,
   *   so a refused caller never gets to send one
   */
  add(method, pattern, handler, opts = {}) {
    this.routes.push({
      method: method.toUpperCase(),
      segs: pattern.split('/').filter(Boolean),
      handler,
      maxBody: opts.maxBody ?? 0,
      before: opts.before,
    });
  }

  /** Find a route; returns null when nothing matches. */
  match(method, pathname) {
    let segs;
    try {
      segs = pathname.split('/').filter(Boolean).map(decodeURIComponent);
    } catch {
      return null; // 百分号编码写坏了，不可能是哪个地址
    }
    for (const r of this.routes) {
      if (r.method !== method) continue;
      if (r.segs.length !== segs.length) continue;
      const params = {};
      let ok = true;
      for (let i = 0; i < segs.length; i++) {
        const p = r.segs[i];
        if (p.startsWith(':')) params[p.slice(1)] = segs[i];
        else if (p !== segs[i]) { ok = false; break; }
      }
      if (ok) return { route: r, params };
    }
    return null;
  }

  /** Handle a request. Returns false when no route matched. */
  async dispatch(req, res) {
    const u = parseUrl(req.url, true);
    const m = this.match(req.method, u.pathname);
    if (!m) return false;
    const ctx = { params: m.params, query: u.query, body: null };
    if (m.route.before && !m.route.before(req, res)) return true;
    if (m.route.maxBody > 0) {
      try {
        ctx.body = await readBody(req, m.route.maxBody);
      } catch (e) {
        // 太大的不断开：对方还在往这边发，一断它看到的是「连接被重置」，不知道是太大了。
        // 剩下的由 readBody 读掉不要，两分钟还没发完的由 requestTimeout 断开。
        if (e.code === 'E_TOO_LARGE') sendJson(res, 413, { error: e.message });
        else sendJson(res, 400, { error: e.message }, { connection: 'close' });
        return true;
      }
    }
    await m.route.handler(req, res, ctx);
    return true;
  }
}

/** Buffer a request body up to maxBytes; rejects oversize early. */
function readBody(req, maxBytes) {
  return new Promise((resolve, reject) => {
    const tooLarge = () => {
      req.resume();
      reject(Object.assign(new Error('body too large'), { code: 'E_TOO_LARGE' }));
    };
    if (Number(req.headers['content-length'] || 0) > maxBytes) return tooLarge();
    const chunks = [];
    let size = 0;
    req.on('data', (c) => {
      size += c.length;
      if (size > maxBytes) return tooLarge();
      chunks.push(c);
    });
    req.on('end', () => resolve(Buffer.concat(chunks)));
    req.on('error', reject);
  });
}

function sendJson(res, status, obj, extraHeaders = {}) {
  const body = Buffer.from(JSON.stringify(obj));
  res.writeHead(status, {
    'content-type': 'application/json; charset=utf-8',
    'content-length': body.length,
    ...extraHeaders,
  });
  res.end(body);
}

const plainTag = (t) => t.trim().replace(/^W\//, '').replace(/-gz"$/, '"');

/**
 * 发一份会反复用到的 JSON：没变就回 304，收 gzip 的给压过的。
 * `body.json` 是正文；编号和压好的那份算出来之后记在 `body` 上，下次直接用。
 */
async function sendCached(req, res, body, headers) {
  body.etag ??= `"${crypto.createHash('sha1').update(body.json).digest('hex').slice(0, 20)}"`;
  const zip =
    body.json.length >= 1024 && /\bgzip\b(?!\s*;\s*q=0(\.0+)?\s*(,|$))/i.test(req.headers['accept-encoding'] || '');
  const head = {
    ...headers,
    vary: 'accept-encoding',
    etag: zip ? body.etag.replace(/"$/, '-gz"') : body.etag,
  };
  const known = String(req.headers['if-none-match'] || '').split(',');
  if (known.some((t) => plainTag(t) === body.etag)) {
    res.writeHead(304, head);
    return res.end();
  }
  const out = zip ? await (body.gz ??= gzip(body.json)) : body.json;
  res.writeHead(200, {
    ...head,
    'content-type': 'application/json; charset=utf-8',
    ...(zip && { 'content-encoding': 'gzip' }),
    'content-length': out.length,
  });
  res.end(out);
}

module.exports = { Router, sendJson, sendCached, readBody };
