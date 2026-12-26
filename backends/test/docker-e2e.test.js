'use strict';

// Container-level E2E suite — runs against an ALREADY-RUNNING backend
// (normally the Docker image, started by scripts/docker-e2e.sh):
//
//   E2E_BASE_URL=http://127.0.0.1:18990 node --test test/docker-e2e.test.js
//
// Env knobs:
//   E2E_BASE_URL    required — where the container listens
//   E2E_CONTAINER   optional — docker container name; enables the
//                   restart-persistence test (`docker restart`)
//   E2E_LB_TOKEN /  optional — when set the suite runs in AUTH MODE and
//   E2E_GROUP_TOKEN verifies token enforcement instead of the main suite
//
// Unlike test/api.test.js (unit-level, spawns its own node per case) this
// exercises the real image: Alpine node, non-root user, volume-mounted
// /data, healthcheck wiring — i.e. what actually ships to ECS.

const test = require('node:test');
const assert = require('node:assert');
const fs = require('node:fs');
const path = require('node:path');
const { execFileSync } = require('node:child_process');

const { ALL, GroupClient, makeKeyPair, makeEntry } = require('./helpers');
const { verifyEntry } = require('../server/lib/canonical');

const BASE = process.env.E2E_BASE_URL;
const CONTAINER = process.env.E2E_CONTAINER || '';
const LB_TOKEN = process.env.E2E_LB_TOKEN || '';
const GROUP_TOKEN = process.env.E2E_GROUP_TOKEN || '';
// 由 scripts/docker-e2e.sh 置位：镜像架构与宿主不同（走 QEMU）时为 1。
// 只用来放宽那些依赖宿主内核如实上报的断言，不放宽任何产品行为。
const EMULATED = process.env.E2E_EMULATED === '1';
const AUTH_MODE = Boolean(LB_TOKEN || GROUP_TOKEN);

if (!BASE) {
  // Part of the same glob as the unit suite — without a running container
  // there is nothing to test here. scripts/docker-e2e.sh sets the env.
  test('docker E2E (skipped: E2E_BASE_URL not set — run scripts/docker-e2e.sh)', {
    skip: true,
  }, () => {});
  return;
}
const PORT = Number(new URL(BASE).port || 80);

const vec = JSON.parse(
  fs.readFileSync(path.join(__dirname, 'fixtures', 'lb_vector.json'), 'utf8'),
);

const post = (body, headers = {}) =>
  fetch(`${BASE}/entries`, {
    method: 'POST',
    headers: { 'content-type': 'application/json', ...headers },
    body: typeof body === 'string' ? body : JSON.stringify(body),
  });

async function waitHealthy(timeoutMs = 15000) {
  const t0 = Date.now();
  while (Date.now() - t0 < timeoutMs) {
    try {
      const r = await fetch(`${BASE}/healthz`);
      if (r.ok) return;
    } catch {}
    await new Promise((r) => setTimeout(r, 200));
  }
  throw new Error('backend not healthy in time');
}

