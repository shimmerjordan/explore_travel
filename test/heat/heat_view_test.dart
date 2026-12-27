import 'dart:async';

import 'package:drift/drift.dart' show ApplyInterceptor, QueryExecutor, QueryInterceptor;
import 'package:drift/native.dart';
import 'package:explore_journal/app/providers.dart';
import 'package:explore_journal/core/prefs.dart';
import 'package:explore_journal/data/db/database.dart';
import 'package:explore_journal/services/geo/geocoding_service.dart';
import 'package:explore_journal/services/geo/learned_regions.dart';
import 'package:explore_journal/services/heat/heat3d_camera.dart';
import 'package:explore_journal/services/heat/heat_source.dart';
import 'package:explore_journal/ui/heat/heat_style_sheet.dart';
import 'package:explore_journal/ui/heat/heat_tilt_screen.dart';
import 'package:explore_journal/ui/heat/region_cloud_layer.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../support/admin_maps.dart';
import '../support/screens.dart';

/// 数读了几遍轨迹表；[hold] 非空时，读到这一步先等着。
class _Spy extends QueryInterceptor {
  int reads = 0;
  Future<void>? hold;

  @override
  Future<List<Map<String, Object?>>> runSelect(
      QueryExecutor executor, String statement, List<Object?> args) async {
    final points = statement.contains('RECURSIVE pick');
    final wait = hold;
    if (points) reads++;
    final rows = await executor.runSelect(statement, args);
    if (points && wait != null) await wait;
    return rows;
  }
}

