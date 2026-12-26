import 'package:drift/native.dart';
import 'package:explore_journal/data/db/database.dart';
import 'package:explore_journal/services/playback/merged_trip_model.dart';
import 'package:explore_journal/ui/common/trail_lines.dart';
import 'package:explore_journal/ui/playback/playback_screen.dart';
import 'package:explore_journal/ui/playback/replay_player.dart';
import 'package:flutter/material.dart';
import 'package:flutter_map/flutter_map.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../support/screens.dart';

void main() {
  late AppDb db;
  setUp(() {
    SharedPreferences.setMockInitialValues({});
    db = AppDb.forTesting(NativeDatabase.memory());
  });
  tearDown(() => db.close());

  /// 每 [every] 秒一个点往北走 [n] 步，每步约 11 米。
  Future<void> walk(int layer, DateTime from, int n,
          {int every = 1, double lat = 30, double lng = 104}) =>
      db.insertPoints([
        for (var i = 0; i < n; i++)
          TrackPointsCompanion.insert(
              lat: lat + i * 1e-4,
              lng: lng,
              time: from.add(Duration(seconds: i * every)),
              layerId: layer)
      ]);

  Future<int> layer() => db.insertLayer(TrackLayersCompanion.insert(
      name: '默认图层', colorValue: 0xFF26A69A, createdAt: DateTime(2026)));

  /// 十二月八次、八月六次，外加 [trips] 条合并记录。
  Future<void> seed({int trips = 0}) async {
    final id = await layer();
    for (var d = 1; d <= 8; d++) {
      await walk(id, DateTime(2026, 12, d, 9), 40);
    }
    for (var d = 1; d <= 6; d++) {
      await walk(id, DateTime(2026, 8, d, 9), 40);
    }
    final uuid = (await db.allLayers()).firstWhere((l) => l.id == id).uuid;
    for (var i = 0; i < trips; i++) {
      await db.insertMergedTrip(MergedTripsCompanion.insert(
        name: '第 $i 趟',
        createdAt: DateTime(2026),
        segmentsJson: encodeTripSegments([
          for (final d in [1, 2])
            TripSegment(
                uuid,
                DateTime(2026, 12, d, 8, 59).millisecondsSinceEpoch,
                DateTime(2026, 12, d, 9, 2).millisecondsSinceEpoch)
        ]),
      ));
    }
  }

  /// 屏上所有回放线的总点数。
  int drawn(WidgetTester t) => t
      .widgetList<PolylineLayer>(find.byType(PolylineLayer))
      .expand((l) => l.polylines)
      .fold(0, (n, l) => n + l.points.length);

  double cursor(WidgetTester t) => t.widget<Slider>(find.byType(Slider)).value;

  for (final MapEntry(key: name, value: size) in screens.entries) {
    testWidgets('回放（$name）：四条合并记录也挤不掉记录列表，点一条就放', (t) async {
      await seed(trips: 4);
      await openPage(t, size, const PlaybackScreen(), db: db);
      final wide = size.width >= 840;
      // 宽屏一进来右边就摆着最近那次，整条路都画好了
      expect(find.byType(ReplayPlayer), wide ? findsOneWidget : findsNothing);
      if (wide) {
        expect(drawn(t), greaterThan(1));
        expect(t.getSize(find.byType(FlutterMap)).width, greaterThan(500));
        expect(t.getTopLeft(find.byType(FlutterMap)).dx, greaterThan(399));
      }
      expect(find.text('第 0 趟'), findsOneWidget);
      final row = find.textContaining('12月8日 09:00');
      await t.scrollUntilVisible(row, 100,
          scrollable: find.byType(Scrollable).first);
      expect(find.textContaining('2026年12月 · 8 次 · 3.5 km'), findsOneWidget);
      await t.ensureVisible(row);
      await t.pump();
      await t.tap(row);
      await settle(t);
      expect(find.byTooltip('暂停'), findsOneWidget);
      expect(find.byType(FlutterMap), findsOneWidget);
      await t.tap(find.byTooltip('更多').last);
      await settle(t);
      expect(find.text('做成总结卡'), findsOneWidget);
      expect(t.takeException(), isNull);
    });
  }

  testWidgets('三小时的行程半分钟放完，到头自己停，再点从头来', (t) async {
    final id = await layer();
    await walk(id, DateTime(2026, 12, 1, 9), 5400, every: 2);
    await openPage(t, screens['手机竖屏']!, const PlaybackScreen(), db: db);
    await t.tap(find.textContaining('12月1日 09:00'));
    await settle(t);
    final start = cursor(t);
    for (var i = 0; i < 100; i++) {
      await t.pump(const Duration(milliseconds: 100));
    }
    final tenth = (cursor(t) - start) / t.widget<Slider>(find.byType(Slider)).max;
    expect(tenth, closeTo(1 / 3, 0.02), reason: '十秒该放完三分之一');
    for (var i = 0; i < 210; i++) {
      await t.pump(const Duration(milliseconds: 100));
    }
    expect(find.byTooltip('播放'), findsOneWidget);
    expect(find.text('12:00'), findsNothing); // 11:59
    await t.tap(find.byTooltip('播放'));
    await t.pump(const Duration(milliseconds: 100));
    expect(cursor(t), lessThan(200000));
  });

  testWidgets('停了一个多小时：跳过去，并且说一声', (t) async {
    final id = await layer();
    await walk(id, DateTime(2026, 12, 1, 9), 300);
    for (var m = 6; m < 80; m += 2) {
      await walk(id, DateTime(2026, 12, 1, 9, m), 1, lat: 30 + 299e-4);
    }
    await walk(id, DateTime(2026, 12, 1, 10, 20), 300, lat: 30 + 299e-4);
    await openPage(t, screens['车机全屏']!, const PlaybackScreen(), db: db);
    await t.tap(find.byTooltip('播放'));
    var said = 0;
    for (var i = 0; i < 300; i++) {
      await t.pump(const Duration(milliseconds: 100));
      if (find.textContaining('跳过 1 小时 1').evaluate().isNotEmpty) said++;
    }
    expect(said, inInclusiveRange(8, 20), reason: '亮一秒多就收起来');
  });

  testWidgets('拖进度条：线立刻跟到那儿，松手接着放', (t) async {
    await seed();
    await openPage(t, screens['车机全屏']!, const PlaybackScreen(), db: db);
    await t.tap(find.byTooltip('播放'));
    await settle(t);
    final slider = find.byType(Slider);
    final gesture = await t.startGesture(t.getCenter(slider));
    await gesture.moveBy(const Offset(60, 0));
    await t.pump();
    final at = cursor(t);
    expect(at / t.widget<Slider>(slider).max, greaterThan(.5));
    await t.pump(const Duration(seconds: 1));
    expect(cursor(t), at, reason: '手指还按着，不能自己往前跑');
    await gesture.up();
    await settle(t);
    expect(cursor(t), greaterThan(at));
  });

  testWidgets('挑几次合起来放、存成一条；返回键先退出挑选', (t) async {
    await seed();
    await openPage(t, screens['车机全屏']!, const PlaybackScreen(), db: db);
    await t.tap(find.text('选几次合起来'));
    await t.pump();
    await t.binding.handlePopRoute();
    await t.pump();
    expect(find.text('回放'), findsOneWidget);

    await t.tap(find.text('选几次合起来'));
    await t.pump();
    await t.tap(find.textContaining('12月8日'));
    await t.tap(find.textContaining('12月7日'));
    await t.pump();
    await t.tap(find.text('存成一条'));
    await settle(t);
    await t.enterText(find.byType(TextField), '去湖边');
    await t.tap(find.text('保存'));
    await settle(t);
    await t.tap(find.text('去湖边'));
    await settle(t);
    // 两次记录去掉中间那一天，一共 78 秒
    expect(t.widget<Slider>(find.byType(Slider)).max, 78000);
  });

  testWidgets('播放时走完的线不重画：每帧只换正在走的那一条', (t) async {
    final id = await layer();
    // 三段路，中间信号断开、跳得远
    for (var i = 0; i < 3; i++) {
      await walk(id, DateTime(2026, 12, 1, 9, i * 6), 200, lat: 30 + i * .1);
    }
    await openPage(t, screens['车机全屏']!, const PlaybackScreen(), db: db);
    await t.tap(find.byTooltip('播放'));
    final finished = <Widget>{}, walking = <Widget>{};
    for (var i = 0; i < 290; i++) {
      await t.pump(const Duration(milliseconds: 100));
      final lines = t.widgetList<TrailLines>(find.byType(TrailLines)).toList();
      finished.add(lines.first);
      walking.add(lines.last);
    }
    expect(walking.length, greaterThan(250));
    expect(finished.length, lessThanOrEqualTo(4));
  });

  testWidgets('一次记录都没有时说得清为什么、怎么办', (t) async {
    await layer();
    await openPage(t, screens['车机去掉系统栏']!, const PlaybackScreen(), db: db);
    expect(find.text('还没有可以回放的记录'), findsOneWidget);
  });
}
