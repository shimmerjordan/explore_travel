import 'dart:math' as math;
import 'dart:typed_data';

import '../../core/geo_math.dart' as geo;
import '../fog/fog_cells.dart';
import '../geo/coord_converter.dart';

/// 一条路画多粗 —— 全 App 唯一的一组数。地图迷雾、彩色图层、回放、热图、总结卡都
/// 从这里取，同一条路在哪里看都一样粗。
///
/// 数值量自世界迷雾 3.8 的官方截图：17 级时走廊总宽 44 个逻辑像素（5.5 格），随地图
/// 缩小而变细，但比地面慢一点点（12.6 级还有 6 格宽）；到约 1.8 个逻辑像素就不再变细，
/// 省级视图里细路仍然看得见。
abstract final class TrailWidth {
  /// 缩小后的半径下限，单位是屏幕上的逻辑像素。
  static const double minRadius = 0.9;

  /// 「最细…最粗」五档的倍率，下标即 `AppSettings.trailLevel`。
  static const List<double> levels = [0.6, 0.8, 1.0, 1.3, 1.6];

  /// [zoom] 级（可带小数）地图上，走廊的半径是多少逻辑像素。
  static double radiusAt(double zoom, {int level = 2}) =>
      math.max(minRadius, _scaled(zoom)) * levels[level];

  static double _scaled(num zoom) =>
      22 * math.pow(2.0, 0.97 * (zoom - 17)).toDouble();
}

/// 边缘从全清到全雾的过渡有多宽：官方截图里 10%–90% 这一段实测 0.65 格，换算成整段
/// 过渡就是 1.07 格。缩小后不再跟着变窄，留 1.2 个像素：再窄会出锯齿，再宽细路发糊。
const double _featherCells = 1.07, _minFeatherPx = 1.2;

/// 全球一条边有多少格的对数（2^22）。
const int _worldBits = 22;

/// 一片格子（或块）的范围，闭区间。
typedef FogRange = ({int x0, int y0, int x1, int y1});

/// 要画的一块像素窗口。
///
/// 像素坐标是全球统一的：([x], [y]) 是窗口左上角在 [zoom] 级整张世界图里的位置。
/// 覆盖度只由全球坐标决定，所以相邻窗口各画各的，拼起来与一次画完逐像素相同 ——
/// 地图瓦片没有接缝靠的就是这一点。
class FogWindow {
  final int zoom;

  /// 一个 256 逻辑像素的瓦片画成多少像素。
  final int tilePx;
  final int x, y, width, height;

  /// 走廊半径与边缘过渡宽度，单位像素。
  final double radius, feather;

  /// 底图是不是火星坐标（高德、谷歌中国）：是的话把格子挪到底图上对应的位置。
  final bool gcj02;

  FogWindow({
    required this.zoom,
    required this.tilePx,
    required this.x,
    required this.y,
    required this.width,
    required this.height,
    this.gcj02 = false,
    int level = 2,
    double magnify = 1,
  })  : radius = math.max(TrailWidth.minRadius / magnify,
                TrailWidth._scaled(zoom)) *
            TrailWidth.levels[level] *
            tilePx /
            256,
        feather = math.max(_minFeatherPx,
            _featherCells * math.pow(2.0, zoom - 14) * tilePx / 256);

  /// 地图瓦片 ([tx], [ty])，四周多画一个像素：放大上屏时要和邻居插值，少了这一圈，
  /// 瓦片交界处的边缘会断开一小截。
  ///
  /// [magnify] 是它上屏时会被放大几倍：粗细下限按屏幕算，不补偿的话，同一条细路在
  /// 两级缩放之间会忽粗忽细差一倍。
  FogWindow.tile(int zoom, int tx, int ty,
      {required int tilePx, int level = 2, double magnify = 1, bool gcj02 = false})
      : this(
          zoom: zoom,
          tilePx: tilePx,
          x: tx * tilePx - 1,
          y: ty * tilePx - 1,
          width: tilePx + 2,
          height: tilePx + 2,
          level: level,
          magnify: magnify,
          gcj02: gcj02,
        );

  /// 一个像素跨几格（放大时小于 1）。
  late final double cellsPerPx = math.pow(2.0, _worldBits - zoom) / tilePx;

  /// 每个小方块 2^[binShift] 格：不超过一个像素。缩小时一个像素盖很多格，把它们并成
  /// 一个方块再画，工作量只和像素数有关，和走过多少路无关。
  late final int binShift = _log2(math.max(1, cellsPerPx.floor()));

