import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:dio/dio.dart';
import 'package:drift/native.dart';
import 'package:explore_journal/app/providers.dart';
import 'package:explore_journal/data/db/database.dart';
import 'package:explore_journal/services/fog/fog_engine.dart';
import 'package:explore_journal/services/leaderboard/leaderboard_model.dart';
import 'package:explore_journal/services/leaderboard/leaderboard_server.dart';
import 'package:explore_journal/services/leaderboard/leaderboard_service.dart';
import 'package:explore_journal/ui/leaderboard/leaderboard_screen.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../support/fog_blocks.dart';
import '../support/screens.dart';

/// 假的排行榜服务器，记着谁来问过。
class _Server implements HttpClientAdapter {
  final log = <String>[];
  List<LeaderboardEntry> list = [];
  bool down = false;

  @override
  Future<ResponseBody> fetch(RequestOptions o, Stream<Uint8List>? body, _) async {
    log.add('${o.method} ${o.uri.host}${o.uri.path}');
    await body?.drain<void>();
    if (down) {
      throw DioException.connectionError(requestOptions: o, reason: 'down');
    }
    final Object reply;
    if (o.method == 'POST') {
      reply = {'accepted': true, 'reason': '', 'rank': 140, 'total': 300};
    } else if (o.headers['if-none-match'] == '"1"') {
      return ResponseBody.fromString('', 304);
    } else {
      reply = [for (final e in list) e.toJson()];
    }
    return ResponseBody.fromString(jsonEncode(reply), 200, headers: {
      'content-type': ['application/json'],
      'etag': ['"1"'],
      if (o.method == 'GET') 'x-total-count': ['${list.length}'],
    });
  }

  @override
  void close({bool force = false}) {}
}

