'use strict';

const test = require('node:test');
const assert = require('node:assert');
const crypto = require('node:crypto');
const { once } = require('node:events');
const fs = require('node:fs');
const http = require('node:http');
const net = require('node:net');
const os = require('node:os');
const path = require('node:path');

const { JsonStore } = require('../server/lib/store');
const { verifyEntry } = require('../server/lib/canonical');
const { startServer, makeKeyPair, makeEntry } = require('./helpers');

/** 压不动的字节，像真头像那样。 */
const avatar = (size) => crypto.randomBytes(size).toString('base64');

async function board(t, env) {
  const srv = await startServer(env);
  t.after(() => srv.stop());
  return {
    ...srv,
    post: async (entry, headers) => {
      const r = await fetch(`${srv.base}/entries`, {
        method: 'POST',
        headers,
        body: JSON.stringify(entry),
      });
      return { status: r.status, ...(await r.json()) };
    },
  };
}

/** 不经 fetch：它会自己解压，看不到线上实际走了多少字节。 */
function raw(url, headers = {}) {
  return new Promise((resolve, reject) => {
    http
      .get(url, { headers }, (res) => {
        const chunks = [];
        res.on('data', (c) => chunks.push(c));
        res.on('end', () =>
          resolve({ status: res.statusCode, headers: res.headers, body: Buffer.concat(chunks) }),
        );
      })
      .on('error', reject);
  });
}

test('旧 App 取整份：头像写在里面、签名都对，压过，没变就是 304', async (t) => {
  const b = await board(t);
  for (let i = 0; i < 5; i++) {
    await b.post(
      makeEntry(makeKeyPair(), { peerId: `p${i}`, globalKm2: i, avatarBase64: avatar(900) }),
    );
  }

  const plain = await raw(`${b.base}/entries`);
  const list = JSON.parse(plain.body);
  assert.deepStrictEqual(list.map((e) => e.peerId), ['p4', 'p3', 'p2', 'p1', 'p0']);
  assert.ok(list.every(verifyEntry));
  assert.ok(list.every((e) => !('rank' in e) && !('avatar' in e)));

  const zipped = await raw(`${b.base}/entries`, { 'accept-encoding': 'gzip' });
  assert.strictEqual(zipped.headers['content-encoding'], 'gzip');
  assert.strictEqual(zipped.headers.vary, 'accept-encoding');
  assert.ok(zipped.body.length < plain.body.length);
  // 两种写法是两个编号：混了的话，中间的缓存会把压过的发给不会解的人。
  assert.notStrictEqual(zipped.headers.etag, plain.headers.etag);

  for (const [etag, encoding] of [
    [plain.headers.etag, 'identity'],
    [zipped.headers.etag, 'gzip'],
    [`W/${zipped.headers.etag}`, 'gzip'],
  ]) {
    const again = await raw(`${b.base}/entries`, {
      'accept-encoding': encoding,
      'if-none-match': etag,
    });
    assert.strictEqual(again.status, 304, etag);
    assert.strictEqual(again.body.length, 0);
  }

  await b.post(makeEntry(makeKeyPair(), { peerId: 'new' }));
  const after = await raw(`${b.base}/entries`, { 'if-none-match': plain.headers.etag });
  assert.strictEqual(after.status, 200);
  assert.strictEqual(JSON.parse(after.body).length, 6);
});

test('新 App 取前几名加自己：头像只给编号，拿回来拼上签名还是对的', async (t) => {
  const b = await board(t);
  const face = avatar(9000);
  for (let i = 0; i < 6; i++) {
    await b.post(
      makeEntry(makeKeyPair(), {
        peerId: `p${i}`,
        globalKm2: 100 - i,
        avatarBase64: i === 5 ? '' : i < 2 ? face : avatar(9000),
      }),
    );
  }

  const r = await raw(`${b.base}/entries?top=2&me=p4`);
  assert.ok(r.body.length < 2500, `${r.body.length}`);
  assert.strictEqual(r.headers['x-total-count'], '6');
  const list = JSON.parse(r.body);
  assert.deepStrictEqual(list.map((e) => [e.peerId, e.rank]), [['p0', 1], ['p1', 2], ['p4', 5]]);
  assert.strictEqual(list[0].avatar, list[1].avatar, '同一张图只有一个编号');

  for (const e of list) {
    assert.ok(!('avatarBase64' in e));
    const pic = await raw(`${b.base}/avatars/${e.avatar}.jpg`);
    assert.strictEqual(pic.headers['content-type'], 'image/jpeg');
    assert.strictEqual(pic.headers['x-content-type-options'], 'nosniff');
    assert.match(pic.headers['cache-control'], /immutable/);
    assert.ok(verifyEntry({ ...e, avatarBase64: pic.body.toString('base64') }));
    const again = await raw(`${b.base}/avatars/${e.avatar}.jpg`, {
      'if-none-match': pic.headers.etag,
    });
    assert.strictEqual(again.status, 304);
  }
  assert.strictEqual((await raw(`${b.base}/avatars/${'0'.repeat(32)}.jpg`)).status, 404);
  assert.strictEqual((await raw(`${b.base}/avatars/..%2f..%2fetc%2fpasswd`)).status, 404);

  // 自己已经在前几名里，或者榜上没有自己，就不多带。
  const names = async (q) =>
    JSON.parse((await raw(`${b.base}/entries?${q}`)).body).map((e) => e.peerId);
  assert.deepStrictEqual(await names('top=2&me=p1'), ['p0', 'p1']);
  assert.deepStrictEqual(await names('top=2&me=nobody'), ['p0', 'p1']);
  assert.deepStrictEqual(await names('top=2'), ['p0', 'p1']);
  // 没有头像的直接说没有，不用再问一次。
  const last = JSON.parse((await raw(`${b.base}/entries?top=6`)).body).at(-1);
  assert.strictEqual(last.avatarBase64, '');
  assert.ok(!('avatar' in last));
});

