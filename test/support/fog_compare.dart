import 'dart:typed_data';

import 'package:explore_journal/services/fog/fog_cells.dart';

/// 两份迷雾逐格相同（全黑的块与没有这个块算一样）。
bool sameCells(FogCells a, FogCells b) =>
    commonCells(a, b) == a.count && a.count == b.count;

/// 两份都亮着的格子数。
int commonCells(FogCells a, FogCells b) {
  final both = Uint8List(FogCells.blockBytes);
  var n = 0;
  for (final MapEntry(:key, value: bits) in a.blocks.entries) {
    final other = b.blocks[key];
    if (other == null) continue;
    for (var i = 0; i < both.length; i++) {
      both[i] = bits[i] & other[i];
    }
    n += FogCells.popcount(both);
  }
  return n;
}

/// 并集（不改动入参）。
FogCells unionOf(Iterable<FogCells> parts) {
  final out = FogCells();
  for (final part in parts) {
    for (final MapEntry(:key, value: bits) in part.blocks.entries) {
      out.addBlock(FogCells.blockXOf(key), FogCells.blockYOf(key), bits);
    }
  }
  return out;
}

/// 每个亮格向四周放宽一格（八邻）。
FogCells grownByOne(FogCells cells) {
  final out = FogCells();
  for (final (x, y) in litCells(cells)) {
    for (var dy = -1; dy <= 1; dy++) {
      for (var dx = -1; dx <= 1; dx++) {
        out.add(x + dx, y + dy);
      }
    }
  }
  return out;
}

/// 所有亮格的全局坐标。
Iterable<(int, int)> litCells(FogCells cells) sync* {
  for (final MapEntry(:key, value: bits) in cells.blocks.entries) {
    final x0 = FogCells.blockXOf(key) * 64, y0 = FogCells.blockYOf(key) * 64;
    for (var i = 0; i < 4096; i++) {
      if (bits[i >> 3] & (0x80 >> (i & 7)) != 0) {
        yield (x0 + (i & 63), y0 + (i >> 6));
      }
    }
  }
}

/// [got] 相对 [truth] 的查全、查准（容一格）。
({double recall, double precision}) matchWithinOne(
        FogCells truth, FogCells got) =>
    (
      recall: commonCells(truth, grownByOne(got)) / truth.count,
      precision: commonCells(got, grownByOne(truth)) / got.count,
    );