void main() {
  late AppDb db;
  late Directory docs;
  late LeaderboardService board;
  late _Server server;
  late ({String privateKey, String publicKey}) mine;

  setUp(() async {
    docs = await Directory.systemTemp.createTemp('ej-board-');
    db = AppDb.forTesting(NativeDatabase.memory());
    board = LeaderboardService(documents: () async => docs);
    server = _Server();
    mine = await board.generateKeyPair();
  });
  tearDown(() async {
    await db.close();
    await docs.delete(recursive: true);
  });

  void settings([String? url]) => SharedPreferences.setMockInitialValues({
        'app_settings_v1': jsonEncode({
          'selfPeerId': 'me',
          'displayName': '走得很慢但是一直在走的人和他的一辆车',
          'leaderboardPrivateKey': mine.privateKey,
          'leaderboardPublicKey': mine.publicKey,
          'leaderboardServerUrl': url,
        })
      });

  Future<List<LeaderboardEntry>> crowd(int n) async {
    final k = await board.generateKeyPair();
    return [
      for (var i = 0; i < n; i++)
        await board.sign(
            LeaderboardEntry(
              peerId: 'p$i',
              publicKey: k.publicKey,
              displayName: '第 $i 位名字特别特别特别特别特别长的旅人',
              avatarBase64: '',
              globalKm2: 90000.0 - i,
              globalPercent: (90000.0 - i) / 510072000,
              monthKm2: const {},
              statsAt: DateTime.utc(2026, 12, 1),
              signature: '',
            ),
            k.privateKey)
    ];
  }

  /// 点亮一小片。
  Future<void> walk() async {
    final id = (await db.allLayers()).first.id;
    await FogEngine(db).importBlocks(layerId: id, blocks: [
      (
        tileX: 400,
        tileY: 200,
        blockX: 1,
        blockY: 1,
        bitmap: Uint8List(512)..fillRange(0, 512, 0xFF),
      )
    ]);
  }

  Future<ProviderContainer> open(WidgetTester t, Size size) =>
      openPage(t, size, const LeaderboardScreen(), db: db, overrides: [
        leaderboardServiceProvider.overrideWithValue(board),
        leaderboardServerProvider.overrideWithValue(LeaderboardServer(board,
            dio: (_) => Dio()..httpClientAdapter = server)),
      ]);

  /// 等到 [done]。存文件、算面积都是真的在跑，光拨假时钟等不到。
  Future<void> until(WidgetTester t, bool Function() done) async {
    final waited = Stopwatch()..start();
    while (!done() && waited.elapsed < const Duration(seconds: 30)) {
      await t.runAsync(() => Future.delayed(const Duration(milliseconds: 5)));
      await t.pump(const Duration(milliseconds: 20));
    }
    expect(done(), isTrue, reason: '等不到');
  }

  bool idle() => find.byType(LinearProgressIndicator).evaluate().isEmpty;

  for (final MapEntry(key: name, value: size) in screens.entries) {
    testWidgets('$name：进来自己同步一次，一百多人的榜单放得下', (t) async {
      settings('ej.example.com');
      await t.runAsync(() async {
        await walk();
        server.list = await crowd(105);
      });
      await open(t, size);
      await until(t, () => server.log.length == 2 && idle());
      expect(server.log,
          ['GET ej.example.com/entries', 'POST ej.example.com/entries']);
      expect(find.text('我排第 140 名，共 300 人'), findsOneWidget);
      expect(find.textContaining('第 0 位'), findsOneWidget);
      expect(find.textContaining('本月'), findsNothing);

      final list = t.state<ScrollableState>(find.byType(Scrollable).last);
      // 后来的人排在屏幕外面，列表要滚起来才知道自己变长了。
      for (var i = 0; i < 2; i++) {
        list.position.jumpTo(list.position.maxScrollExtent);
        await t.pump();
      }
      expect(find.text('140'), findsOneWidget, reason: '自己那行在最后，名次也对');
      expect(find.text('我 · 走得很慢但是一直在走的人和他的一辆车'), findsOneWidget);

      await t.tap(find.byTooltip('刷新'));
      await t.pump();
      await until(t, idle);
      expect(server.log, hasLength(3), reason: '没变就只问一声');
    });

    testWidgets('$name：连不上时说明白，点重试就好', (t) async {
      settings('ej.example.com');
      server.down = true;
      await t.runAsync(walk);
      await open(t, size);
      await until(t, () => find.text('重试').evaluate().isNotEmpty);
      expect(find.text('更新失败 · 网络连不上'), findsOneWidget);
      expect(find.text('我排第 1 名，共 1 人'), findsOneWidget,
          reason: '没网也要算自己的');
      server.down = false;
      await t.tap(find.text('重试'));
      await t.pump();
      await until(t, idle);
      expect(find.text('重试'), findsNothing);
    });

    testWidgets('$name：哪儿都没去过也没填服务器，告诉他怎么办；填完马上同步', (t) async {
      settings();
      await open(t, size);
      await until(t, idle);
      expect(server.log, isEmpty, reason: '没填地址就不联网');
      expect(find.text('榜单上还没有人'), findsOneWidget);
      await t.ensureVisible(find.text('填服务器地址'));
      await t.tap(find.text('填服务器地址'));
      await settle(t);
      server.list = await t.runAsync(() => crowd(3)) ?? [];
      await t.enterText(find.byType(TextField).first, 'https://ej.example.com ');
      await t.pump();
      Navigator.of(t.element(find.byType(TextField).first)).pop();
      await settle(t);
      await until(t, () => server.log.isNotEmpty && idle());
      expect(server.log, ['GET ej.example.com/entries']);
      expect(find.textContaining('第 2 位'), findsOneWidget);
    });
  }

  testWidgets('不为了排行榜去读轨迹点', (t) async {
    settings();
    await t.runAsync(() async {
      await walk();
      await db.customStatement('DROP TABLE track_points');
    });
    await open(t, screens['车机全屏']!);
    await until(t, () => find.textContaining('我排第 1 名').evaluate().isNotEmpty);
    expect(find.text('重试'), findsNothing);
    expect(find.text('填一个排行榜服务器，和更多人比'), findsOneWidget);
  });
}
