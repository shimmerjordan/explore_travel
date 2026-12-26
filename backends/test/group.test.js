'use strict';

// 组队中继协议 v2。模块直接装在本进程的 http 服务上：能把「24 小时过期」「120 秒
// 没动静」调短，也能看到每条连接的发送缓冲。走 server.js 的部分在 api.test.js。

process.env.LOG_LEVEL ??= 'error';

const test = require('node:test');
const assert = require('node:assert');
const http = require('node:http');
const { parse: parseUrl } = require('node:url');

const groupModule = require('../server/modules/group');
const { clientIp } = require('../server/lib/ratelimit');
const { ALL, GroupClient, wsConnect } = require('./helpers');

const PROFILE = 0;
const POSITION = 1;

async function relay(t, cfg = {}) {
  const mod = groupModule({ groupConnectsPerMin: 1000, ...cfg });
  const server = http.createServer((req, res) => res.writeHead(404).end());
  const sockets = [];
  server.on('upgrade', (req, socket) => {
    socket.on('error', () => socket.destroy());
    const u = parseUrl(req.url, true);
    if (mod.onUpgrade(req, socket, u.pathname, u.query)) sockets.push(socket);
    else socket.destroy();
  });
  await new Promise((r) => server.listen(0, '127.0.0.1', r));
  t.after(() => {
    mod.shutdown();
    for (const s of sockets) s.destroy();
    server.close();
  });
  const { port } = server.address();
  return {
    port,
    sockets,
    status: mod.status,
    join: (peer, opts) => GroupClient.join(port, opts?.group ?? 'trip', peer, opts),
  };
}

const sleep = (ms) => new Promise((r) => setTimeout(r, ms));

test('花名册：进来的人看到大家，大家看到他上线、离线', async (t) => {
  const r = await relay(t);
  const a = await r.join('aaa');
  assert.deepStrictEqual(a.welcome.peers, []);
  const b = await r.join('bbb');
  assert.deepStrictEqual(b.welcome.peers, [{ slot: a.welcome.me, online: true, id: 'aaa' }]);
  assert.strictEqual(b.welcome.boot, a.welcome.boot);
  assert.notStrictEqual(b.welcome.me, a.welcome.me);
  assert.deepStrictEqual(await a.next('peer'), {
    type: 'peer',
    slot: b.welcome.me,
    online: true,
    id: 'bbb',
  });
  b.close();
  assert.strictEqual((await a.next('peer')).online, false);
  // 离线的人还占着席位，回来还是原来那个。
  const b2 = await r.join('bbb');
  assert.strictEqual(b2.welcome.me, b.welcome.me);
  // 别的房间看不见这里的人。
  const z = await r.join('zzz', { group: 'other' });
  assert.deepStrictEqual(z.welcome.peers, []);
  await a.next('peer');
  await a.none('peer');
});

test('状态只留最新一份，多人的并成一帧，新人进来全拿到', async (t) => {
  const r = await relay(t);
  const a = await r.join('aaa');
  const b = await r.join('bbb');
  a.state(PROFILE, '老名字');
  a.state(PROFILE, '新名字');
  a.state(POSITION, 'p1');
  b.state(PROFILE, '乙');
  b.state(POSITION, 'p2');
  await sleep(50);
  const c = await r.join('ccc');
  const { states, seq } = await c.next('states');
  assert.strictEqual(seq, 5);
  assert.deepStrictEqual(
    states.map((s) => [s.slot, s.key, s.data]).sort(),
    [
      [a.welcome.me, PROFILE, '新名字'],
      [a.welcome.me, POSITION, 'p1'],
      [b.welcome.me, PROFILE, '乙'],
      [b.welcome.me, POSITION, 'p2'],
    ].sort(),
  );
  await c.none('states');
});

