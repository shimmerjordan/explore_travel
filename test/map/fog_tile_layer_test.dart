import 'dart:math' as math;
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:drift/drift.dart' show ApplyInterceptor, QueryExecutor, QueryInterceptor;
import 'package:drift/native.dart';
import 'package:explore_journal/data/db/database.dart';
import 'package:explore_journal/models/models.dart';
import 'package:explore_journal/services/fog/fog_cells.dart';
import 'package:explore_journal/services/fog/fog_engine.dart';
import 'package:explore_journal/services/map/fog_tile_baker.dart';
import 'package:explore_journal/services/map/fog_tile_layer.dart';
import 'package:explore_journal/services/map/fog_tile_worker.dart';
import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter_map/flutter_map.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:latlong2/latlong.dart';

/// 打开后读库会失败，像恢复备份时库正在被换掉那样。
class _Flaky extends QueryInterceptor {
  bool broken = false;

  @override
  Future<List<Map<String, Object?>>> runSelect(
          QueryExecutor executor, String statement, List<Object?> args) =>
      broken
          ? Future.error(StateError('database is closed'))
          : super.runSelect(executor, statement, args);
}

/// 迷雾图层在真的地图里：盖得严、只重画该重画的、手指按着时不添乱、换样式不花屏。
void main() {
  const veil = Color(0x8C0B0B0B);
  const home = LatLng(30.6586, 104.0648);
  late Size size;
  late _Flaky flaky;
  late AppDb db;
  late FogEngine fog;
  late MapController map;
  late List<FogTileJob> jobs;
  final screen = GlobalKey();

  setUp(() {
    size = const Size(360, 480);
    flaky = _Flaky();
    db = AppDb.forTesting(NativeDatabase.memory().interceptWith(flaky));
    fog = FogEngine(db);
    map = MapController();
    FogTileWorker.onBake = (j) => jobs.add(j);
    jobs = [];
  });
  tearDown(() async {
    FogTileWorker.onBake = null;
    await db.close();
  });

  /// 以 [home] 为中心、东西各 [km] 公里的一条横线。点隔得太远不会连，所以半公里一个。
  Future<void> walk(WidgetTester t, double km, {int layer = 1, double dLat = 0}) =>
      t.runAsync(() => fog.revealPath([
            for (var x = -km; x < km; x += 0.5)
              (home.latitude + dLat, home.longitude + x / 96),
            (home.latitude + dLat, home.longitude + km / 96),
          ], layerId: layer));

  Future<void> show(
    WidgetTester t, {
    double zoom = 15,
    double rotation = 0,
    Color veil = veil,
    Map<int, Color> tints = const {},
    List<int> layers = const [1],
    Object? refresh,
    bool visible = true,
  }) async {
    t.view.devicePixelRatio = 1;
    t.view.physicalSize = size;
    addTearDown(t.view.reset);
    await t.pumpWidget(MaterialApp(
      home: TickerMode(
        enabled: visible,
        child: RepaintBoundary(
          key: screen,
          child: FlutterMap(
            mapController: map,
            options: MapOptions(
                initialCenter: home,
                initialZoom: zoom,
                initialRotation: rotation,
                backgroundColor: const Color(0x00000000)),
            children: [
              FogTileLayer(
                db: db,
                layerIds: layers,
                veil: veil,
                tints: tints,
                mapProvider: MapProvider.osm,
                refreshKey: refresh,
                changes: fog.changes,
              ),
            ],
          ),
        ),
      ),
    ));
  }

  /// 等后台画完：连着一阵子没有新活。
  Future<void> settle(WidgetTester t) async {
    for (var quiet = 0, seen = jobs.length; quiet < 12; quiet++) {
      await t.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 6)));
      await t.pump(const Duration(milliseconds: 20));
      if (jobs.length != seen) quiet = 0;
      seen = jobs.length;
    }
  }

  Future<ByteData> shot(WidgetTester t) async {
    final b = screen.currentContext!.findRenderObject() as RenderRepaintBoundary;
    return (await t.runAsync(() async {
      final img = await b.toImage();
      final d = await img.toByteData(format: ui.ImageByteFormat.rawRgba);
      img.dispose();
      return d!;
    }))!;
  }

  int alpha(ByteData d, num x, num y) =>
      d.getUint8((y.floor() * size.width.toInt() + x.floor()) * 4 + 3);
  int rgba(ByteData d, num x, num y) =>
      d.getUint32((y.floor() * size.width.toInt() + x.floor()) * 4);
  Set<int> colours(ByteData d) =>
      {for (var i = 0; i < d.lengthInBytes; i += 4) d.getUint32(i)};

  const full = 0x0606068C; // 整片的雾：预乘 RGBA

  testWidgets('一格都没走过：第一帧起整屏就是雾，放大缩小转动都没有缝', (t) async {
    await show(t);
    expect(colours(await shot(t)), {full}, reason: '第一帧');
    await settle(t);
    expect(colours(await shot(t)), {full});
    expect(jobs, isEmpty, reason: '没有数据的地方不用后台画');
    for (final (zoom, turn) in [(3.0, 0.0), (11.37, 0.0), (15.62, 33.0)]) {
      map.moveAndRotate(home, zoom, turn);
      await t.pump();
      expect(colours(await shot(t)), {full}, reason: '$zoom 级转 $turn°');
    }
  });

  testWidgets('走过的路露出底图，粗细均匀，瓦片交界处看不出来', (t) async {
    await walk(t, 5);
    await show(t, zoom: 15.37);
    await settle(t);
    final d = await shot(t);
    final mid = size.height / 2;
    expect(alpha(d, 180, mid), 0);
    expect(rgba(d, 180, 40), full);
    // 横线的每一列剖面都相同：两张瓦片之间既没有断口也没有叠深。
    List<int> column(int x) => [for (var y = 200; y < 280; y++) alpha(d, x, y)];
    final want = column(10);
    for (var x = 11; x < size.width; x++) {
      final got = column(x);
      for (var i = 0; i < want.length; i++) {
        expect(got[i], closeTo(want[i], 2), reason: '第 $x 列');
      }
    }
  });

  testWidgets('跳到很远的地方：第一帧先盖满雾，再露出那边的路', (t) async {
    await walk(t, 1);
    const far = LatLng(39.9087, 116.3975);
    await t.runAsync(() => fog.revealDisc(
        lat: far.latitude, lng: far.longitude, radiusMeters: 90, layerId: 1));
    await show(t);
    await settle(t);
    map.move(far, 15);
    await t.pump();
    expect(colours(await shot(t)), {full});
    await settle(t);
    final d = await shot(t);
    expect(alpha(d, 180, 240), 0);
    expect(rgba(d, 20, 20), full);
  });

  testWidgets('新录的一段只重画受影响的几张，画面立刻跟上', (t) async {
    await walk(t, 5);
    await show(t);
    await settle(t);
    expect(jobs, isNotEmpty);
    jobs.clear();
    // 往北 600 米的一小段。头一次碰到这个块，按整块算；再往后只算真正变了的几格。
    await walk(t, 0.05, dLat: 0.0055);
    await settle(t);
    expect(jobs, isNotEmpty);
    expect(jobs.length, lessThanOrEqualTo(4));
    jobs.clear();
    await walk(t, 0.12, dLat: 0.0055);
    await settle(t);
    expect(jobs.length, 1);
    final p = map.camera.latLngToScreenPoint(
        LatLng(home.latitude + 0.0055, home.longitude + 0.001));
    expect(alpha(await shot(t), p.x, p.y), 0);
  });

  testWidgets('手指按着时不为新录的点重画，松开再补；平移露出的新地方照画', (t) async {
    await walk(t, 9);
    await show(t);
    await settle(t);
    FogTileLayer.setGestureActive(true);
    jobs.clear();
    await walk(t, 0.05, dLat: 0.0055);
    await settle(t);
    expect(jobs, isEmpty);
    map.move(LatLng(home.latitude, home.longitude + 0.007), 15); // 163 像素
    await settle(t);
    expect(jobs, isNotEmpty);
    final p = map.camera.latLngToScreenPoint(
        LatLng(home.latitude + 0.0055, home.longitude));
    expect(rgba(await shot(t), p.x, p.y), full);
    FogTileLayer.setGestureActive(false);
    await settle(t);
    expect(alpha(await shot(t), p.x, p.y), 0);
  });

  testWidgets('缩放换级：新的画好之前先用旧的顶着，不闪回整片雾', (t) async {
    await walk(t, 9);
    await show(t, zoom: 15);
    await settle(t);
    for (final zoom in [15.8, 17.0, 14.2, 12.0]) {
      map.move(home, zoom);
      await t.pump();
      // 路就在屏幕正中这条横线上；缩到很小时只有两个像素宽，上下各看一个像素。
      bool clear(ByteData d, int x) =>
          [239, 240, 241].any((y) => alpha(d, x, y) < 60);
      final first = await shot(t);
      for (var x = 60; x < 300; x += 7) {
        expect(clear(first, x), isTrue, reason: '$zoom 级，第 $x 列');
      }
      await settle(t);
      expect(clear(await shot(t), 180), isTrue, reason: '$zoom 级画好之后');
    }
  });

  testWidgets('换颜色：整屏一起换，途中不会一块新一块旧', (t) async {
    await walk(t, 9);
    await show(t);
    await settle(t);
    await show(t, veil: const Color(0xA6FFFFFF));
    var changed = false;
    for (var i = 0; i < 200 && !changed; i++) {
      await t.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 2)));
      await t.pump(const Duration(milliseconds: 4));
      final d = await shot(t);
      final corners = {
        for (final (x, y) in [(5, 5), (350, 5), (5, 470), (350, 470), (180, 150)])
          rgba(d, x, y),
      };
      expect(corners.length, 1);
      expect(alpha(d, 180, 240), 0);
      changed = corners.single == 0xA6A6A6A6;
    }
    expect(changed, isTrue);
  });

  testWidgets('着色图层染色，其余图层只露底图；增删图层后重读', (t) async {
    await walk(t, 5);
    await walk(t, 5, layer: 2, dLat: 0.004);
    await show(t, layers: [1, 2], tints: {2: const Color(0xB3FF7043)});
    await settle(t);
    final p = map.camera.latLngToScreenPoint(
        LatLng(home.latitude + 0.004, home.longitude));
    var d = await shot(t);
    expect(alpha(d, 180, 240), 0);
    expect(rgba(d, p.x, p.y), 0xB34F2FB3);
    await show(t, layers: [1]);
    await settle(t);
    d = await shot(t);
    expect(alpha(d, 180, 240), 0);
    expect(rgba(d, p.x, p.y), full);
  });

  testWidgets('批量导入不逐条通知，靠 refreshKey 重读', (t) async {
    await show(t, refresh: 0);
    await settle(t);
    await t.runAsync(() => fog.mergeCells(
        FogCells()
          ..addDisc(FogEngine.lngToGlobalX(home.longitude),
              FogEngine.latToGlobalY(home.latitude), 8),
        1));
    await show(t, refresh: 1);
    await settle(t);
    expect(alpha(await shot(t), 180, 240), 0);
  });

  testWidgets('被别的页面盖住时不画，回来再补上', (t) async {
    await walk(t, 5);
    await show(t, visible: false);
    await settle(t);
    expect(jobs, isEmpty);
    await show(t);
    await settle(t);
    expect(alpha(await shot(t), 180, 240), 0);
  });

  testWidgets('转屏：看得到的路第一帧还在，多出来的地方先盖雾再补上', (t) async {
    await walk(t, 9);
    await show(t);
    await settle(t);
    size = const Size(1000, 360);
    await show(t);
    var d = await shot(t);
    expect(alpha(d, 500, 180), 0, reason: '中间的路不能先被雾盖掉');
    expect({for (var x = 0; x < 1000; x++) rgba(d, x, 40)}, {full});
    await settle(t);
    d = await shot(t);
    for (var x = 0; x < 1000; x += 9) {
      expect(alpha(d, x, 180), 0, reason: '第 $x 列');
    }
  });

  testWidgets('退到后台时照样录：后台不画，回到前台就补上', (t) async {
    await walk(t, 5);
    await show(t);
    await settle(t);
    jobs.clear();
    void go(List<AppLifecycleState> states) =>
        states.forEach(t.binding.handleAppLifecycleStateChanged);
    go([
      AppLifecycleState.inactive,
      AppLifecycleState.hidden,
      AppLifecycleState.paused,
    ]);
    await walk(t, 0.3, dLat: 0.0055);
    await settle(t);
    expect(jobs, isEmpty);
    go([
      AppLifecycleState.hidden,
      AppLifecycleState.inactive,
      AppLifecycleState.resumed,
    ]);
    await settle(t);
    final p = map.camera.latLngToScreenPoint(
        LatLng(home.latitude + 0.0055, home.longitude));
    expect(alpha(await shot(t), p.x, p.y), 0);
  });

  testWidgets('恢复成更早的备份后重走同一段，照样露出来', (t) async {
    await show(t, zoom: 17, refresh: 0);
    await walk(t, 0.1);
    await settle(t);
    expect(alpha(await shot(t), 180, 240), 0);
    await t.runAsync(() => db.delete(db.fogTiles).go());
    await show(t, zoom: 17, refresh: 1);
    await settle(t);
    expect(colours(await shot(t)), {full});
    await walk(t, 0.1);
    await settle(t);
    expect(alpha(await shot(t), 180, 240), 0);
  });

  testWidgets('读库失败一次：先盖着雾，地图一动就重读', (t) async {
    await walk(t, 5);
    flaky.broken = true;
    await show(t);
    await settle(t);
    expect(t.takeException(), isNull);
    expect(colours(await shot(t)), {full});
    flaky.broken = false;
    map.move(LatLng(home.latitude, home.longitude + 0.012), 15);
    await settle(t);
    expect(alpha(await shot(t), 180, 240), 0);
  });

  testWidgets('开了很远的路：攒下的瓦片有上限，每一帧不会越来越慢', (t) async {
    size = const Size(1368, 540);
    await walk(t, 1);
    await show(t, zoom: 16);
    await settle(t);
    Future<int> drive(double lat) async {
      final sw = Stopwatch()..start();
      for (var i = 0; i < 100; i++) {
        map.move(LatLng(lat, 100 + i * 0.006), 16);
        await t.pump();
      }
      return sw.elapsedMicroseconds;
    }

    await drive(20);
    final early = await drive(21);
    for (var i = 0; i < 25; i++) {
      await drive(22 + i * 0.2);
    }
    // 机器正忙时单次会偏大，看三次里最快的。
    final late = [for (var i = 0; i < 3; i++) await drive(45 + i * 0.2)];
    expect(late.reduce(math.min), lessThan(early * 2));
  });

  testWidgets('画到一半离开地图，不出错', (t) async {
    await walk(t, 9);
    await show(t);
    await t.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 15)));
    await t.pump();
    await t.pumpWidget(const SizedBox());
    await t.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 40)));
    await t.pump(const Duration(seconds: 1));
    expect(t.takeException(), isNull);
  });
}
