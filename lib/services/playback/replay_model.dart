import 'package:latlong2/latlong.dart';

/// 回放用的数据：走过的线、去掉空档的时间轴。不碰地图和数据库，好单独测。
/// 从库里怎么读出来见 replay_source.dart。
///
/// 时刻一律用毫秒数（`millisecondsSinceEpoch`）：播放时每秒要比较几万次，不值得为此
/// 反复造 [DateTime]。

/// 一条不断开的线。已经抽稀过：直路上只剩两头的点，每个点带着走到那里的时刻。
class ReplayRun {
  ReplayRun(this.points, this.at) : assert(points.length == at.length);

  /// 底图坐标，直接能画。
  final List<LatLng> points;

  /// 各点的时刻，从小到大。
  final List<int> at;

  int get start => at.first;
  int get end => at.last;

  /// 最后一个「时刻不晚于 [ms]」的点，还没开始是 -1。
  int _indexAt(int ms) {
    var lo = 0, hi = at.length - 1, found = -1;
    while (lo <= hi) {
      final mid = (lo + hi) >> 1;
      if (at[mid] > ms) {
        hi = mid - 1;
      } else {
        found = mid;
        lo = mid + 1;
      }
    }
    return found;
  }

  /// [ms] 这一刻走到了哪儿。走完之后停在最后一点。
  LatLng headAt(int ms) {
    final i = _indexAt(ms);
    if (i < 0) return points.first;
    if (i == points.length - 1) return points.last;
    final a = points[i], b = points[i + 1];
    final f = (ms - at[i]) / (at[i + 1] - at[i]);
    return LatLng(a.latitude + (b.latitude - a.latitude) * f,
        a.longitude + (b.longitude - a.longitude) * f);
  }

  /// 到 [ms] 为止走过的部分，线头停在 [headAt]。
  List<LatLng> until(int ms) {
    final i = _indexAt(ms);
    if (i < 0) return const [];
    return [
      ...points.getRange(0, i + 1),
      if (i < points.length - 1 && ms > at[i]) headAt(ms),
    ];
  }
}

/// 一次记录、或者一位队友在这段时间里走过的线。
class ReplayTrack {
  ReplayTrack(this.runs, {this.layerId, this.peerId, this.name = ''})
      : assert(runs.isNotEmpty);

  final List<ReplayRun> runs;

  /// 自己的记录在哪个图层；队友的是 null。
  final int? layerId;
  final String? peerId;

  /// 队友的名字。
  final String name;

  int get start => runs.first.start;
  int get end => runs.last.end;

  /// 这时候线头在哪儿；还没开始、已经走完都是 null。
  LatLng? headAt(int ms) => ms < start || ms > end
      ? null
      : runs.lastWhere((r) => r.start <= ms).headAt(ms);
}

/// 去掉空档之后的播放时间轴：停车、断开、两次记录之间的时间都不算，几次记录同时在走
/// 就一起放。
class ReplayTimeline {
  ReplayTimeline._(this.segments, this.total);

  /// [moving] 是在走动的那些时间段，顺序随意，可以重叠。
  factory ReplayTimeline.of(Iterable<(int, int)> moving) {
    final sorted = moving.where((m) => m.$2 > m.$1).toList()
      ..sort((a, b) => a.$1.compareTo(b.$1));
    final out = <(int, int)>[];
    var total = 0;
    for (final m in sorted) {
      if (out.isNotEmpty && m.$1 <= out.last.$2) {
        if (m.$2 <= out.last.$2) continue;
        total += m.$2 - out.last.$2;
        out.last = (out.last.$1, m.$2);
      } else {
        total += m.$2 - m.$1;
        out.add(m);
      }
    }
    return ReplayTimeline._(out, Duration(milliseconds: total));
  }

  final List<(int, int)> segments;
  final Duration total;

  bool get isEmpty => segments.isEmpty;

  /// 播放到 [cursor] 对应的真实时刻，以及上一次跳过空档是多久以前的事。
  ({int at, int skipped, Duration since}) locate(Duration cursor) {
    var left = cursor.inMilliseconds;
    for (var i = 0;; i++) {
      final (from, to) = segments[i];
      if (left <= to - from || i == segments.length - 1) {
        return (
          at: (from + left).clamp(from, to),
          skipped: i == 0 ? 0 : from - segments[i - 1].$2,
          since: Duration(milliseconds: left),
        );
      }
      left -= to - from;
    }
  }
}

/// 一次回放要用的全部东西。
class Replay {
  Replay(this.own, this.peers, this.timeline, this.meters,
      {this.hourly = const [], this.days = const {}})
      : _byEnd = [
          for (final t in own)
            for (final r in t.runs) (track: t, run: r),
          for (final t in peers)
            for (final r in t.runs) (track: t, run: r),
        ]..sort((a, b) => a.run.end.compareTo(b.run.end));

  final List<ReplayTrack> own;
  final List<ReplayTrack> peers;
  final ReplayTimeline timeline;
  final double meters;

  /// 一天二十四小时各有多少秒在走，看得出什么钟点在路上。
  final List<int> hourly;

  /// 有记录的日子。
  final Set<DateTime> days;

  /// 所有的线按走完的先后排。走完的那些总是最前面的一截，记个数就知道是哪些，不用每帧
  /// 重新画。
  final List<({ReplayTrack track, ReplayRun run})> _byEnd;

  int finishedAt(int ms) {
    var lo = 0, hi = _byEnd.length;
    while (lo < hi) {
      final mid = (lo + hi) >> 1;
      if (_byEnd[mid].run.end <= ms) {
        lo = mid + 1;
      } else {
        hi = mid;
      }
    }
    return lo;
  }

  Iterable<({ReplayTrack track, ReplayRun run})> finished(int count) =>
      _byEnd.take(count);

  /// 正走到一半的线。
  Iterable<({ReplayTrack track, ReplayRun run})> walking(int ms) =>
      _byEnd.skip(finishedAt(ms)).where((r) => r.run.start < ms);

  Iterable<LatLng> get points =>
      own.expand((t) => t.runs).expand((r) => r.points);
}
