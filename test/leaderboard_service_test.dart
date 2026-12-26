import 'dart:convert';
import 'dart:io';

import 'package:explore_journal/services/leaderboard/leaderboard_model.dart';
import 'package:explore_journal/services/leaderboard/leaderboard_service.dart';
import 'package:explore_journal/services/leaderboard/leaderboard_sync.dart';
import 'package:flutter_test/flutter_test.dart';

/// 本机排行榜的规矩：谁的收、留哪份、怎么存。
void main() {
  late Directory docs;
  late LeaderboardService board;
  setUp(() async {
    docs = await Directory.systemTemp.createTemp('ej-board-');
    board = LeaderboardService(documents: () async => docs);
  });
  tearDown(() => docs.delete(recursive: true));

  File file() => File('${docs.path}/leaderboard/entries.jsonl');

  Future<({String privateKey, String publicKey})> keys() =>
      board.generateKeyPair();

  Future<LeaderboardEntry> entry(
    ({String privateKey, String publicKey}) k,
    double km2,
    DateTime at, {
    String peerId = 'jia',
  }) =>
      board.sign(
          LeaderboardEntry(
            peerId: peerId,
            publicKey: k.publicKey,
            displayName: '阿甲',
            avatarBase64: '',
            globalKm2: km2,
            globalPercent: km2 / 510072000,
            monthKm2: const {},
            statsAt: at,
            signature: '',
          ),
          k.privateKey);

  test('和服务端算出来的签名原文一字不差，旧版 App 签的也认', () async {
    final vectors = jsonDecode(
            File('backends/test/fixtures/lb_vector.json').readAsStringSync())
        as Map<String, dynamic>;
    expect(vectors.keys, ['old', 'now']);
    for (final v in vectors.values.cast<Map<String, dynamic>>()) {
      final e = LeaderboardEntry.fromJson(v['entry'] as Map<String, dynamic>);
      expect(utf8.decode(e.canonicalBytes()), v['canonical']);
      expect(e.toJson(), v['entry']);
      expect(await board.verify(e), isTrue);
      final fake =
          LeaderboardEntry.fromJson(v['tampered'] as Map<String, dynamic>);
      expect(await board.verify(fake), isFalse);
    }
  });

  group('合并比的是签名时间，不是大小', () {
    final early = DateTime.utc(2026, 12, 1), late = DateTime.utc(2026, 12, 2);

    test('重算变小的换得上，旧的大数再来也压不住', () async {
      final k = await keys();
      final big = await entry(k, 120, early), small = await entry(k, 7.5, late);
      expect(await board.mergeBatch([big]), 1);
      expect(await board.mergeBatch([small]), 1);
      expect(await board.mergeBatch([big, small]), 0);
      expect(board.current.single.globalKm2, 7.5);
    });

    test('队友发来的也一样', () async {
      final k = await keys();
      final sync = LeaderboardSync(board);
      final big = LeaderboardSync.encode(await entry(k, 120, early));
      await sync.onState(big);
      await sync.onState(LeaderboardSync.encode(await entry(k, 7.5, late)));
      await sync.onState(big);
      expect(board['jia']!.globalKm2, 7.5);
    });
  });

  test('改过数字的、换了钥匙的、时间在一天以后的，都不收', () async {
    final now = DateTime.now().toUtc();
    final k = await keys();
    final real = await entry(k, 10, now.subtract(const Duration(days: 1)));
    final forged = LeaderboardEntry.fromJson(
        {...(await entry(k, 11, now)).toJson(), 'globalKm2': 9999.0});
    final other = await entry(await keys(), 9999, now);
    final future = await entry(k, 9999, now.add(const Duration(days: 2)));
    expect(await board.mergeBatch([real, forged, other, future]), 1);
    expect(board['jia']!.globalKm2, 10);
  });

  group('自己的成绩', () {
    late ({String privateKey, String publicKey}) k;
    setUp(() async => k = await keys());

    Future<LeaderboardEntry> publish(double km2, {String name = '我'}) =>
        board.publishSelf(
          peerId: 'jia',
          publicKeyB64: k.publicKey,
          privateKeyB64: k.privateKey,
          displayName: name,
          avatarBase64: '',
          km2: km2,
        );

    test('没变就不重新签，变了才签；每月面积交空的', () async {
      final first = await publish(12.3456789);
      expect(first.globalKm2, 12.345679);
      expect(first.monthKm2, isEmpty);
      expect(await board.verify(first), isTrue);
      // 迷雾一样、加的先后不同，只差末几位。
      expect(await publish(12.3456789000001), same(first));
      final renamed = await publish(12.3456789, name: '新名字');
      expect(renamed.statsAt.isAfter(first.statsAt), isTrue);
      expect(board.current, [renamed]);
    });

    test('榜上那份签得比现在还晚一点（另一台设备的表快），照样换得上', () async {
      final ahead = DateTime.now().toUtc().add(const Duration(hours: 2));
      await board.mergeBatch([await entry(k, 120, ahead)]);
      final mine = await publish(7.5);
      expect(board['jia']!.globalKm2, 7.5);
      expect(mine.statsAt.isAfter(ahead), isTrue);
    });

    test('表曾经停在几年以后：那时签的不作数，按现在的时间重签', () async {
      final wrong = await entry(k, 12.3, DateTime.utc(2099));
      await file().create(recursive: true);
      await file().writeAsString('${jsonEncode(wrong.toJson())}\n');
      final mine = await publish(12.3);
      expect(mine.statsAt.difference(DateTime.now()).inMinutes, 0);
    });
  });

  group('存盘', () {
    test('一人只留一行，重新打开还在', () async {
      final k = await keys();
      for (var day = 1; day <= 3; day++) {
        await board.mergeBatch([await entry(k, 10.0 - day, DateTime.utc(2026, 12, day))]);
      }
      expect(await file().readAsLines(), hasLength(1));
      final again = LeaderboardService(documents: () async => docs);
      await again.load();
      expect(again.current.single.globalKm2, 7);
      expect(docs.listSync(recursive: true).whereType<File>(), hasLength(1));
    });

    test('还没读完就有人把成绩发来：原来的人一个不丢', () async {
      final k = await keys(), k2 = await keys();
      await board.mergeBatch([await entry(k, 1, DateTime.utc(2026, 12))]);
      final again = LeaderboardService(documents: () async => docs);
      final loading = again.load();
      await again.mergeBatch(
          [await entry(k2, 2, DateTime.utc(2026, 12), peerId: 'yi')]);
      await loading;
      expect(again.current, hasLength(2));
      expect(await file().readAsLines(), hasLength(2));
    });

    test('断电剩下半行：只丢那一行', () async {
      final k = await keys();
      final whole = '${jsonEncode((await entry(k, 1, DateTime.utc(2026, 12))).toJson())}\n';
      final bytes = utf8.encode(whole);
      await file().create(recursive: true);
      // 正好断在一个汉字中间。
      final cut = whole.indexOf('阿甲');
      await file().writeAsBytes(
          [...bytes, ...utf8.encode(whole.substring(0, cut)), 0xE9, 0x98]);
      await board.load();
      expect(board.current, hasLength(1));
    });
  });
}
