import '../../core/geo_math.dart' as geo;
import 'point_filter.dart';

/// 相邻两个定位点之间要不要连线、哪些点根本不该画 —— 全 App 唯一的规则。
///
/// 录制、轨迹文件导入、GPX/KML 导出分段、用历史轨迹重建迷雾都用它，所以同一段
/// 路「自己录的 / 导出再导入的 / 导进世界迷雾的」画出来的线逐格相同。
///
/// 以前的录制规则是「相距 ≤ 250 m 且 ≤ 30 s 才连」，省电档 30 秒一个点，时速超过
/// 30 km/h 就断成一串点；高速上任何档位都断。
abstract final class TrackLink {
  /// 世界迷雾导入轨迹时把相距 2 km 以内的相邻点连成直线。留一点余量，保证我们
  /// 导出的 GPX 在那边连出来的线与这里一致。
  static const double maxGapMeters = 1900;

  /// 超过这个间隔就当成新的一段。停着不动时后台每 2 分钟仍会取一次点，正常记录
  /// 不会断在这里；手机没电、进隧道绕了一大圈才会。
  static const int maxPauseSec = 10 * 60;

  /// 精度比这还差的点只留在库里，不画：室内基站定位一偏几百米，连上去就是一根
  /// 来回的尖刺。
  static const double maxDrawableAccuracy = 100;

  /// 这个点能不能画到地图上。
  static bool drawable({required int flags, double? accuracy}) =>
      flags & PointFlags.anomaly == 0 &&
      !(accuracy != null && accuracy > maxDrawableAccuracy);

  /// 两个可画的点之间要不要连线。时间必须往前走：缓冲里补进来的旧点不能连到新点上。
  ///
  /// 时间按整秒算 —— 库里只存到秒，录制当时用毫秒判断的话，日后用库里的点重算会在
  /// 边界上得出不同结论。
  static bool connects(double lat0, double lng0, int t0Ms, double lat1,
      double lng1, int t1Ms) {
    final dt = t1Ms ~/ 1000 - t0Ms ~/ 1000;
    if (dt < 0 || dt > maxPauseSec) return false;
    // 跨过 180 度经线的两点在平面地图的两头，连起来会横穿整张图。
    if ((lng1 - lng0).abs() > 180) return false;
    final gap = geo.haversineMeters(lat0, lng0, lat1, lng1);
    if (gap > maxGapMeters) return false;
    // 同一秒内的两个点没有速度可言，只允许定位抖动那么大的位移。
    if (dt == 0) return gap <= maxDrawableAccuracy;
    return gap / dt <= PointFilter.maxSpeedMps;
  }

  /// 把按时间排好的点切成一段段连续的线，画不了的点直接跳过。几路点交错着也不会串。
  static List<List<T>> runs<T>(
      Iterable<T> points, TrackFix Function(T) read) {
    final out = <List<T>>[];
    final open = <int, List<T>>{};
    final cutter = TrackCutter();
    for (final p in points) {
      final fix = read(p), source = PointFlags.sourceOf(fix.flags);
      switch (cutter.next(fix)) {
        case true:
          open[source]!.add(p);
        case false:
          out.add(open[source] = [p]);
        case null:
      }
    }
    return out;
  }
}

typedef TrackFix = ({
  double lat,
  double lng,
  int tMs,
  int flags,
  double? accuracy
});

/// 一个点一个点地分段，点多得装不进内存时用；[TrackLink.runs] 也是它分的。
class TrackCutter {
  /// 每一路的上一个点。
  final _last = <int, TrackFix>{};

  /// 和同一路的上一个点连起来是 true，另起一段是 false，画不了的点是 null。
  bool? next(TrackFix p) {
    final source = PointFlags.sourceOf(p.flags);
    // 车机刚睡醒的头一个定位常常误差上百米，自己画不了，断开还得算数。
    if (p.flags & PointFlags.segmentStart != 0) _last.remove(source);
    if (!TrackLink.drawable(flags: p.flags, accuracy: p.accuracy)) return null;
    final a = _last[source];
    _last[source] = p;
    return a != null &&
        TrackLink.connects(a.lat, a.lng, a.tMs, p.lat, p.lng, p.tMs);
  }
}