  /// 一个小方块在屏幕上占几个像素。
  late final double binPx = (1 << binShift) / cellsPerPx;

  /// 需要读进来的小方块，已经含了窗口外会影响到边缘的那一圈。
  late final FogRange bins = () {
    var x0 = x * cellsPerPx, x1 = (x + width) * cellsPerPx;
    var y0 = y * cellsPerPx, y1 = (y + height) * cellsPerPx;
    if (gcj02) (x0, y0, x1, y1) = _unshift(x0, y0, x1, y1);
    // 走廊伸得到的距离，加上平滑最多会挪动的 1.5 个方块，再加平滑要看的两圈邻居。
    final reach = ((radius + feather / 2) / binPx + 1.5).ceil() + 2;
    final size = 1 << binShift;
    final last = (FogCells.perAxis >> binShift) - 1;
    return (
      x0: math.max(0, (x0 / size).floor() - reach),
      y0: math.max(0, (y0 / size).floor() - reach),
      x1: math.min(last, (x1 / size).floor() + reach),
      y1: math.min(last, (y1 / size).floor() + reach),
    );
  }();

  /// 换算成格子：这以外的格子怎么变，都不影响这个窗口。
  late final FogRange cells = (
    x0: bins.x0 << binShift,
    y0: bins.y0 << binShift,
    x1: ((bins.x1 + 1) << binShift) - 1,
    y1: ((bins.y1 + 1) << binShift) - 1,
  );

  /// 换算成 64×64 的块：取数按块取。
  late final FogRange blocks = (
    x0: cells.x0 >> 6,
    y0: cells.y0 >> 6,
    x1: cells.x1 >> 6,
    y1: cells.y1 >> 6,
  );

  /// 底图坐标的窗口对应到真实坐标的哪一片。
  (double, double, double, double) _unshift(
      double x0, double y0, double x1, double y1) {
    var ax = double.infinity, ay = double.infinity;
    var bx = double.negativeInfinity, by = double.negativeInfinity;
    for (final cx in [x0, (x0 + x1) / 2, x1]) {
      for (final cy in [y0, (y0 + y1) / 2, y1]) {
        final p = CoordConverter.gcj02ToWgs84(
            geo.worldYToLat(cy / FogCells.perAxis),
            geo.worldXToLng(cx / FogCells.perAxis));
        final wx = geo.lngToWorldX(p.lng) * FogCells.perAxis;
        final wy = geo.latToWorldY(p.lat) * FogCells.perAxis;
        ax = math.min(ax, wx);
        ay = math.min(ay, wy);
        bx = math.max(bx, wx);
        by = math.max(by, wy);
      }
    }
    // 九个采样点之间偏移还会有几格起伏；范围大到跨国时，窗口角可能落在境外（没有
    // 偏移）而中间在境内，按最大偏移留足。
    final slack = zoom >= 10 ? 4.0 : 160.0;
    return (ax - slack, ay - slack, bx + slack, by + slack);
  }

  static int _log2(int v) {
    var n = 0;
    while (v > 1) {
      v >>= 1;
      n++;
    }
    return n;
  }
}

/// 一个 64×64 块交给栅格化的样子：[bits] 从 [at] 开始的 512 字节是位图，[thumb] 从
/// [thumbAt] 开始的 8 字节是 8×8 缩略图（每位代表 8×8 格里有没有亮的），位序相同。
typedef FogBlockVisitor = void Function(int blockX, int blockY,
    Uint8List? bits, int at, Uint8List thumb, int thumbAt);

/// 把格子画成走廊。
///
/// 数据里的路是一格宽的锯齿线，直接按「离格子中心多远」画，斜路的边缘会一鼓一鼓。
/// 世界迷雾的边缘平直得多，但交叉口内角仍是尖的（排除了整体模糊）。这里先把每个亮格
/// 挪到它与八邻亮格的重心、做两遍，锯齿就被拉直；再以挪过的位置为圆心画圆盘取并集。
/// 用官方截图里看得见原始格子的那几张标定过：线宽、羽化、边缘起伏都对得上。
///
/// 纯 Dart，不碰 dart:ui。草稿缓冲会复用，一个实例不能同时画两张。
class FogRaster {
  Int32List _grid = Int32List(0); // 方块位置 → 亮块编号（0 = 没亮），四周留一圈空
  Int32List _at = Int32List(0); // 亮块编号 → 方块位置
  Uint8List _around = Uint8List(0); // 九宫格里亮了几个
  Float32List _dx = Float32List(0), _dy = Float32List(0);
  Float32List _dx2 = Float32List(0), _dy2 = Float32List(0);
  int _lit = 0;

