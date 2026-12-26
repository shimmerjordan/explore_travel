'use strict';

const test = require('node:test');
const assert = require('node:assert');
const fs = require('node:fs');
const http = require('node:http');
const net = require('node:net');
const path = require('node:path');

const {
  ALL,
  GroupClient,
  startServer,
  makeKeyPair,
  makeEntry,
  wsConnect,
} = require('./helpers');

const vec = JSON.parse(
  fs.readFileSync(path.join(__dirname, 'fixtures', 'lb_vector.json'), 'utf8'),
);

test('leaderboard API end-to-end', async (t) => {
  const srv = await startServer();
  t.after(() => srv.stop());
  const post = (body) =>
    fetch(`${srv.base}/entries`, {
      method: 'POST',
      headers: { 'content-type': 'application/json' },
      body: JSON.stringify(body),
    });

  await t.test('rejects malformed body', async () => {
    const r = await fetch(`${srv.base}/entries`, { method: 'POST', body: 'not json' });
    assert.strictEqual(r.status, 400);
  });

  await t.test('accepts a real Dart-signed entry', async () => {
    const r = await post(vec.old.entry);
    assert.strictEqual(r.status, 200);
    assert.deepStrictEqual(await r.json(), { accepted: true, reason: '', rank: 1, total: 1 });
  });

  await t.test('rejects tampered entry with 422', async () => {
    const r = await post(vec.old.tampered);
    assert.strictEqual(r.status, 422);
  });

  const kp = makeKeyPair();
  await t.test('accepts JS-signed entry; GET /entries serves both + ETag', async () => {
    const r = await post(makeEntry(kp));
    assert.deepStrictEqual(await r.json(), { accepted: true, reason: '', rank: 2, total: 2 });

    const g1 = await fetch(`${srv.base}/entries`);
    assert.strictEqual(g1.status, 200);
    const list = await g1.json();
    assert.strictEqual(list.length, 2);
    const etag = g1.headers.get('etag');
    assert.ok(etag);
    const g2 = await fetch(`${srv.base}/entries`, {
      headers: { 'if-none-match': etag },
    });
    assert.strictEqual(g2.status, 304);
  });

  await t.test('LWW: stale statsAt refused, newer accepted', async () => {
    const stale = makeEntry(kp, { statsAt: '2026-07-09T00:00:00.000Z', globalKm2: 1.0 });
    const r1 = await post(stale);
    const j1 = await r1.json();
    assert.strictEqual(j1.accepted, false);

    const newer = makeEntry(kp, { statsAt: '2026-07-11T00:00:00.000Z', globalKm2: 99.5 });
    const r2 = await post(newer);
    assert.strictEqual((await r2.json()).accepted, true);
    const e = await (await fetch(`${srv.base}/entries/peer-a`)).json();
    assert.strictEqual(e.globalKm2, 99.5);
  });

  await t.test('TOFU: same peerId under a new key refused', async () => {
    const kp2 = makeKeyPair();
    const r = await post(
      makeEntry(kp2, { statsAt: '2026-07-12T00:00:00.000Z' }),
    );
    const j = await r.json();
    assert.strictEqual(j.accepted, false);
    assert.match(j.reason, /TOFU/);
  });

  await t.test('future skew >24h refused', async () => {
    const future = new Date(Date.now() + 48 * 3600 * 1000).toISOString();
    const r = await post(makeEntry(kp, { statsAt: future }));
    const j = await r.json();
    assert.strictEqual(j.accepted, false);
    assert.match(j.reason, /future/);
  });

  await t.test('unknown peer → 404', async () => {
    const nf = await fetch(`${srv.base}/entries/nobody`);
    assert.strictEqual(nf.status, 404);
  });
});

test('leaderboard write token', async (t) => {
  const srv = await startServer({ LB_WRITE_TOKEN: 'sekrit' });
  t.after(() => srv.stop());
  const kp = makeKeyPair();
  const entry = makeEntry(kp);

  const noAuth = await fetch(`${srv.base}/entries`, {
    method: 'POST',
    body: JSON.stringify(entry),
  });
  assert.strictEqual(noAuth.status, 401);

  const ok = await fetch(`${srv.base}/entries`, {
    method: 'POST',
    headers: { authorization: 'Bearer sekrit' },
    body: JSON.stringify(entry),
  });
  assert.strictEqual(ok.status, 200);

  // reads stay public
  const g = await fetch(`${srv.base}/entries`);
  assert.strictEqual(g.status, 200);
});

test('persistence survives restart', async (t) => {
  const srv = await startServer();
  const kp = makeKeyPair();
  await fetch(`${srv.base}/entries`, {
    method: 'POST',
    body: JSON.stringify(makeEntry(kp)),
  });
  await srv.stop(); // SIGTERM → flush

  const srv2 = await startServer({ DATA_DIR: srv.dataDir, PORT: String(srv.port + 1) });
  t.after(() => srv2.stop());
  const list = await (await fetch(`${srv2.base}/entries`)).json();
  assert.strictEqual(list.length, 1);
  assert.strictEqual(list[0].peerId, 'peer-a');
});

