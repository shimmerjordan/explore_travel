#!/usr/bin/env node
// 把 `flutter build web` 的产物收拾成适合弱网的样子。零依赖，只要有 node。
//
//   node web-front/scripts/pack-web.mjs <build/web> <输出目录> [--no-compress] [--need-fonts]
//
//   · 每个文件按内容算哈希写进 pack.json；页面用 `文件?v=哈希` 取，浏览器留着就不用再问
//   · 预先压好 .br 和 .gz，服务端照着发，不在请求时现压
//   · 画图组件（CanvasKit）和补字用的字体都放在自己站上，首屏不连任何别的网站
//   · 首屏字体换成常用字的小份；调试用的符号表、源码映射删掉
//
// --no-compress  给会自己压缩的静态托管用（Vercel、Cloudflare Pages）
// --need-fonts   补字字体下不全就算失败。平时下不全只提醒一声，那些字改从谷歌取
//
// 设了环境变量 EJ_FONT_CACHE 就把下过的字体留在那个目录里，下次不用再下。

import { createHash } from 'node:crypto';
import {
  cpSync, existsSync, mkdirSync, readFileSync, readdirSync, renameSync, rmSync, statSync, writeFileSync,
} from 'node:fs';
import { dirname, join, relative } from 'node:path';
import { promisify } from 'node:util';
import zlib from 'node:zlib';

const flags = new Set(process.argv.slice(2).filter((a) => a.startsWith('--')));
const [src, out] = process.argv.slice(2).filter((a) => !a.startsWith('--'));
if (!src || !out) {
  console.error('用法：pack-web.mjs <build/web> <输出目录> [--no-compress] [--need-fonts]');
  process.exit(2);
}

const at = (p) => join(out, p);
const read = (p) => readFileSync(at(p), 'utf8');
const write = (p, data) => {
  mkdirSync(dirname(at(p)), { recursive: true });
  writeFileSync(at(p), data);
};
const list = (dir = out) => readdirSync(dir, { withFileTypes: true })
  .flatMap((e) => (e.isDirectory() ? list(join(dir, e.name)) : [relative(out, join(dir, e.name))]))
  .sort();
const hashOf = (p) => createHash('sha256').update(readFileSync(at(p))).digest('hex').slice(0, 12);
const once = (text, from, to, what) => {
  if (text.split(from).length !== 2) throw new Error(`${what}：应该正好有一处 ${from}`);
  return text.replace(from, () => to);
};

rmSync(out, { recursive: true, force: true });
cpSync(src, out, { recursive: true });
if (!existsSync(at('index.html'))) {
  // 没有网页产物也要能做出镜像，服务会给一页说明。
  console.warn('没有 index.html，原样拷贝');
  process.exit(0);
}

// ── 用不上的 ────────────────────────────────────────────────────────────────
for (const p of list()) {
  if (/\.(map|symbols|deps)$/.test(p) || p === 'drift_worker.dart' || p === '.last_build_id') rmSync(at(p));
}
const page = read('index.html');
const build = JSON.parse(/_flutter\.buildConfig = (\{.*\});/.exec(page)?.[1] ?? 'null');
if (!build) throw new Error('index.html 里找不到 _flutter.buildConfig');
if (!build.builds.some((b) => b.renderer === 'skwasm')) {
  for (const p of list()) if (p.startsWith('canvaskit/skwasm')) rmSync(at(p));
}

// ── 画图组件：目录名带上引擎版本，换版本就换地址 ────────────────────────────
const kit = `canvaskit-${build.engineRevision.slice(0, 10)}`;
renameSync(at('canvaskit'), at(kit));

// ── 字体 ────────────────────────────────────────────────────────────────────
// 主字体换成小份（tool/web_font.py 做的）。
const fonts = JSON.parse(read('assets/FontManifest.json'));
const pixel = fonts.find((f) => f.family === 'PixelZh');
if (pixel && existsSync(at('fonts/PixelZh.woff2'))) {
  for (const { asset } of pixel.fonts) rmSync(at(`assets/${asset}`), { force: true });
  pixel.fonts = [{ asset: '../fonts/PixelZh.woff2' }];
  write('assets/FontManifest.json', JSON.stringify(fonts));
}

// 主字体里没有的字，引擎会按需去取 Noto 的小分片，一片几十 KB。有哪些写死在编译产物里，照着
// 全部下一份放到自己站上（约 23 MB，用到哪片浏览器才下哪片）。不能只挑中文：同一个汉字用哪一套，
// 要看浏览器设的语言。
const FAMILIES = /"((?:noto|roboto)[a-z0-9]*\/v\d+\/[\w.-]+\.(?:woff2|ttf|otf))"/g;
const app = read('main.dart.js');
const pieces = [...new Set([...app.matchAll(FAMILIES)].map((m) => m[1]))];
const cache = process.env.EJ_FONT_CACHE;
const missing = [];
const fetchPiece = async (piece) => {
  const kept = cache && join(cache, piece);
  if (kept && existsSync(kept)) return write(`fonts/noto/${piece}`, readFileSync(kept));
  for (let n = 1; ; n++) {
    try {
      const r = await fetch(`https://fonts.gstatic.com/s/${piece}`, { signal: AbortSignal.timeout(20_000) });
      if (!r.ok) throw new Error(`HTTP ${r.status}`);
      const data = Buffer.from(await r.arrayBuffer());
      write(`fonts/noto/${piece}`, data);
      if (kept) { mkdirSync(dirname(kept), { recursive: true }); writeFileSync(kept, data); }
      return;
    } catch (e) {
      // 连着好几个都不通，就是这台机器上不了那个网站，不用一个个等到超时。
      if (n >= 3 || missing.length >= 16) { missing.push(piece); return; }
      await new Promise((done) => setTimeout(done, 500 * n));
    }
  }
};
const queue = [...pieces];
await Promise.all(Array.from({ length: 16 }, async () => { while (queue.length) await fetchPiece(queue.pop()); }));
const ownFonts = pieces.length > 0 && missing.length === 0;
if (!ownFonts) {
  const what = `补字字体没下全（${pieces.length} 个里缺 ${missing.length} 个）`;
  if (flags.has('--need-fonts') || !pieces.length) throw new Error(what);
  console.warn(`${what}：生僻字和表情会改从 fonts.gstatic.com 取`);
  rmSync(at('fonts/noto'), { recursive: true, force: true });
}

