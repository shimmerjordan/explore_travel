'use strict';

// 新版本检查。GitHub 用本机的假服务器顶替，间隔用环境变量压到毫秒级。

const { test } = require('node:test');
const assert = require('node:assert');
const fs = require('node:fs');
const http = require('node:http');
const os = require('node:os');
const path = require('node:path');

const { startServer } = require('./helpers');

const PACKAGE_VERSION = require('../package.json').version;

const tmp = fs.mkdtempSync(path.join(os.tmpdir(), 'ejupd-'));
process.on('exit', () => fs.rmSync(tmp, { recursive: true, force: true }));

let files = 0;
function manifestFile(text) {
  const file = path.join(tmp, `latest-${files++}.json`);
  fs.writeFileSync(file, text);
  return file;
}
const manifest = (version, build) => JSON.stringify({ format: 1, version, build, packages: [] });

/** 假的 Release 下载点。`reply.with` 随时可以换，`reply.hits` 数来了几次。 */
async function fakeRelease(t, first) {
  const reply = { with: first, hits: 0 };
  const server = http.createServer((req, res) => {
    reply.hits++;
    reply.with(req, res);
  });
  await new Promise((r) => server.listen(0, '127.0.0.1', r));
  t.after(() => {
    server.closeAllConnections();
    server.close();
  });
  reply.base = `http://127.0.0.1:${server.address().port}`;
  reply.url = `${reply.base}/latest.json`;
  return reply;
}

const send =
  (body, status = 200) =>
  (req, res) => {
    res.writeHead(status, { 'content-type': 'application/json' });
    res.end(body);
  };

async function backend(t, env) {
  const s = await startServer({
    EJ_UPDATE_DELAY_MS: '10',
    EJ_UPDATE_INTERVAL_MS: '30',
    EJ_UPDATE_CHECK: '',
    EJ_SELF_MANIFEST: manifestFile(manifest('2.0.0', 100)),
    ...env,
  });
  t.after(() => s.stop());
  return s;
}

const status = async (s) => (await fetch(`${s.base}/api/status`)).json();

async function until(what, done) {
  const deadline = Date.now() + 5000;
  while (!(await done())) {
    assert.ok(Date.now() < deadline, `timed out waiting for ${what}`);
    await new Promise((r) => setTimeout(r, 10));
  }
}
const sleep = (ms) => new Promise((r) => setTimeout(r, ms));
const newVersionWarnings = (s) => s.logs.filter((l) => /\[warn\].*new version/.test(l));

test('有新版时 /api/status 给出 update，同一个版本只告警一次', async (t) => {
  const release = await fakeRelease(t, send(manifest('2.1.0', 200)));
  const s = await backend(t, { EJ_UPDATE_URL: release.url });
  await until('several checks', () => release.hits >= 4);

  const before = Math.floor(Date.now() / 1000) - 60;
  const body = await status(s);
  assert.deepStrictEqual(body.version, { version: '2.0.0', build: 100 });
  const { checkedAt, ...rest } = body.update;
  assert.deepStrictEqual(rest, {
    available: true,
    version: '2.1.0',
    build: 200,
    how: 'docker compose pull && docker compose up -d',
  });
  assert.ok(Number.isInteger(checkedAt) && checkedAt >= before);

  const warned = newVersionWarnings(s);
  assert.strictEqual(warned.length, 1, warned.join('\n'));
  assert.match(warned[0], /2\.1\.0 \(build 200\).*2\.0\.0 \(build 100\).*docker compose pull/);

  // 又出了一版，再告警一次。
  release.with = send(manifest('2.2.0', 300));
  await until('the newer release', async () => (await status(s)).update?.build === 300);
  assert.strictEqual(newVersionWarnings(s).length, 2);
});

test('没有更新的 build 时 update 是 null', async (t) => {
  // 版本号字符串更大但 build 没变大，不算。
  const release = await fakeRelease(t, send(manifest('9.0.0', 100)));
  const s = await backend(t, { EJ_UPDATE_URL: release.url });
  await until('two checks', () => release.hits >= 2);
  assert.strictEqual((await status(s)).update, null);
  assert.strictEqual(newVersionWarnings(s).length, 0);
});

test('跟着重定向走（GitHub 的下载地址就是 302）', async (t) => {
  const release = await fakeRelease(t, (req, res) => {
    if (req.url === '/latest.json') {
      res.writeHead(302, { location: '/objects/latest.json' });
      return res.end();
    }
    send(manifest('2.1.0', 200))(req, res);
  });
  const s = await backend(t, { EJ_UPDATE_URL: release.url });
  await until('the update', async () => (await status(s)).update !== null);
});

