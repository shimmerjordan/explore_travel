import 'dart:math' as math;

import 'package:drift/drift.dart' show Value;
import 'package:drift/native.dart';
import 'package:explore_journal/core/geo_math.dart';
import 'package:explore_journal/data/db/database.dart';
import 'package:explore_journal/services/geo/coord_converter.dart';
import 'package:explore_journal/services/heat/heat_loader.dart';
import 'package:explore_journal/services/location/point_filter.dart';
import 'package:explore_journal/services/location/track_link.dart';
import 'package:explore_journal/services/playback/replay_source.dart';
import 'package:explore_journal/services/stats/record_spans.dart';
import 'package:flutter_test/flutter_test.dart';

/// 从库里读出「有哪几次记录」和「一次记录怎么放」。
void main() {
  final t0 = DateTime(2026, 8, 1, 8);
  late AppDb db;
  setUp(() => db = AppDb.forTesting(NativeDatabase.memory()));
  tearDown(() => db.close());

  TrackPointsCompanion pt(Duration at, double lat, double lng,
          {int layer = 1, int flags = 0, double? accuracy}) =>
      TrackPointsCompanion.insert(
          lat: lat,
          lng: lng,
          time: t0.add(at),
          layerId: layer,
          flags: Value(flags),
          accuracy: Value(accuracy));

  /// 每秒一个点，往北走 [n] 步，每步约 11 米。
  List<TrackPointsCompanion> walk(Duration from, int n,
          {int layer = 1, double lat = 30, double lng = 104}) =>
      [
        for (var i = 0; i < n; i++)
          pt(from + Duration(seconds: i), lat + i * 1e-4, lng, layer: layer)
      ];

  Future<int> layer(String name) => db.insertLayer(TrackLayersCompanion.insert(
      name: name, colorValue: 0xFF26A69A, createdAt: t0));

  /// 老办法：点全读出来，按十分钟断开。跳着找的结果必须和它一样。
  Future<List<RecordSpan>> spansBySplitting() async {
    final out = <RecordSpan>[];
    for (final l in await db.allLayers()) {
      final pts = await db.pointsForLayer(l.id)
        ..sort((a, b) => a.time.compareTo(b.time));
      var from = 0;
      for (var i = 1; i <= pts.length; i++) {
        if (i < pts.length &&
            pts[i].time.difference(pts[i - 1].time).inSeconds <=
                TrackLink.maxPauseSec) {
          continue;
        }
        final part = pts.sublist(from, i);
        final good = part
            .where((p) => TrackLink.drawable(flags: p.flags, accuracy: p.accuracy));
        if (good.length >= 10) {
          out.add(RecordSpan(l.id, part.first.time, part.last.time));
        }
        from = i;
      }
    }
    return out..sort((a, b) => b.start.compareTo(a.start));
  }

  test('列记录：随机的断断续续，和逐点切开的结果一样', () async {
    final a = await layer('甲'), b = await layer('乙');
    final rnd = math.Random(3);
    for (final id in [a, b]) {
      var at = 0;
      final rows = <TrackPointsCompanion>[];
      for (var i = 0; i < 3000; i++) {
        at += switch (rnd.nextInt(40)) {
          0 => 600, // 刚好十分钟，还算同一次
          1 => 601,
          2 => rnd.nextInt(20000),
          _ => rnd.nextInt(90),
        };
        rows.add(pt(Duration(seconds: at), 30 + i * 1e-5, 104,
            layer: id,
            flags: rnd.nextInt(8) == 0 ? PointFlags.anomaly : 0,
            accuracy: rnd.nextInt(8) == 0 ? 400 : 10));
      }
      await db.insertPoints(rows);
    }
    final spans = await recordedSpans(db);
    expect(spans.length, greaterThan(100));
    expect(spans.map((s) => s.layerId).toSet(), {a, b});
    expect(spans, await spansBySplitting());
  });

  test('里程：和逐点相加一样，飞出去的点不算', () async {
    final id = await layer('甲');
    await db.insertPoints([
      ...walk(Duration.zero, 100, layer: id),
      pt(const Duration(seconds: 50), 31, 105, layer: id, flags: PointFlags.anomaly),
      pt(const Duration(seconds: 60), 31, 105, layer: id, accuracy: 900),
    ]);
    final spans = await recordedSpans(db);
    final one = haversineMeters(30, 104, 30 + 99e-4, 104);
    expect((await measureSpans(db, spans)).single, closeTo(one, 0.01));
    expect((await loadReplay(db, spans, gcj: false)).meters, closeTo(one, 0.01));
  });

  test('定位突然跳到别处的那一下不算里程', () async {
    final id = await layer('甲');
    await db.insertPoints([
      ...walk(Duration.zero, 60, layer: id, lat: 39),
      ...walk(const Duration(minutes: 2), 60, layer: id),
    ]);
    final spans = await recordedSpans(db);
    final walked = haversineMeters(39, 104, 39 + 59e-4, 104) +
        haversineMeters(30, 104, 30 + 59e-4, 104);
    expect((await measureSpans(db, spans)).single, closeTo(walked, 0.01));
    expect((await loadReplay(db, spans, gcj: false)).meters,
        closeTo(walked, 0.01));
  });

  test('刚开始录时先报了几下几千公里外的老地方：不放进来，镜头照样对着走的路', () async {
    final id = await layer('甲');
    await db.insertPoints([
      for (var s = 0; s < 60; s += 20) pt(Duration(seconds: s), 39.2, -123, layer: id),
      ...walk(const Duration(minutes: 1), 60, layer: id),
      // 中途又冒出来一个，正好没被认出来
      pt(const Duration(seconds: 121), 39.2, -123, layer: id),
      ...walk(const Duration(seconds: 122), 60, layer: id, lat: 30 + 60e-4),
    ]);
    final r = await loadReplay(db, await recordedSpans(db), gcj: false);
    expect(r.points.map((p) => p.longitude).toSet(), {104.0});
    expect(r.timeline.total, const Duration(seconds: 118));

    // 整段都在那儿没动过的话，它就是那次记录。
    await db.delete(db.trackPoints).go();
    await db.insertPoints([
      for (var s = 0; s < 600; s += 20) pt(Duration(seconds: s), 39.2, -123, layer: id)
    ]);
    final still = await loadReplay(db, await recordedSpans(db), gcj: false);
    expect(still.points, isNotEmpty);
  });

  test('断开的地方和地图上一样：隔太远不连线，时间轴也不在那儿干等', () async {
    final id = await layer('甲');
    await db.insertPoints([
      ...walk(Duration.zero, 60, layer: id),
      // 进隧道五分钟，出来已经在五公里外
      ...walk(const Duration(minutes: 6), 60, layer: id, lat: 30.05),
    ]);
    final r = await loadReplay(db, await recordedSpans(db), gcj: false);
    expect(r.own.single.runs, hasLength(2));
    expect(r.timeline.segments, hasLength(2));
    expect(r.timeline.total, const Duration(seconds: 118));
    // 信号断掉的那会儿线头停在进隧道的地方
    final inTunnel = t0.add(const Duration(minutes: 3)).millisecondsSinceEpoch;
    expect(r.own.single.headAt(inTunnel)!.latitude, closeTo(30 + 59e-4, 1e-9));
  });

  test('断开标在一个误差太大、画不了的点上，也照样断开', () async {
    final id = await layer('甲');
    await db.insertPoints([
      ...walk(Duration.zero, 20, layer: id),
      pt(const Duration(seconds: 60), 30.004, 104,
          layer: id, flags: PointFlags.segmentStart, accuracy: 400),
      ...walk(const Duration(seconds: 61), 20, layer: id, lat: 30.01),
    ]);
    final r = await loadReplay(db, await recordedSpans(db), gcj: false);
    expect(r.own.single.runs, hasLength(2));
  });

  test('坐船、坐飞机过 180 度经线：不会有一条线横穿整张图', () async {
    final id = await layer('甲');
    await db.insertPoints([
      for (var i = 0; i < 40; i++)
        pt(Duration(seconds: i * 5), -17, i < 20 ? 179.98 + i * 1e-3 : -180 + (i - 20) * 1e-3,
            layer: id),
    ]);
    final r = await loadReplay(db, await recordedSpans(db), gcj: false);
    for (final run in r.own.single.runs) {
      for (var i = 1; i < run.points.length; i++) {
        expect((run.points[i].longitude - run.points[i - 1].longitude).abs(),
            lessThan(1));
      }
    }
    final heat = await loadHeatIndex(db, [id], gcj02: false, fog: false);
    for (var i = 0; i < heat.segs.length; i += 4) {
      expect((heat.segs[i] - heat.segs[i + 2]).abs(), lessThan(0.01));
    }
  });

  group('手机和车机都在录、同步后混在一个图层里', () {
    const car = 99, phone = 77;

    /// 从第 [from] 秒起每 [every] 秒一个点往北开，[east] 是偏东多少度。
    Future<void> rec(int layer, int device, int from, int to,
            {int every = 1, double east = 0, double speed = 1e-4}) =>
        db.insertPoints([
          for (var s = from; s <= to; s += every)
            pt(Duration(seconds: s), 30 + s * speed, 104 + east,
                layer: layer, flags: PointFlags.ofSource(device))
        ]);

    test('一起录的：只有一个点在走，线不来回折，里程不翻倍', () async {
      final id = await layer('甲');
      await rec(id, car, 0, 900);
      await rec(id, phone, 1, 899, every: 2, east: 8e-5);
      final spans = await recordedSpans(db);
      final r = await loadReplay(db, spans, gcj: false);
      expect(r.own.single.runs.single.points, hasLength(2));
      final one = haversineMeters(30, 104, 30.09, 104);
      expect(r.meters, closeTo(one, 1));
      expect(await measureSpans(db, spans), [closeTo(one, 1)]);
    });

    test('一台录完另一台接着录：还是一个点一路走到底', () async {
      final id = await layer('甲');
      await rec(id, phone, 0, 600);
      await rec(id, car, 300, 1500, east: 8e-5);
      final r = await loadReplay(db, await recordedSpans(db), gcj: false);
      expect(r.own, hasLength(1));
      expect(r.meters, closeTo(haversineMeters(30, 104, 30.15, 104), 30));
      expect(r.timeline.total.inSeconds, closeTo(1500, 5));
    });

    test('手机搁在家里、车开出去了：各是各的', () async {
      final id = await layer('甲');
      await rec(id, car, 0, 900);
      await rec(id, phone, 0, 900, every: 60, east: -0.1, speed: 0);
      final r = await loadReplay(db, await recordedSpans(db), gcj: false);
      expect(r.own, hasLength(2));
      expect(r.meters, closeTo(haversineMeters(30, 104, 30.09, 104), 1));
      final half = t0.add(const Duration(minutes: 7)).millisecondsSinceEpoch;
      expect(r.own.map((t) => t.headAt(half)!.longitude),
          unorderedEquals([104, closeTo(103.9, 1e-9)]));
    });
  });

  group('手机和车机各记各的图层', () {
    late int phone, car;
    setUp(() async {
      phone = await layer('手机');
      car = await layer('车机');
    });

    /// 第 [from] 分钟起每 [every] 秒一个点往北开，[north] 是出发的纬度。
    Future<void> rec(int layer, int from, int to,
            {int every = 5, double north = 30}) =>
        db.insertPoints([
          for (var s = from * 60; s <= to * 60; s += every)
            pt(Duration(seconds: s), north + s * 1e-4, 104, layer: layer)
        ]);

    Future<List<int>> listed() async => [
          for (final s in await distinctSpans(db, await recordedSpans(db)))
            s.layerId
        ];

    test('同一趟只列一次，留录得久的那份', () async {
      await rec(phone, 0, 40, every: 30);
      await rec(car, 3, 44);
      expect(await listed(), [car]);
      // 导进来又留了一份，一模一样
      await rec(await layer('导入'), 3, 44);
      expect(await listed(), [car]);
    });

    test('偶尔一处定位飘了，还认得出是同一趟', () async {
      await rec(phone, 0, 40);
      await rec(car, 0, 38);
      await db.insertPoints(
          [pt(const Duration(minutes: 19, seconds: 1), 31, 105, layer: car)]);
      expect(await listed(), [phone]);
    });

    test('同一时刻在两个地方、一台走了另一台没录到的一大段：都列', () async {
      await rec(phone, 0, 40);
      await rec(car, 0, 38, north: 30.05);
      expect(await listed(), unorderedEquals([phone, car]));

      await db.delete(db.trackPoints).go();
      await rec(phone, 0, 40);
      await rec(car, 20, 70);
      expect(await listed(), unorderedEquals([phone, car]));
    });
  });

  test('停车那段直接跳过，说得出跳了多久；红灯不算', () async {
    final id = await layer('甲');
    final jitter = math.Random(1);
    await db.insertPoints([
      ...walk(Duration.zero, 300, layer: id),
      // 停 1 小时 20 分，每两分钟一个点，来回飘十来米
      for (var m = 0; m < 80; m += 2)
        pt(Duration(minutes: 5 + m), 30 + 299e-4 + jitter.nextDouble() * 1e-4,
            104,
            layer: id),
      ...walk(const Duration(minutes: 85), 200, layer: id, lat: 30 + 299e-4),
      // 等 90 秒红灯
      ...walk(const Duration(minutes: 85, seconds: 290), 200,
          layer: id, lat: 30 + 499e-4),
    ]);
    final r = await loadReplay(db, await recordedSpans(db), gcj: false);
    expect(r.timeline.segments, hasLength(2));
    expect(r.timeline.total, lessThan(const Duration(minutes: 14)));
    final first = r.timeline.segments.first;
    final after = r.timeline.locate(
        Duration(milliseconds: first.$2 - first.$1 + 1000));
    expect(after.since, const Duration(seconds: 1));
    expect(Duration(milliseconds: after.skipped).inMinutes, 80);
    // 停车前后还是同一条线
    expect(r.own.single.runs, hasLength(1));
    expect([r.hourly[8], r.hourly[9]], [300, 199 + 199],
        reason: '停车时来回飘的、等红灯的，都不算在走');
  });

  test('有的软件给整条路写同一个时刻：放得了，不出错', () async {
    final id = await layer('甲');
    await db.insertPoints(
        [for (var i = 0; i < 12; i++) pt(Duration.zero, 30 + i * 1e-4, 104, layer: id)]);
    final r = await loadReplay(db, await recordedSpans(db), gcj: false);
    expect(r.timeline.total, const Duration(seconds: 1));
    final at = r.timeline.locate(Duration.zero).at;
    expect(r.own.single.headAt(at)!.latitude, closeTo(30.0011, 1e-9));
  });

  test('从头到尾没挪窝的记录也放得了', () async {
    final id = await layer('甲');
    await db.insertPoints([
      for (var m = 0; m < 60; m += 2) pt(Duration(minutes: m), 30, 104, layer: id)
    ]);
    final r = await loadReplay(db, await recordedSpans(db), gcj: false);
    expect(r.timeline.total, const Duration(minutes: 58));
  });

  test('抽稀：点少了一大截，线形偏不到两米，按时间插出来的位置也对得上', () async {
    final id = await layer('甲');
    final rnd = math.Random(5);
    var lat = 30.0, lng = 104.0, dir = 0.0;
    final raw = <TrackPointsCompanion>[];
    for (var i = 0; i < 6000; i++) {
      // 每隔几分钟等一次红灯
      final v = i % 400 < 60 ? 0.0 : 12.0;
      if (rnd.nextInt(90) == 0) dir += rnd.nextDouble() - .5;
      lat += v * math.cos(dir) / 111320;
      lng += v * math.sin(dir) / 111320 / math.cos(lat * math.pi / 180);
      raw.add(pt(Duration(seconds: i), lat, lng, layer: id));
    }
    await db.insertPoints(raw);
    final r = await loadReplay(db, await recordedSpans(db), gcj: false);
    final run = r.own.single.runs.single;
    expect(run.points.length, lessThan(600));
    for (final p in raw) {
      final head = run.headAt(p.time.value.millisecondsSinceEpoch);
      expect(
          haversineMeters(
              p.lat.value, p.lng.value, head.latitude, head.longitude),
          lessThan(31));
    }
  });

  test('合起来的记录再多，要画的点也不超过两万个', () async {
    final id = await layer('甲');
    final rnd = math.Random(5);
    await db.insertPoints([
      for (var trip = 0; trip < 60; trip++)
        for (var i = 0; i < 1000; i++)
          pt(Duration(hours: trip, seconds: i), 30 + trip * .01 + i * 1e-4,
              104 + rnd.nextDouble() * 1e-3,
              layer: id)
    ]);
    final r = await loadReplay(db, await recordedSpans(db), gcj: false);
    expect(r.own, hasLength(60));
    expect(r.points.length, inInclusiveRange(2000, 20000));
  });

  test('队友在那段时间走过的路一起读出来，底图偏移也跟着', () async {
    final id = await layer('甲');
    await db.insertPoints(walk(Duration.zero, 60, layer: id));
    await db.batch((b) => b.insertAll(db.peerLocations, [
          for (var i = 0; i < 30; i++)
            PeerLocationsCompanion.insert(
                peerId: 'p1',
                peerName: const Value('小周'),
                lat: 30 + i * 1e-4,
                lng: 104.001,
                time: t0.add(Duration(seconds: i))),
          PeerLocationsCompanion.insert(
              peerId: 'p1',
              lat: 30,
              lng: 104,
              time: t0.add(const Duration(days: 1))),
        ]));
    final r = await loadReplay(db, await recordedSpans(db), gcj: true);
    expect(r.peers.single.name, '小周');
    final shifted = CoordConverter.wgs84ToGcj02(30, 104.001);
    expect(r.peers.single.runs.single.points.first.latitude, shifted.lat);
    expect(r.peers.single.runs.single.points.first.longitude, shifted.lng);
  });
}
