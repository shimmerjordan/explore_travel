import 'dart:math' as math;

import 'package:drift/drift.dart';
import 'package:latlong2/latlong.dart';

import '../../core/geo_math.dart';
import '../../data/db/database.dart';
import '../geo/coord_converter.dart';
import '../location/point_filter.dart';
import '../location/track_link.dart';
import '../stats/distinct_tracks.dart';
import '../stats/footprint_stats.dart' show movingSeconds;
import '../stats/off_main.dart';
import '../stats/record_spans.dart';
import 'replay_model.dart';

int _sec(DateTime t) => t.millisecondsSinceEpoch ~/ 1000;

/// 每次记录走了多少米，和 [spans] 一一对应。
Future<List<double>> measureSpans(AppDb db, List<RecordSpan> spans) =>
    offMain(db, _measureJob(spans));

Future<List<double>> Function(AppDb) _measureJob(List<RecordSpan> spans) =>
    (db) async => [for (final s in spans) _meters(await _tracks(db, s))];

/// 把选中的几次记录读成能直接放的样子。[gcj] 是底图要不要偏移。
Future<Replay> loadReplay(AppDb db, List<RecordSpan> spans,
        {required bool gcj}) =>
    offMain(db, _loadJob(spans, gcj));

Future<Replay> Function(AppDb) _loadJob(List<RecordSpan> spans, bool gcj) =>
    (db) => _Loader(db, gcj).load(spans);

// ─── 点 ────────────────────────────────────────────────────────────────

/// 一次记录里画得出来的点，一截一截的；手机和车机一起录的只留一份，见 [distinctTracks]。
Future<List<List<TrackFix>>> _tracks(AppDb db, RecordSpan s) async {
  final rows = await db.customSelect(
      'SELECT time, lat, lng, flags, accuracy FROM track_points '
      'WHERE layer_id = ? AND time >= ? AND time <= ? ORDER BY time, id',
      variables: [
        Variable(s.layerId),
        Variable(_sec(s.start)),
        Variable(_sec(s.end)),
      ]).get();
  final out = <TrackFix>[];
  // 画不了的点不要，它带着的断开留给同一路的下一个点。
  final cut = <int>{};
  for (final r in rows) {
    final flags = r.data['flags'] as int;
    final accuracy = r.data['accuracy'] as double?;
    final source = PointFlags.sourceOf(flags);
    if (!TrackLink.drawable(flags: flags, accuracy: accuracy)) {
      if (flags & PointFlags.segmentStart != 0) cut.add(source);
      continue;
    }
    out.add((
      tMs: (r.data['time'] as int) * 1000,
      lat: r.data['lat'] as double,
      lng: r.data['lng'] as double,
      flags: cut.remove(source) ? flags | PointFlags.segmentStart : flags,
      accuracy: accuracy,
    ));
  }
  return distinctTracks(out, (p) => p);
}

double _meters(List<List<TrackFix>> tracks) =>
    tracks.fold(0.0, (sum, t) => sum + metersAlong(t));

List<List<TrackFix>> _runs(List<TrackFix> fixes) =>
    TrackLink.runs(fixes, (p) => p);

/// 去掉快得不可能赶到、自己又没挪过窝的那几截：刚开始录时，手机有时先报几下上次关机的地方，
/// 能隔着几千公里。留着的话镜头要缩到装得下它，真正走的路就看不见了。
List<List<TrackFix>> _withoutStrays(List<List<TrackFix>> runs) {
  bool jumped(TrackFix a, TrackFix b) {
    final sec = (b.tMs - a.tMs) / 1000;
    final far = haversineMeters(a.lat, a.lng, b.lat, b.lng);
    return sec >= 0 &&
        far > TrackLink.maxGapMeters &&
        far > PointFilter.maxSpeedMps * sec;
  }

  final places = <List<List<TrackFix>>>[];
  for (final run in runs) {
    if (places.isEmpty || jumped(places.last.last.last, run.first)) {
      places.add([]);
    }
    places.last.add(run);
  }
  final walked = places.where((p) => _meters(p) > 100);
  return walked.isEmpty ? runs : [...walked.expand((p) => p)];
}

class _Loader {
  _Loader(this.db, this.gcj);

  final AppDb db;
  final bool gcj;