test('位置按对方要的频率合并着给，其它状态立刻给并把压着的位置带上', async (t) => {
  const r = await relay(t);
  const a = await r.join('aaa');
  const b = await r.join('bbb');
  b.rate(1);
  a.state(POSITION, 'p1');
  assert.strictEqual((await b.next('states')).states[0].data, 'p1');
  const t0 = Date.now();
  a.state(POSITION, 'p2');
  a.state(POSITION, 'p3');
  const got = await b.next('states');
  assert.deepStrictEqual(got.states.map((s) => s.data), ['p3'], '中间那份被盖掉了');
  assert.ok(Date.now() - t0 > 800, '要等到节拍才给');

  a.state(POSITION, 'p4');
  await b.none('states', 100);
  a.state(PROFILE, '甲');
  const both = await b.next('states', 300);
  assert.deepStrictEqual(both.states.map((s) => s.data), ['p4', '甲']);

  // 后台一分钟一次；回到前台马上补上。
  b.rate(60);
  a.state(POSITION, 'p5');
  await b.none('states', 300);
  b.rate(0);
  assert.strictEqual((await b.next('states')).states[0].data, 'p5');
});

test('消息：全员、私聊、确认', async (t) => {
  const r = await relay(t);
  const [a, b, c] = [await r.join('aaa'), await r.join('bbb'), await r.join('ccc')];
  a.msg(ALL, 7, '大家好');
  assert.strictEqual((await a.next('ack')).cid, 7);
  for (const x of [b, c]) {
    const m = await x.next('msg');
    assert.deepStrictEqual([m.from, m.cid, m.data], [a.welcome.me, 7, '大家好']);
  }
  a.msg(b.welcome.me, 8, '悄悄话');
  assert.strictEqual((await b.next('msg')).data, '悄悄话');
  await c.none('msg');
  await a.none('msg');
});

test('同一条重发只回确认，不会再给别人一遍', async (t) => {
  const r = await relay(t);
  const [a, b] = [await r.join('aaa'), await r.join('bbb')];
  a.msg(ALL, 1, 'x');
  a.msg(ALL, 1, 'x');
  assert.strictEqual((await a.next('ack')).cid, 1);
  assert.strictEqual((await a.next('ack')).cid, 1);
  // 换了连接重发也认得出来。
  a.close();
  const a2 = await r.join('aaa');
  a2.msg(ALL, 1, 'x');
  await a2.next('ack');
  // 别人用同一个号是另一条。
  b.msg(ALL, 1, 'y');
  assert.strictEqual((await a2.next('msg')).data, 'y');
  assert.strictEqual((await b.next('msg')).data, 'x');
  await b.none('msg');
});

test('断线重连：带着游标回来，只补缺的，按序', async (t) => {
  const r = await relay(t);
  const [a, b] = [await r.join('aaa'), await r.join('bbb')];
  a.msg(ALL, 1, 'm1');
  a.state(PROFILE, '甲');
  const m1 = await b.next('msg');
  const st = await b.next('states');
  b.close();
  await a.next('peer');
  for (let i = 2; i <= 6; i++) a.msg(i % 2 ? b.welcome.me : ALL, i, `m${i}`);
  await a.next('ack');
  const since = `${b.welcome.boot}.${st.seq}.${m1.seq}`;
  const b2 = await r.join('bbb', { since });
  assert.strictEqual(b2.welcome.msgSeq, m1.seq);
  for (let i = 2; i <= 6; i++) assert.strictEqual((await b2.next('msg')).data, `m${i}`);
  await b2.none('msg');
  await b2.none('states');
});

test('没带游标的新人不补历史；游标属于上一个房间的从头给', async (t) => {
  const r = await relay(t);
  const a = await r.join('aaa');
  a.msg(ALL, 1, 'm1');
  a.msg(ALL, 2, 'm2');
  await a.next('ack');
  await a.next('ack');
  const fresh = await r.join('new');
  assert.strictEqual(fresh.welcome.msgSeq, 2);
  await fresh.none('msg');
  const other = (a.welcome.boot % 1000) + 1;
  for (const since of [`${other}.9.9`, `${a.welcome.boot}.0.99`]) {
    const back = await r.join(`back${since.length}`, { since });
    assert.strictEqual(back.welcome.msgSeq, 0);
    assert.strictEqual((await back.next('msg')).data, 'm1');
    assert.strictEqual((await back.next('msg')).data, 'm2');
  }
});