test('头像的 base64 写得不规范：照原样带着，不给编号', async (t) => {
  const b = await board(t);
  const odd = `${avatar(1000).replace(/=+$/, '')}\n`;
  assert.strictEqual((await b.post(makeEntry(makeKeyPair(), { avatarBase64: odd }))).accepted, true);
  const [e] = JSON.parse((await raw(`${b.base}/entries?top=10`)).body);
  assert.strictEqual(e.avatarBase64, odd);
  assert.ok(verifyEntry(e));
});

test('交成绩：头像没换过的只报编号，服务器不认识就让它整份再交', async (t) => {
  const b = await board(t);
  const kp = makeKeyPair();
  const face = avatar(9000);
  const id = crypto.createHash('sha256').update(Buffer.from(face, 'base64')).digest('hex').slice(0, 32);
  const { avatarBase64: _, ...next } = makeEntry(kp, {
    avatarBase64: face,
    statsAt: '2026-07-11T00:00:00.000Z',
  });

  assert.strictEqual((await b.post({ ...next, avatar: id })).status, 409);
  await b.post(makeEntry(kp, { avatarBase64: face }));
  assert.strictEqual((await b.post({ ...next, avatar: id })).accepted, true);

  const stored = JSON.parse((await raw(`${b.base}/entries/peer-a`)).body);
  assert.strictEqual(stored.avatarBase64, face);
  assert.strictEqual(stored.statsAt, '2026-07-11T00:00:00.000Z');
  assert.ok(!('avatar' in stored));
  assert.ok(verifyEntry(stored));
  // 省掉的只是传输，签名照样要对。
  assert.strictEqual((await b.post({ ...next, avatar: id, globalKm2: 9999 })).status, 422);
});

test('比的是签名时间不是大小：变小了照样换上，旧的大数再来也压不住', async (t) => {
  const b = await board(t);
  const kp = makeKeyPair();
  const big = makeEntry(kp, { globalKm2: 120, statsAt: '2026-07-10T00:00:00.000Z' });
  const small = makeEntry(kp, { globalKm2: 7.5, statsAt: '2026-07-11T00:00:00.000Z' });
  await b.post(big);
  assert.strictEqual((await b.post(small)).accepted, true);
  const again = await b.post(big);
  assert.strictEqual(again.accepted, false);
  assert.match(again.reason, /stale/);
  const [only] = JSON.parse((await raw(`${b.base}/entries`)).body);
  assert.strictEqual(only.globalKm2, 7.5);
  // 同一份再交一遍不算错，也不会把榜单弄成「变过了」。
  const { etag } = (await raw(`${b.base}/entries`)).headers;
  assert.strictEqual((await b.post(small)).accepted, true);
  assert.strictEqual((await raw(`${b.base}/entries`, { 'if-none-match': etag })).status, 304);
});

test('口令不对、交得太勤：不等正文就回绝', async (t) => {
  const b = await board(t, { LB_WRITE_TOKEN: 'sekrit', LB_WRITES_PER_MIN: '1' });
  /** 只发请求头，说好的 5 万字节正文一个也不发。 */
  const silent = (token) =>
    new Promise((resolve, reject) => {
      const s = net.connect(b.port, '127.0.0.1', () =>
        s.write(
          `POST /entries HTTP/1.1\r\nHost: x\r\nAuthorization: Bearer ${token}\r\nContent-Length: 50000\r\n\r\n`,
        ),
      );
      s.setTimeout(2000, () => s.destroy(new Error('一直在等正文')));
      s.on('error', reject);
      s.once('data', (d) => {
        resolve(String(d).split('\r\n')[0]);
        s.destroy();
      });
    });
  assert.match(await silent('wrong'), /401/);
  await b.post(makeEntry(makeKeyPair()), { authorization: 'Bearer sekrit' });
  assert.match(await silent('sekrit'), /429/);
});