  int _binX0 = 0, _binY0 = 0, _cols = 0, _rows = 0, _stride = 0, _shift = 0;

  /// 画出 [w] 里每个像素被走廊盖住多少（0–255，按行）；一格都没有时返回 null。
  /// [visit] 要把 [FogWindow.blocks] 范围里的块逐个交出来，同一块可以交多次（并集）。
  Uint8List? render(FogWindow w,
      void Function(FogRange blocks, FogBlockVisitor visitor) visit) {
    final b = w.bins;
    if (b.x1 < b.x0 || b.y1 < b.y0) return null;
    _binX0 = b.x0;
    _binY0 = b.y0;
    _cols = b.x1 - b.x0 + 1;
    _rows = b.y1 - b.y0 + 1;
    _stride = _cols + 2;
    _shift = w.binShift;
    final slots = _stride * (_rows + 2);
    if (_grid.length < slots) {
      _grid = Int32List(slots);
      _at = Int32List(slots + 1);
      _around = Uint8List(slots + 1);
      _dx = Float32List(slots + 1);
      _dy = Float32List(slots + 1);
      _dx2 = Float32List(slots + 1);
      _dy2 = Float32List(slots + 1);
    }
    _lit = 0;
    try {
      visit(w.blocks, _addBlock);
      if (_lit == 0) return null;
      _straighten();
      return _paint(w);
    } finally {
      final grid = _grid, at = _at;
      for (var i = 1; i <= _lit; i++) {
        grid[at[i]] = 0;
      }
    }
  }

  /// 字节 b 的 8 格按 2^k 个一组并起来，剩下的位靠左排。
  static final List<Uint8List> _merge = [
    for (var k = 0; k < 3; k++)
      Uint8List.fromList([
        for (var b = 0; b < 256; b++)
          () {
            final group = 1 << k, mask = (1 << group) - 1;
            var out = 0;
            for (var i = 0; i < 8 >> k; i++) {
              if ((b >> (8 - group * (i + 1))) & mask != 0) out |= 0x80 >> i;
            }
            return out;
          }(),
      ]),
  ];

  void _addBlock(int blockX, int blockY, Uint8List? bits, int at,
      Uint8List thumb, int thumbAt) {
    final k = _shift;
    if (k >= 6) {
      // 整块不到一个方块：有亮格就算亮。
      var any = 0;
      for (var i = 0; i < 8; i++) {
        any |= thumb[thumbAt + i];
      }
      if (any != 0) _mark(blockX >> (k - 6), blockY >> (k - 6));
      return;
    }
    if (k >= 3) {
      final group = 1 << (k - 3);
      final merge = _merge[k - 3];
      final x0 = (blockX << 6) >> k, y0 = (blockY << 6) >> k;
      for (var r = 0; r < 8; r += group) {
        var b = 0;
        for (var i = 0; i < group; i++) {
          b |= thumb[thumbAt + r + i];
        }
        if (b != 0) _markBits(merge[b], x0, y0 + r ~/ group);
      }
      return;
    }
    final group = 1 << k;
    final merge = _merge[k];
    final perByte = 8 >> k;
    final x0 = (blockX << 6) >> k, y0 = (blockY << 6) >> k;
    for (var sy = 0; sy < 8; sy++) {
      final row = thumb[thumbAt + sy];
      if (row == 0) continue;
      final firstBin = y0 + ((sy << 3) >> k);
      if (firstBin > _binY0 + _rows || firstBin + perByte < _binY0) continue;
      for (var r = sy << 3; r < (sy << 3) + 8; r += group) {
        for (var col = 0; col < 8; col++) {
          if (row & (0x80 >> col) == 0) continue;
          var b = 0;
          for (var i = 0; i < group; i++) {
            b |= bits![at + ((r + i) << 3) + col];
          }
          if (b != 0) _markBits(merge[b], x0 + col * perByte, y0 + (r >> k));
        }
      }
    }
  }

  void _markBits(int bits, int x, int y) {
    for (var i = 0; bits != 0; i++, bits = (bits << 1) & 0xFF) {
      if (bits & 0x80 != 0) _mark(x + i, y);
    }
  }