  /// 抽稀时允许线偏多少米。两米在街道级别的地图上不到一个像素；合起来的记录太多时逐步
  /// 放宽，保证画得动。
  double _tolerance = 2;
  static const _maxPoints = 20000;
  int _points = 0;
  final _all = <List<ReplayRun>>[];

  final _hourly = List.filled(24, 0);
  final _days = <DateTime>{};

  Future<Replay> load(List<RecordSpan> spans) async {
    final sorted = [...spans]..sort((a, b) => a.start.compareTo(b.start));
    final own = <ReplayTrack>[];
    final moving = <(int, int)>[];
    var meters = 0.0;
    for (final s in sorted) {
      final tracks = await _tracks(db, s);
      meters += _meters(tracks);
      final runs = _withoutStrays([for (final t in tracks) ..._runs(t)]
        ..sort((a, b) => a.first.tMs.compareTo(b.first.tMs)));
      _tally(runs);
      // 这台录完那台接着录的，是同一个点往下走；同时在两处的各走各的。
      final lanes = <List<ReplayRun>>[];
      for (final run in runs) {
        final line = _Line.of(run);
        final stays = _findStays(line);
        final lane = lanes.where((l) => l.last.end <= run.first.tMs).firstOrNull;
        (lane ?? (lanes..add([])).last).add(_thin(line, stays));
        var from = 0;
        for (final (a, b) in stays) {
          moving.add((run[from].tMs, run[a].tMs));
          from = b;
        }
        moving.add((run[from].tMs, run.last.tMs));
      }
      own.addAll([
        for (final lane in lanes) ReplayTrack(_keep(lane), layerId: s.layerId)
      ]);
    }
    final timeline = ReplayTimeline.of(moving);
    return Replay(
        own,
        await _peers(sorted),
        // 从头到尾没挪过窝的，就按原来的时间放；整条路只有一个时刻的，当它走了一秒。
        timeline.isEmpty
            ? ReplayTimeline.of([
                for (final t in own)
                  (t.start, math.max(t.end, t.start + 1000))
              ])
            : timeline,
        meters,
        hourly: _hourly,
        days: _days);
  }

  void _tally(List<List<TrackFix>> runs) {
    var last = DateTime(0);
    for (final run in runs) {
      for (final (i, f) in run.indexed) {
        final t = DateTime.fromMillisecondsSinceEpoch(f.tMs);
        if (i > 0) _hourly[t.hour] += movingSeconds(run[i - 1], f);
        if (t.day != last.day || t.month != last.month || t.year != last.year) {
          _days.add(DateTime(t.year, t.month, t.day));
          last = t;
        }
      }
    }
  }

  /// 那段时间里队友走过的线。出发前、到达后各多看半小时。
  Future<List<ReplayTrack>> _peers(List<RecordSpan> spans) async {
    const pad = 30 * 60 * 1000;
    final out = <ReplayTrack>[];
    final windows = ReplayTimeline.of([
      for (final s in spans)
        (
          s.start.millisecondsSinceEpoch - pad,
          s.end.millisecondsSinceEpoch + pad
        ),
    ]).segments;
    for (final (from, to) in windows) {
      final rows = await db.peerLocationsBetween(
          DateTime.fromMillisecondsSinceEpoch(from),
          DateTime.fromMillisecondsSinceEpoch(to));
      final byPeer = <String, List<PeerLocation>>{};
      for (final r in rows) {
        (byPeer[r.peerId] ??= []).add(r);
      }
      for (final MapEntry(key: id, value: rows) in byPeer.entries) {
        final runs = [
          for (final run in _runs([
            for (final r in rows)
              (
                tMs: r.time.millisecondsSinceEpoch,
                lat: r.lat,
                lng: r.lng,
                flags: 0,
                accuracy: null
              )
          ]))
            _thin(_Line.of(run), const [])
        ];
        out.add(ReplayTrack(_keep(runs), peerId: id, name: rows.last.peerName));
      }
    }
    return out;
  }

  ReplayRun _thin(_Line line, List<(int, int)> stays) {
    final keep = <int>[];
    var from = 0;
    for (final (a, b) in stays) {
      keep.addAll(line.thin(from, a, _tolerance));
      from = b;
    }
    keep.addAll(line.thin(from, line.length - 1, _tolerance));
    return ReplayRun([for (final i in keep) _display(line.points[i])],
        [for (final i in keep) line.at[i]]);
  }

