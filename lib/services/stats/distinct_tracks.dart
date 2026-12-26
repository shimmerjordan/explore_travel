import '../../core/geo_math.dart' show haversineMeters;
import '../location/point_filter.dart';
import '../location/track_link.dart';
import 'footprint_stats.dart' show legMeters;

/// 同一趟路录了两份的只留一份：手机和车机都带着，或者记进了两个图层。同一时刻在差不多同一个
/// 地方就是同一趟，走得远的那份留全，别的只留它没录到的部分。同一时刻却在两个地方的（手机没带
/// 在身上、导进来的是别人的路）都留着。
///
/// [points] 都要是画得出来的，同一路里按时间排好；分在几个图层里的给出 [layer]。返回的每一截
/// 只来自一路，截与截之间不算里程。
List<List<T>> distinctTracks<T>(List<T> points, TrackFix Function(T) read,
    {int Function(T)? layer}) {
  if (points.isEmpty) return const [];
  (int, int) trackOf(T p) =>
      (layer?.call(p) ?? 0, PointFlags.sourceOf(read(p).flags));
  final first = trackOf(points.first);
  if (points.every((p) => trackOf(p) == first)) return [points];

  final tracks = <(int, int), List<(TrackFix, T)>>{};
  for (final p in points) {
    (tracks[trackOf(p)] ??= []).add((read(p), p));
  }
  final byLength = [
    for (final t in tracks.values) (metersAlong(t.map((x) => x.$1)), t)
  ]..sort((a, b) => b.$1.compareTo(a.$1));

  final done = <List<TrackFix>>[];
  final kept = <List<(TrackFix, T)>>[];
  for (final (_, track) in byLength) {
    final from = track.first.$1.tMs, to = track.last.$1.tMs;
    final others = [
      for (final t in done)
        if (t.first.tMs - _momentMs <= to && t.last.tMs + _momentMs >= from) t
    ];
    var piece = <(TrackFix, T)>[], alone = true;
    void close() {
      // 两台前后脚开始和停下、哪一台飘出去一下，都会剩个零头。
      if (piece.isNotEmpty &&
          (alone || piece.last.$1.tMs - piece.first.$1.tMs >= _momentMs)) {
        kept.add(piece);
      }
      piece = [];
      alone = true;
    }

    for (final x in track) {
      final seen = {for (final o in others) _whereabouts(o, x.$1)};
      if (seen.contains(_Other.here)) {
        close();
        continue;
      }
      piece.add(x);
      alone = alone && !seen.contains(_Other.elsewhere);
    }
    close();
    done.add([for (final (fix, _) in track) fix]);
  }

  // 一路断了线、中间那段由别的路补上了的话，断口两头的直线就不再算路。
  final all = [
    for (final piece in kept)
      for (final (fix, _) in piece) fix
  ]..sort((a, b) => a.tMs.compareTo(b.tMs));
  bool filled(TrackFix a, TrackFix b) {
    for (var i = _firstAfter(all, a.tMs);
        i < all.length && all[i].tMs < b.tMs;
        i++) {
      if (passedBetween(a, all[i], b)) return true;
    }
    return false;
  }

  final out = <List<T>>[];
  for (final piece in kept) {
    TrackFix? last;
    for (final (fix, p) in piece) {
      if (last == null || !_joined(last, fix) && filled(last, fix)) out.add([]);
      last = fix;
      out.last.add(p);
    }
  }
  return out;
}

/// 挨个连起来有多少米，规矩见 [legMeters]。
double metersAlong(Iterable<TrackFix> track) {
  var meters = 0.0;
  TrackFix? a;
  for (final b in track) {
    if (a != null) {
      meters += legMeters(a.lat, a.lng, b.lat, b.lng, b.tMs - a.tMs);
    }
    a = b;
  }
  return meters;
}

const _momentMs = 60 * 1000;

/// 别的那一路当时：没在录、在别处（或者断着）、就在旁边。
enum _Other { idle, elsewhere, here }

_Other _whereabouts(List<TrackFix> track, TrackFix p) {
  final next = _firstAfter(track, p.tMs);
  final a = next > 0 ? track[next - 1] : null;
  final b = a?.tMs == p.tMs
      ? a
      : next < track.length
          ? track[next]
          : null;
  if (a != null && b != null && _joined(a, b)) {
    return passedBetween(a, p, b) ? _Other.here : _Other.elsewhere;
  }
  return a != null && p.tMs - a.tMs <= _momentMs ||
          b != null && b.tMs - p.tMs <= _momentMs
      ? _Other.elsewhere
      : _Other.idle;
}

/// 地图上这两个点之间有没有线。
bool _joined(TrackFix a, TrackFix b) =>
    b.flags & PointFlags.segmentStart == 0 &&
    TrackLink.connects(a.lat, a.lng, a.tMs, b.lat, b.lng, b.tMs);

/// 别的一路走到 [p] 时，这一路正从 [a] 往 [b] 去，两边像不像在一起。[a] 和 [b] 离得近就是在
/// 旁边三百米内；离得越远，中间怎么绕的越说不准，放得越宽。
bool passedBetween(TrackFix a, TrackFix p, TrackFix b) =>
    _apart(a, p) + _apart(p, b) <= 600 + 1.5 * _apart(a, b);

double _apart(TrackFix a, TrackFix b) =>
    haversineMeters(a.lat, a.lng, b.lat, b.lng);

/// [track] 里头一个晚于 [ms] 的点是第几个。
int _firstAfter(List<TrackFix> track, int ms) {
  var lo = 0, hi = track.length;
  while (lo < hi) {
    final mid = (lo + hi) >> 1;
    track[mid].tMs <= ms ? lo = mid + 1 : hi = mid;
  }
  return lo;
}