test('慢的人不占服务器内存；恢复后新位置插在剩下的语音前面，一条不少', async (t) => {
  const r = await relay(t, { groupBytesPerSec: 1e9 });
  const [a, slow, b] = [await r.join('aaa'), await r.join('slow'), await r.join('bbb')];
  // 塞住服务端给他的那条 socket，等于内核一个字节都收不下了。
  const stuck = r.sockets[1];
  stuck.cork();
  const N = 400;
  const body = 'v'.repeat(8000);
  for (let i = 0; i < N; i++) a.msg(ALL, i, `${i}|${body}`);
  for (let i = 0; i < N; i++) {
    await b.next('msg');
    assert.ok(stuck.writableLength < 25 * 1024, `发送缓冲堆到了 ${stuck.writableLength}`);
  }
  a.state(POSITION, 'here');
  await b.next('states');
  stuck.uncork();
  const order = [];
  while (order.length < N + 1) {
    const buf = await slow.ws.next((x) => x[0] === 0x13 || x[0] === 0x12);
    order.push(buf[0] === 0x12 ? 'pos' : parseInt(buf.toString('utf8', 10, 14), 10));
  }
  assert.deepStrictEqual(order.filter((x) => x !== 'pos'), [...Array(N).keys()]);
  assert.ok(order.indexOf('pos') <= 3, `位置排在第 ${order.indexOf('pos')} 个`);
});

test('环只留最近 500 条；内存超总量时先丢最久没动静的房间', async (t) => {
  const r = await relay(t, { groupBytesPerSec: 1e9, groupMaxMemoryMb: 1 });
  const old = await r.join('old', { group: 'old' });
  old.msg(ALL, 1, 'x'.repeat(8000));
  await old.next('ack');
  const a = await r.join('aaa');
  for (let i = 0; i < 520; i++) a.msg(ALL, i, `m${i}`);
  for (let i = 0; i < 520; i++) await a.next('ack');
  const late = await r.join('late', { since: `${a.welcome.boot}.0.0` });
  assert.strictEqual((await late.next('msg')).data, 'm20');
  for (let i = 0; i < 130; i++) a.msg(ALL, 1000 + i, 'y'.repeat(8000));
  for (let i = 0; i < 130; i++) await a.next('ack');
  assert.ok(r.status().memoryBytes <= 1024 * 1024);
  const back = await r.join('back', { group: 'old', since: `${old.welcome.boot}.0.0` });
  await back.none('msg');
});

test('走掉的人留下的状态也算在总内存里，不够时先丢他们的', async (t) => {
  const r = await relay(t, { groupBytesPerSec: 1e9, groupMaxMemoryMb: 1 });
  const host = await r.join('host');
  host.state(PROFILE, 'h');
  for (let i = 0; i < 24; i++) {
    const guest = await r.join(`guest${i}`);
    guest.state(PROFILE, 'g'.repeat(60000));
    await host.next('states');
    guest.ws.close();
    await host.ws.next((x) => x[0] === 0x11 && x[2] === 0);
  }
  assert.ok(r.status().memoryBytes <= 1024 * 1024, `占了 ${r.status().memoryBytes}`);
  const late = await r.join('late');
  const { states } = await late.next('states');
  assert.ok(states.some((x) => x.data === 'h'), '在线的人的状态要留着');
});