void main() {
  late AppDb db;
  late _Spy spy;
  setUp(() {
    SharedPreferences.setMockInitialValues({});
    spy = _Spy();
    db = AppDb.forTesting(NativeDatabase.memory().interceptWith(spy));
  });
  tearDown(() => db.close());

  Widget view() => Heat3DView(
        initialCamera: Heat3DCamera(
            centerX01: HeatIndex.lngToWorldX(104),
            centerY01: HeatIndex.latToWorldY(30),
            zoom: 14,
            viewport: const Size(400, 400)),
        onExit: (_, __, ___) {},
      );

  Future<void> walkAt(DateTime from) async {
    final id = (await db.allLayers()).first.id;
    await db.insertPoints([
      for (var i = 0; i < 20; i++)
        TrackPointsCompanion.insert(
            layerId: id,
            lat: 30 + i * 1e-4,
            lng: 104,
            time: from.add(Duration(seconds: i * 10)))
    ]);
  }

  /// 高度场在后台建，假时钟等不到它。
  Future<void> settleReal(WidgetTester t) async {
    for (var i = 0; i < 6; i++) {
      await t.runAsync(() => Future.delayed(const Duration(milliseconds: 100)));
      await settle(t, 2);
    }
  }

  for (final MapEntry(key: name, value: size) in screens.entries) {
    testWidgets('3D 热图（$name）：顶栏和样式面板都放得下、按得着', (t) async {
      await openPage(t, size, Scaffold(body: view()), db: db);
      final handle = t.ensureSemantics();
      for (final label in ['山脊视图', '区域视图']) {
        final r = t.getRect(find.bySemanticsLabel(label));
        expect(r.height, greaterThanOrEqualTo(48));
        expect(r.width, greaterThanOrEqualTo(48));
      }
      final mode = t.getRect(find.bySemanticsLabel('山脊视图'));
      final range = t.getRect(find.bySemanticsLabel(RegExp('^时间范围：全部')));
      if (range.top > mode.top) {
        expect(size.width, lessThan(393), reason: '放得下就在一行');
        expect(range.left, mode.left);
      }
      handle.dispose();
      await t.tap(find.byTooltip('热图样式'));
      await settle(t);
      expect(find.text('3D 高度'), findsOneWidget);
      expect(find.text('时间范围'), findsNothing, reason: '只在顶栏上选');
      expect(t.takeException(), isNull);
    });
  }

  testWidgets('换样式只重画，不重读；松手才存盘；换时间才重读', (t) async {
    final box = await openPage(
        t, screens['车机全屏']!, Scaffold(body: view()), db: db);
    expect(spy.reads, 2, reason: '近三个月一遍，全部一遍');
    unawaited(showHeatStyleSheet(t.element(find.byType(Heat3DView))));
    await settle(t);
    final slider = find.byType(Slider).first;
    final drag = await t.startGesture(t.getCenter(slider));
    for (var i = 0; i < 20; i++) {
      await drag.moveBy(const Offset(4, 0));
      await t.pump();
    }
    expect(box.read(settingsProvider).heatExposure, 1.0);
    await drag.up();
    await settle(t);
    expect(box.read(settingsProvider).heatExposure, isNot(1.0));
    expect(spy.reads, 2);

    await box
        .read(settingsProvider.notifier)
        .update((p) => p.copyWith(heatRange: 2));
    await settle(t);
    expect(spy.reads, 3);
  });

  testWidgets('慢的那次读完得晚，也盖不掉后来选的', (t) async {
    // 去年走过，今年没有。
    await walkAt(DateTime(DateTime.now().year - 1, 6));
    const empty = '这一片还没有走过的路，拖动地图去别处看看';
    final box = await openPage(
        t, screens['车机全屏']!, Scaffold(body: view()), db: db);
    await settleReal(t);
    expect(find.text(empty), findsNothing);

    Future<void> range(int v) => box
        .read(settingsProvider.notifier)
        .update((p) => p.copyWith(heatRange: v));
    await range(1);
    await settleReal(t);
    expect(find.text(empty), findsOneWidget);

    final slow = Completer<void>();
    spy.hold = slow.future;
    await range(0); // 会读到去年那些，但卡住了
    await settle(t);
    spy.hold = null;
    await range(1);
    await settleReal(t);
    slow.complete();
    await settleReal(t);
    expect(find.text(empty), findsOneWidget);
  });

  testWidgets('第一次切到区域视图：去过的地方都收进画面，名字随后写上', (t) async {
    final id = (await db.allLayers()).first.id;
    await db.insertPoints([
      for (final lng in [100.0, 116.0])
        for (var i = 0; i < 3; i++)
          TrackPointsCompanion.insert(
              layerId: id,
              lat: 32,
              lng: lng,
              time: DateTime(2026, 5, lng ~/ 10, 8, i))
    ]);
    // 画面停在 104 度的街道上，两头都在几百公里外。
    await openPage(t, screens['车机全屏']!, Scaffold(body: view()),
        db: db, overrides: [
          geocodingServiceProvider.overrideWithValue(GeocodingService(
              const AppSettings(), LearnedRegionsStore(), NoOutlines())),
        ]);
    await t.tap(find.bySemanticsLabel('区域视图'));
    await settleReal(t);
    final chip = t.getRect(find.byType(RegionLabelChip));
    expect(find.text('中国'), findsOneWidget);
    expect(Offset.zero & t.view.physicalSize / t.view.devicePixelRatio,
        predicate<Rect>((page) => page.contains(chip.center)));

    await t.tap(find.byTooltip('查看全部区域'));
    await settle(t);
    final row = find.ancestor(
        of: find.text('2 天'), matching: find.byType(ListTile));
    expect(t.widget<ListTile>(row).subtitle, isNull, reason: '只认出国家时不写两遍');
  });

  testWidgets('还没读完就退回山脊、关掉页面，不出错', (t) async {
    await walkAt(DateTime(2026, 5, 1));
    await openPage(t, screens['车机全屏']!, Scaffold(body: view()), db: db);
    await t.tap(find.bySemanticsLabel('区域视图'));
    await t.pump();
    await t.tap(find.bySemanticsLabel('山脊视图'));
    await t.pump();
    await t.tap(find.bySemanticsLabel('区域视图'));
    await t.pumpWidget(const SizedBox());
    await settleReal(t);
    expect(t.takeException(), isNull);
  });
}
