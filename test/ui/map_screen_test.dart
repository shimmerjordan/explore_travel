import 'dart:async';

import 'package:drift/native.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_map/flutter_map.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:geolocator/geolocator.dart';
import 'package:latlong2/latlong.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:explore_journal/app/device_controller.dart';
import 'package:explore_journal/app/providers.dart';
import 'package:explore_journal/app/recording_controller.dart';
import 'package:explore_journal/data/db/database.dart';
import 'package:explore_journal/main.dart';
import 'package:explore_journal/models/models.dart' show MapProvider;
import 'package:explore_journal/services/device/device_profile.dart';
import 'package:explore_journal/services/geo/coord_converter.dart';
import 'package:explore_journal/services/map/tile_loader.dart';
import 'package:explore_journal/services/map/fog_tile_layer.dart';
import 'package:explore_journal/services/ai/chat_session.dart';
import 'package:explore_journal/ui/companion/companion_card.dart';
import 'package:explore_journal/ui/heat/heat_tilt_screen.dart';
import 'package:explore_journal/ui/map/map_screen.dart';

import '../support/fake_tiles.dart';

/// 单次定位永远要不到，位置只会从流里来：车库里启动、出库后才有信号。
class _FakeGeo extends GeolocatorPlatform {
  final stream = StreamController<Position>.broadcast();
  bool refused = false, switchedOff = false;
  final opened = <String>[];

  void emit(double lat, double lng) => stream.add(Position(
        latitude: lat,
        longitude: lng,
        timestamp: DateTime.now(),
        accuracy: 8,
        altitude: 0,
        altitudeAccuracy: 0,
        heading: 90,
        headingAccuracy: 0,
        speed: 3,
        speedAccuracy: 0,
      ));

  @override
  Future<LocationPermission> checkPermission() async =>
      refused ? LocationPermission.denied : LocationPermission.always;
  @override
  Future<LocationPermission> requestPermission() async =>
      LocationPermission.deniedForever;
  @override
  Future<bool> isLocationServiceEnabled() async => !switchedOff;
  @override
  Future<bool> openAppSettings() async {
    opened.add('应用');
    return true;
  }

  @override
  Future<bool> openLocationSettings() async {
    opened.add('定位');
    return false;
  }

  @override
  Future<Position?> getLastKnownPosition(
          {bool forceLocationManager = false}) async =>
      null;
  @override
  Future<Position> getCurrentPosition({LocationSettings? locationSettings}) =>
      Future.error(TimeoutException('无信号'));
  @override
  Stream<Position> getPositionStream({LocationSettings? locationSettings}) =>
      stream.stream;
}

/// 要照顾的屏幕：坦克 400 车机全屏、分屏、界面调到「特大」，手机竖着和横着。车机顶上有
/// 一条透明状态栏，应用画在它下面。
const _screens = {
  '车机全屏 1368×540': (Size(1368, 540), 56.0),
  '车机分屏 950×540': (Size(950, 540), 56.0),
  '车机特大 1052×415': (Size(1052, 415), 43.0),
  '车机分屏大 681×540': (Size(681, 540), 56.0),
  '车机分屏特大 524×415': (Size(524, 415), 43.0),
  '手机横屏 852×393': (Size(852, 393), 24.0),
  '手机竖屏 393×852': (Size(393, 852), 40.0),
  '手机竖屏特大 302×671': (Size(302, 671), 31.0),
  '手机分屏 411×400': (Size(411, 400), 24.0),
  '手机分屏大 357×353': (Size(357, 353), 0.0),
};

