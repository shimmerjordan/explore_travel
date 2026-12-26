import 'dart:math' as math;
import 'dart:typed_data';

import 'package:drift/drift.dart' show Value;
import 'package:drift/native.dart';
import 'package:explore_journal/data/db/database.dart';
import 'package:explore_journal/services/fog/fog_engine.dart';
import 'package:explore_journal/services/heat/globe_lights.dart';
import 'package:explore_journal/services/location/point_filter.dart';
import 'package:flutter_test/flutter_test.dart';

import '../support/fog_blocks.dart';

/// 地球上的光点：分格、亮度、转到哪儿。
void main() {
  /// 第 [i] 个光点在哪儿。
  (double, double) where(GlobeLights l, int i) {
    final [x, y, z] = l.xyz.sublist(i * 3, i * 3 + 3);
    return (
      math.asin(y) * 180 / math.pi,
      math.atan2(x, z) * 180 / math.pi,
    );
  }

  test('光点落在格子中间，离原来的地方不到两公里', () {
    for (final (lat, lng) in [
      (30.57, 104.07),
      (-33.86, 151.21),
      (64.15, -21.94),
      (0.0, 180.0),
      (89.99, -179.99)
    ]) {
      final l = GlobeLights.of({GlobeLights.cellAt(lat, lng): 1});
      final (a, b) = where(l, 0);
      expect(a, closeTo(lat, 0.0101));
      expect(math.cos((b - lng) * math.pi / 180), closeTo(1, 1e-6));
    }
  });

  test('越常去越亮，差几千倍也不会把别处比没了', () {
    final l = GlobeLights.of({1000: 1, 2000: 50, 3000: 5000});
    expect(l.heat[2], 1);
    expect(l.heat[0], inExclusiveRange(0.05, l.heat[1]));
    expect(l.heat[1], lessThan(1));
    expect(l.rgb[2], 0xFFF4D6);
    expect(l.rgb[0] >> 16, 0xFF);
  });

  test('太多时留下最亮的', () {
    final l = GlobeLights.of(
        {for (var i = 0; i < GlobeLights.max + 500; i++) i * 7: i + 1});
    expect(l.length, GlobeLights.max);
    final least = l.heat.reduce(math.min);
    expect(least, closeTo(math.log(502) / math.log(GlobeLights.max + 501), 1e-5));
  });

  test('正中间偏向常去的地方；分在日期变更线两边也不会转到非洲去', () {
    int at(double lat, double lng) => GlobeLights.cellAt(lat, lng);
    final (lat, lng) = GlobeLights.of({at(30, 104): 900, at(40, 116): 100}).center!;
    expect(lat, closeTo(31, 0.5));
    expect(lng, closeTo(105.1, 0.5));
    final (_, sea) = GlobeLights.of({at(0, 170): 1, at(0, -170): 1}).center!;
    expect(sea.abs(), closeTo(180, 0.1));
    expect(GlobeLights.of(const {}).center, isNull);
    expect(GlobeLights.of(const {}).length, 0);
  });

  test('从库里读：迷雾和轨迹都算，飞点和看不见的图层不算', () async {
    final db = AppDb.forTesting(NativeDatabase.memory());
    addTearDown(db.close);
    Future<int> layer(String name, {bool visible = true}) => db.insertLayer(
        TrackLayersCompanion.insert(
            name: name,
            colorValue: 0xFF26A69A,
            visible: Value(visible),
            createdAt: DateTime(2026)));
    final shown = await layer('看得见'), hidden = await layer('藏起来', visible: false);
    Future<void> walk(int layer, double lat, {int flags = 0}) =>
        db.insertPoints([
          for (var i = 0; i < 600; i++)
            TrackPointsCompanion.insert(
                layerId: layer,
                lat: lat,
                lng: 104.01,
                flags: Value(flags),
                time: DateTime(2026, 8, 1, 8).add(Duration(seconds: i)))
        ]);
    await walk(shown, 30.01);
    await walk(hidden, 40.01);
    await walk(shown, 50.01, flags: PointFlags.anomaly);
    final x = FogEngine.lngToGlobalX(120.01) ~/ 64;
    final y = FogEngine.latToGlobalY(20.01) ~/ 64;
    await FogEngine(db).importBlocks(layerId: shown, blocks: [
      (
        tileX: x ~/ 128,
        tileY: y ~/ 128,
        blockX: x % 128,
        blockY: y % 128,
        bitmap: Uint8List(512)..[0] = 0x0F,
      )
    ]);
    final l = await GlobeLights.load(db);
    final seen = {
      for (var i = 0; i < l.length; i++) where(l, i).$1.round(): l.heat[i]
    };
    expect(seen.keys, unorderedEquals([30, 20]));
    // 十分钟算一百格，迷雾那块只点亮了四格。
    expect(seen[30], 1);
    expect(seen[20], closeTo(math.log(5) / math.log(101), 1e-6));
  });
}
