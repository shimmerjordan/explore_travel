import 'dart:math' as math;
import 'dart:typed_data';

import 'package:drift/native.dart';
import 'package:explore_journal/data/db/database.dart';
import 'package:explore_journal/services/fog/fog_engine.dart';
import 'package:explore_journal/services/stats/explored_area.dart';
import 'package:flutter_test/flutter_test.dart';

/// 面积是等级、排行榜和足迹页的底子。拿最笨的办法（一格一格数）对一遍。
void main() {
  late AppDb db;
  setUp(() => db = AppDb.forTesting(NativeDatabase.memory()));
  tearDown(() => db.close());

  const w = FogEngine.bitmapWidth;

  /// 成都附近这一块的左上角。
  final x0 = FogEngine.lngToGlobalX(104) ~/ w;
  final y0 = FogEngine.latToGlobalY(30.6) ~/ w;

  FogTilesCompanion tile(int x, int y, int layer, Uint8List bits) =>
      FogTilesCompanion.insert(
          tileX: x,
          tileY: y,
          zoom: FogEngine.tileZoom,
          layerId: layer,
          bitmap: bits,
          updatedAt: DateTime(2026));

  double cellKm2(int y) {
    final lat = (FogEngine.globalYToLat(y * w) +
            FogEngine.globalYToLat((y + 1) * w)) /
        2;
    return math.pow(FogEngine.metersPerPixelAt(lat) / 1000, 2).toDouble();
  }

  test('几个图层叠在一起只算一遍，几个框都盖着的归最小的', () async {
    final rnd = math.Random(5);
    Uint8List some() => Uint8List.fromList(
        List.generate(FogEngine.bitmapBytes, (_) => rnd.nextInt(256)));
    final blocks = <(int, int, int), Uint8List>{
      for (var x = 0; x < 6; x++)
        for (var y = 0; y < 6; y++)
          for (final layer in [1, 2, 3])
            if (rnd.nextInt(3) > 0) (x0 + x, y0 + y, layer): some(),
    };
    await db.batchUpsertFogTiles([
      for (final e in blocks.entries)
        tile(e.key.$1, e.key.$2, e.key.$3, e.value)
    ]);

    // 大框盖住全部，小框从块的中间切过去，还有一个挨不着的。
    double lat(double y) => FogEngine.globalYToLat(((y0 + y) * w).round());
    double lng(double x) => FogEngine.globalXToLng(((x0 + x) * w).round());
    final boxes = [
      (minLat: 20.0, minLng: 100.0, maxLat: 40.0, maxLng: 110.0),
      (minLat: lat(4.3), minLng: lng(1.6), maxLat: lat(1.2), maxLng: lng(4.1)),
      (minLat: lat(3.1), minLng: lng(2.2), maxLat: lat(0.4), maxLng: lng(5.7)),
      (minLat: -10.0, minLng: 0.0, maxLat: 0.0, maxLng: 10.0),
    ];
    double size(GeoBox b) => (b.maxLat - b.minLat) * (b.maxLng - b.minLng);

    var total = 0.0;
    final share = List.filled(boxes.length, 0.0);
    for (var x = x0; x < x0 + 6; x++) {
      for (var y = y0; y < y0 + 6; y++) {
        for (var py = 0; py < w; py++) {
          for (var px = 0; px < w; px++) {
            // 图层 3 没有选上。
            if (![1, 2].any((l) => switch (blocks[(x, y, l)]) {
                  final bits? => FogEngine.isSet(bits, px, py),
                  null => false,
                })) {
              continue;
            }
            total += cellKm2(y);
            final at = (
              FogEngine.globalYToLat(y * w + py),
              FogEngine.globalXToLng(x * w + px)
            );
            int? best;
            for (final (i, b) in boxes.indexed) {
              if (at.$1 < b.minLat ||
                  at.$1 > b.maxLat ||
                  at.$2 < b.minLng ||
                  at.$2 > b.maxLng) {
                continue;
              }
              if (best == null || size(b) < size(boxes[best])) best = i;
            }
            if (best != null) share[best] += cellKm2(y);
          }
        }
      }
    }
    final got = await litArea(db, [1, 2], boxes: boxes);
    expect(got.total, closeTo(total, total * 1e-9));
    for (var i = 0; i < boxes.length; i++) {
      expect(got.boxes[i], closeTo(share[i], total * 1e-9), reason: '第 $i 个框');
    }
    expect(got.boxes.last, 0);
    expect(got.boxes.take(3).every((v) => v > 0), isTrue);
  });

  test('一页装不下时，正好隔在两页之间的同一块也只算一遍', () async {
    final full = Uint8List.fromList(List.filled(FogEngine.bitmapBytes, 255));
    // 三个图层都有这 1500 块，4500 行，第一页的末尾落在某一块的中间。
    await db.batchUpsertFogTiles([
      for (var i = 0; i < 1500; i++)
        for (final layer in [1, 2, 3]) tile(x0 + i, y0, layer, full)
    ]);
    final got = await litArea(db, [1, 2, 3]);
    expect(got.total, closeTo(1500 * w * w * cellKm2(y0), 1e-6));
  });

  test('没有图层、没有迷雾都是 0', () async {
    expect((await litArea(db, [])).total, 0);
    final none = await litArea(db, [1],
        boxes: [(minLat: 0, minLng: 0, maxLat: 1, maxLng: 1)]);
    expect((none.total, none.boxes.single), (0, 0));
  });
}