  void _mark(int binX, int binY) {
    final x = binX - _binX0, y = binY - _binY0;
    if (x < 0 || y < 0 || x >= _cols || y >= _rows) return;
    final slot = (y + 1) * _stride + x + 1;
    if (_grid[slot] == 0) {
      _grid[slot] = ++_lit;
      _at[_lit] = slot;
    }
  }

  /// 每个亮块挪到九宫格亮块的重心，做两遍。八个邻居都亮的在片区内部，不需要挪。
  void _straighten() {
    final grid = _grid, at = _at, around = _around, s = _stride, n = _lit;
    final dx = _dx, dy = _dy, dx2 = _dx2, dy2 = _dy2;
    for (var i = 1; i <= n; i++) {
      final c = at[i];
      var count = 1, sx = 0, sy = 0;
      if (grid[c - s - 1] != 0) (count++, sx--, sy--);
      if (grid[c - s] != 0) (count++, sy--);
      if (grid[c - s + 1] != 0) (count++, sx++, sy--);
      if (grid[c - 1] != 0) (count++, sx--);
      if (grid[c + 1] != 0) (count++, sx++);
      if (grid[c + s - 1] != 0) (count++, sx--, sy++);
      if (grid[c + s] != 0) (count++, sy++);
      if (grid[c + s + 1] != 0) (count++, sx++, sy++);
      around[i] = count;
      dx[i] = sx / count;
      dy[i] = sy / count;
    }
    for (var i = 1; i <= n; i++) {
      if (around[i] == 9) continue;
      final c = at[i];
      var sx = 0.0, sy = 0.0;
      for (var oy = -1; oy <= 1; oy++) {
        for (var ox = -1; ox <= 1; ox++) {
          final j = grid[c + oy * s + ox];
          if (j == 0) continue;
          sx += ox + dx[j];
          sy += oy + dy[j];
        }
      }
      dx2[i] = sx / around[i];
      dy2[i] = sy / around[i];
    }
  }

  static const int _lutSize = 1024;
  final Uint8List _lut = Uint8List(_lutSize + 1);
  double _lutRadius = -1, _lutFeather = -1;

  /// 距离平方 → 覆盖度。
  void _prepareLut(double radius, double feather) {
    if (radius == _lutRadius && feather == _lutFeather) return;
    _lutRadius = radius;
    _lutFeather = feather;
    final outer = radius + feather / 2;
    for (var i = 0; i <= _lutSize; i++) {
      final d = math.sqrt(i / _lutSize) * outer;
      final t = ((outer - d) / feather).clamp(0.0, 1.0);
      _lut[i] = (t * t * (3 - 2 * t) * 255).round();
    }
  }

