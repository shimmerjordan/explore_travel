import 'dart:io';
import 'dart:typed_data';

import 'package:dio/dio.dart';
import 'package:drift/drift.dart' show Value;
import 'package:drift/native.dart';
import 'package:explore_journal/data/db/database.dart';
import 'package:explore_journal/services/fog/fog_engine.dart';
import 'package:explore_journal/services/geo/admin_regions.dart';
import 'package:explore_journal/ui/explore/explore_screen.dart';
import 'package:explore_journal/ui/explore/figure.dart';
import 'package:explore_journal/ui/explore/footprint_tab.dart';
import 'package:explore_journal/ui/explore/lit_map_tab.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../support/admin_maps.dart';
import '../support/fog_blocks.dart';
import '../support/screens.dart';

/// 「足迹」页的三个标签。
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late AppDb db;
  late AdminMaps site;
  late Directory docs;
  setUp(() {
    SharedPreferences.setMockInitialValues({});
    docs = useTempDocuments();
    site = AdminMaps();
    db = AppDb.forTesting(NativeDatabase.memory());
  });
  tearDown(() => db.close());

  AdminRegionStore store() =>
      AdminRegionStore(Dio()..httpClientAdapter = site);

  /// 走过成都、香港，去过涩谷三处，还在成都连着走了两天。
  Future<void> travel() async {
    final id = (await db.allLayers()).first.id;
    ({int tileX, int tileY, int blockX, int blockY, Uint8List bitmap}) block(
        String city,
        [int dx = 0]) {
      final [lat, lng] = AdminMaps.inside(city);
      final x = FogEngine.lngToGlobalX(lng) ~/ 64 + dx;
      final y = FogEngine.latToGlobalY(lat) ~/ 64;
      return (
        tileX: x ~/ 128,
        tileY: y ~/ 128,
        blockX: x % 128,
        blockY: y % 128,
        bitmap: Uint8List(512)..fillRange(0, 512, 0xFF),
      );
    }

    await FogEngine(db).importBlocks(layerId: id, blocks: [
      block('成都市'),
      block('香港特别行政区'),
      for (var i = 0; i < 3; i++) block('Shibuya', i),
    ]);
    final [lat, lng] = AdminMaps.inside('成都市');
    final now = DateTime.now();
    await db.insertPoints([
      for (var day = 1; day <= 2; day++)
        for (var i = 0; i < 20; i++)
          TrackPointsCompanion.insert(
              layerId: id,
              lat: lat + i * 1e-3,
              lng: lng,
              time: DateTime(now.year, now.month, now.day - day, 9, i))
    ]);
  }

  /// 等 [f] 出现。读文件、算面积都是真的在跑，光拨假时钟等不到。
  Future<void> until(WidgetTester t, Finder f) async {
    for (var i = 0; i < 300 && f.evaluate().isEmpty; i++) {
      await t.runAsync(() => Future.delayed(const Duration(milliseconds: 5)));
      await t.pump(const Duration(milliseconds: 20));
    }
    expect(f, findsOneWidget);
    await settle(t);
  }

  Future<void> open(WidgetTester t, Size size) async {
    await openPage(t, size, ExploreScreen(store: store()), db: db);
    await until(t, find.textContaining(' km²'));
  }

  /// 屏上写着的去过几个地方。
  void expectCounts(WidgetTester t, List<int> counts) => expect([
        for (final f in t.widgetList<Figure>(find.byType(Figure)))
          (f.value, f.label)
      ], [
        (counts[0], '国家和地区'),
        (counts[1], '省'),
        (counts[2], '市'),
      ]);

  /// 页面关掉，再等底图的缓存收完尾（十秒），免得留到测试结束以后。
  Future<void> close(WidgetTester t) async {
    await t.pumpWidget(const SizedBox());
    await t.pump(const Duration(seconds: 11));
  }

  for (final MapEntry(key: name, value: size) in screens.entries) {
    testWidgets('三个标签（$name）：放得下，去过几个地方处处一致', (t) async {
      await t.runAsync(() async {
        await travel();
        await store().update(
            learned: const [], fogPoints: Float64List.fromList([
          ...AdminMaps.inside('成都市'),
          ...AdminMaps.inside('香港特别行政区'),
          for (var i = 0; i < 3; i++) ...AdminMaps.inside('Shibuya'),
        ]));
      });
      await open(t, size);
      expectCounts(t, [3, 2, 3]);
      // 亚洲这一格的旗子和上面数的是同一份。
      expect(find.textContaining('亚洲  3 / ', findRichText: true),
          findsOneWidget);
      expect(find.bySemanticsLabel(RegExp('，去过')), findsNWidgets(3));

      await t.tap(find.text('点亮地图'));
      await until(t, find.byType(LitMapTab));
      expectCounts(t, [3, 2, 3]);

      await t.tap(find.text('统计'));
      await until(t, find.text('记录天数'));
      expect(find.byType(ActivityCalendar), findsOneWidget);
      expect(find.text('最长连续'), findsOneWidget);
      // 日历的最后一列是这一周，不能画到屏幕外面。
      final box = t.getRect(find.byType(ActivityCalendar));
      final painter = t
          .widget<CustomPaint>(find.descendant(
              of: find.byType(ActivityCalendar),
              matching: find.byType(CustomPaint)))
          .painter! as CalendarPainter;
      expect(painter.cellAt(0, 6).right, lessThanOrEqualTo(box.width));
      expect(painter.cell, greaterThan(5));
      await close(t);
    });
  }

  testWidgets('最常去的地方：同一趟进了两个图层，只算去过一次', (t) async {
    await t.runAsync(() async {
      await travel();
      final car = await db.insertLayer(TrackLayersCompanion.insert(
          name: '车机', colorValue: 0, createdAt: DateTime(2026)));
      final home = await db.insertPlace(PlacesCompanion.insert(
          name: '家', lat: 30, lng: 104, createdAt: DateTime(2026)));
      await db.insertVisits([
        for (final (layer, day, minutes) in [(1, 1, 60), (car, 1, 55), (1, 2, 60)])
          VisitsCompanion.insert(
              placeId: Value(home),
              layerId: layer,
              startedAt: DateTime(2026, 1, day, 8),
              endedAt: DateTime(2026, 1, day, 8, minutes),
              lat: 30,
              lng: 104,
              radius: 50,
              pointCount: 20,
              createdAt: DateTime(2026)),
      ]);
    });
    await open(t, screens.values.first);
    await t.tap(find.text('统计'));
    await until(t, find.text('最常去的地方', skipOffstage: false));
    expect(find.textContaining('2 次 · 一共 2 小时', skipOffstage: false),
        findsOneWidget);
    await close(t);
  });

  testWidgets('还没下载过边界：点「下载」，数出来，点国旗看去过哪些市', (t) async {
    await t.runAsync(travel);
    await open(t, screens['手机竖屏']!);
    expect(find.textContaining('要下载地图边界才数得出来'), findsOneWidget);
    expect(find.byTooltip('更新去过的地方'), findsNothing);
    await t.tap(find.text('下载'));
    await until(t, find.text('更新好了'));
    expectCounts(t, [3, 2, 3]);

    await t.tap(find.bySemanticsLabel('中国，去过'));
    await settle(t);
    expect(find.text('四川省'), findsOneWidget);
    expect(find.text('成都市'), findsOneWidget);
    expect(find.textContaining('占全境 <0.0001%'), findsOneWidget);
    await close(t);
  });

  testWidgets('更新时有一处没下载下来：说清楚是哪处，数字不变少', (t) async {
    await t.runAsync(travel);
    await open(t, screens['车机全屏']!);
    await t.tap(find.text('下载'));
    await until(t, find.text('更新好了'));
    // 旧版本更新完不留下载的边界。
    File('${docs.path}/admin_regions/510000_full.json').deleteSync();
    site.broken.add('510000_full');
    await t.tap(find.byTooltip('更新去过的地方'));
    await until(t, find.text('四川省没下载下来，先沿用上次的结果'));
    expectCounts(t, [3, 2, 3]);
    await close(t);
  });
}
