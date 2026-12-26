import 'dart:math' as math;
import 'dart:typed_data';

import '../../data/db/database.dart';
import '../fog/fog_engine.dart';
import '../stats/off_main.dart';
import '../stats/sample_points.dart';
import 'heat_loader.dart' show eachFogBlock;

/// 走过的地方在地球上的光点，约两公里见方合成一个。
class GlobeLights {
  GlobeLights._(this.xyz, this.heat, this.rgb, this.center);

  /// 单位球面上的位置，每个点三个数：x 朝东经 90 度，y 朝北极，z 朝本初子午线。
  final Float32List xyz;

  /// 去得多不多，0 到 1。
  final Float32List heat;

  /// 颜色：偶尔路过是暗橙，常去的是暖白。
  final Int32List rgb;

  /// 这些光点的正中间，纬度在前；一个都没有时是 null。
  final (double, double)? center;

  int get length => heat.length;

  /// 再多就画不动了。
  static const max = 60000;

  static const _perDegree = 50;
  static const _cols = 360 * _perDegree;

  /// 这个坐标归在哪一格。
  static int cellAt(double lat, double lng) =>
      ((lat + 90) * _perDegree).floor() * _cols +
      ((lng + 180) * _perDegree).floor() % _cols;

  /// [visits] 是每一格去过多少。
  factory GlobeLights.of(Map<int, int> visits) {
    var cells = visits.entries.toList();
    if (cells.length > max) {
      cells = (cells..sort((a, b) => b.value.compareTo(a.value))).sublist(0, max);
    }
    final most = math.log(1 + cells.fold(0, (m, c) => math.max(m, c.value)));
    final n = cells.length;
    final xyz = Float32List(n * 3);
    final heat = Float32List(n), rgb = Int32List(n);
    var x = 0.0, y = 0.0, z = 0.0;
    for (final (i, MapEntry(key: cell, value: times)) in cells.indexed) {
      final (px, py, pz) = onSphere(
          (cell ~/ _cols + 0.5) / _perDegree - 90,
          (cell % _cols + 0.5) / _perDegree - 180);
      xyz[i * 3] = px;
      xyz[i * 3 + 1] = py;
      xyz[i * 3 + 2] = pz;
      // 取对数：天天待着的家和公司再亮，也不能把别处都比没了。
      final t = math.log(1 + times) / most;
      heat[i] = t;
      rgb[i] = 0xFF0000 |
          (0x8A + (0xF4 - 0x8A) * t).round() << 8 |
          (0x1E + (0xD6 - 0x1E) * t).round();
      x += px * times;
      y += py * times;
      z += pz * times;
    }
    return GlobeLights._(
        xyz,
        heat,
        rgb,
        n == 0
            ? null
            : (
                math.atan2(y, math.sqrt(x * x + z * z)) * 180 / math.pi,
                math.atan2(x, z) * 180 / math.pi
              ));
  }

  /// 从看得见的图层里读出来，不占界面 isolate。
  static Future<GlobeLights> load(AppDb db) => offMain(db, _load);
}

/// 经纬度在单位球面上的位置。
(double, double, double) onSphere(double lat, double lng) {
  final a = lat * math.pi / 180, b = lng * math.pi / 180;
  return (math.cos(a) * math.sin(b), math.sin(a), math.cos(a) * math.cos(b));
}

Future<GlobeLights> _load(AppDb db) async {
  final visits = <int, int>{};
  void add(double lat, double lng, int n) {
    final cell = GlobeLights.cellAt(lat, lng);
    visits[cell] = (visits[cell] ?? 0) + n;
  }

  for (final layer in await db.allLayers()) {
    if (!layer.visible) continue;
    // 去过哪儿看迷雾：导入的和自己录的都在里面。
    const w = FogEngine.bitmapWidth;
    await eachFogBlock(
        db,
        layer.id,
        (x, y, cells) => add(FogEngine.globalYToLat(y * w + w ~/ 2),
            FogEngine.globalXToLng(x * w + w ~/ 2), cells));
    // 去得多不多看轨迹：迷雾走一遍和走一百遍是一样的。待一分钟算十格，差不多是走路
    // 一分钟新点亮的格数，两样加在一起才合适。
    await for (final rows in samplePoints(db, layer.id, 60)) {
      for (final r in rows) {
        add(r.data['lat'] as double, r.data['lng'] as double, 10);
      }
    }
  }
  return GlobeLights.of(visits);
}