test('对面是发布列表时，预发布也认得出来', async (t) => {
  const release = await fakeRelease(t, (req, res) => {
    if (req.url === '/releases') {
      return send(
        JSON.stringify([
          {
            draft: true,
            assets: [{ name: 'latest.json', browser_download_url: 'ftp://nope/latest.json' }],
          },
          {
            prerelease: true,
            assets: [
              { name: 'notes.txt', browser_download_url: `http://${req.headers.host}/notes.txt` },
              { name: 'latest.json', browser_download_url: `http://${req.headers.host}/latest.json` },
            ],
          },
        ]),
      )(req, res);
    }
    send(manifest('2.1.0-pre.1', 200))(req, res);
  });
  const s = await backend(t, { EJ_UPDATE_URL: `${release.base}/releases` });
  await until('the prerelease update', async () => (await status(s)).update !== null);
  const body = await status(s);
  assert.strictEqual(body.update.version, '2.1.0-pre.1');
  assert.strictEqual(body.update.build, 200);
  assert.strictEqual(newVersionWarnings(s).length, 1);
});

test('列表里全是草稿、没有清单可拿时 update 保持 null', async (t) => {
  const release = await fakeRelease(t, send(JSON.stringify([{ draft: true, assets: [] }])));
  const s = await backend(t, { EJ_UPDATE_URL: release.url });
  await until('two checks', () => release.hits >= 2);
  assert.strictEqual((await status(s)).update, null);
  assert.ok(s.logs.some((l) => /\[warn\].*version check failed/.test(l)));
});

test('EJ_UPDATE_CHECK=0/false/off 时一个请求都不发', async (t) => {
  const release = await fakeRelease(t, send(manifest('2.1.0', 200)));
  for (const off of ['0', 'false', 'off']) {
    const s = await backend(t, { EJ_UPDATE_URL: release.url, EJ_UPDATE_CHECK: off });
    await sleep(200);
    const body = await status(s);
    assert.strictEqual(body.update, null, off);
    // 版本照报，关掉的只是检查。
    assert.deepStrictEqual(body.version, { version: '2.0.0', build: 100 });
  }
  assert.strictEqual(release.hits, 0);
});

test('对面回的东西不对或连不上时照常服务，update 保持 null', async (t) => {
  const broken = {
    'not json': send('<html>nope</html>'),
    'no build': send('{"version":"2.1.0"}'),
    'error status': send(manifest('2.1.0', 200), 500),
    'too large': send(`{"version":"2.1.0","build":200,"notes":"${'x'.repeat(300 * 1024)}"}`),
    'connection dropped': (req) => req.socket.destroy(),
  };
  for (const [name, reply] of Object.entries(broken)) {
    const release = await fakeRelease(t, reply);
    const s = await backend(t, { EJ_UPDATE_URL: release.url });
    // 第二次请求发出来，说明第一次已经失败完了、定时器还在走。
    await until(name, () => release.hits >= 2);
    assert.strictEqual((await status(s)).update, null, name);
    assert.ok(
      s.logs.some((l) => /\[warn\].*version check failed/.test(l)),
      name,
    );
    await s.stop();
  }
});

test('查失败不抹掉上次查到的结果', async (t) => {
  const release = await fakeRelease(t, send(manifest('2.1.0', 200)));
  const s = await backend(t, { EJ_UPDATE_URL: release.url });
  await until('the update', async () => (await status(s)).update !== null);
  release.with = send('gone', 404);
  const seen = release.hits;
  await until('failing checks', () => release.hits >= seen + 3);
  assert.strictEqual((await status(s)).update.build, 200);
});

test('自身清单缺失或损坏时退回 package.json，不声明新版也不出网', async (t) => {
  const release = await fakeRelease(t, send(manifest('99.0.0', 999999)));
  for (const file of [path.join(tmp, 'absent.json'), manifestFile('{oops')]) {
    const s = await backend(t, { EJ_UPDATE_URL: release.url, EJ_SELF_MANIFEST: file });
    await sleep(200);
    const body = await status(s);
    assert.deepStrictEqual(body.version, { version: PACKAGE_VERSION, build: null });
    assert.strictEqual(body.update, null);
  }
  assert.strictEqual(release.hits, 0);
});
