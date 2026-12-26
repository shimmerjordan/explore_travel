// 网页自己的离线缓存：网断了、或者慢得半天没回音，就用上次打开成功的那一版。
//
// 第一次打开时什么都不预先下载（那会和页面自己的下载抢带宽），只把经过这里的文件留一份。
// 打包脚本把它放到 flutter_service_worker.js 这个名字下，好顶掉旧版本网页装过的那个。

const NAME = 'explore-journal';
const HOME = new URL('./', self.location).href;
const PENDING = HOME + '?pending';
const PATIENCE = 3000;

self.addEventListener('install', () => self.skipWaiting());

self.addEventListener('activate', (e) => e.waitUntil((async () => {
  for (const name of await caches.keys()) if (name.startsWith('flutter-')) await caches.delete(name);
  await self.clients.claim();
})()));

self.addEventListener('fetch', (e) => {
  const { method, mode, url } = e.request;
  if (method !== 'GET' || !url.startsWith(HOME)) return;
  // 缓存自己出了毛病（满了、被浏览器清了一半），就当没有它，照常从网上取。
  const plainly = () => fetch(e.request);
  if (mode === 'navigate') {
    if (/^(index\.html)?([?#]|$)/.test(url.slice(HOME.length))) e.respondWith(page(e).catch(plainly));
  } else if (/\?v=\w+$|\/canvaskit-\w+\/|\/fonts\/noto\//.test(url)) {
    // 地址里带着版本，内容永远不变。
    e.respondWith(file(e.request).catch(plainly));
  }
});

async function page(e) {
  const cache = await caches.open(NAME);
  const last = await cache.match(HOME);
  const fresh = fetch(e.request).then(async (r) => {
    // 网站前面套了登录门：让浏览器跟过去，拿旧页面挡着就永远没法重新登录。
    if (r.type === 'opaqueredirect') return r;
    if (!r.ok) throw new Error(r.status);
    await cache.put(PENDING, r.clone()).catch(() => {});
    if (last) await renew(cache, await r.clone().text());
    return r;
  });
  if (!last) return fresh;
  e.waitUntil(fresh.catch(() => {}));
  const timeout = new Promise((done) => setTimeout(done, PATIENCE, last));
  return Promise.race([fresh, timeout]).catch(() => last);
}

// 服务器换了新版：这台浏览器用着哪些文件，先把它们的新版下全，再切过去。网慢等不及，这次就
// 先开上一版，后面接着下，下次打开是新的；不然每发一版，弱网里的人都要对着空页面等几分钟。
async function renew(cache, html) {
  const packed = /const packed = (\{.*\});$/m.exec(html);
  if (!packed) return;
  const { page: main, config, hashes } = JSON.parse(packed[1]);
  const wanted = new Set([main]);
  for (const { url } of await cache.keys()) {
    const [old, hash] = url.slice(HOME.length).split('?v=');
    const path = old.replace(/^canvaskit-\w+\//, config.canvasKitBaseUrl);
    if (hashes[path]) wanted.add(hash ? `${path}?v=${hashes[path]}` : path);
  }
  await Promise.all([...wanted].map(async (path) => {
    const url = HOME + path;
    if (await cache.match(url, { ignoreVary: true })) return;
    const r = await fetch(url);
    if (r.status !== 200) throw new Error(r.status);
    // 存不下就算了，让页面自己去取；别因为这个一直停在旧版。
    await cache.put(url, r).catch((e) => { if (e.name !== 'QuotaExceededError') throw e; });
  }));
}

async function file(request) {
  const cache = await caches.open(NAME);
  const kept = await cache.match(request.url, { ignoreVary: true });
  if (kept) return kept;
  const r = await fetch(request);
  if (r.status === 200) await cache.put(request.url, r.clone()).catch(() => {});
  return r;
}

// 页面画出来了才算数：把它那一版的首页转正，别的版本留下的文件清掉。首页先换、文件没下全
// 就断网的话，下次会打不开。
self.addEventListener('message', (e) => e.waitUntil((async () => {
  const cache = await caches.open(NAME);
  const next = await cache.match(PENDING);
  const html = next && await next.text();
  if (!html || typeof e.data !== 'string' || !html.includes(e.data)) return;
  await cache.put(HOME, new Response(html, { headers: { 'Content-Type': 'text/html; charset=utf-8' } }));
  await cache.delete(PENDING);
  for (const { url } of await cache.keys()) {
    const [, hash, kit] = /\?v=(\w+)$|\/(canvaskit-\w+)\//.exec(url) ?? [];
    if ((hash || kit) && !html.includes(hash || kit)) await cache.delete(url);
  }
})()));
