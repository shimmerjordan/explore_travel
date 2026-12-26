// Generates a signed leaderboard entry test vector for the backend's
// cross-language signature tests. Run from the repo root:
//
//   dart run tool/gen_lb_vector.dart > backends/test/fixtures/lb_vector.json
//
// Uses the SAME model + signing code as the app, so the fixture is by
// construction byte-compatible with what real clients send.
import 'dart:convert';
import 'dart:io';

import 'package:cryptography/cryptography.dart';
import 'package:explore_journal/services/leaderboard/leaderboard_model.dart';

Future<void> main() async {
  final alg = Ed25519();
  // Deterministic seed so the fixture is stable across regenerations.
  final seed = List<int>.generate(32, (i) => (i * 7 + 3) & 0xff);
  final kp = await alg.newKeyPairFromSeed(seed);
  final pub = await kp.extractPublicKey();
  final pubB64 = base64.encode(pub.bytes);

  Future<LeaderboardEntry> sign(LeaderboardEntry e) async {
    final sig = await alg.sign(e.canonicalBytes(), keyPair: kp);
    return e.copyWith(signature: base64.encode(sig.bytes));
  }

  // 旧版 App 交的：带着每个月的面积。
  final old = await sign(LeaderboardEntry(
    peerId: 'test-peer-0001',
    publicKey: pubB64,
    displayName: '测试者 Tester ✓',
    avatarBase64: '',
    globalKm2: 12345.6789012345,
    globalPercent: 0.0024204821,
    monthKm2: const {'2026-05': 4.5, '2026-04': 12.3, '2026-07': 0.0186378065},
    statsAt: DateTime.utc(2026, 7, 10, 8, 30, 12, 345),
    signature: '',
  ));
  // 现在交的：有头像、没有每月面积，占比小到要写成科学计数法，名字里什么字都有。
  final now = await sign(LeaderboardEntry(
    peerId: 'test-peer-0002',
    publicKey: pubB64,
    displayName: '阿"甲"\\\n🌍\u2028\u0007',
    avatarBase64: base64.encode([for (var i = 0; i < 100; i++) (i * 37) & 0xff]),
    globalKm2: 42.0,
    globalPercent: 42 / 510072000.0,
    monthKm2: const {},
    statsAt: DateTime.utc(2026, 12, 25, 9),
    signature: '',
  ));

  Map<String, Object?> vector(LeaderboardEntry e) => {
        'entry': e.toJson(),
        'canonical': utf8.decode(e.canonicalBytes()),
        // 签完名又改大了的，谁都不该收。
        'tampered': {...e.toJson(), 'globalKm2': 999999.0},
      };
  stdout.writeln(const JsonEncoder.withIndent('  ')
      .convert({'old': vector(old), 'now': vector(now)}));
}
