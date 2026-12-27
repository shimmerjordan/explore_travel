import 'dart:async';

import 'package:drift/drift.dart' show Value;
import 'package:drift/native.dart';
import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter_map/flutter_map.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:geolocator/geolocator.dart';
import 'package:latlong2/latlong.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:explore_journal/app/providers.dart';
import 'package:explore_journal/data/db/database.dart';
import 'package:explore_journal/main.dart';
import 'package:explore_journal/models/models.dart';
import 'package:explore_journal/services/geo/coord_converter.dart';
import 'package:explore_journal/ui/heat/heat_style_sheet.dart';
import 'package:explore_journal/ui/home/home_screen.dart';
import 'package:explore_journal/ui/layers/layers_screen.dart';
import 'package:explore_journal/ui/map/map_screen.dart';
import 'package:explore_journal/ui/settings/settings_screen.dart';

const _screens = {
  '车机全屏': Size(1368, 540),
  '车机分屏': Size(950, 540),
  '手机竖屏': Size(393, 852),
  '手机竖屏特大': Size(302, 671),
};

/// 位置只从流里来，由测试决定什么时候给。
class _FakeGeo extends GeolocatorPlatform {
  final _stream = StreamController<Position>.broadcast();

  void emit(double lat, double lng) => _stream.add(Position(
        latitude: lat,
        longitude: lng,
        timestamp: DateTime.now(),
        accuracy: 8,
        altitude: 0,
        altitudeAccuracy: 0,
        heading: 0,
        headingAccuracy: 0,
        speed: 0,
        speedAccuracy: 0,
      ));

  @override
  Future<LocationPermission> checkPermission() async =>
      LocationPermission.always;
  @override
  Future<bool> isLocationServiceEnabled() async => true;
  @override
  Future<Position?> getLastKnownPosition(
          {bool forceLocationManager = false}) async =>
      null;
  @override
  Future<Position> getCurrentPosition({LocationSettings? locationSettings}) =>
      Future.error(TimeoutException('无信号'));
  @override
  Stream<Position> getPositionStream({LocationSettings? locationSettings}) =>
      _stream.stream;
}

