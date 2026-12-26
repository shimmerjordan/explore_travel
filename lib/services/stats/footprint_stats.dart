import '../../data/db/database.dart';
import '../location/point_filter.dart';
import '../location/track_link.dart';
import 'distinct_tracks.dart';

/// 隔得比这还久的两个点之间不算里程：停录后第二天早上在别处接着录，中间那条直线
/// 不是走出来的。
const int kMaxGapMs = 30 * 60 * 1000;

/// 相邻两个定位点之间算走了多少米，隔了 [ms] 毫秒。时间轴、足迹统计、回放都用它。
///
/// 快到飞机都追不上的是定位跳了，不算；上限和画线用的是同一个，免得高铁上线画出来
/// 了、里程却是零。
double legMeters(double lat1, double lng1, double lat2, double lng2, int ms) {
  if (ms <= 0 || ms > kMaxGapMs) return 0;
  final d = PointFilter.haversineMeters(lat1, lng1, lat2, lng2);
  return d / (ms / 1000) > PointFilter.maxSpeedMps ? 0 : d;
}

/// 从 [a] 到 [b] 的这段时间里有多少秒在走。停着不动也会隔一阵记一个点，那种不算；慢悠悠
/// 逛街一秒也有半米，三十厘米以下当成停着、定位在飘。
int movingSeconds(TrackFix a, TrackFix b) {
  final ms = b.tMs - a.tMs;
  final meters = legMeters(a.lat, a.lng, b.lat, b.lng, ms);
  return meters > 0 && meters >= 0.3 * ms / 1000 ? ms ~/ 1000 : 0;
}

/// 沿着 [points] 走了多少米，同一趟录了两份的只算一份。每个图层里的点按时间排好。
///
/// 地图上不画的点不算：室内靠基站定位，一晚上能来回跳出几十公里。
double pathDistanceMeters(Iterable<TrackPoint> points) {
  TrackFix fix(TrackPoint p) => (
        lat: p.lat,
        lng: p.lng,
        tMs: p.time.millisecondsSinceEpoch,
        flags: p.flags,
        accuracy: p.accuracy,
      );
  final drawn = [
    for (final p in points)
      if (TrackLink.drawable(flags: p.flags, accuracy: p.accuracy)) p
  ];
  return distinctTracks(drawn, fix, layer: (p) => p.layerId)
      .fold(0.0, (sum, track) => sum + metersAlong(track.map(fix)));
}

/// Coarse travel mode from average speed (km/h). Display only — this is the
/// user's own trip, they know whether it was a bus or a bike.
String travelModeLabel(double kmh) {
  if (kmh < 7) return '步行';
  if (kmh < 25) return '骑行';
  if (kmh < 150) return '驾车';
  return '火车 / 飞行';
}