test('group relay: rooms, status, token — through the real server', async (t) => {
  const srv = await startServer({ GROUP_TOKEN: 'roomkey' });
  t.after(() => srv.stop());
  const join = (group, peer) => GroupClient.join(srv.port, group, peer, { token: 'roomkey' });

  await assert.rejects(GroupClient.join(srv.port, 'trip', 'aaa'), /401/);
  const [a, b, outsider] = [
    await join('trip', 'aaa'),
    await join('trip', 'bbb'),
    await join('other', 'zzz'),
  ];
  t.after(() => [a, b, outsider].forEach((x) => x.close()));

  a.msg(ALL, 1, '你好🌍');
  assert.strictEqual((await b.next('msg')).data, '你好🌍');
  await outsider.none('msg');

  const info = await (await fetch(`${srv.base}/group/v2/info`)).json();
  assert.deepStrictEqual(info, {
    service: 'explore_journal-group-relay',
    v: 2,
    auth: true,
  });
  const s = await (await fetch(`${srv.base}/api/status`)).json();
  assert.strictEqual(s.modules.group.rooms, 2);
  assert.strictEqual(s.modules.group.clients, 3);
  assert.strictEqual(s.modules.group.messages, 1);

  await t.test('/info 也接受升级，给「测试连接」用，不占席位', async () => {
    await assert.rejects(wsConnect(srv.port, '/group/v2/info'), /401/);
    const probe = await wsConnect(srv.port, '/group/v2/info', {
      authorization: 'Bearer roomkey',
    });
    assert.strictEqual(await probe.closed, 1000);
    const after = await (await fetch(`${srv.base}/api/status`)).json();
    assert.strictEqual(after.modules.group.rooms, 2);
  });

  await t.test('旧端点：426 + 请升级 App', async () => {
    const r = await fetch(`${srv.base}/group/v1/info`);
    assert.strictEqual(r.status, 426);
    assert.strictEqual((await r.json()).error, '请升级 App');
    await assert.rejects(wsConnect(srv.port, '/group/v1/ws?group=trip&peer=aaa'), /426/);
  });

  await t.test('反向代理把升级去掉了：426 + 说清楚该改哪里，不是 404', async () => {
    const r = await fetch(`${srv.base}/group/v2/ws?group=trip&peer=aaa`);
    assert.strictEqual(r.status, 426);
    assert.match((await r.json()).error, /反向代理/);
  });

  await t.test('服务停下时好好道别', async () => {
    await srv.stop();
    assert.strictEqual(await a.ws.closed, 1001);
  });
});

test('group relay: a reset while being refused does not take the server down', async (t) => {
  const srv = await startServer({ GROUP_TOKEN: 'roomkey' });
  t.after(() => srv.stop());
  for (let i = 0; i < 20; i++) {
    await new Promise((resolve) => {
      const sock = net.connect(srv.port, '127.0.0.1', () => {
        sock.write(
          'GET /group/v2/ws?group=g&peer=p HTTP/1.1\r\nHost: x\r\nUpgrade: websocket\r\n' +
            'Connection: Upgrade\r\nSec-WebSocket-Key: AAAA\r\nSec-WebSocket-Version: 13\r\n\r\n',
        );
        setImmediate(() => sock.resetAndDestroy());
      });
      sock.on('error', () => {});
      sock.on('close', resolve);
    });
  }
  assert.strictEqual((await fetch(`${srv.base}/healthz`)).status, 200);
});

test('一个人开满不说话的连接，别人照样连得上，组队里的人也不掉线', async (t) => {
  const srv = await startServer();
  t.after(() => srv.stop());
  const mate = await GroupClient.join(srv.port, 'trip', 'aaa');
  const idle = [];
  t.after(() => idle.forEach((s) => s.destroy()));
  for (let i = 0; i < 1100; i++) {
    const s = net.connect(srv.port, '127.0.0.1');
    s.on('error', () => {});
    idle.push(s);
    // 一半连上就不动，一半发了请求头、正文迟迟不来。
    if (i % 2) s.write('POST /entries HTTP/1.1\r\nHost: x\r\nContent-Length: 9\r\n\r\n');
    if (i % 100 === 99) await new Promise((r) => setTimeout(r, 20));
  }
  // 不用 fetch：它手里还留着开服时那条连接。
  const status = await new Promise((resolve, reject) => {
    http.get(`${srv.base}/healthz`, { agent: false }, (r) => resolve(r.statusCode)).on('error', reject);
  });
  assert.strictEqual(status, 200);
  const late = await GroupClient.join(srv.port, 'trip', 'bbb');
  late.msg(ALL, 1, '在吗');
  assert.strictEqual((await mate.next('msg')).data, '在吗');
  mate.close();
  late.close();
});
