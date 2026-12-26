/// 总结卡要展示的东西，从已有的统计里挑出来、按一段时间范围收敛。
///
/// 刻意做成不依赖 Flutter 的纯数据装配：卡片长什么样是 UI 的事，"这段时间到底
/// 发生了什么"是这里的事，后者可以单独测。
library;

import 'dart:math' as math;

import 'package:latlong2/latlong.dart';

/// 卡片覆盖的时间范围。[title] 是给人看的标题（「2026 年」「7 月 9 日的旅程」）。
class SummaryRange {
  final DateTime from;
  final DateTime to;
  final String title;
  const SummaryRange(
      {required this.from, required this.to, required this.title});

  bool contains(DateTime t) => !t.isBefore(from) && !t.isAfter(to);

  /// 某一整年。
  factory SummaryRange.year(int year) => SummaryRange(
        from: DateTime(year),
        to: DateTime(year + 1).subtract(const Duration(microseconds: 1)),
        title: '$year 年',
      );
}

/// 卡片上的一处地点：名字 + 停留时长（秒）。
class SummaryPlace {
  final String name;
  final int dwellSeconds;
  const SummaryPlace(this.name, this.dwellSeconds);
}

/// 归一化到 0..1 的一个轨迹点，已按范围内所有点的包围盒等比缩放并居中。
/// y 轴已翻转成"上北下南"的绘制坐标。
class SummaryShapePoint {
  final double x;
  final double y;

  /// 与上一个点是否连成一段（地图上断开的地方这里也断开，避免画出跨城直线）。
  final bool connected;
  const SummaryShapePoint(this.x, this.y, {required this.connected});
}

class SummaryCardData {
  final SummaryRange range;

  /// 米。
  final double totalMeters;
  final int recordedDays;
  final int longestStreakDays;
  final List<String> countries;

  /// 24 格，按小时的活动强度，已归一化到 0..1（全零表示没有数据）。
  final List<double> hourly;

  /// 按停留时长排序的前几处地点。
  final List<SummaryPlace> places;

  /// 轨迹形状。空表示这段范围没有轨迹点（例如整段历史都是 FOW 位图导入的）——
  /// 卡片这时不画形状，而不是画一张空图。
  final List<SummaryShapePoint> shape;

  const SummaryCardData({
    required this.range,
    required this.totalMeters,
    required this.recordedDays,
    required this.longestStreakDays,
    required this.countries,
    required this.hourly,
    required this.places,
    required this.shape,
  });

  bool get hasShape => shape.length >= 2;

  /// 这段范围里一个点都没有——卡片该说"这段时间还没有记录"，而不是摆一排 0。
  bool get isEmpty => totalMeters <= 0 && recordedDays == 0 && shape.isEmpty;

  /// 把走过的线归一化进 0..1 的正方形（等比，留边）。[runs] 里每条线内部是连着的，
  /// 线与线之间不连。
  static List<SummaryShapePoint> buildShape(Iterable<List<LatLng>> runs) {
    var minLat = 90.0, maxLat = -90.0, minLng = 180.0, maxLng = -180.0;
    for (final p in runs.expand((r) => r)) {
      minLat = math.min(minLat, p.latitude);
      maxLat = math.max(maxLat, p.latitude);
      minLng = math.min(minLng, p.longitude);
      maxLng = math.max(maxLng, p.longitude);
    }
    // 经度按纬度收缩，否则高纬度的形状会被横向拉扁。
    final lngScale = math
        .cos((minLat + maxLat) / 2 * math.pi / 180)
        .abs()
        .clamp(0.05, 1.0);
    final w = (maxLng - minLng) * lngScale;
    final h = maxLat - minLat;
    final span = math.max(w, h);
    if (span <= 0) return const []; // 没有点，或者全程站在原地

    return [
      for (final run in runs)
        for (final (i, p) in run.indexed)
          SummaryShapePoint(
            ((p.longitude - minLng) * lngScale - w / 2) / span + 0.5,
            0.5 - ((p.latitude - minLat) - h / 2) / span, // 上北
            connected: i > 0,
          ),
    ];
  }

  /// 把小时直方图归一化到 0..1。
  static List<double> normalizeHourly(List<int> hourly) {
    if (hourly.length != 24) return List<double>.filled(24, 0);
    final peak = hourly.fold<int>(0, (m, v) => v > m ? v : m);
    if (peak <= 0) return List<double>.filled(24, 0);
    return [for (final v in hourly) v / peak];
  }
}