void main() {
  late AppDb db;
  late _FakeGeo geo;
  setUp(() {
    GeolocatorPlatform.instance = geo = _FakeGeo();
    SharedPreferences.setMockInitialValues({
      'map_last_camera': ['30.0', '104.0', '16'],
    });
    db = AppDb.forTesting(NativeDatabase.memory());
  });
  tearDown(() => db.close());

  Future<ProviderContainer> pump(
      WidgetTester tester, Size size, Widget app) async {
    tester.view
      ..physicalSize = size
      ..devicePixelRatio = 1;
    tester.platformDispatcher.textScaleFactorTestValue = 1.25;
    addTearDown(tester.view.reset);
    addTearDown(tester.platformDispatcher.clearAllTestValues);
    await tester.pumpWidget(ProviderScope(
        overrides: [dbProvider.overrideWithValue(db)], child: app));
    for (var i = 0; i < 12; i++) {
      await tester.pump(const Duration(milliseconds: 100));
    }
    return ProviderScope.containerOf(
        tester.element(find.byType(Scaffold).first));
  }

  Future<void> settle(WidgetTester tester) async {
    for (var i = 0; i < 6; i++) {
      await tester.pump(const Duration(milliseconds: 100));
    }
  }

  Future<void> tapVisible(WidgetTester tester, Finder f) async {
    await tester.ensureVisible(f);
    await tester.pump();
    await tester.tap(f);
    await settle(tester);
  }

  for (final MapEntry(key: name, value: size) in _screens.entries) {
    testWidgets('个人资料（$name）：打五个字只写一次设置，保存够得着', (tester) async {
      final box =
          await pump(tester, size, const MaterialApp(home: HomeScreen()));
      var writes = 0;
      box.listen(settingsProvider, (_, __) => writes++);
      await tester.tap(find.bySemanticsLabel(RegExp('，个人资料')));
      await settle(tester);
      for (var n = 1; n <= 5; n++) {
        await tester.enterText(find.byType(TextField), '山里的旅人'.substring(0, n));
        await tester.pump();
      }
      expect(writes, 0);
      await tapVisible(tester, find.text('保存'));
      expect(writes, 1);
      expect(box.read(settingsProvider).displayName, '山里的旅人');
      expect(find.text('保存'), findsNothing);
      expect(tester.takeException(), isNull);
    });

    testWidgets('热图样式（$name）：最后一个开关点得到', (tester) async {
      final box = await pump(
          tester,
          size,
          MaterialApp(
            home: Scaffold(
              body: Builder(
                builder: (context) => TextButton(
                  onPressed: () => showHeatStyleSheet(context),
                  child: const Text('开'),
                ),
              ),
            ),
          ));
      await tester.tap(find.text('开'));
      await settle(tester);
      final before = box.read(settingsProvider).heatFogBaseline;
      await tapVisible(tester, find.text('导入的迷雾也算'));
      expect(box.read(settingsProvider).heatFogBaseline, !before);
      expect(tester.takeException(), isNull);
    });

    testWidgets('更多页（$name）：八块一屏放得下', (tester) async {
      await pump(tester, size, const MaterialApp(home: HomeScreen()));
      for (final label in const [
        '手账', '时间轴', '回放', '图层', 'AI 规划', '歌单', '同步与备份', '设置', //
      ]) {
        final r = tester.getRect(find.text(label));
        expect(r.bottom, lessThan(size.height), reason: '$label $r');
        expect(
            tester
                .renderObject<RenderParagraph>(find.text(label))
                .didExceedMaxLines,
            isFalse,
            reason: '$label 没写全');
      }
      expect(tester.takeException(), isNull);
    });
  }

  for (final MapEntry(key: name, value: size) in _screens.entries) {
    testWidgets('设置页和地图地址弹层（$name）：从头滑到尾都不溢出', (tester) async {
      final box =
          await pump(tester, size, const MaterialApp(home: SettingsScreen()));
      await box
          .read(settingsProvider.notifier)
          .update((s) => s.copyWith(debugMode: true));
      final page = find.byType(Scrollable).first;
      await tester.scrollUntilVisible(find.text('地图地址与密钥'), 200,
          scrollable: page);
      await tapVisible(tester, find.text('地图地址与密钥'));
      final gcj = box.read(settingsProvider).ovitalGcj02;
      await tapVisible(tester, find.text('奥维用国内坐标'));
      expect(box.read(settingsProvider).ovitalGcj02, !gcj);
      await tester.binding.handlePopRoute();
      await settle(tester);

      await tester.scrollUntilVisible(find.text('调试面板'), 200, scrollable: page);
      expect(tester.takeException(), isNull);
    });
  }

  Future<void> addJournal(String title, double lat, double lng) =>
      db.insertJournal(JournalEntriesCompanion.insert(
          time: DateTime(2026),
          lat: lat,
          lng: lng,
          title: title,
          richContent: const Value(''),
          layerId: 1));

  for (final MapEntry(key: name, value: size) in _screens.entries) {
    testWidgets('图层和附近手账（$name）：滑到底都点得中', (tester) async {
      for (var i = 0; i < 12; i++) {
        await db.insertLayer(TrackLayersCompanion.insert(
            name: '图层 $i', colorValue: 1, createdAt: DateTime(2026)));
        await addJournal('第 $i 篇', 30 + i * .001, 104);
      }
      final handle = tester.ensureSemantics();
      final box = await pump(tester, size, const ExploreJournalApp());

      await tester.tap(find.bySemanticsLabel(RegExp('^记录到图层：')));
      await settle(tester);
      await tapVisible(tester, find.text('图层 11'));
      final layers = await db.allLayers();
      expect(box.read(effectiveActiveLayerIdProvider),
          layers.firstWhere((l) => l.name == '图层 11').id);
      await tester.tap(find.bySemanticsLabel(RegExp('^记录到图层：')));
      await settle(tester);
      await tapVisible(tester, find.text('管理图层'));
      expect(find.byType(LayersScreen), findsOneWidget);
      await tester.binding.handlePopRoute();
      await settle(tester);

      geo.emit(30, 104);
      await settle(tester);
      await tester.tap(find.bySemanticsLabel('附近手账'));
      await settle(tester);
      expect(find.text('附近 5 公里 12 条手账'), findsOneWidget);
      await tester.scrollUntilVisible(find.text('第 11 篇'), 120,
          scrollable: find.byType(Scrollable).last);
      await tapVisible(tester, find.text('第 11 篇'));
      expect(find.text('附近 5 公里 12 条手账'), findsNothing);
      expect(tester.takeException(), isNull);
      handle.dispose();
      await tester.pumpWidget(const SizedBox());
      await tester.pump(const Duration(seconds: 3));
    });
  }

  testWidgets('手账图钉的针尖正好落在坐标上', (tester) async {
    await addJournal('江边', 30.001, 104.001);
    final handle = tester.ensureSemantics();
    await pump(tester, _screens['手机竖屏']!, const ExploreJournalApp());
    final pin = tester.getRect(find.bySemanticsLabel('手账：江边'));
    final gc = CoordConverter.wgs84ToGcj02(30.001, 104.001);
    final map = find.byType(FlutterMap);
    final camera = MapCamera.of(tester.element(find.byType(MarkerLayer).first));
    final at = tester.getTopLeft(map) +
        Offset(camera.latLngToScreenPoint(LatLng(gc.lat, gc.lng)).x,
            camera.latLngToScreenPoint(LatLng(gc.lat, gc.lng)).y);
    expect(pin.bottomCenter.dx, closeTo(at.dx, 0.5));
    expect(pin.bottomCenter.dy, closeTo(at.dy, 0.5));
    handle.dispose();
    await tester.pumpWidget(const SizedBox());
    await tester.pump(const Duration(seconds: 1));
  });

  testWidgets('地图拖远了重新查一次，还在屏幕上的图钉不重建', (tester) async {
    // 屏幕中线偏左约 380 像素。
    final at = CoordConverter.gcj02ToWgs84(30, 104 - .0082);
    await addJournal('江边', at.lat, at.lng);
    final handle = tester.ensureSemantics();
    await pump(tester, _screens['车机全屏']!, const ExploreJournalApp());
    final pin = find.bySemanticsLabel('手账：江边');
    final before = tester.getCenter(pin);
    await addJournal('新来的', at.lat, at.lng - .01);

    var rebuilt = 0;
    debugOnRebuildDirtyWidget = (e, _) {
      if ('${e.widget.runtimeType}' == '_JournalPin') rebuilt++;
    };
    try {
      await tester.dragFrom(const Offset(400, 270), const Offset(800, 0));
      await settle(tester);
    } finally {
      debugOnRebuildDirtyWidget = null;
    }
    expect(tester.getCenter(pin).dx - before.dx, greaterThan(700));
    expect(find.bySemanticsLabel('手账：新来的'), findsOneWidget);
    expect(rebuilt, 1, reason: '只建新来的那个');
    handle.dispose();
    await tester.pumpWidget(const SizedBox());
    await tester.pump(const Duration(seconds: 1));
  });

  testWidgets('气泡开关在图层弹层里；藏掉的一条，关掉再打开就回来', (tester) async {
    await addJournal('江边', 30.001, 104.001);
    await db.insertLayer(TrackLayersCompanion.insert(
        name: '默认图层', colorValue: 1, createdAt: DateTime(2026)));
    final handle = tester.ensureSemantics();
    await pump(tester, _screens['车机全屏']!, const ExploreJournalApp());
    final pin = find.bySemanticsLabel('手账：江边');
    expect(pin, findsOneWidget);

    await tester.longPress(pin);
    await settle(tester);
    await tester.tap(find.text('隐藏这个气泡'));
    await settle(tester);
    expect(pin, findsNothing);

    await tester.tap(find.bySemanticsLabel(RegExp('^记录到图层：')));
    await settle(tester);
    final toggle = find.widgetWithText(SwitchListTile, '手账气泡');
    await tapVisible(tester, toggle);
    await tapVisible(tester, toggle);
    await tester.binding.handlePopRoute();
    await settle(tester);
    expect(pin, findsOneWidget);
    expect(find.byType(MapScreen), findsOneWidget);
    handle.dispose();
    await tester.pumpWidget(const SizedBox());
    await tester.pump(const Duration(seconds: 1));
  });

  testWidgets('在首页换地图供应商：默认高德，点了就换；奥维要先填地址', (tester) async {
    final handle = tester.ensureSemantics();
    final box = await pump(tester, _screens['手机竖屏']!, const ExploreJournalApp());
    Finder chip(String name) => find.bySemanticsLabel('地图供应商：$name，点按更换');
    MapProvider using() => box.read(settingsProvider).mapProvider;
    expect(using(), MapProvider.amap);

    await tester.tap(chip('高德'));
    await settle(tester);
    await tapVisible(tester, find.text('Google'));
    expect(using(), MapProvider.google);
    expect(find.text('地图供应商'), findsNothing, reason: '选完就关上');

    await tester.tap(chip('Google'));
    await settle(tester);
    await tapVisible(tester, find.text('奥维'));
    expect(using(), MapProvider.google, reason: '还没有地址，先不换');
    await tester.enterText(find.widgetWithText(TextField, '奥维地图地址'),
        r'http://192.168.1.9:8080/{$z}/{$x}/{$y}');
    await tester.tapAt(const Offset(200, 8)); // 打完字马上点外面关掉
    await settle(tester);
    expect(using(), MapProvider.ovital, reason: '填好了直接换过去');
    expect(chip('奥维'), findsOneWidget);

    handle.dispose();
    await tester.pumpWidget(const SizedBox());
    await tester.pump(const Duration(seconds: 1));
  });
}
