import 'dart:typed_data';

import 'package:drift/drift.dart' hide isNull;
import 'package:drift/native.dart';
import 'package:explore_journal/data/db/database.dart';
import 'package:flutter_test/flutter_test.dart';

/// 图层合并、清空图层时，迷雾要跟着走：主键里带图层号，同一块两个图层都有时得把
/// 格子合到一起。
void main() {
  late AppDb db;
  late int a, b;
  final may = DateTime(2026, 5, 1), june = DateTime(2026, 6, 1);

  Uint8List lit(List<int> cells) {
    final bits = Uint8List(512);
    for (final c in cells) {
      bits[c >> 3] |= 0x80 >> (c & 7);
    }
    return bits;
  }

  Future<void> fog(int x, int layer, List<int> cells, DateTime at) =>
      db.batchUpsertFogTiles([
        FogTilesCompanion.insert(
            tileX: x,
            tileY: 7,
            zoom: 100,
            layerId: layer,
            bitmap: lit(cells),
            updatedAt: at),
      ]);

  String cellsOf(Uint8List bits) => [
        for (var c = 0; c < 4096; c++)
          if (bits[c >> 3] & (0x80 >> (c & 7)) != 0) c
      ].join(' ');

  /// 每一行迷雾：(块, 图层) → (亮着的格子, 更新时间)。
  Future<Map<(int, int), (String, DateTime)>> rows() async => {
        for (final t in await db.select(db.fogTiles).get())
          (t.tileX, t.layerId): (cellsOf(t.bitmap), t.updatedAt),
      };

  setUp(() async {
    db = AppDb.forTesting(NativeDatabase.memory());
    a = await db.insertLayer(
        TrackLayersCompanion.insert(name: 'A', colorValue: 1, createdAt: may));
    b = await db.insertLayer(
        TrackLayersCompanion.insert(name: 'B', colorValue: 2, createdAt: may));
    // 第 1 块两边都有，第 2 块只有 A，第 3 块只有 B。
    await fog(1, a, [3, 5], june);
    await fog(1, b, [5, 900], may);
    await fog(2, a, [8], may);
    await fog(3, b, [4095], may);
  });
  tearDown(() => db.close());

  test('合并图层：迷雾并进目标图层，重启不会冒出多余的图层', () async {
    await db.recordFogErase(3, 7, 100, a, lit([4095]), at: june);
    await db.recordFogErase(1, 7, 100, b, lit([77]), at: june);
    final before = DateTime.now().subtract(const Duration(seconds: 1));

    await db.mergeLayers([a], b);

    final now = await rows();
    expect(now.keys, unorderedEquals([(1, b), (2, b), (3, b)]));
    expect(now[(1, b)]!.$1, '3 5 900');
    expect(now[(2, b)]!.$1, '8');
    // 搬过来的算刚改过，才压得过别处更早的擦除；没动的那块时间不变。
    expect(now[(1, b)]!.$2.isAfter(before), isTrue);
    expect(now[(2, b)]!.$2.isAfter(before), isTrue);
    expect(now[(3, b)], ('4095', may));
    // A 里擦掉过的不能算到 B 头上；B 自己擦过的还算数。
    final erases = await db.allFogErases();
    expect([for (final e in erases) (e.tileX, e.layerId)], [(1, b)]);

    expect(await db.ensureLayersForContent(), 0);
    expect((await db.allLayers()).map((l) => l.id), isNot(contains(a)));
  });

  test('清空图层：几个图层在同一块都有迷雾也能归到默认图层', () async {
    await db.recordFogErase(9, 7, 100, a, lit([1]), at: june);
    await db.recordFogErase(9, 7, 100, b, lit([2]), at: may);

    final id = await db.resetContentToDefaultLayer();

    expect(await rows(), {
      (1, id): ('3 5 900', june),
      (2, id): ('8', may),
      (3, id): ('4095', may),
    });
    final erase = (await db.allFogErases()).single;
    expect((erase.layerId, cellsOf(erase.mask), erase.erasedAt), (id, '1 2', june));
  });
}
