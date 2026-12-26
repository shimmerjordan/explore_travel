import 'dart:math' as math;
import 'dart:typed_data';
import 'dart:ui';

import 'heat_field.dart';
import 'heat_palette.dart';

/// 一批要一起画的三角形：从第 [row0] 行起的 [rows] 行顶点，[indices] 按这几行自己的编号，
/// 由远到近排好。
typedef RidgeBand = ({int row0, int rows, Uint16List indices});

/// 热度山脊的三角网。镜头怎么动都不变的部分在这里各算一次，每帧只剩投影顶点。
class RidgeMesh {
  RidgeMesh(this.field) : heights = field.cornerHeights();

  final HeatField field;

  /// 格子四角的高度，每行 [w] 个。
  final Float32List heights;

  int get w => field.gw + 1;

  /// 低于这个高度就是平地，不画。
  static const _flat = 0.005;

  int? _bandsYaw;
  List<RidgeBand> _bands = const [];

  /// 朝 [yawDeg] 看过去，由远到近的格子：近的盖住远的。
  List<RidgeBand> bands(double yawDeg) {
    final yaw = yawDeg.round() % 360;
    if (yaw == _bandsYaw) return _bands;
    _bandsYaw = yaw;
    final sinY = math.sin(yaw * math.pi / 180);
    final cosY = math.cos(yaw * math.pi / 180);
    // 顶点编号只有 16 位，一批装不下整张网；一批的三角形也别太多。
    final per = math.max(1, math.min(65500 ~/ w - 1, 40000 ~/ field.gw));
    final out = <RidgeBand>[];
    for (var r0 = 0; r0 < field.gh; r0 += per) {
      final rows = math.min(per, field.gh - r0);
      final indices = _farToNear(r0, rows, sinY, cosY);
      if (indices.isNotEmpty) {
        out.add((row0: r0, rows: rows + 1, indices: indices));
      }
    }
    return _bands = cosY >= 0 ? out : out.reversed.toList();
  }

  /// 按远近分桶，不逐个比较着排：镜头每转一度就要重排十几万格。
  Uint16List _farToNear(int r0, int rows, double sinY, double cosY) {
    final gw = field.gw;
    const perCell = 4;
    final lo = math.min(0, gw * sinY) + math.min(0, rows * cosY);
    int bucket(int x, int y) =>
        ((x * sinY + y * cosY - lo) * perCell).floor();
    bool lit(int a) =>
        heights[a] > _flat ||
        heights[a + 1] > _flat ||
        heights[a + w] > _flat ||
        heights[a + w + 1] > _flat;

    final start = Int32List((gw + rows + 2) * perCell);
    for (var y = 0; y < rows; y++) {
      for (var x = 0; x < gw; x++) {
        if (lit((r0 + y) * w + x)) start[bucket(x, y) + 1]++;
      }
    }
    for (var i = 1; i < start.length; i++) {
      start[i] += start[i - 1];
    }
    final out = Uint16List(start.last * 6);
    for (var y = 0; y < rows; y++) {
      for (var x = 0; x < gw; x++) {
        if (!lit((r0 + y) * w + x)) continue;
        final a = y * w + x, c = a + w;
        var n = start[bucket(x, y)]++ * 6;
        out[n++] = a;
        out[n++] = a + 1;
        out[n++] = c;
        out[n++] = a + 1;
        out[n++] = c + 1;
        out[n++] = c;
      }
    }
    return out;
  }

  Object? _colorsFor;
  Int32List _colors = Int32List(0);

  /// 每个顶点的 ARGB：颜色看高度，光从左上角来，最高处发白。[slope] 是满高占几格宽。
  Int32List colors(HeatPalette palette, double slope) {
    final key = (palette.name, (slope * 10).round());
    if (key == _colorsFor) return _colors;
    _colorsFor = key;
    final ramp = [
      for (var i = 0; i < 256; i++)
        Color.lerp(palette.at(i / 255), const Color(0xFFFFFFFF),
                math.max(0, i / 255 - 0.9) / 0.1)!
            .toARGB32()
    ];
    final gw = field.gw, gh = field.gh;
    final out = Int32List(heights.length);
    const lx = -0.45, ly = -0.45, lz = 0.77;
    for (var y = 0; y <= gh; y++) {
      for (var x = 0; x <= gw; x++) {
        final k = y * w + x;
        final h = heights[k];
        if (h <= _flat) continue;
        final nx = (heights[x > 0 ? k - 1 : k] - heights[x < gw ? k + 1 : k]) *
            slope /
            2;
        final ny = (heights[y > 0 ? k - w : k] - heights[y < gh ? k + w : k]) *
            slope /
            2;
        final facing = (nx * lx + ny * ly + lz) / math.sqrt(nx * nx + ny * ny + 1);
        final lit = 0.55 + 0.45 * facing.clamp(0.0, 1.0);
        final c = ramp[(h * 255).round()];
        final t = ((h - 0.02) / 0.13).clamp(0.0, 1.0);
        final alpha = t * t * (3 - 2 * t);
        out[k] = (alpha * 255).round() << 24 |
            ((c >> 16 & 0xFF) * lit).round() << 16 |
            ((c >> 8 & 0xFF) * lit).round() << 8 |
            ((c & 0xFF) * lit).round();
      }
    }
    return _colors = out;
  }
}