// ══════════════════════════ AUTH MODE ═══════════════════════════════
if (AUTH_MODE) {
  test('auth mode: tokens are enforced end-to-end', async (t) => {
    await waitHealthy();

    if (LB_TOKEN) {
      await t.test('POST /entries without token → 401', async () => {
        const r = await post(makeEntry(makeKeyPair()));
        assert.strictEqual(r.status, 401);
      });
      await t.test('POST /entries with token → accepted', async () => {
        const r = await post(makeEntry(makeKeyPair(), { peerId: 'auth-ok' }), {
          authorization: `Bearer ${LB_TOKEN}`,
        });
        assert.strictEqual((await r.json()).accepted, true);
      });
      await t.test('reads stay public', async () => {
        const r = await fetch(`${BASE}/entries`);
        assert.strictEqual(r.status, 200);
      });
    }

    if (GROUP_TOKEN) {
      await t.test('WS without token refused, with token accepted', async () => {
        await assert.rejects(GroupClient.join(PORT, 'trip', 'x1'), /401/);
        const ok = await GroupClient.join(PORT, 'trip', 'x1', {
          token: encodeURIComponent(GROUP_TOKEN),
        });
        ok.close();
        const info = await (await fetch(`${BASE}/group/v2/info`)).json();
        assert.strictEqual(info.auth, true);
      });
    }
  });
} else {
  // ═══════════════════════ MAIN CORRECTNESS SUITE ════════════════════

  test('container health + status shape', async (t) => {
    await waitHealthy();
    await t.test('/healthz says ok', async () => {
      const r = await fetch(`${BASE}/healthz`);
      assert.strictEqual(r.status, 200);
      assert.strictEqual(await r.text(), 'ok');
    });
    await t.test('/api/status exposes both modules', async () => {
      const s = await (await fetch(`${BASE}/api/status`)).json();
      assert.ok(s.uptimeSec >= 0);
      // rssMb 来自 process.memoryUsage().rss。QEMU 用户态模拟下 libuv 读不到
      // 真实的常驻集，rss 恒为 0，于是 rssMb 也是 0 —— 这是模拟环境的限制，
      // 不是产品缺陷（字段在、类型对、值是如实透传的）。所以外来架构上只要求
      // 「是个非负数」，原生架构仍然要求为正：真到了那天服务报不出内存，
      // amd64 那一轮会红。
      assert.strictEqual(typeof s.rssMb, 'number', `rssMb 不是数字: ${s.rssMb}`);
      assert.ok(s.rssMb >= 0, `rssMb 为负: ${s.rssMb}`);
      if (!EMULATED) {
        assert.ok(s.rssMb > 0, `原生架构上 rssMb 应为正数，实际 ${s.rssMb}`);
      }
      assert.ok('leaderboard' in s.modules);
      assert.ok('group' in s.modules);
    });
    await t.test('unknown route → 404 JSON', async () => {
      const r = await fetch(`${BASE}/no/such/route`);
      assert.strictEqual(r.status, 404);
    });
  });

  test('leaderboard: full API + data correctness', async (t) => {
    const kp = makeKeyPair();

    await t.test('Dart-signed vector accepted; JS-signed accepted', async () => {
      assert.strictEqual((await (await post(vec.old.entry)).json()).accepted, true);
      assert.strictEqual((await (await post(vec.now.entry)).json()).accepted, true);
      const mine = makeEntry(kp, {
        peerId: 'e2e-peer',
        displayName: 'E2E 测试员 ✓',
        globalKm2: 12345.6789012345,
        monthKm2: { '2026-06': 100.25, '2026-07': 0.0186378065 },
      });
      assert.strictEqual((await (await post(mine)).json()).accepted, true);
    });

    await t.test('GET /entries/{id} roundtrip is byte-exact', async () => {
      const got = await (await fetch(`${BASE}/entries/e2e-peer`)).json();
      // Doubles, unicode, month maps — everything survives verbatim.
      assert.strictEqual(got.globalKm2, 12345.6789012345);
      assert.strictEqual(got.displayName, 'E2E 测试员 ✓');
      assert.deepStrictEqual(got.monthKm2, {
        '2026-06': 100.25,
        '2026-07': 0.0186378065,
      });
      assert.ok(verifyEntry(got));
    });

    await t.test('validation: malformed → 400, forged → 422, unknown → 404', async () => {
      assert.strictEqual((await post('not json')).status, 400);
      assert.strictEqual((await post({ peerId: 'x' })).status, 400);
      assert.strictEqual((await post(vec.old.tampered)).status, 422);
      assert.strictEqual(
        (await fetch(`${BASE}/entries/nobody-here`)).status,
        404,
      );
    });

    await t.test('LWW + TOFU + future-skew enforced', async () => {
      const stale = makeEntry(kp, {
        peerId: 'e2e-peer',
        statsAt: '2026-07-01T00:00:00.000Z',
      });
      assert.strictEqual((await (await post(stale)).json()).accepted, false);

      const impostor = makeEntry(makeKeyPair(), {
        peerId: 'e2e-peer',
        statsAt: '2026-07-20T00:00:00.000Z',
      });
      const tofu = await (await post(impostor)).json();
      assert.strictEqual(tofu.accepted, false);
      assert.match(tofu.reason, /TOFU/);

      const future = makeEntry(kp, {
        peerId: 'e2e-peer',
        statsAt: new Date(Date.now() + 48 * 3600 * 1000).toISOString(),
      });
      const fut = await (await post(future)).json();
      assert.strictEqual(fut.accepted, false);
      assert.match(fut.reason, /future/);
    });

    await t.test('top list carries avatar ids; the avatar completes the entry', async () => {
      const r = await fetch(`${BASE}/entries?top=1&me=${vec.now.entry.peerId}`);
      const list = await r.json();
      assert.strictEqual(r.headers.get('x-total-count'), '3');
      assert.deepStrictEqual(list.map((e) => e.rank), [1, 3]);
      const mine = list[1];
      assert.ok(!('avatarBase64' in mine));
      const pic = await fetch(`${BASE}/avatars/${mine.avatar}.jpg`);
      assert.match(pic.headers.get('cache-control'), /immutable/);
      const avatarBase64 = Buffer.from(await pic.arrayBuffer()).toString('base64');
      assert.ok(verifyEntry({ ...mine, avatarBase64 }));
    });

    await t.test('ETag: second poll costs a 304', async () => {
      const g1 = await fetch(`${BASE}/entries`);
      const etag = g1.headers.get('etag');
      assert.ok(etag);
      assert.strictEqual(g1.headers.get('cache-control'), 'max-age=15');
      const g2 = await fetch(`${BASE}/entries`, {
        headers: { 'if-none-match': etag },
      });
      assert.strictEqual(g2.status, 304);
    });
  });

  test('group relay through the container', async (t) => {
    const a = await GroupClient.join(PORT, 'e2etrip', 'aa');
    const b = await GroupClient.join(PORT, 'e2etrip', 'bb');
    const c = await GroupClient.join(PORT, 'e2etrip', 'cc');
    const outsider = await GroupClient.join(PORT, 'elsewhere', 'zz');
    t.after(() => [a, b, c, outsider].forEach((x) => x.close()));

    await t.test('broadcast + private + isolation, unicode byte-clean', async () => {
      a.msg(ALL, 1, '你好🌍 émoji ✓');
      assert.strictEqual((await a.next('ack')).cid, 1);
      assert.strictEqual((await b.next('msg')).data, '你好🌍 émoji ✓');
      assert.strictEqual((await c.next('msg')).data, '你好🌍 émoji ✓');
      a.msg(b.welcome.me, 2, '私聊');
      assert.strictEqual((await b.next('msg')).data, '私聊');
      await c.none('msg', 500);
      await outsider.none('msg', 100);
    });

    await t.test('latest state is kept for whoever comes later', async () => {
      a.state(0, '旧名字');
      a.state(0, '新名字');
      await b.next('states');
      const late = await GroupClient.join(PORT, 'e2etrip', 'late');
      const { states } = await late.next('states');
      assert.deepStrictEqual(states.map((s) => s.data), ['新名字']);
      late.close();
    });

    await t.test('a voice clip in 8 KB pieces arrives whole and in order', async () => {
      const N = 24; // 60 s 语音约 180 KB
      for (let i = 0; i < N; i++) b.msg(ALL, 100 + i, `${i}|${'V'.repeat(8000)}`);
      for (let i = 0; i < N; i++) {
        const m = await a.next('msg', 5000);
        assert.strictEqual(parseInt(m.data, 10), i);
        assert.strictEqual(m.data.length, 8000 + `${i}|`.length);
      }
    });

    await t.test('/api/status reflects live relay counters', async () => {
      const s = await (await fetch(`${BASE}/api/status`)).json();
      assert.ok(s.modules.group.rooms >= 2);
      assert.ok(s.modules.group.clients >= 4);
      assert.ok(s.modules.group.messages >= 26);
      assert.ok(s.modules.group.bytesOut >= 2 * 24 * 8000);
    });

    await t.test('old app gets 426', async () => {
      assert.strictEqual((await fetch(`${BASE}/group/v1/info`)).status, 426);
    });
  });

  test('data survives `docker restart` (volume persistence)', {
    skip: CONTAINER ? false : 'E2E_CONTAINER not set',
  }, async () => {
    // The store debounces writes for 2 s; `docker restart` sends SIGTERM
    // which flushes synchronously — that is exactly the path we verify.
    const before = await (await fetch(`${BASE}/entries`)).json();
    assert.ok(before.length >= 2);

    execFileSync('docker', ['restart', '-t', '5', CONTAINER], {
      stdio: 'ignore',
    });
    await waitHealthy(30000);

    const after = await (await fetch(`${BASE}/entries`)).json();
    assert.strictEqual(after.length, before.length);
    const sortById = (l) => [...l].sort((x, y) => x.peerId.localeCompare(y.peerId));
    assert.deepStrictEqual(sortById(after), sortById(before));
  });
}