test('同一身份再连：旧连接收到 4001，别人看不到他闪一下', async (t) => {
  const r = await relay(t);
  const a = await r.join('aaa');
  const b = await r.join('bbb');
  await a.next('peer');
  const b2 = await r.join('bbb');
  assert.strictEqual(await b.ws.closed, 4001);
  assert.strictEqual(b2.welcome.me, b.welcome.me);
  await a.none('peer');
  a.msg(ALL, 1, 'hi');
  assert.strictEqual((await b2.next('msg')).data, 'hi');
  assert.strictEqual(r.status().clients, 2);
});

test('发得太快只是变慢，一条都不丢', async (t) => {
  const r = await relay(t, { groupBytesPerSec: 64 * 1024 });
  const [a, b] = [await r.join('aaa'), await r.join('bbb')];
  const t0 = Date.now();
  const N = 40; // 约 320 KB，额度只攒得下两秒的 128 KB
  for (let i = 0; i < N; i++) a.msg(ALL, i, `${i}|${'z'.repeat(8000)}`);
  for (let i = 0; i < N; i++) {
    assert.strictEqual(parseInt((await b.next('msg', 10000)).data, 10), i);
  }
  assert.ok(Date.now() - t0 > 1500, '限速没有生效');
});

test('过期：消息过了期限不再补，没人的房间整个回收', async (t) => {
  const r = await relay(t, { groupTtlMs: 200 });
  const a = await r.join('aaa');
  a.msg(ALL, 1, 'm1');
  await a.next('ack');
  await sleep(400);
  const b = await r.join('bbb', { since: `${a.welcome.boot}.0.0` });
  await b.none('msg', 100);
  a.close();
  b.close();
  await sleep(500);
  assert.deepStrictEqual(
    { rooms: r.status().rooms, memory: r.status().memoryBytes },
    { rooms: 0, memory: 0 },
  );
  const again = await r.join('aaa');
  assert.notStrictEqual(again.welcome.boot, a.welcome.boot);
});

test('一直没声音的连接会被断开，只发 ping 的不会', async (t) => {
  const r = await relay(t, { groupIdleMs: 300 });
  const quiet = await r.join('quiet');
  const pinging = await r.join('pinging');
  const timer = setInterval(
    () => pinging.ws.socket.write(pinging.ws.frame(0x9, Buffer.alloc(0))),
    50,
  );
  t.after(() => clearInterval(timer));
  await quiet.ws.closed;
  assert.strictEqual((await pinging.next('peer')).online, false);
  await sleep(400);
  assert.strictEqual(r.status().clients, 1);
});

test('口令：放在请求头里，对了才让进', async (t) => {
  const r = await relay(t, { groupToken: '房间+口令%25' });
  await assert.rejects(r.join('aaa'), /401.*访问口令不对/);
  await assert.rejects(r.join('aaa', { token: 'nope' }), /401/);
  await assert.rejects(r.join('aaa', { token: '%E0%A4%A' }), /401/);
  await r.join('aaa', { token: encodeURIComponent('房间+口令%25') });
  const plain = await relay(t, { groupToken: 'ab+/=%25' });
  await plain.join('aaa', { token: 'ab+/=%25' });
});

test('人数、连接数、频率、参数各有各的拒绝', async (t) => {
  const r = await relay(t, { groupMaxRoomSize: 2, groupMaxClients: 3 });
  await r.join('aaa');
  await r.join('bbb');
  await assert.rejects(r.join('ccc'), /409/);
  await r.join('bbb'); // 自己回来不算多一个
  await r.join('ccc', { group: 'other' });
  await assert.rejects(r.join('ddd', { group: 'other' }), /503/);
  // 连接数满了，断线的人也马上回得来：他的旧连接在这边可能还没断。
  await r.join('ccc', { group: 'other' });
  assert.strictEqual(r.status().clients, 3);
  await assert.rejects(r.join('a%20b'), /400/);
  await assert.rejects(r.join('aaa', { group: 'BAD*' }), /400/);

  const strict = await relay(t, { groupConnectsPerMin: 2 });
  const from = (ip) =>
    wsConnect(strict.port, '/group/v2/ws?group=g&peer=p', { 'cf-connecting-ip': ip });
  await from('1.1.1.1');
  await from('1.1.1.1');
  await assert.rejects(from('1.1.1.1'), /429/);
  await from('2.2.2.2');
});