void main() {
  late _FakeGeo geo;
  late AppDb db;

  setUp(() {
    // 后台权限已经提醒过，免得一开始录就弹出来挡住别的用例。
    SharedPreferences.setMockInitialValues(
        {'perm_walkthrough_offered_v1': true});
    geo = _FakeGeo();
    GeolocatorPlatform.instance = geo;
    db = AppDb.forTesting(NativeDatabase.memory());
    // 底图全都取不到，好看住“加载不出来”那条提示。
    tileLoader = TileLoader(fetch: (_) async => throw 'offline');
  });
  tearDown(() => db.close());

  Future<void> open(WidgetTester tester,
      {Size size = const Size(1368, 540),
      double inset = 0,
      double textScale = 1,
      bool viewOnly = false,
      DeviceProfile device = const DeviceProfile()}) async {
    tester.view
      ..physicalSize = size
      ..devicePixelRatio = 1
      ..padding = FakeViewPadding(top: inset)
      ..viewPadding = FakeViewPadding(top: inset);
    tester.platformDispatcher.textScaleFactorTestValue = textScale;
    addTearDown(tester.view.reset);
    addTearDown(tester.platformDispatcher.clearAllTestValues);
    await tester.pumpWidget(ProviderScope(
      overrides: [
        dbProvider.overrideWithValue(db),
        viewOnlyProvider.overrideWithValue(viewOnly),
        deviceProvider.overrideWith((ref) => DeviceNotifier(ref, device)),
      ],
      child: const ExploreJournalApp(),
    ));
    for (var i = 0; i < 12; i++) {
      expect(find.textContaining('没有这里的地图'), findsNothing,
          reason: '图还没回来，不能先说没有');
      await tester.pump(const Duration(milliseconds: 100));
    }
  }

  /// 拆掉页面，把只剩收尾的定时器跑完。
  Future<void> close(WidgetTester tester) async {
    await tester.pumpWidget(const SizedBox());
    await tester.pump(const Duration(seconds: 1));
  }

  Future<void> useGoogle(WidgetTester tester) async {
    await ProviderScope.containerOf(tester.element(find.byType(MapScreen)))
        .read(settingsProvider.notifier)
        .update((s) => s.copyWith(mapProvider: MapProvider.google));
    for (var i = 0; i < 4; i++) {
      await tester.pump(const Duration(milliseconds: 100));
    }
  }

  MapCamera camera(WidgetTester tester) =>
      MapCamera.of(tester.element(find.byType(MarkerLayer).first));

  LatLng gcj(double lat, double lng) {
    final p = CoordConverter.wgs84ToGcj02(lat, lng);
    return LatLng(p.lat, p.lng);
  }

  void expectAt(MapCamera cam, LatLng at) {
    expect(cam.center.latitude, closeTo(at.latitude, 1e-6));
    expect(cam.center.longitude, closeTo(at.longitude, 1e-6));
  }

  group('控件布局', () {
    const labels = [
      '底图：标准地图，点按切换为卫星影像',
      '地图夜间配色已关，点按开启',
      '进入 3D 热力图',
      '旅人，查看个人资料',
      '放大',
      '缩小',
      '回到我的位置',
      'AI 旅伴',
      '打开模拟行走面板',
      '附近手账',
      '组队',
      '足迹',
      '更多',
      '开始记录',
    ];

    for (final MapEntry(key: name, value: (size, inset)) in _screens.entries) {
      testWidgets('$name：每颗至少 48dp，两两不重叠，不溢出', (tester) async {
        final handle = tester.ensureSemantics();
        // 图层名起得很长，地图又转着（多一个指南针）。
        final first = (await db.allLayers()).first;
        await db.updateLayer(first.copyWith(name: '2026 川藏线自驾和朋友一起'));
        await open(tester, size: size, inset: inset, textScale: 1.25);
        MapController.of(tester.element(find.byType(MarkerLayer).first))
            .rotate(30);
        await tester.pump(const Duration(milliseconds: 100));

        void check(List<String> labels) {
          final rects = {
            for (final l in labels)
              l: tester.getRect(find.bySemanticsLabel(l).first)
          };
          for (final l in rects.keys) {
            final r = rects[l]!;
            expect(r.shortestSide, greaterThanOrEqualTo(48), reason: '$l $r');
            expect((Offset.zero & size).contains(r.topLeft), isTrue,
                reason: '$l $r');
            expect(r.bottom, lessThanOrEqualTo(size.height), reason: '$l $r');
            expect(r.top, greaterThanOrEqualTo(inset), reason: '$l $r');
            if (size.width > size.height) {
              expect(r.left, greaterThanOrEqualTo(24), reason: '$l 贴着左缘');
              for (final corner in [
                // 两角的悬浮球是车机系统画的，手机没有。
                if (name.startsWith('车机')) ...[
                  Offset.zero & const Size(72, 72),
                  Offset(size.width - 72, 0) & const Size(72, 72),
                ],
              ]) {
                expect(r.overlaps(corner), isFalse,
                    reason: '$l 在悬浮球的角上 $r');
              }
            }
            for (final other in rects.keys) {
              if (l == other) continue;
              expect(r.overlaps(rects[other]!), isFalse,
                  reason: '$l $r 与 $other ${rects[other]}');
            }
          }
        }

        final layer =
            tester.getSemantics(find.bySemanticsLabel(RegExp('^记录到图层：'))).label;
        String source() => tester
            .getSemantics(find.bySemanticsLabel(RegExp('^地图供应商：')))
            .label;
        expect(source(), contains('高德'), reason: '没选过时用高德');
        expect(tester.getSize(find.text('2026 川藏线自驾和朋友一起')).width,
            greaterThan(52),
            reason: '图层名起码露出四个字');
        // 换成高德以外的，加载不出来那条提示才点得动，也要够大、不压着别的。
        await useGoogle(tester);
        final broken = tester
            .getSemantics(find.bySemanticsLabel(RegExp('格地图加载不出来')))
            .label;
        check([...labels, source(), layer, broken, '编辑足迹']);
        await tester.tap(find.bySemanticsLabel('编辑足迹'));
        await tester.pump();
        // 窄窗里编辑条占满底下一行，这几样先让开。
        final squeezed = size.width > size.height && size.width < 640;
        check([
          for (final l in labels)
            if (!squeezed || !const ['AI 旅伴', '打开模拟行走面板'].contains(l)) l,
          source(),
          layer,
          if (!squeezed) broken,
          '退出编辑',
          '擦掉足迹',
          '补上足迹',
        ]);
        expect(tester.takeException(), isNull);
        handle.dispose();
        await close(tester);
      });
    }
  });

  for (final MapEntry(key: name, value: (size, inset)) in _screens.entries) {
    testWidgets('$name：弹出键盘时旅伴卡不溢出，输入框在键盘上方', (tester) async {
      await open(tester, size: size, inset: inset, textScale: 1.25);
      ProviderScope.containerOf(tester.element(find.byType(MapScreen)))
          .read(companionProvider)
          .messages
          .add(AiMessage(role: 'user', text: '附近有什么好吃的'));
      await tester.tap(find.byType(CompanionAvatarButton));
      await tester.pump(const Duration(milliseconds: 600));
      // 车机输入法占掉 57% 的高度。
      final keyboard = size.height * (size.width > size.height ? .57 : .4);
      tester.view.viewInsets = FakeViewPadding(bottom: keyboard);
      await tester.pump(const Duration(milliseconds: 300));
      expect(tester.takeException(), isNull);
      final card = tester.getRect(find.byType(CompanionCard));
      expect(card.top, greaterThanOrEqualTo(0));
      final input = tester.getRect(find.descendant(
          of: find.byType(CompanionCard), matching: find.byType(TextField)));
      expect(input.bottom, lessThanOrEqualTo(size.height - keyboard));
      debugPrint('[COMPANION] $name 卡片 $card 输入框 $input');
      await close(tester);
    });
  }

  group('底图还没齐', () {
    testWidgets('等久了说正在加载第几格；高德取不到是没网，别家取不到才劝换一家',
        (tester) async {
      final net = Completer<Uint8List>();
      tileLoader = TileLoader(fetch: (_) => net.future);
      await open(tester, size: const Size(393, 852));
      expect(find.textContaining('正在加载地图 0/'), findsOneWidget);

      net.completeError('offline');
      for (var i = 0; i < 4; i++) {
        await tester.pump(const Duration(milliseconds: 100));
      }
      expect(find.textContaining('正在加载地图'), findsNothing);
      expect(find.textContaining('格加载不出来，网好了会自动补上'), findsOneWidget);
      await useGoogle(tester);
      await tester.tap(find.textContaining('格加载不出来，点这里换一家地图'));
      await tester.pump(const Duration(milliseconds: 500));
      await tester.pump(const Duration(milliseconds: 500));
      expect(find.text('地图供应商'), findsOneWidget);
      expect(find.text('奥维'), findsOneWidget);
      await close(tester);
    });

    testWidgets('半秒内就有结果的，不闪那一下', (tester) async {
      tileLoader = TileLoader(
          fetch: (_) => Future.delayed(
              const Duration(milliseconds: 150), () => throw 'offline'));
      await open(tester, size: const Size(393, 852));
      for (var i = 0; i < 60; i++) {
        await tester.pump(const Duration(milliseconds: 50));
        expect(find.textContaining('正在加载地图'), findsNothing);
      }
      await close(tester);
    });

    testWidgets('这家在这里没有地图：说清楚，点一下就能换；只缺几格、是海都不说',
        (tester) async {
      Future<void> look(Uint8List Function(int x) tile) async {
        PaintingBinding.instance.imageCache
          ..clear()
          ..clearLiveImages();
        final net = Completer<void>();
        tileLoader = TileLoader(fetch: (url) async {
          await net.future;
          return tile(int.parse(Uri.parse(url).queryParameters['x']!));
        });
        await open(tester, size: const Size(393, 852));
        net.complete();
        for (var i = 0; i < 12; i++) {
          await tester.runAsync(
              () => Future<void>.delayed(const Duration(milliseconds: 5)));
          await tester.pump(const Duration(milliseconds: 100));
        }
        expect(find.textContaining('加载'), findsNothing);
      }

      final note = find.text('高德没有这里的地图，点这里换一家');
      await look((_) => amapSea);
      expect(note, findsNothing);
      await close(tester);
      await look((x) => x.isEven ? amapNoMap : amapSea);
      expect(note, findsNothing);
      await close(tester);

      await look((_) => amapNoMap);
      await tester.tap(note);
      await tester.pump(const Duration(milliseconds: 500));
      await tester.pump(const Duration(milliseconds: 500));
      expect(find.text('地图供应商'), findsOneWidget);
      await close(tester);
    });
  });

  testWidgets('只读的网页版：没有录制和编辑，底部说明是只读', (tester) async {
    final handle = tester.ensureSemantics();
    await open(tester, viewOnly: true);
    expect(find.bySemanticsLabel('开始记录'), findsNothing);
    expect(find.bySemanticsLabel('编辑足迹'), findsNothing);
    expect(find.text('只读 · 展示模式'), findsOneWidget);
    expect(find.bySemanticsLabel('更多'), findsOneWidget);
    handle.dispose();
    await close(tester);
  });

  group('首个定位', () {
    testWidgets('单次定位要不到：流里来的第一个点把地图带过去，只带一次', (tester) async {
      await open(tester);
      expect(camera(tester).zoom, 4, reason: '还不知道在哪，先看全国');
      geo.emit(31.2304, 121.4737);
      await tester.pump();
      await tester.pump();
      expectAt(camera(tester), gcj(31.2304, 121.4737));
      expect(camera(tester).zoom, 15);

      geo.emit(31.3, 121.5);
      await tester.pump();
      await tester.pump();
      expectAt(camera(tester), gcj(31.2304, 121.4737));
      await close(tester);
    });

    testWidgets('用户已经自己拖过地图，就不再拽走', (tester) async {
      await open(tester);
      await tester.dragFrom(const Offset(700, 270), const Offset(-200, 0));
      await tester.pump();
      final before = camera(tester).center;
      geo.emit(31.2304, 121.4737);
      await tester.pump();
      await tester.pump();
      expectAt(camera(tester), before);
      await close(tester);
    });

    testWidgets('记得上次看的地方：退到后台时存下，下次打开还在', (tester) async {
      SharedPreferences.setMockInitialValues({
        'map_last_camera': ['22.54', '114.05', '13.5'],
      });
      await open(tester);
      expectAt(camera(tester), const LatLng(22.54, 114.05));
      expect(camera(tester).zoom, 13.5);

      await tester.tap(find.byTooltip('放大'));
      await tester.pump();
      for (final state in const [
        AppLifecycleState.inactive,
        AppLifecycleState.hidden,
        AppLifecycleState.paused,
      ]) {
        tester.binding.handleAppLifecycleStateChanged(state);
      }
      await tester.pump();
      final prefs = await SharedPreferences.getInstance();
      expect(prefs.getStringList('map_last_camera')!.last, '14.5');
      for (final state in const [
        AppLifecycleState.hidden,
        AppLifecycleState.inactive,
        AppLifecycleState.resumed,
      ]) {
        tester.binding.handleAppLifecycleStateChanged(state);
      }
      await close(tester);
    });
  });

  testWidgets('来一个定位点：底图、迷雾和页面都不重建', (tester) async {
    await db.insertLayer(TrackLayersCompanion.insert(
        name: '默认图层', colorValue: 1, createdAt: DateTime(2026)));
    await open(tester);
    geo.emit(31.2304, 121.4737);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 200));
    expect(find.byType(FogTileLayer), findsOneWidget);

    final rebuilt = <Type, int>{};
    debugOnRebuildDirtyWidget = (e, _) =>
        rebuilt.update(e.widget.runtimeType, (n) => n + 1, ifAbsent: () => 1);
    try {
      geo.emit(31.2310, 121.4745);
      await tester.pump();
      await tester.pump();
    } finally {
      debugOnRebuildDirtyWidget = null;
    }
    debugPrint('[REBUILD] 一个定位点：$rebuilt');
    expect(rebuilt[MapScreen], isNull);
    expect(rebuilt[TileLayer], isNull);
    expect(rebuilt[FogTileLayer], isNull);
    await close(tester);
  });

  testWidgets('没给定位权限、定位开关关着：点了会说原因，带去能改的那一页', (tester) async {
    geo.refused = true;
    await open(tester);
    Future<void> press(Finder f) async {
      await tester.tap(f);
      for (var i = 0; i < 6; i++) {
        await tester.pump(const Duration(milliseconds: 100));
      }
    }

    for (final button in ['开始记录', '回到我的位置']) {
      await press(find.bySemanticsLabel(button));
      expect(find.textContaining('没有定位权限'), findsOneWidget, reason: button);
      await press(find.text('取消'));
      expect(geo.opened, isEmpty);
      await press(find.bySemanticsLabel(button));
      await press(find.text('去设置'));
      expect(geo.opened, ['应用'], reason: button);
      geo.opened.clear();
    }

    geo
      ..refused = false
      ..switchedOff = true;
    await press(find.bySemanticsLabel('开始记录'));
    expect(find.textContaining('定位开关关着'), findsOneWidget);
    await press(find.text('去设置'));
    expect(geo.opened, ['定位']);
    expect(find.textContaining('打不开系统设置'), findsOneWidget);

    // 都给了，只是还没信号：不再提设置。
    geo.switchedOff = false;
    await press(find.bySemanticsLabel('回到我的位置'));
    expect(find.text('还没有定位'), findsOneWidget);
    expect(find.text('去设置'), findsNothing);
    for (var i = 0; i < 10; i++) {
      await tester.pump(const Duration(milliseconds: 300)); // 等提示自己收走
    }
    await close(tester);
  });

  testWidgets('没人点「开始记录」、车机自己录起来时，也提醒一次去放行后台', (tester) async {
    SharedPreferences.setMockInitialValues({});
    // 关掉自动记录：这里只看录制状态变了以后页面怎么做，不真的去开定位服务。
    await open(tester,
        device: const DeviceProfile(carChoice: true, autoRecordChoice: false));
    final box =
        ProviderScope.containerOf(tester.element(find.byType(MapScreen)));
    Future<void> record(bool on) async {
      box.read(recordingActiveProvider.notifier).state = on;
      for (var i = 0; i < 6; i++) {
        await tester.pump(const Duration(milliseconds: 100));
      }
    }

    final ask = find.text('熄火再上车也要接着记？');
    await record(true);
    expect(ask, findsOneWidget);
    await tester.tap(find.text('取消'));
    await record(false);
    expect(ask, findsNothing);
    await record(true);
    expect(ask, findsNothing, reason: '只提醒一次');
    await record(false);
    await close(tester);
  });

  group('返回键', () {
    /// 返回值与系统看到的一致：false 就是「没人处理，退出 App」。
    Future<bool> back(WidgetTester tester) async {
      final handled = await tester.binding.handlePopRoute();
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 600));
      return handled;
    }

    testWidgets('先收旅伴卡，再退出编辑，最后才离开 App', (tester) async {
      await open(tester);
      await tester.tap(find.bySemanticsLabel('编辑足迹'));
      await tester.pump();
      await tester.tap(find.byType(CompanionAvatarButton));
      await tester.pump(const Duration(milliseconds: 600));
      expect(find.byType(CompanionCard), findsOneWidget);

      expect(await back(tester), isTrue);
      expect(find.byType(CompanionCard), findsNothing);
      expect(find.text('擦掉足迹'), findsOneWidget);

      expect(await back(tester), isTrue);
      expect(find.text('擦掉足迹'), findsNothing);

      expect(await back(tester), isFalse);
      await close(tester);
    });

    testWidgets('编辑到一半进了 3D 热图：先退热图，编辑还在', (tester) async {
      await open(tester);
      await tester.tap(find.bySemanticsLabel('编辑足迹'));
      await tester.pump();
      await tester.tap(find.byTooltip('进入 3D 热力图'));
      // 热度索引在另一个 isolate 里算，要给它真实时间。
      for (var i = 0; i < 20; i++) {
        await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 50)));
        await tester.pump(const Duration(milliseconds: 50));
      }
      expect(find.byType(Heat3DView), findsOneWidget);

      expect(await back(tester), isTrue);
      expect(find.byType(Heat3DView), findsNothing);
      expect(find.text('擦掉足迹'), findsOneWidget);
      await close(tester);
    });

    testWidgets('录制中按返回只退到后台', (tester) async {
      debugDefaultTargetPlatformOverride = TargetPlatform.android;
      final calls = <String>[];
      const channel = MethodChannel('flutter_foreground_task/methods');
      tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(channel,
          (c) async {
        calls.add(c.method);
        return null;
      });
      try {
        await open(tester);
        final box =
            ProviderScope.containerOf(tester.element(find.byType(MapScreen)));
        box.read(recordingActiveProvider.notifier).state = true;
        await tester.pump();
        expect(await back(tester), isTrue);
        expect(calls, contains('minimizeApp'));
        box.read(recordingActiveProvider.notifier).state = false;
        await close(tester);
      } finally {
        debugDefaultTargetPlatformOverride = null;
        tester.binding.defaultBinaryMessenger
            .setMockMethodCallHandler(channel, null);
      }
    });
  });
}
