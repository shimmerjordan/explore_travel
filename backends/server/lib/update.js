'use strict';

// 新版本检查：只提示，不动自己（换镜像是 compose / watchtower 的事）。
//
// 自己是哪一版，看镜像自带的安卓更新清单（跟镜像同一次构建出来的）；最新是哪一版，看
// GitHub Release 上挂的同一份清单，预发布也算。比的是 build 号 —— 版本号字符串重新打包时
// 可以不变。
//
// 不放进 MODULES：那是能开能关的服务，「全关了就拒绝启动」的判断不该算上它。

const fs = require('node:fs');
const path = require('node:path');
const log = require('./log');

const DEFAULT_MANIFEST = '/app-dist/latest.json';
// GitHub 的 /releases/latest 不认预发布，走列表接口：pre 号升了、版本号没升也看得到。
const DEFAULT_URL =
  'https://api.github.com/repos/shimmerjordan/explore_travel/releases?per_page=5';
const DEFAULT_DELAY_MS = 30 * 1000;
const DEFAULT_INTERVAL_MS = 6 * 3600 * 1000;
const TIMEOUT_MS = 15 * 1000;
// 清单本身几 KB；上限只是不让一个指错了的地址把内存灌满。
const MAX_BYTES = 256 * 1024;
const HOW = 'docker compose pull && docker compose up -d';

/** 清单 → {version, build}；不像样就返回 null。版本号会进日志和看板，所以限字符。 */
function parseManifest(text) {
  let doc;
  try {
    doc = JSON.parse(text);
  } catch {
    return null;
  }
  const { version, build } = doc || {};
  if (typeof version !== 'string' || !/^[0-9A-Za-z.+_-]{1,32}$/.test(version)) return null;
  if (!Number.isSafeInteger(build) || build <= 0) return null;
  return { version, build };
}

/** 没有清单（单独部署后端、本机直接跑）时退回 package.json，build 记 null。 */
function readSelf(file) {
  try {
    const self = parseManifest(fs.readFileSync(file, 'utf8'));
    if (self) return self;
    log.warn('update', `${file} is not a valid manifest`);
  } catch (e) {
    if (e.code !== 'ENOENT') log.warn('update', `cannot read ${file}: ${e.message}`);
  }
  return { version: require(path.join(__dirname, '..', '..', 'package.json')).version, build: null };
}

async function fetchText(url) {
  const res = await fetch(url, {
    headers: { accept: 'application/json', 'user-agent': 'explore-journal-backend' },
    signal: AbortSignal.timeout(TIMEOUT_MS),
  });
  if (res.status !== 200) {
    await res.body?.cancel();
    throw new Error(`HTTP ${res.status}`);
  }
  const chunks = [];
  let size = 0;
  // 边收边数：Content-Length 可以没有，也可以不老实。
  for await (const chunk of res.body) {
    size += chunk.length;
    if (size > MAX_BYTES) throw new Error(`manifest larger than ${MAX_BYTES} bytes`);
    chunks.push(chunk);
  }
  return Buffer.concat(chunks).toString('utf8');
}

/**
 * 取最新一版。GitHub 那头回的是发布列表（含预发布），拿最新一条不是草稿的挂着的
 * latest.json；地址上也可以直接放一份清单（自建镜像、测试桩），那就照用。
 */
async function fetchLatest(url) {
  const text = await fetchText(url);
  let doc;
  try {
    doc = JSON.parse(text);
  } catch {
    throw new Error('not a valid manifest');
  }
  if (Array.isArray(doc)) {
    for (const rel of doc) {
      if (!rel || rel.draft === true || !Array.isArray(rel.assets)) continue;
      const asset = rel.assets.find(
        (a) =>
          a &&
          a.name === 'latest.json' &&
          typeof a.browser_download_url === 'string' &&
          /^https?:\/\//.test(a.browser_download_url),
      );
      if (!asset) continue;
      const latest = parseManifest(await fetchText(asset.browser_download_url));
      if (!latest) throw new Error('not a valid manifest');
      return latest;
    }
    throw new Error('no latest.json in recent releases');
  }
  const latest = parseManifest(text);
  if (!latest) throw new Error('not a valid manifest');
  return latest;
}

// 写错的间隔（NaN、0、负数）在 setTimeout 里等于 1 ms，会变成对着对方猛刷。
const positive = (n, fallback) => (Number.isFinite(n) && n > 0 ? n : fallback);

module.exports = (cfg) => {
  const version = readSelf(cfg.selfManifest || DEFAULT_MANIFEST);
  const url = cfg.updateUrl || DEFAULT_URL;
  const interval = positive(cfg.updateIntervalMs, DEFAULT_INTERVAL_MS);
  const warned = new Set();
  let update = null;
  let timer = null;
  let stopped = false;

  async function check() {
    try {
      const latest = await fetchLatest(url);
      if (latest.build > version.build) {
        update = {
          available: true,
          ...latest,
          checkedAt: Math.floor(Date.now() / 1000),
          how: HOW,
        };
        const key = `${latest.version} (build ${latest.build})`;
        if (!warned.has(key)) {
          warned.add(key);
          log.warn(
            'update',
            `new version ${key} available, running ${version.version} (build ${version.build}); ` +
              `upgrade with: ${HOW}`,
          );
        }
      } else {
        update = null;
      }
    } catch (e) {
      // 够不着就留着上次的结果。fetch 把真正的原因放在 cause 里。
      log.warn('update', `version check failed: ${e.cause?.message || e.message}`);
    }
    // 查完才排下一次，慢网络下不会叠起来。
    if (!stopped) timer = setTimeout(check, interval).unref();
  }

  // 不知道自己的 build 就没法比，那也不必出网。
  if (cfg.updateCheck !== false && version.build !== null) {
    timer = setTimeout(check, positive(cfg.updateDelayMs, DEFAULT_DELAY_MS)).unref();
  }

  return {
    version,
    status: () => update,
    stop() {
      stopped = true;
      clearTimeout(timer);
    },
  };
};