test('握手没成的请求不占席位，别人看不到一个从没来过的人', async (t) => {
  const r = await relay(t);
  const bad = wsConnect(r.port, '/group/v2/ws?group=trip&peer=ghost', {
    'Sec-WebSocket-Version': '8',
  });
  await assert.rejects(bad, /400/);
  assert.strictEqual(r.status().rooms, 0);
  assert.deepStrictEqual((await r.join('aaa')).welcome.peers, []);
});

test('只有代理转来的连接才看转发头，公网直连的伪造不了', () => {
  const ip = (remoteAddress, headers, trustProxy = false) =>
    clientIp({ socket: { remoteAddress }, headers }, trustProxy);
  // Cloudflare 直接连过来：两个头说的是同一个人，前面那段是来访者自己编的。
  const cf = { 'cf-connecting-ip': '9.9.9.9', 'x-forwarded-for': '8.8.8.8, 9.9.9.9' };
  for (const local of ['127.0.0.1', '::ffff:172.17.0.1', '192.168.1.5', '::1', 'fd00::2']) {
    assert.strictEqual(ip(local, cf), '9.9.9.9', local);
  }
  // 前面是自己的 Nginx/Caddy：没人替它擦掉来访者自带的 cf-connecting-ip，不能信。
  const forged = { 'cf-connecting-ip': '6.6.6.6', 'x-forwarded-for': '9.9.9.9' };
  assert.strictEqual(ip('127.0.0.1', forged), '9.9.9.9');
  // Cloudflare 后面再套一层自己的反代：它只看得到隧道的内网地址，这时才轮到 cf 头。
  assert.strictEqual(ip('10.0.0.2', { ...cf, 'x-forwarded-for': '172.18.0.3' }), '9.9.9.9');
  assert.strictEqual(ip('10.0.0.2', { 'cf-connecting-ip': '9.9.9.9' }), '9.9.9.9');
  assert.strictEqual(ip('10.0.0.2', { 'x-forwarded-for': '8.8.8.8, 10.0.0.9' }), '8.8.8.8');
  // 最前面那个是客户端自己写的：换一个写法不能就换一份配额。
  assert.strictEqual(ip('10.0.0.2', { 'x-forwarded-for': '7.7.7.7, 8.8.8.8' }), '8.8.8.8');
  assert.strictEqual(ip('10.0.0.2', { 'x-forwarded-for': '192.168.1.8, 10.0.0.9' }), '192.168.1.8');
  assert.strictEqual(ip('10.0.0.2', { 'x-forwarded-for': '乱写的, 8.8.8.8, unknown' }), '8.8.8.8');
  assert.strictEqual(ip('10.0.0.2', { 'x-forwarded-for': '::ffff:8.8.8.8, ::ffff:10.0.0.9' }), '8.8.8.8');
  assert.strictEqual(ip('10.0.0.2', {}), '10.0.0.2');
  for (const remote of ['1.2.3.4', '::ffff:1.2.3.4', '172.32.0.1']) {
    assert.strictEqual(ip(remote, cf), remote.replace('::ffff:', ''), remote);
    assert.strictEqual(ip(remote, cf, true), '9.9.9.9');
  }
});

test('IPv6 按一户人家的 /64 算，换尾巴换不来新配额', () => {
  const ip = (remoteAddress, headers = {}) => clientIp({ socket: { remoteAddress }, headers }, false);
  for (const a of ['2408:8000:1:2::1', '2408:8000:1:2:aaaa:bbbb:cccc:dddd', '2408:8000:0001:0002::']) {
    assert.strictEqual(ip(a), '2408:8000:1:2::/64', a);
    assert.strictEqual(ip('127.0.0.1', { 'x-forwarded-for': a }), '2408:8000:1:2::/64', a);
  }
  assert.strictEqual(ip('2408::1'), '2408:0:0:0::/64');
  assert.notStrictEqual(ip('2408:8000:1:3::1'), ip('2408:8000:1:2::1'));
});

