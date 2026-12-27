import 'dart:async';
import 'dart:io';
import 'dart:math' as math;

import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter_map/flutter_map.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:latlong2/latlong.dart';

import 'package:explore_journal/models/models.dart';
import 'package:explore_journal/services/map/base_tile_layer.dart';
import 'package:explore_journal/services/map/tile_backdrop.dart';
import 'package:explore_journal/services/map/tile_loader.dart';
import 'package:explore_journal/services/map/tile_store.dart';

import '../support/fake_tiles.dart';

const _land = Color(0xFF2E7D32), _sea = Color(0xFF1565C0);
const _home = LatLng(30.66, 104.06);

void main() {
  final binding = TestWidgetsFlutterBinding.ensureInitialized();
  late FakeTiles net;
  late MapController map;
  late ValueNotifier<TileStatus> status;
  final shot = GlobalKey();

  setUp(() async {
    net = FakeTiles((await binding.runAsync(() => solidTile(_land)))!);
    map = MapController();
    status = ValueNotifier((total: 0, waiting: 0, failed: 0, noMap: 0));
    PaintingBinding.instance.imageCache
      ..clear()
      ..clearLiveImages();
  });

  /// 车机那么大的一屏地图；没有磁盘缓存，看过的只在内存里。
  Future<void> open(WidgetTester tester,
      {TileLoader? loader,
      Size size = const Size(1368, 540),
      LatLng at = _home,
      double zoom = 15,
      bool small = false,
      bool progress = true,
      String url = 'https://t/{z}/{x}/{y}.png'}) async {
    tester.view.physicalSize = size;
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    loader ??= TileLoader(fetch: net.get);
    await tester.pumpWidget(MaterialApp(
      home: RepaintBoundary(
        key: shot,
        child: FlutterMap(
          mapController: map,
          options: MapOptions(
              initialCenter: at,
              initialZoom: zoom,
              minZoom: 3,
              backgroundColor: const Color(0xFFFFFFFF)),
          children: [
            BaseTileLayer(
                provider: MapProvider.osm,
                style: MapStyle.standard,
                customOsmUrl: url,
                small: small,
                status: progress ? status : null,
                loader: loader),
          ],
        ),
      ),
    ));
  }

  /// 真的过一会儿（解码、读盘都要真时间），界面上过 [ms] 毫秒。
  Future<void> tick(WidgetTester tester, [int ms = 16]) async {
    await tester
        .runAsync(() => Future<void>.delayed(const Duration(milliseconds: 5)));
    await tester.pump(Duration(milliseconds: ms));
  }

  /// 等到没有新的请求、该出的都出来了。
  Future<void> settle(WidgetTester tester) async {
    for (var i = 0, quiet = 0; i < 400 && quiet < 12; i++) {
      final seen = net.asked.length;
      await tick(tester, 50);
      quiet = net.asked.length == seen ? quiet + 1 : 0;
    }
  }

  /// 屏幕上有百分之几是 [color]。
  Future<double> share(WidgetTester tester, [Color color = _land]) async {
    final picture =
        tester.renderObject<RenderRepaintBoundary>(find.byKey(shot));
    final data = await tester.runAsync(() async {
      final image = await picture.toImage();
      final bytes = await image.toByteData();
      image.dispose();
      return bytes!;
    });
    final want = (color.r * 255).round() << 24 |
        (color.g * 255).round() << 16 |
        (color.b * 255).round() << 8 |
        0xFF;
    var hit = 0, all = 0;
    for (var i = 0; i + 4 <= data!.lengthInBytes; i += 4 * 7) {
      all++;
      if (data.getUint32(i) == want) hit++;
    }
    return 100 * hit / all;
  }

  /// 清楚的那层还空着几格；光看屏幕看不出来，底下有粗图垫着。
  int empty(WidgetTester tester) => tester
      .widgetList<RawImage>(find.byType(RawImage))
      .where((tile) => tile.image == null)
      .length;

  /// 两根手指捏一下，缩小 [levels] 级。[each] 在途中每一帧之后跑。
  Future<void> pinch(WidgetTester tester, double levels,
      {Future<void> Function()? each}) async {
    final center = tester.getCenter(find.byType(FlutterMap));
    const from = 500.0;
    final to = from / math.pow(2, levels);
    Offset half(double d) => Offset(0, d / 2);
    final a = await tester.startGesture(center - half(from), pointer: 11);
    final b = await tester.startGesture(center + half(from), pointer: 12);
    for (var i = 1; i <= 12; i++) {
      final d = from + (to - from) * i / 12;
      await a.moveTo(center - half(d));
      await b.moveTo(center + half(d));
      await tick(tester);
      await each?.call();
    }
    await a.up();
    await b.up();
    await tick(tester);
  }

  testWidgets('一口气缩到全国：路上每一帧都有图，没停过的那些级一张都不下', (tester) async {
    await open(tester);
    await settle(tester);
    expect(await share(tester), 100);
    net.asked.clear();

    var worst = 100.0;
    final stops = {15};
    while (map.camera.zoom > 4.5) {
      await pinch(tester, 2.9,
          each: () async => worst = math.min(worst, await share(tester)));
      stops.add(map.camera.zoom.round());
    }
    expect(worst, 100);
    await settle(tester);
    expect(await share(tester), 100);
    // 粗图在缩小之前就都有了，连往外缩要用的一起；路过而没停的那些级一张都不下。
    expect({for (final url in net.asked) int.parse(url.split('/')[3])}, stops);
  });

  testWidgets('停过的地方断了网，照样能一路缩到全国', (tester) async {
    await open(tester, size: const Size(393, 851));
    await settle(tester);
    net.online = false;
    for (var i = 0; i < 6 && map.camera.zoom > 3; i++) {
      await pinch(tester, 2.4,
          each: () async => expect(await share(tester), 100,
              reason: '缩到 ${map.camera.zoom.toStringAsFixed(1)} 级'));
    }
    expect(map.camera.zoom, 3);
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('刚打开就缩小、网又慢：停下来先补粗图，再下清楚的', (tester) async {
    net.gate = Completer();
    await open(tester);
    while (map.camera.zoom > 4.5) {
      await pinch(tester, 2.65);
    }
    await tick(tester, 120);
    await tick(tester, 120);
    final passing = net.asked.length;
    expect(passing, lessThanOrEqualTo(20), reason: '同时在路上的有上限');
    expect(await share(tester), 0);

    // 路上那些终于下完了，空出来的位置先给谁。
    final stuck = net.gate!;
    net.gate = Completer();
    stuck.complete();
    await tick(tester);
    await tick(tester);
    final next = net.asked.skip(passing).toList();
    final coarse = next.takeWhile((url) => url.contains('/3/')).length;
    expect(coarse, inInclusiveRange(3, 8));
    expect(next.skip(coarse), everyElement(contains('/4/')));
    expect(next, hasLength(12));

    net.gate!.complete();
    net.gate = null;
    await settle(tester);
    expect(await share(tester), 100);
  });

  testWidgets('粗图还没到齐就一路缩到底：手里有的先画着，画一帧也不卡', (tester) async {
    net.stuck.addAll([3, 5, 7, 9, 11, 12]);
    await open(tester, size: const Size(2880, 1080));
    await settle(tester);
    expect(await share(tester), 100);

    // 第 13 级那十来张垫满过一屏 15 级，缩到 12.3 级还占着中间一块。
    map.move(_home, 12.3);
    await tick(tester);
    expect(await share(tester), inInclusiveRange(10, 40));

    // 满屏要两百万格第 13 级的图，手里只有十来张。
    final watch = Stopwatch()..start();
    map.move(_home, 5.3);
    await tester.pump();
    expect(watch.elapsed, lessThan(const Duration(seconds: 2)));
  });

  testWidgets('粗图和清楚的是同一张时，只下一次', (tester) async {
    await open(tester, zoom: 3, size: const Size(393, 851));
    await settle(tester);
    expect(net.asked, isNotEmpty);
    expect(net.asked.toSet(), hasLength(net.asked.length));
    expect(net.level(3), hasLength(net.asked.length));
  });

  testWidgets('地图跨过日期变更线，两边都有图', (tester) async {
    await open(tester, at: const LatLng(60, 179.9), zoom: 6);
    await settle(tester);
    expect(await share(tester), 100);
    net.online = false;
    await pinch(tester, 1.4,
        each: () async => expect(await share(tester), 100));
    await tester.pumpWidget(const SizedBox());
  });

  test('屏幕比整个地球还宽时，同一张图要画好几处', () {
    TileView view(double lng) => TileView(
        MapCamera(
            crs: const Epsg3857(),
            center: LatLng(0, lng),
            zoom: 3,
            rotation: 0,
            nonRotatedSize: const math.Point(2880, 400)),
        3);
    List<double> across(TileView view, int x) =>
        [for (final spot in view.spotsOf(TileCoordinates(x, 4, 3))) spot.dx];
    // 一圈 8 格、2048 点宽；屏幕从 -416 到 2464。
    expect(across(view(0), 0), [0, 2048]);
    expect(across(view(0), 3), [768]);
    expect(across(view(0), 7), [-256, 1792]);
    // 正对着日期变更线，屏幕从 -1440 到 1440。
    expect(across(view(-180), 0), [0]);
    expect(across(view(-180), 3), [-1280, 768]);
    expect(view(0).spotsOf(const TileCoordinates(3, 4, 3)).single,
        const Offset(768, 1024));
  });

  testWidgets('一屏拖走再拖回、关掉 App 再打开：一张都不用重下', (tester) async {
    final tmp = Directory.systemTemp.createTempSync('ej_tiles');
    addTearDown(() => tmp.deleteSync(recursive: true));
    for (final visit in ['头一次', '重新打开']) {
      // 新开的 App：内存里的图没了，磁盘上的还在。
      PaintingBinding.instance.imageCache
        ..clear()
        ..clearLiveImages();
      await open(tester,
          loader: TileLoader(
              store: TileStore(() async => Directory('${tmp.path}/tiles')),
              fetch: net.get));
      await settle(tester);
      await tester.dragFrom(const Offset(1300, 270), const Offset(-1200, 0));
      await settle(tester);
      final before = net.asked.length;
      await tester.dragFrom(const Offset(60, 270), const Offset(1200, 0));
      await settle(tester);
      expect(await share(tester), 100);
      expect(net.asked, hasLength(before), reason: '$visit，拖回来');
      if (visit == '头一次') {
        expect(net.asked.toSet(), hasLength(net.asked.length));
        net.asked.clear();
      } else {
        expect(net.asked, isEmpty);
      }
      await tester.pumpWidget(const SizedBox());
      await settle(tester);
    }
  });

  testWidgets('跳回刚看过的地方：图都还在内存里，也不会空着', (tester) async {
    await open(tester);
    for (final at in [_home, const LatLng(30, 103), _home]) {
      map.move(at, 15);
      await settle(tester);
      expect(
          find.byType(RawImage).evaluate().length, greaterThanOrEqualTo(6 * 3));
      expect(empty(tester), 0);
    }
  });

  testWidgets('什么时候去下：停下来 0.11 秒，或者在这一级待够 0.2 秒', (tester) async {
    await open(tester);
    await settle(tester);
    net.asked.clear();
    final center = tester.getCenter(find.byType(FlutterMap));

    /// 每 10 毫秒画一帧，[move] 动一下地图，到第一次去要图时为止，过了多少毫秒。
    Future<int> until({Future<void> Function(int ms)? move}) async {
      for (var ms = 10; ms <= 500; ms += 10) {
        await move?.call(ms);
        await tester.pump(const Duration(milliseconds: 10));
        if (net.asked.isNotEmpty) return ms;
      }
      fail('半秒了还没去要图');
    }

    // 滚轮连着滚四级：路过的那三级不下。
    for (var i = 0; i < 4; i++) {
      await tester.pump(const Duration(milliseconds: 60));
      await tester.sendEventToBinding(PointerScrollEvent(
          position: center, scrollDelta: const Offset(0, 200)));
    }
    expect(map.camera.zoom, 11);
    expect(net.asked, isEmpty);
    expect(await until(), inInclusiveRange(110, 120));
    expect(net.asked, everyElement(contains('/11/')));
    await settle(tester);

    // 手指不停，但一直在同一级里。
    net.asked.clear();
    final a = await tester.startGesture(center - const Offset(0, 200));
    final b = await tester.startGesture(center + const Offset(0, 200));
    final waited = await until(move: (ms) async {
      await a.moveTo(center - Offset(0, 130 - ms / 20));
      await b.moveTo(center + Offset(0, 130 - ms / 20));
    });
    expect(map.camera.zoom.round(), 10);
    expect(waited, inInclusiveRange(200, 220));
    await a.up();
    await b.up();
  });

  testWidgets('同一级里拖动，隔 80 毫秒才看一次', (tester) async {
    // 屏幕很矮，每看一次只多要几张，一口气就都发出去了。
    await open(tester, size: const Size(700, 60), zoom: 14);
    await settle(tester);
    final center = tester.getCenter(find.byType(FlutterMap));
    final hand = await tester.startGesture(center);
    final times = <int>[];
    for (var ms = 0, had = net.level(14).length; ms < 600; ms += 10) {
      await hand.moveBy(const Offset(-40, 0));
      await tester.pump(const Duration(milliseconds: 10));
      if (net.level(14).length > had) times.add(ms);
      had = net.level(14).length;
    }
    await hand.up();
    expect(times.length, greaterThanOrEqualTo(5));
    for (var i = 1; i < times.length; i++) {
      expect(times[i] - times[i - 1], greaterThanOrEqualTo(80));
    }
  });

  testWidgets('缩到底、都清楚了以后，路上留着的细图都放掉', (tester) async {
    int held() {
      PaintingBinding.instance.imageCache.clear();
      return PaintingBinding.instance.imageCache.liveImageCount;
    }

    await open(tester);
    await settle(tester);
    while (map.camera.zoom > 5.5) {
      await pinch(tester, 2.9);
    }
    await settle(tester);
    final after = held();
    final (at, zoom) = (map.camera.center, map.camera.zoom);
    await tester.pumpWidget(const SizedBox());
    map = MapController();
    await open(tester, at: at, zoom: zoom);
    await settle(tester);
    expect(after, held(), reason: '和直接打开这里一样多');
  });

  testWidgets('刚捏到下一级就松手：停下来照样清楚', (tester) async {
    await open(tester);
    await settle(tester);
    final center = tester.getCenter(find.byType(FlutterMap));
    final a = await tester.startGesture(center - const Offset(0, 250));
    final b = await tester.startGesture(center + const Offset(0, 250));
    Future<void> spread(double half, int ms) async {
      await a.moveTo(center - Offset(0, half));
      await b.moveTo(center + Offset(0, half));
      await tester.pump(Duration(milliseconds: ms));
    }

    await spread(240, 16);
    await spread(190, 16); // 还在第 15 级，刚看过，得等一等再看
    await spread(165, 100); // 到了第 14 级，屏幕上摆的已经是这一级的格子
    expect(map.camera.zoom.round(), 14);
    await a.up();
    await b.up();
    await settle(tester);
    expect(empty(tester), 0);
  });

  testWidgets('怎么捏、怎么甩、什么时候松手都行：停下来总是清楚的', (tester) async {
    await open(tester, size: const Size(800, 480));
    await settle(tester);
    final center = tester.getCenter(find.byType(FlutterMap));
    final random = math.Random(20261227);
    double between(double low, double high) =>
        low + random.nextDouble() * (high - low);

    // 手指事件和画面各走各的：有时来几下才画一帧，有时一下都没来也画。
    var clock = Duration.zero;
    Future<void> wait(int most) async {
      final time = Duration(milliseconds: random.nextInt(most));
      clock += time;
      if (random.nextBool()) await tester.pump(time);
    }

    /// 几根手指从 [from] 一起挪到 [to]。
    Future<void> fingers(List<Offset> from, List<Offset> to) async {
      final hands = [
        for (final at in from) await tester.startGesture(center + at)
      ];
      final steps = 1 + random.nextInt(7);
      for (var i = 1; i <= steps; i++) {
        for (final (n, hand) in hands.indexed) {
          await hand.moveTo(center + Offset.lerp(from[n], to[n], i / steps)!,
              timeStamp: clock);
        }
        await wait(40);
      }
      for (final hand in hands) {
        await hand.up(timeStamp: clock);
      }
    }

    for (var round = 0; round < 120; round++) {
      final did = <String>[];
      for (var n = random.nextInt(3); n >= 0; n--) {
        final zoom = map.camera.zoom;
        final out = zoom > 14 || zoom > 6 && random.nextBool();
        final how = ['捏', '甩', '滚轮', '双击', '双击按住拖'][random.nextInt(5)];
        switch (how) {
          case '捏':
            final near = Offset(0, between(20, 90)),
                far = Offset(0, between(100, 220));
            final slide = Offset(between(-120, 120), 0);
            final (a, b) = out ? (far, near) : (near, far);
            await fingers([-a, a], [slide - b, slide + b]);
          case '甩':
            await fingers([Offset.zero],
                [Offset(between(-300, 300), between(-100, 100))]);
          case '滚轮':
            for (var i = random.nextInt(4); i >= 0; i--) {
              await tester.sendEventToBinding(PointerScrollEvent(
                  position: center,
                  scrollDelta: Offset(0, between(20, 240) * (out ? 1 : -1))));
              await wait(60);
            }
          case '双击' when !out:
            await tester.tapAt(center);
            await tester.pump(const Duration(milliseconds: 60));
            await tester.tapAt(center);
          case '双击按住拖':
            await tester.tapAt(center);
            await tester.pump(const Duration(milliseconds: 60));
            await fingers(
                [Offset.zero], [Offset(0, between(10, 60) * (out ? -1 : 1))]);
        }
        await wait(120);
        did.add('$how ${zoom.toStringAsFixed(2)}→'
            '${map.camera.zoom.toStringAsFixed(2)}');
      }
      await settle(tester);
      expect(find.byType(RawImage).evaluate().length, greaterThanOrEqualTo(6));
      expect(empty(tester), 0, reason: '第 $round 轮：${did.join('；')}');
    }
  });

  testWidgets('换了图源：旧图立刻不见，不会以为没换成', (tester) async {
    await open(tester);
    await settle(tester);
    expect(await share(tester), 100);
    net.gate = Completer();
    await open(tester, url: 'https://other/{z}/{x}/{y}.png');
    await tick(tester);
    expect(await share(tester), 0);
    net
      ..body = (await tester.runAsync(() => solidTile(_sea)))!
      ..gate!.complete()
      ..gate = null;
    await settle(tester);
    expect(await share(tester, _sea), 100);
  });

  testWidgets('取不到的格子：1 秒、2 秒、4 秒……自己再试；后台不试，回来立刻试', (tester) async {
    net.online = false;
    await open(tester);
    await settleOffline(tester);
    final screen = status.value.total;
    expect(screen, greaterThanOrEqualTo(6 * 3));
    expect(status.value,
        (total: screen, waiting: 0, failed: screen, noMap: 0));

    Future<int> asks(Duration wait) async {
      net.asked.clear();
      await tester.pump(wait);
      await tick(tester);
      return net.asked.length;
    }

    // 上面已经过了头两次，间隔到了 4 秒以上；熬到隔一分钟一次。
    for (var i = 0; i < 40; i++) {
      await asks(const Duration(seconds: 10));
    }
    var most = 0;
    for (var i = 0; i < 6; i++) {
      if (await asks(const Duration(seconds: 10)) > 0) most++;
    }
    expect(most, 1, reason: '一直没网，一分钟只试一轮');

    // 切到后台时正好有一轮在路上，之后才失败。
    net.gate = Completer();
    while (await asks(const Duration(seconds: 10)) == 0) {}
    binding.handleAppLifecycleStateChanged(AppLifecycleState.paused);
    net.gate!.complete();
    net.gate = null;
    await tick(tester);
    expect(await asks(const Duration(minutes: 5)), 0, reason: '在后台不试');
    net.online = true;
    binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
    await settle(tester);
    expect(await share(tester), 100);
    expect(status.value.failed, 0);

    // 垫在底下的粗图也一起补上了。
    net.online = false;
    await pinch(tester, 2.9,
        each: () async => expect(await share(tester), 100));
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('断网时拖走再拖回来：那些格子也会自己补上', (tester) async {
    net.online = false;
    await open(tester, progress: false);
    await tick(tester, 200);
    await tester.pump(const Duration(seconds: 10));
    await tick(tester);
    for (final way in [-1, 1]) {
      await tester.dragFrom(
          Offset(700 - way * 600, 270), Offset(way * 1200, 0));
      await tick(tester, 100);
      await tick(tester, 100);
      await tester.dragFrom(
          Offset(700 - way * 600, 270), Offset(way * 1200, 0));
      await tick(tester, 100);
      await tick(tester, 100);
    }
    net.online = true;
    await tester.pump(const Duration(minutes: 1));
    await settle(tester);
    expect(empty(tester), 0);
  });

  testWidgets('网好了，有一张下得动，剩下的几秒内就补上，不等那一分钟', (tester) async {
    net.online = false;
    await open(tester);
    for (var i = 0; i < 40; i++) {
      await tester.pump(const Duration(seconds: 10));
      await tick(tester);
    }
    // 刚好赶在两轮之间来了网，用户拖了一下。
    net.asked.clear();
    while (net.asked.isEmpty) {
      await tester.pump(const Duration(seconds: 5));
      await tick(tester);
    }
    net.online = true;
    await tester.dragFrom(const Offset(700, 270), const Offset(-300, 0));
    await tick(tester, 100);
    await tick(tester, 100);
    await tester.pump(const Duration(seconds: 4));
    await settle(tester);
    expect(status.value.failed, 0);
    expect(await share(tester), 100);
  });

  testWidgets('加载进度：只数屏幕上的', (tester) async {
    net.gate = Completer();
    await open(tester);
    await tick(tester, 120);
    await tick(tester, 120);
    final (:total, :waiting, :failed, noMap: _) = status.value;
    expect(total, inInclusiveRange(6 * 3, 7 * 4));
    expect((waiting, failed), (total, 0));
    net.gate!.complete();
    net.gate = null;
    await settle(tester);
    expect(status.value, (total: total, waiting: 0, failed: 0, noMap: 0));
  });

  testWidgets('拿到的全是占位图：都算到齐了，也数得出是这家没有地图', (tester) async {
    net.body = amapNoMap;
    await open(tester);
    await settle(tester);
    final total = status.value.total;
    expect(total, greaterThanOrEqualTo(6 * 3));
    expect(status.value, (total: total, waiting: 0, failed: 0, noMap: total));
  });

  testWidgets('卡片里的小地图：只下看得见的那几张', (tester) async {
    await open(tester, small: true, size: const Size(300, 160));
    await settle(tester);
    expect(await share(tester), 100);
    expect(net.asked.length, lessThanOrEqualTo(3 * 2));
    expect(net.level(15), hasLength(net.asked.length));
  });
}

/// 断网时会一直重试，等不到安静；过两秒就够看清楚。
Future<void> settleOffline(WidgetTester tester) async {
  for (var i = 0; i < 40; i++) {
    await tester
        .runAsync(() => Future<void>.delayed(const Duration(milliseconds: 2)));
    await tester.pump(const Duration(milliseconds: 50));
  }
}