  LatLng _display(LatLng p) {
    if (!gcj) return p;
    final g = CoordConverter.wgs84ToGcj02(p.latitude, p.longitude);
    return LatLng(g.lat, g.lng);
  }

  /// 记下这几条线。总点数超了就把精度放宽一倍，连同前面的一起再抽一遍。
  List<ReplayRun> _keep(List<ReplayRun> runs) {
    _all.add(runs);
    _points += _count(runs);
    while (_points > _maxPoints && _tolerance < 1000) {
      _tolerance *= 2;
      _points = 0;
      for (final list in _all) {
        for (final (i, r) in list.indexed) {
          final line = _Line(r.points, r.at);
          final keep = line.thin(0, line.length - 1, _tolerance);
          list[i] = ReplayRun([for (final k in keep) r.points[k]],
              [for (final k in keep) r.at[k]]);
        }
        _points += _count(list);
      }
    }
    return runs;
  }

  static int _count(List<ReplayRun> runs) =>
      runs.fold(0, (n, r) => n + r.points.length);
}

/// 一条线，外加换算成米的平面坐标，好比较远近。
class _Line {
  _Line(this.points, this.at)
      : x = [
          for (final p in points)
            p.longitude *
                _degree *
                math.cos(points.first.latitude * math.pi / 180)
        ],
        y = [for (final p in points) p.latitude * _degree];

  factory _Line.of(List<TrackFix> run) => _Line(
      [for (final p in run) LatLng(p.lat, p.lng)],
      [for (final p in run) p.tMs]);

  static const _degree = 111320.0;

  final List<LatLng> points;
  final List<int> at;
  final List<double> x, y;

  int get length => points.length;

  double distance2(int i, int j) {
    final dx = x[i] - x[j], dy = y[i] - y[j];
    return dx * dx + dy * dy;
  }

  /// 下标 [a] 到 [b] 之间（含两头）留哪些点：去掉以后线形偏不到 [tolerance] 米，而且
  /// 线头按时间匀速走时也偏不出 15 倍。后一条是给走走停停的直路留的，不然线头会在红灯
  /// 前面就慢慢蹭过去。
  List<int> thin(int a, int b, double tolerance) {
    final keep = <int>{a, b};
    final todo = [(a, b)];
    while (todo.isNotEmpty) {
      final (i, j) = todo.removeLast();
      final dx = x[j] - x[i], dy = y[j] - y[i];
      final len2 = dx * dx + dy * dy;
      final dt = at[j] - at[i];
      var worst = 1.0, split = -1;
      for (var k = i + 1; k < j; k++) {
        final px = x[k] - x[i], py = y[k] - y[i];
        final along =
            len2 == 0 ? 0.0 : ((px * dx + py * dy) / len2).clamp(0.0, 1.0);
        final f = dt == 0 ? 0.0 : (at[k] - at[i]) / dt;
        final off = math.max(
            _hypot(px - dx * along, py - dy * along) / tolerance,
            _hypot(px - dx * f, py - dy * f) / (tolerance * 15));
        if (off > worst) {
          worst = off;
          split = k;
        }
      }
      if (split >= 0) {
        keep.add(split);
        todo
          ..add((i, split))
          ..add((split, j));
      }
    }
    return keep.toList()..sort();
  }

  static double _hypot(double a, double b) => math.sqrt(a * a + b * b);
}

/// 停在一处没走的几段，每段是首尾两个下标。[_stayMeters] 之内待够 [_stayMs] 就算。
List<(int, int)> _findStays(_Line line) {
  final out = <(int, int)>[];
  final at = line.at, n = line.length;
  var i = 0;
  while (i < n - 1) {
    var j = i;
    while (j + 1 < n &&
        line.distance2(i, j + 1) <= _stayMeters * _stayMeters) {
      j++;
    }
    if (at[j] - at[i] >= _stayMs) {
      // 停着时定位偶尔飘出去一下又回来，算同一次停留。
      if (out.isNotEmpty && at[i] - at[out.last.$2] < 60000) {
        out.last = (out.last.$1, j);
      } else {
        out.add((i, j));
      }
      i = j;
    } else {
      // 不用一个点一个点地试：早十几秒、晚十几秒开始算，看不出差别。
      final from = i++;
      while (i < n - 1 && at[i] - at[from] < 15000) {
        i++;
      }
    }
  }
  return out;
}

const _stayMeters = 60.0;
const _stayMs = 3 * 60 * 1000;
