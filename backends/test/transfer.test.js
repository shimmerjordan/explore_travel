'use strict';

// 整机导出导入：管理页 (web-front) 用的两个内部接口。

const test = require('node:test');
const assert = require('node:assert');
const fs = require('node:fs');
const path = require('node:path');

const { startServer, makeKeyPair, makeEntry } = require('./helpers');

const TOKEN = 'per-boot-secret';

async function server(t, env = { EJ_INTERNAL_TOKEN: TOKEN }) {
  const srv = await startServer(env);
  t.after(() => srv.stop());
  const data = (init = {}, token = TOKEN) =>
    fetch(`${srv.base}/internal/data`, {
      ...init,
      headers: { authorization: `Bearer ${token}` },
    });
  const post = async (entry) => {
    const r = await fetch(`${srv.base}/entries`, { method: 'POST', body: JSON.stringify(entry) });
    return r.json();
  };
  const ids = async () => (await (await fetch(`${srv.base}/entries`)).json()).map((e) => e.peerId).sort();
  return { ...srv, data, post, ids };
}

test('没有口令、口令不对，都当没有这个地址', async (t) => {
  const bare = await server(t, {});
  assert.strictEqual((await bare.data()).status, 404);
  assert.strictEqual((await bare.data({}, '')).status, 404);

  const srv = await server(t);
  for (const token of ['', 'wrong', `${TOKEN}x`]) {
    assert.strictEqual((await srv.data({}, token)).status, 404);
    assert.strictEqual((await srv.data({ method: 'PUT', body: '{}' }, token)).status, 404);
  }
});

test('整份榜单带到另一台：成绩、认准的公钥都在，原来的留一份，重启后还在', async (t) => {
  const from = await server(t);
  const kp = makeKeyPair();
  await from.post(makeEntry(kp, { peerId: 'moved' }));
  const exported = await (await from.data()).text();

  const to = await server(t);
  await to.post(makeEntry(makeKeyPair(), { peerId: 'local' }));
  const r = await to.data({ method: 'PUT', body: exported });
  assert.deepStrictEqual([r.status, await r.json()], [200, { imported: ['leaderboard'] }]);
  assert.deepStrictEqual(await to.ids(), ['moved']);
  const kept = fs.readdirSync(to.dataDir).find((f) => f.startsWith('leaderboard.json.pre-import-'));
  assert.ok(kept);
  assert.ok('local' in JSON.parse(fs.readFileSync(path.join(to.dataDir, kept), 'utf8')).entries);

  // 公钥钉子跟着过来了：别人拿同一个 peerId 换一把钥匙交不上。
  const stolen = await to.post(
    makeEntry(makeKeyPair(), { peerId: 'moved', statsAt: '2026-07-11T00:00:00.000Z' }),
  );
  assert.strictEqual(stolen.accepted, false);

  const onDisk = JSON.parse(fs.readFileSync(path.join(to.dataDir, 'leaderboard.json'), 'utf8'));
  assert.deepStrictEqual(Object.keys(onDisk.entries), ['moved']);
});

test('有一条不对，整份都不换', async (t) => {
  const srv = await server(t);
  await srv.post(makeEntry(makeKeyPair(), { peerId: 'keep' }));
  const good = JSON.parse(await (await srv.data()).text());
  const bad = [
    'not json',
    JSON.stringify({ leaderboard: { entries: [] } }),
    JSON.stringify({ leaderboard: { ...good.leaderboard, entries: { x: { peerId: 'x' } } } }),
    JSON.stringify({ leaderboard: { entries: {}, pins: { a: 1 } } }),
  ];
  for (const body of bad) {
    assert.strictEqual((await srv.data({ method: 'PUT', body })).status, 400, body);
  }
  assert.deepStrictEqual(await srv.ids(), ['keep']);
  // 没带某个模块的部分，就不动它。
  assert.strictEqual((await srv.data({ method: 'PUT', body: '{}' })).status, 200);
  assert.deepStrictEqual(await srv.ids(), ['keep']);
});