  Uint8List _paint(FogWindow w) {
    _prepareLut(w.radius, w.feather);
    final width = w.width, height = w.height;
    final out = Uint8List(width * height);
    final lut = _lut;
    final outer = w.radius + w.feather / 2, inner = w.radius - w.feather / 2;
    final outer2 = outer * outer;
    final inner2 = inner <= 0 ? -1.0 : inner * inner;
    final toLut = _lutSize / outer2;
    final cell = 1 << _shift;
    final px = w.binPx;
    final warp = w.gcj02
        ? _Warp(w.zoom, _binX0 << _shift, _binY0 << _shift,
            (_binX0 + _cols) << _shift, (_binY0 + _rows) << _shift)
        : null;
    final perCell = 1 / w.cellsPerPx;
    final at = _at, around = _around, dx = _dx2, dy = _dy2;

    for (var i = 1; i <= _lit; i++) {
      final slot = at[i];
      final by = slot ~/ _stride - 1, bx = slot - (by + 1) * _stride - 1;
      final inside = around[i] == 9;
      // 圆心（片区内部的方块取左上角），先是全球格坐标，再换成窗口里的像素。
      var cx = (_binX0 + bx + (inside ? 0.0 : 0.5 + dx[i])) * cell;
      var cy = (_binY0 + by + (inside ? 0.0 : 0.5 + dy[i])) * cell;
      if (warp != null) {
        warp.locate(cx, cy);
        cx += warp.x;
        cy += warp.y;
      }
      cx = cx * perCell - w.x;
      cy = cy * perCell - w.y;

      if (inside) {
        final x0 = math.max(0, cx.floor()), x1 = math.min(width, (cx + px).ceil());
        final y0 = math.max(0, cy.floor()), y1 = math.min(height, (cy + px).ceil());
        if (x0 >= x1) continue;
        for (var y = y0; y < y1; y++) {
          final row = y * width;
          for (var o = row + x0; o < row + x1; o++) {
            out[o] = 255;
          }
        }
        continue;
      }

      if (cx + outer <= 0 || cx - outer >= width) continue;
      final y0 = math.max(0, (cy - outer - 0.5).ceil());
      final y1 = math.min(height - 1, (cy + outer - 0.5).floor());
      for (var y = y0; y <= y1; y++) {
        final ry = y + 0.5 - cy;
        final ry2 = ry * ry;
        final reach = math.sqrt(math.max(0.0, outer2 - ry2));
        final x0 = math.max(0, (cx - reach - 0.5).ceil());
        final x1 = math.min(width - 1, (cx + reach - 0.5).floor());
        final row = y * width;
        // 中间一段离圆心够近，整段填满；只有两侧的过渡带要逐像素算。
        var solid0 = x1 + 1, solid1 = x1;
        if (inner2 > ry2) {
          final core = math.sqrt(inner2 - ry2);
          final a = math.max(x0, (cx - core - 0.5).ceil());
          final b = math.min(x1, (cx + core - 0.5).floor());
          if (a <= b) {
            solid0 = a;
            solid1 = b;
          }
        }
        for (var x = x0; x < solid0; x++) {
          final rx = x + 0.5 - cx;
          final v = lut[((rx * rx + ry2) * toLut).toInt()];
          if (v > out[row + x]) out[row + x] = v;
        }
        for (var o = row + solid0; o <= row + solid1; o++) {
          out[o] = 255;
        }
        for (var x = solid1 + 1; x <= x1; x++) {
          final rx = x + 0.5 - cx;
          final v = lut[((rx * rx + ry2) * toLut).toInt()];
          if (v > out[row + x]) out[row + x] = v;
        }
      }
    }
    return out;
  }
}

/// 火星坐标偏移（单位：格）。在全球对齐的网格点上精确算，中间双线性插值：偏移本身
/// 变化很缓，但每张瓦片只取一个常数的话，相邻瓦片的路会错开一个像素。
class _Warp {
  final int _bits, _x0, _y0, _cols;
  final Float64List _sx, _sy;

  /// [locate] 的结果。
  double x = 0, y = 0;

  _Warp._(this._bits, this._x0, this._y0, this._cols, this._sx, this._sy);

  factory _Warp(int zoom, int x0, int y0, int x1, int y1) {
    // 14 级以上网格不再加密：一个网格 2.4 km，插值误差不到 0.05 格。
    final int bits = _worldBits - math.min(zoom, 14);
    final gx0 = x0 >> bits, gy0 = y0 >> bits;
    final cols = (x1 >> bits) - gx0 + 2, rows = (y1 >> bits) - gy0 + 2;
    final sx = Float64List(cols * rows), sy = Float64List(cols * rows);
    for (var j = 0; j < rows; j++) {
      for (var i = 0; i < cols; i++) {
        final wx = ((gx0 + i) << bits) / FogCells.perAxis;
        final wy = ((gy0 + j) << bits) / FogCells.perAxis;
        final p =
            CoordConverter.wgs84ToGcj02(geo.worldYToLat(wy), geo.worldXToLng(wx));
        sx[j * cols + i] = (geo.lngToWorldX(p.lng) - wx) * FogCells.perAxis;
        sy[j * cols + i] = (geo.latToWorldY(p.lat) - wy) * FogCells.perAxis;
      }
    }
    return _Warp._(bits, gx0, gy0, cols, sx, sy);
  }

  void locate(double cx, double cy) {
    final size = 1 << _bits;
    final fx = cx / size - _x0, fy = cy / size - _y0;
    final i = fx.toInt(), j = fy.toInt();
    final tx = fx - i, ty = fy - j;
    final a = j * _cols + i, b = a + _cols;
    final w00 = (1 - tx) * (1 - ty), w10 = tx * (1 - ty);
    final w01 = (1 - tx) * ty, w11 = tx * ty;
    x = _sx[a] * w00 + _sx[a + 1] * w10 + _sx[b] * w01 + _sx[b + 1] * w11;
    y = _sy[a] * w00 + _sy[a + 1] * w10 + _sy[b] * w01 + _sy[b + 1] * w11;
  }
}