// ── 引用都带上内容哈希 ──────────────────────────────────────────────────────
// 数据库组件由编译后的代码按名字取，直接改代码里的那个名字。
let js = app;
for (const p of ['sqlite3.wasm', 'drift_worker.js']) js = once(js, `"${p}"`, `"${p}?v=${hashOf(p)}"`, 'main.dart.js');
write('main.dart.js', js);
write('manifest.json', read('manifest.json').replace(/"src": *"([^"?]+)"/g, (all, p) => (existsSync(at(p)) ? `"src":"${p}?v=${hashOf(p)}"` : all)));
renameSync(at('sw.js'), at('flutter_service_worker.js'));

const entry = `main.dart.js?v=${hashOf('main.dart.js')}`;
const hashes = Object.fromEntries(
  list().filter((p) => /^(assets|fonts\/PixelZh|canvaskit-)/.test(p)).map((p) => [p, hashOf(p)]),
);
const packed = {
  page: entry,
  config: { canvasKitBaseUrl: `${kit}/`, ...(ownFonts && { fontFallbackBaseUrl: 'fonts/noto/' }) },
  hashes,
};
const roboto = ownFonts && pieces.find((p) => p.startsWith('roboto/'));
// 这些要等主程序跑起来才会去取，提前到和主程序一起下，省掉两三个来回。
const early = [
  'assets/FontManifest.json',
  ...fonts.flatMap((f) => f.fonts.map(({ asset }) => join('assets', asset))),
].map((p) => `${p}?v=${hashes[p]}`).concat(roboto ? `fonts/noto/${roboto}` : []);

const fill = (text, name) => {
  let t = once(text, '/*PACKED*/null', JSON.stringify(packed), name);
  t = once(t, '"mainJsPath":"main.dart.js"', `"mainJsPath":"${entry}"`, name);
  return t.replace(/^\/\/# sourceMappingURL=.*$/m, '');
};
write('flutter_bootstrap.js', fill(read('flutter_bootstrap.js'), 'flutter_bootstrap.js'));
let html = fill(page, 'index.html');
html = once(html, '<!--PRELOAD-->', early.map((p) => `<link rel="preload" as="fetch" crossorigin href="${p}">`).join('\n  '), 'index.html');
html = html.replace(/(<link [^>]*href=")([\w./-]+\.(?:png|json))(")/g, (all, a, p, b) => (existsSync(at(p)) ? `${a}${p}?v=${hashOf(p)}${b}` : all));
if (!/const packed = \{.*\};$/m.test(html)) throw new Error('index.html 里那行 const packed 变了样，sw.js 靠它认新版');
write('index.html', html);

// ── 压缩 + 清单 ─────────────────────────────────────────────────────────────
const TEXT = /\.(js|mjs|css|html|json|wasm|ttf|otf|svg|bin|txt|md|frag)$|\/NOTICES$/;
const brotli = promisify(zlib.brotliCompress), gzip = promisify(zlib.gzip);
const C = zlib.constants;
const manifest = {};
await Promise.all(list().map(async (p) => {
  const data = readFileSync(at(p));
  const e = { hash: hashOf(p), len: data.length };
  if (p.startsWith(`${kit}/`) || p.startsWith('fonts/noto/')) e.forever = true;
  if (!flags.has('--no-compress') && TEXT.test(p) && data.length >= 1024) {
    const [br, gz] = await Promise.all([
      brotli(data, { params: { [C.BROTLI_PARAM_QUALITY]: 11, [C.BROTLI_PARAM_LGWIN]: 24, [C.BROTLI_PARAM_SIZE_HINT]: data.length } }),
      gzip(data, { level: 9 }),
    ]);
    if (br.length < data.length * 0.95) { write(`${p}.br`, br); e.br = true; }
    if (gz.length < data.length * 0.95) { write(`${p}.gz`, gz); e.gz = true; }
  }
  manifest[p] = e;
}));
write('pack.json', JSON.stringify(manifest));

const wire = (p) => ['.br', '.gz', ''].map((x) => at(p.split('?')[0] + x)).find(existsSync);
const kb = (n) => `${(n / 1024).toFixed(0)} KB`;
const first = ['index.html', entry, `${kit}/chromium/canvaskit.js`, `${kit}/chromium/canvaskit.wasm`, ...early];
let total = 0;
for (const p of first) {
  const n = statSync(wire(p)).size;
  total += n;
  console.log(`  ${kb(n).padStart(8)}  ${p}`);
}
console.log(`首屏 ${first.length} 个文件 ${kb(total)}；补字字体 ${ownFonts ? `${pieces.length} 片在自己站上` : '走谷歌'}`);