test('太大的正文回 413，对方看得到；写坏的地址是 404，不是 500', async (t) => {
  const b = await board(t);
  const r = await fetch(`${b.base}/entries`, { method: 'POST', body: 'x'.repeat(3 * 1024 * 1024) });
  assert.strictEqual(r.status, 413);

  // 慢网络上一点点发：回话早就到了，剩下的还得让它发完。
  const slow = http.request(`${b.base}/entries`, {
    method: 'POST', headers: { 'content-length': 3 * 1024 * 1024 },
  });
  const status = new Promise((done, fail) => {
    slow.on('response', (res) => { res.resume(); done(res.statusCode); }).on('error', fail);
  });
  for (let i = 0; i < 48; i++) {
    slow.write(Buffer.alloc(64 * 1024));
    await new Promise((done) => setTimeout(done, 5));
  }
  slow.end();
  await once(slow, 'close');
  assert.strictEqual(await status, 413);
  assert.strictEqual((await raw(`${b.base}/entries/%E0%A4%A`)).status, 404);
});

test('榜单塞满了：不再收新人，已经在榜上的照样更新，重开也一样', async (t) => {
  const env = { LB_MAX_MB: '0.1', LB_WRITES_PER_MIN: '1000', LB_READS_PER_MIN: '1000' };
  const b = await board(t, env);
  const key = makeKeyPair();
  const face = avatar(9000);
  const mine = (day, km2) => makeEntry(key, {
    peerId: 'me', globalKm2: km2, statsAt: `2026-07-${day}T00:00:00.000Z`, avatarBase64: face,
  });
  assert.ok((await b.post(mine(10, 1))).accepted);

  // 先用没头像的占位置，再一个个换成大头像，也不能绕过去。
  const others = Array.from({ length: 30 }, (_, i) => ({ key: makeKeyPair(), peerId: `x${i}` }));
  for (const o of others) assert.ok((await b.post(makeEntry(o.key, { peerId: o.peerId }))).accepted);
  let last;
  for (const o of others) {
    last = await b.post(makeEntry(o.key, {
      peerId: o.peerId, statsAt: '2026-07-11T00:00:00.000Z', avatarBase64: avatar(9000),
    }));
  }
  assert.strictEqual(last.accepted, false);
  assert.match(last.reason, /full/);
  const size = async (base) => (await (await fetch(`${base}/entries`)).text()).length;
  assert.ok((await size(b.base)) < 140 * 1024, '总共不能超出上限太多');

  // 满了以后，多走几公里、数字长了几位，还得收。
  const mineAgain = await b.post(mine(12, 123456.789));
  assert.deepStrictEqual([mineAgain.accepted, mineAgain.rank], [true, 1]);

  await b.stop();
  const again = await board(t, { ...env, DATA_DIR: b.dataDir });
  const late = await again.post(makeEntry(makeKeyPair(), { peerId: 'late', avatarBase64: face }));
  assert.match(late.reason, /full/);
  assert.ok((await again.post(mine(13, 1234567.891))).accepted);
});

test('编号取成 __proto__ 之类的也只是个普通名字', async (t) => {
  const b = await board(t);
  for (const peerId of ['__proto__', 'constructor']) {
    assert.strictEqual((await raw(`${b.base}/entries/${peerId}`)).status, 404);
    // 直接写 JSON：对象字面量里的 __proto__ 会变成原型，发不出去。
    const text = JSON.stringify(makeEntry(makeKeyPair(), { peerId }));
    const r = await fetch(`${b.base}/entries`, { method: 'POST', body: text });
    assert.strictEqual((await r.json()).accepted, true);
    assert.strictEqual(JSON.parse((await raw(`${b.base}/entries/${peerId}`)).body).peerId, peerId);
  }
  assert.strictEqual(JSON.parse((await raw(`${b.base}/entries`)).body).length, 2);
});

test('存盘：一阵写只落一次盘，写不进去过会儿再试', async (t) => {
  const dir = fs.mkdtempSync(path.join(os.tmpdir(), 'ejbe-store-'));
  t.after(() => fs.rmSync(dir, { recursive: true, force: true }));
  const file = path.join(dir, 'sub', 'a.json');
  let writes = 0;
  const rename = fs.promises.rename;
  fs.promises.rename = (...a) => (writes++, rename(...a));
  t.after(() => (fs.promises.rename = rename));

  // 目录的位置上先放一个文件，写不进去。
  fs.writeFileSync(path.join(dir, 'sub'), '');
  const store = new JsonStore(file, { n: 0 }, 30);
  for (let i = 0; i < 100; i++) {
    store.data.n++;
    store.save();
  }
  await new Promise((r) => setTimeout(r, 80));
  assert.strictEqual(writes, 0);
  fs.rmSync(path.join(dir, 'sub'));
  // 真的写到盘上要多久说不准，盘忙的时候能有几百毫秒。
  for (let i = 0; i < 500 && !fs.existsSync(file); i++) {
    await new Promise((r) => setTimeout(r, 10));
  }
  await new Promise((r) => setTimeout(r, 80));
  assert.strictEqual(writes, 1);
  assert.deepStrictEqual(JSON.parse(fs.readFileSync(file)), { n: 100 });

  // 退出前要求马上写完，写的时候又改了的也不能丢。
  store.data.n = 101;
  store.save();
  const first = store.flush();
  store.data.n = 102;
  store.save();
  await Promise.all([first, store.flush()]);
  assert.deepStrictEqual(JSON.parse(fs.readFileSync(file)), { n: 102 });
  assert.deepStrictEqual(fs.readdirSync(path.dirname(file)), ['a.json']);
});
