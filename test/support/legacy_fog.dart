import 'dart:io' show zlib;
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:explore_journal/core/geo_math.dart' as geo;
import 'package:explore_journal/services/fog/fog_cells.dart';
import 'package:explore_journal/services/fog/fog_merge.dart' show encodeFogTile;

/// 旧版本（0.1.x）往库里写「粗迷雾」的算法，原样保留作细化与迁移测试的夹具：
/// 每个定位点、每个导入的格子都撑成半径为画笔（米）的实心圆盘。
abstract final class LegacyFog {
  static const double defaultPen = 50;

  static double _mpp(double lat) =>
      40075016.686 * math.cos(lat * math.pi / 180.0) / FogCells.perAxis;

  static int _gx(double lng) => (geo.lngToWorldX(lng) * FogCells.perAxis)
      .floor()
      .clamp(0, FogCells.perAxis - 1);
  static int _gy(double lat) => (geo.latToWorldY(lat) * FogCells.perAxis)
      .floor()
      .clamp(0, FogCells.perAxis - 1);

  /// 导入世界迷雾：每个亮格按所在块中心纬度算出的半径撑成圆盘。
  static FogCells expand(FogCells thin, {double pen = defaultPen}) {
    final out = FogCells();
    final halves = <int, Int32List>{};
    for (final MapEntry(:key, value: bits) in thin.blocks.entries) {
      final gx0 = FogCells.blockXOf(key) * 64, gy0 = FogCells.blockYOf(key) * 64;
      final lat = geo.worldYToLat((gy0 + 32) / FogCells.perAxis);
      final r = (pen / _mpp(lat)).ceil().clamp(1, 32);
      final half = halves[r] ??= Int32List.fromList([
        for (var dy = 0; dy <= r; dy++)
          math.sqrt((r * r - dy * dy).toDouble()).floor()
      ]);
      for (var i = 0; i < 4096; i++) {
        if (bits[i >> 3] & (0x80 >> (i & 7)) == 0) continue;
        final gx = gx0 + (i & 63), gy = gy0 + (i >> 6);
        for (var dy = -r; dy <= r; dy++) {
          final y = gy + dy;
          if (y < 0 || y >= FogCells.perAxis) continue;
          final h = half[dy.abs()];
          _fillRun(out, gx - h, gx + h, y);
        }
      }
    }
    return out;
  }

  /// 旧版写出来的瓦片文件：块尾的 3 字节留成 0。
  static Uint8List file(int tileId, FogCells cells) {
    final raw = Uint8List.fromList(zlib.decode(encodeFogTile(tileId, cells)));
    for (var at = 32768 + 512; at < raw.length; at += 515) {
      raw.fillRange(at, at + 3, 0);
    }
    return Uint8List.fromList(zlib.encode(raw));
  }

  static void _fillRun(FogCells out, int x0, int x1, int y) {
    var x = math.max(0, x0);
    final end = math.min(FogCells.perAxis - 1, x1);
    while (x <= end) {
      final key = FogCells.keyOf(x >> 6, y >> 6);
      final block = out.blocks[key] ??= Uint8List(FogCells.blockBytes);
      final row = (y & 63) << 3;
      final stop = math.min(end, x | 63);
      for (; x <= stop; x++) {
        block[row | ((x & 63) >> 3)] |= 0x80 >> (x & 7);
      }
    }
  }

  static void revealPoint(FogCells out, double lat, double lng,
          {double pen = defaultPen}) =>
      out.addDisc(_gx(lng), _gy(lat), (pen / _mpp(lat)).ceil());

  static void revealLine(
      FogCells out, double lat0, double lng0, double lat1, double lng1,
      {double pen = defaultPen}) {
    final x0 = _gx(lng0), y0 = _gy(lat0), x1 = _gx(lng1), y1 = _gy(lat1);
    final r = (pen / _mpp((lat0 + lat1) / 2)).ceil().clamp(1, 1 << 20);
    final steps = math
        .sqrt(math.pow(x1 - x0, 2) + math.pow(y1 - y0, 2))
        .ceil()
        .clamp(1, 8192);
    for (var s = 0; s <= steps; s++) {
      final t = s / steps;
      out.addDisc(
          (x0 + (x1 - x0) * t).round(), (y0 + (y1 - y0) * t).round(), r);
    }
  }

  /// 录制：相邻两点相距 ≤ max(5×画笔, 30 m) 且间隔 ≤ 30 秒才连成走廊，否则只画圆盘。
  static void record(
      FogCells out, Iterable<({double lat, double lng, int tMs})> fixes,
      {double pen = defaultPen}) {
    ({double lat, double lng, int tMs})? last;
    for (final p in fixes) {
      var chained = false;
      if (last != null) {
        final gap = geo.haversineMeters(last.lat, last.lng, p.lat, p.lng);
        final age = p.tMs - last.tMs;
        if (gap > 0.5 &&
            gap <= math.max(pen * 5, 30.0) &&
            age >= 0 &&
            age <= 30000) {
          revealLine(out, last.lat, last.lng, p.lat, p.lng, pen: pen);
          chained = true;
        }
      }
      if (!chained) revealPoint(out, p.lat, p.lng, pen: pen);
      last = p;
    }
  }
}
