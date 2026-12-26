import 'dart:typed_data';

import 'package:drift/drift.dart' show Value;
import 'package:drift/native.dart';
import 'package:explore_journal/data/db/database.dart';
import 'package:explore_journal/services/fog/fog_engine.dart';
import 'package:explore_journal/services/heat/heat_loader.dart';
import 'package:explore_journal/services/heat/heat_source.dart';
import 'package:explore_journal/services/location/point_filter.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  late AppDb db;
  setUp(() => db = AppDb.forTesting(NativeDatabase.memory()));
  tearDown(() => db.close());

  final t0 = DateTime(2026, 9, 5, 8);
  Future<void> put(int sec, double north,
          {int layer = 1, double? accuracy, int flags = 0}) =>
      db.insertPoints([
        TrackPointsCompanion.insert(
            layerId: layer,
            lat: 30 + north / 111320,
            lng: 104,
            accuracy: Value(accuracy),
            flags: Value(flags),
            time: t0.add(Duration(seconds: sec)))
      ]);
  Future<HeatIndex> load(
          {List<int> layers = const [1],
          DateTime? from,
          DateTime? to,
          bool fog = false}) =>
      loadHeatIndex(db, layers, from: from, to: to, gcj02: false, fog: fog);

  test('地图上不画的点，热图也不画；没记录就是空的', () async {
    expect((await load(fog: true)).isEmpty, isTrue);
    await put(0, 0, accuracy: 6);
    await put(10, 400, accuracy: 300); // 基站定位
    await put(15, 20, flags: PointFlags.anomaly);
    await put(20, 60, accuracy: 8);
    expect((await load()).count, 1, reason: '只剩头尾两个点连成的一段');
  });

  test('断开的规则和地图一样：隔太久、另起一段的都不连', () async {
    await put(0, 0);
    await put(10, 20);
    await put(700, 40); // 隔了十一分半
    await put(710, 60, flags: PointFlags.segmentStart);
    await put(720, 80);
    final idx = await load();
    // 0–10 一段，700 落单，710–720 一段
    expect(idx.count, 3);
  });

  test('只读选中的图层和时间', () async {
    for (final layer in [1, 2]) {
      for (var i = 0; i < 5; i++) {
        await put(i * 10, i * 10.0, layer: layer);
      }
    }
    expect((await load()).count, 4);
    expect((await load(layers: [1, 2])).count, 8);
    expect(
        (await load(
                from: t0.add(const Duration(seconds: 10)),
                to: t0.add(const Duration(seconds: 30))))
            .count,
        2);
  });

  test('每秒一个点的记录隔四秒取一个：段数少了，走过的地方和步数一处不少', () async {
    for (var i = 0; i < 201; i++) {
      await put(i, i * 12.0);
    }
    final idx = await load();
    expect(idx.count, 50);
    var length = 0.0;
    for (var i = 0; i < idx.count; i++) {
      length += (idx.segs[i * 4 + 1] - idx.segs[i * 4 + 3]).abs();
    }
    final all = HeatIndex.latToWorldY(30) -
        HeatIndex.latToWorldY(30 + 2400 / 111320);
    expect(length / all, closeTo(1, 0.03));
    expect(idx.weights.reduce((a, b) => a + b), 200);
  });

  test('手机和车机一起录的一趟：只画一遍，两路之间不来回连', () async {
    Future<void> rec(int source, int every, double east) => db.insertPoints([
          for (var s = 0; s <= 600; s += every)
            TrackPointsCompanion.insert(
                layerId: 1,
                lat: 30 + s * 12 / 111320,
                lng: 104 + east / 96400,
                flags: Value(PointFlags.ofSource(source)),
                time: t0.add(Duration(seconds: s)))
        ]);
    await rec(99, 1, 0);
    final alone = await load();
    await rec(77, 1, 9);
    final both = await load();
    expect(both.count, alone.count);
    expect(both.weights, alone.weights);
    for (var i = 0; i < both.count; i++) {
      expect(both.segs[i * 4], both.segs[i * 4 + 2], reason: '正南正北的路');
    }

    // 不是同一趟的两路都要画。
    await db.insertPoints([
      for (var s = 0; s <= 600; s++)
        TrackPointsCompanion.insert(
            layerId: 1,
            lat: 31 + s * 5 / 111320,
            lng: 104,
            flags: Value(PointFlags.ofSource(55)),
            time: t0.add(Duration(seconds: s)))
    ]);
    expect((await load()).count, alone.count * 2);
  });

  test('同一趟进了两个图层：一起看只算走过一次，单看哪个都有', () async {
    Future<void> rec(int layer, int from, int to, {double north = 0}) async {
      for (var s = from; s <= to; s += 10) {
        await put(s, north + s * 10.0, layer: layer);
      }
    }

    for (final name in ['车机', '别人的']) {
      await db.insertLayer(TrackLayersCompanion.insert(
          name: name, colorValue: 0, createdAt: t0));
    }
    await rec(1, 0, 600);
    await rec(2, 60, 600);
    await rec(2, 7200, 7500); // 这趟只有第二个图层有
    expect((await load(layers: [1])).count, 60);
    expect((await load(layers: [2])).count, 54 + 30);
    expect((await load(layers: [1, 2])).count, 60 + 30);
    await rec(3, 0, 600, north: 5000); // 同一时刻在别处
    expect((await load(layers: [1, 2, 3])).count, 60 + 30 + 60);
  });

  test('没有轨迹的迷雾块按点亮了多少垫底', () async {
    Uint8List block(int bytes, {int fill = 0xFF}) =>
        Uint8List.fromList([for (var i = 0; i < 512; i++) i < bytes ? fill : 0]);
    for (final (i, bits) in [
      block(512), // 全亮
      block(20), // 160 格，五条街的一半
      block(16, fill: 0x0F), // 64 格，一条街
    ].indexed) {
      await db.into(db.fogTiles).insert(FogTilesCompanion.insert(
          tileX: 100 + i,
          tileY: 200,
          zoom: FogEngine.tileZoom,
          layerId: 1,
          bitmap: bits,
          updatedAt: t0));
    }
    final idx = await load(fog: true);
    expect(idx.kinds, everyElement(1));
    for (final (i, w) in [1.0, 0.5, 0.2].indexed) {
      expect(idx.weights[i], closeTo(w, 1e-6));
    }
    expect((await load()).isEmpty, isTrue);
  });
}