test('席位用满后让给新人，旧席位的消息不会算到新人头上', async (t) => {
  const r = await relay(t);
  const keep = await r.join('keep');
  const gone = await r.join('gone');
  gone.msg(ALL, 1, '旧');
  await gone.next('ack');
  gone.close();
  for (let i = 0; i < 62; i++) (await r.join(`p${i}`)).close();
  const fresh = await r.join('fresh');
  assert.strictEqual(fresh.welcome.me, gone.welcome.me);
  const back = await r.join('keep', { since: `${keep.welcome.boot}.0.0` });
  await back.none('msg');
});

test('旧协议一律回 426 和「请升级 App」', async (t) => {
  const r = await relay(t);
  await assert.rejects(
    wsConnect(r.port, '/group/v1/ws?group=trip&peer=aaa'),
    /426.*请升级 App/,
  );
});

test('坏帧只断开发它的那条连接', async (t) => {
  const r = await relay(t);
  const good = await r.join('good');
  const bad = [
    Buffer.alloc(0),
    Buffer.from([0x01]),
    Buffer.from([0x02, 0xff, 0, 0]),
    Buffer.from([0x03, 1, 2]),
    Buffer.from([0x99]),
    Buffer.concat([Buffer.from([0x02, 0xff, 0, 0, 0, 1]), Buffer.alloc(8 * 1024 + 1)]),
  ];
  for (const [i, payload] of bad.entries()) {
    const c = await r.join(`bad${i}`);
    c.ws.send(payload);
    assert.strictEqual(await c.ws.closed, 1002, `第 ${i} 种`);
  }
  const text = await r.join('text');
  text.ws.socket.write(text.ws.frame(0x1, Buffer.from('hello')));
  assert.strictEqual(await text.ws.closed, 1003);
  const huge = await r.join('huge');
  huge.ws.send(Buffer.alloc(70 * 1024));
  assert.strictEqual(await huge.ws.closed, 1009);

  // 过大的状态、不认识的状态键：忽略，不断开（新版 App 连旧服务端时会遇到）。
  good.state(PROFILE, 'x'.repeat(65535));
  good.state(200, 'future');
  good.state(PROFILE, 'ok');
  const see = await r.join('see');
  assert.deepStrictEqual((await see.next('states')).states.map((s) => s.data), ['ok']);
  assert.strictEqual(good.ws.closeCode, null);
});

test('分片的消息拼起来再处理', async (t) => {
  const r = await relay(t);
  const [a, b] = [await r.join('aaa'), await r.join('bbb')];
  const whole = Buffer.concat([Buffer.from([0x02, 0xff, 0, 0, 0, 5]), Buffer.from('分成三片')]);
  a.ws.socket.write(a.ws.frame(0x2, whole.subarray(0, 4), { fin: false }));
  a.ws.socket.write(a.ws.frame(0x0, whole.subarray(4, 9), { fin: false }));
  a.ws.socket.write(a.ws.frame(0x0, whole.subarray(9)));
  assert.strictEqual((await b.next('msg')).data, '分成三片');
});

test('一条消息拆成没完没了的碎片：断开，不一直替他攒着', async (t) => {
  const r = await relay(t);
  for (const piece of ['', 'x']) {
    const a = await r.join(`frag${piece}`);
    a.ws.socket.write(a.ws.frame(0x2, Buffer.from([0x02]), { fin: false }));
    const one = a.ws.frame(0x0, Buffer.from(piece), { fin: false });
    a.ws.socket.write(Buffer.concat(Array(2000).fill(one)));
    const late = sleep(1500).then(() => '还连着');
    assert.strictEqual(await Promise.race([a.ws.closed, late]), 1009);
  }
});
