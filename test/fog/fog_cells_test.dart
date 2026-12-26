import 'dart:math' as math;
import 'dart:typed_data';

import 'package:explore_journal/services/fog/fog_cells.dart';
import 'package:flutter_test/flutter_test.dart';

/// 集合里所有亮格的全局坐标。
Set<(int, int)> cellsOf(FogCells c) => {
      for (final e in c.blocks.entries)
        for (var i = 0; i < 4096; i++)
          if (e.value[i >> 3] & (0x80 >> (i & 7)) != 0)
            (
              FogCells.blockXOf(e.key) * 64 + (i & 63),
              FogCells.blockYOf(e.key) * 64 + (i >> 6),
            ),
    };

void main() {
  group('addLine', () {
    test('来回两个方向点亮同一组格子', () {
      final rnd = math.Random(7);
      for (var n = 0; n < 400; n++) {
        final x0 = 1000 + rnd.nextInt(300), y0 = 1000 + rnd.nextInt(300);
        final x1 = 1000 + rnd.nextInt(300), y1 = 1000 + rnd.nextInt(300);
        final a = FogCells()..addLine(x0, y0, x1, y1);
        final b = FogCells()..addLine(x1, y1, x0, y0);
        expect(cellsOf(a), cellsOf(b), reason: '($x0,$y0)-($x1,$y1)');
      }
    });

    test('一格宽：沿长轴每步恰好一格，八连通，含两个端点', () {
      final rnd = math.Random(11);
      for (var n = 0; n < 400; n++) {
        final x0 = 5000 + rnd.nextInt(400), y0 = 5000 + rnd.nextInt(400);
        final x1 = 5000 + rnd.nextInt(400), y1 = 5000 + rnd.nextInt(400);
        final got = cellsOf(FogCells()..addLine(x0, y0, x1, y1));
        final steps = math.max((x1 - x0).abs(), (y1 - y0).abs());
        expect(got.length, steps + 1);
        expect(got, containsAll([(x0, y0), (x1, y1)]));
        final horizontal = (x1 - x0).abs() >= (y1 - y0).abs();
        final path = got.toList()
          ..sort((a, b) =>
              horizontal ? a.$1.compareTo(b.$1) : a.$2.compareTo(b.$2));
        for (var i = 1; i < path.length; i++) {
          expect((path[i].$1 - path[i - 1].$1).abs(), lessThanOrEqualTo(1));
          expect((path[i].$2 - path[i - 1].$2).abs(), lessThanOrEqualTo(1));
        }
        // 每一格离理想直线不超过半格（长轴方向的投影误差）。
        for (final p in got) {
          final t = steps == 0
              ? 0.0
              : horizontal
                  ? (p.$1 - x0) / (x1 - x0)
                  : (p.$2 - y0) / (y1 - y0);
          final off = horizontal
              ? (p.$2 - (y0 + t * (y1 - y0))).abs()
              : (p.$1 - (x0 + t * (x1 - x0))).abs();
          expect(off, lessThanOrEqualTo(0.5 + 1e-9));
        }
      }
    });

    test('跨 ±180° 经线走短的一侧', () {
      const w = FogCells.perAxis;
      final got = cellsOf(FogCells()..addLine(w - 3, 2000, 4, 2003));
      expect(got.length, 8);
      expect(got.every((p) => p.$1 >= w - 3 || p.$1 <= 4), isTrue);
      expect(got, containsAll([(w - 3, 2000), (4, 2003), (0, 2001)]));
      expect(got, cellsOf(FogCells()..addLine(4, 2003, w - 3, 2000)));
    });

    test('起终点同格只亮一格；纬度越界的格子忽略', () {
      expect(cellsOf(FogCells()..addLine(9, 9, 9, 9)), {(9, 9)});
      final edge = cellsOf(FogCells()..addLine(100, -2, 100, 2));
      expect(edge, {(100, 0), (100, 1), (100, 2)});
    });
  });

  test('addDisc 是实心圆；半径 0 只亮一格', () {
    expect(cellsOf(FogCells()..addDisc(640, 640, 0)), {(640, 640)});
    final got = cellsOf(FogCells()..addDisc(640, 640, 5));
    for (var dy = -7; dy <= 7; dy++) {
      for (var dx = -7; dx <= 7; dx++) {
        expect(got.contains((640 + dx, 640 + dy)), dx * dx + dy * dy <= 25,
            reason: '$dx,$dy');
      }
    }
  });

  test('add / contains / count 与块键一致，跨块边界不串位', () {
    final c = FogCells();
    for (final p in [(63, 63), (64, 63), (63, 64), (64, 64)]) {
      c.add(p.$1, p.$2);
    }
    expect(c.blocks.length, 4);
    expect(c.count, 4);
    expect(c.contains(64, 64), isTrue);
    expect(c.contains(65, 64), isFalse);
    expect(c.contains(-1, 64), isFalse);
    expect(cellsOf(c), {(63, 63), (64, 63), (63, 64), (64, 64)});
  });

  test('densest：在足迹最密的那一片里，不在几处的正中间', () {
    expect(FogCells().densest, isNull);
    final c = FogCells()..addLine(3000000, 1500000, 3300000, 1800000);
    for (var i = 0; i < 12; i++) {
      c.addLine(3300000, 1800000 + i * 70, 3301000, 1800000 + i * 70);
    }
    final (x, y) = c.densest!;
    expect(x, inInclusiveRange(3299000, 3302000));
    expect(y, inInclusiveRange(1799000, 1802000));

    final one = FogCells()..add(100, 200);
    final (ox, oy) = one.densest!;
    expect((ox ~/ 64, oy ~/ 64), (100 ~/ 64, 200 ~/ 64));
  });

  test('keysByTile 按世界迷雾瓦片分组', () {
    final c = FogCells()
      ..add(8191, 8191)
      ..add(8192, 8191)
      ..add(8192, 8192)
      ..add(8193, 8192);
    final by = c.keysByTile();
    expect(by.keys.toSet(), {0, 1, 512 + 1});
    expect(by[513], [FogCells.keyOf(128, 128)]);
  });

  test('addBlock 取并集，不改动传入的位图', () {
    final src = Uint8List(512)..[0] = 0x80;
    final c = FogCells()
      ..add(1, 0)
      ..addBlock(0, 0, src);
    expect(cellsOf(c), {(0, 0), (1, 0)});
    expect(src[0], 0x80);
  });
}
