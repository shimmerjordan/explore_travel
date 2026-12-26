import 'dart:math' as math;
import 'dart:typed_data';

/// 一组迷雾格子：稀疏存放，每个 64×64 的块一张 512 字节位图（位序与世界迷雾相同，
/// 行优先、每字节高位在左）。
///
/// 「把几何变成格子」的代码全部在这里。录制、轨迹文件导入、旧迷雾重建、手动补画都
/// 走同一份栅格化，所以同一段路不管从哪条路进来，点亮的格子逐位相同 —— 导入的、
/// 导出再导入的、自己录的，显示效果一致靠的就是这一点。
///
/// 纯 Dart、无 IO，可以整个丢进后台 isolate。
class FogCells {
  /// 每轴的格子总数（2^22，赤道处一格约 9.55 m）。
  static const int perAxis = 1 << 22;

  /// 每个块的边长（格）与字节数。
  static const int blockSize = 64;
  static const int blockBytes = blockSize * blockSize ~/ 8;

  /// 每个世界迷雾瓦片的边长（块）。
  static const int tileBlocks = 128;

  /// 块键 → 位图。块坐标是全局的（0..65535），见 [keyOf]。
  final Map<int, Uint8List> blocks = {};

  int _lastKey = -1;
  Uint8List? _lastBits;

  static int keyOf(int blockX, int blockY) => (blockY << 16) | blockX;
  static int blockXOf(int key) => key & 0xFFFF;
  static int blockYOf(int key) => (key >> 16) & 0xFFFF;

  bool get isEmpty => blocks.isEmpty;
  bool get isNotEmpty => blocks.isNotEmpty;

  Uint8List _bits(int blockX, int blockY) {
    final key = keyOf(blockX, blockY);
    if (key == _lastKey) return _lastBits!;
    _lastKey = key;
    return _lastBits = blocks[key] ??= Uint8List(blockBytes);
  }

  /// 点亮一格。经度方向绕回（越过 ±180° 接到另一侧），纬度越界的忽略。
  void add(int gx, int gy) {
    if (gy < 0 || gy >= perAxis) return;
    final x = gx & (perAxis - 1);
    final px = x & 63, py = gy & 63;
    _bits(x >> 6, gy >> 6)[(py << 3) | (px >> 3)] |= 0x80 >> (px & 7);
  }

  bool contains(int gx, int gy) {
    if (gy < 0 || gy >= perAxis) return false;
    final x = gx & (perAxis - 1);
    final b = blocks[keyOf(x >> 6, gy >> 6)];
    if (b == null) return false;
    final px = x & 63, py = gy & 63;
    return b[(py << 3) | (px >> 3)] & (0x80 >> (px & 7)) != 0;
  }

  /// 一格宽的直线：沿长轴每步恰好一格、八连通 —— 世界迷雾自己记录和导入轨迹时
  /// 画的就是这种线（实测真实 Sync 数据）。
  ///
  /// 端点先排成固定顺序再走，所以 A→B 与 B→A 点亮同一组格子，来回各走一遍不会
  /// 变粗；跨 ±180° 经线时走短的那一侧，不会横穿整张地图。
  void addLine(int x0, int y0, int x1, int y1) {
    var ax = x0, bx = x1;
    if (bx - ax > perAxis ~/ 2) {
      ax += perAxis;
    } else if (ax - bx > perAxis ~/ 2) {
      bx += perAxis;
    }
    var ay = y0, by = y1;
    if (ax > bx || (ax == bx && ay > by)) {
      final tx = ax, ty = ay;
      ax = bx;
      ay = by;
      bx = tx;
      by = ty;
    }
    final dx = bx - ax;
    final dyAbs = (by - ay).abs();
    final sy = by >= ay ? 1 : -1;
    if (dx >= dyAbs) {
      if (dx == 0) {
        add(ax, ay);
        return;
      }
      for (var i = 0; i <= dx; i++) {
        add(ax + i, ay + sy * ((2 * i * dyAbs + dx) ~/ (2 * dx)));
      }
    } else {
      for (var i = 0; i <= dyAbs; i++) {
        add(ax + (2 * i * dx + dyAbs) ~/ (2 * dyAbs), ay + sy * i);
      }
    }
  }

  /// 实心圆盘（手动补画、擦除用；自动记录只画 [addLine]）。
  void addDisc(int cx, int cy, int radius) {
    final r = math.max(0, radius);
    for (var dy = -r; dy <= r; dy++) {
      final half = math.sqrt((r * r - dy * dy).toDouble()).floor();
      for (var dx = -half; dx <= half; dx++) {
        add(cx + dx, cy + dy);
      }
    }
  }

  /// 并入一整块位图。
  void addBlock(int blockX, int blockY, Uint8List bits) {
    final own = _bits(blockX, blockY);
    final n = math.min(own.length, bits.length);
    for (var i = 0; i < n; i++) {
      own[i] |= bits[i];
    }
  }

  /// 并入另一组格子。
  void addAll(FogCells other) => other.blocks.forEach(
      (key, bits) => addBlock(blockXOf(key), blockYOf(key), bits));

  /// 这里有、[other] 里没有的格子。
  FogCells minus(FogCells other) {
    final out = FogCells();
    blocks.forEach((key, bits) {
      final cut = other.blocks[key];
      final left = Uint8List(blockBytes);
      var any = 0;
      for (var i = 0; i < math.min(bits.length, blockBytes); i++) {
        any |= left[i] = bits[i] & ~(cut == null ? 0 : cut[i]);
      }
      if (any != 0) out.blocks[key] = left;
    });
    return out;
  }

  /// 足迹最密的那一片（十几公里见方）的中间在哪一格；一格都没有就是空。
  ///
  /// 不能取所有足迹的中间：去过两座相距很远的城市，那里什么都没有。
  (int, int)? get densest {
    final areas = <int, (int, int, int)>{};
    var best = (0, 0, 0);
    for (final key in blocks.keys) {
      final x = blockXOf(key), y = blockYOf(key);
      final area = keyOf(x >> 5, y >> 5);
      final (n, sumX, sumY) = areas[area] ?? (0, 0, 0);
      final now = areas[area] = (n + 1, sumX + x, sumY + y);
      if (now.$1 > best.$1) best = now;
    }
    final (n, sumX, sumY) = best;
    if (n == 0) return null;
    const half = blockSize ~/ 2;
    return (sumX * blockSize ~/ n + half, sumY * blockSize ~/ n + half);
  }

  /// 亮着的格子数。
  int get count => blocks.values.fold(0, (s, b) => s + popcount(b));

  /// 块键按所属世界迷雾瓦片分组（瓦片号 = tileY × 512 + tileX）。落库、导出都按
  /// 瓦片一批批处理：一条范围查询最多盖 128×128 个块，跨省的长轨迹也不会把中间
  /// 不相干的行全读进来。
  Map<int, List<int>> keysByTile() {
    final out = <int, List<int>>{};
    for (final key in blocks.keys) {
      final tile = (blockYOf(key) ~/ tileBlocks) * 512 +
          blockXOf(key) ~/ tileBlocks;
      (out[tile] ??= []).add(key);
    }
    return out;
  }

  static final Uint8List _pop = () {
    final t = Uint8List(256);
    for (var i = 1; i < 256; i++) {
      t[i] = (i & 1) + t[i >> 1];
    }
    return t;
  }();

  /// 位图里亮着的格子数。
  static int popcount(List<int> bits) {
    var n = 0;
    for (var i = 0; i < bits.length; i++) {
      n += _pop[bits[i]];
    }
    return n;
  }
}
