import 'dart:math' as math;

import 'package:drift/drift.dart';
import 'package:flutter/foundation.dart' show immutable;

import '../../data/db/database.dart';
import '../location/point_filter.dart' show PointFlags;
import '../location/track_link.dart';
import 'distinct_tracks.dart';
import 'off_main.dart';

/// 一次记录：一个图层里连着录下来的一段，中间没有断过十分钟以上。
@immutable
class RecordSpan {
  const RecordSpan(this.layerId, this.start, this.end);

  final int layerId;
  final DateTime start, end;

  Duration get duration => end.difference(start);

  @override
  bool operator ==(Object other) =>
      other is RecordSpan &&
      other.layerId == layerId &&
      other.start == start &&
      other.end == end;

  @override
  int get hashCode => Object.hash(layerId, start, end);
}

/// 有哪几次记录，新的在前。
///
/// 只沿着（图层、时间）索引每次往前跳最多十分钟，十分钟之内再没有点就是断开了。所以不管
/// 库里有几百万个点，一次记录只查几十下，不用把点读出来。
Future<List<RecordSpan>> recordedSpans(AppDb db) async {
  const pause = TrackLink.maxPauseSec;
  const next = '(SELECT time FROM track_points WHERE layer_id = ?1 '
      'AND time > s.b ORDER BY time LIMIT 1)';
  const hop = '(SELECT time FROM track_points WHERE layer_id = ?1 '
      'AND time > s.b AND time <= s.b + $pause ORDER BY time DESC LIMIT 1)';
  final out = <RecordSpan>[];
  for (final layer in await db.allLayers()) {
    final rows = await db.customSelect('''
WITH RECURSIVE s(a, b) AS (
  SELECT MIN(time), MIN(time) FROM track_points WHERE layer_id = ?1
  UNION ALL
  SELECT CASE WHEN $hop IS NULL THEN $next ELSE s.a END, COALESCE($hop, $next)
  FROM s WHERE s.b IS NOT NULL
), spans AS (
  SELECT a, MAX(b) AS b FROM s WHERE a IS NOT NULL GROUP BY a
)
SELECT a, b FROM spans WHERE (SELECT COUNT(*) FROM (
  SELECT 1 FROM track_points WHERE layer_id = ?1 AND time >= a AND time <= b
    AND flags & ${PointFlags.anomaly} = 0
    AND (accuracy IS NULL OR accuracy <= ${TrackLink.maxDrawableAccuracy})
  LIMIT $_minPoints)) = $_minPoints
''', variables: [Variable(layer.id)], readsFrom: {db.trackPoints}).get();
    for (final r in rows) {
      out.add(RecordSpan(layer.id, _date(r.read('a')), _date(r.read('b'))));
    }
  }
  return out..sort((a, b) => b.start.compareTo(a.start));
}

/// 同一趟记进了两个图层（手机和车机各记各的，或者导进来又留了一份）的只留一次，留录得久的
/// 那份。[spans] 是 [recordedSpans] 给的。
Future<List<RecordSpan>> distinctSpans(AppDb db, List<RecordSpan> spans) async {
  final pairs = _maybeSame(spans);
  if (pairs.isEmpty) return spans;
  final again = await offMain(db, _job(pairs));
  return [for (final s in spans) if (!again.contains(s)) s];
}

/// [distinctSpans] 会去掉的那几次。就地算，给已经在后台的用。
Future<Set<RecordSpan>> repeatedSpans(AppDb db, List<RecordSpan> spans) =>
    _job(_maybeSame(spans))(db);

/// 光看时间像是同一趟的，（录得久的，另一份），久的排在前面。
List<(RecordSpan, RecordSpan)> _maybeSame(List<RecordSpan> spans) {
  final pairs = <(RecordSpan, RecordSpan)>[];
  var open = <RecordSpan>[];
  for (final s in spans.reversed) {
    open = [for (final o in open) if (o.end.isAfter(s.start)) o];
    for (final o in open) {
      if (o.layerId == s.layerId) continue;
      final swap = o.duration == s.duration
          ? o.layerId > s.layerId
          : o.duration < s.duration;
      final (long, short) = swap ? (s, o) : (o, s);
      if (_overlapsMostly(short, long)) pairs.add((long, short));
    }
    open.add(s);
  }
  return pairs..sort((a, b) => b.$1.duration.compareTo(a.$1.duration));
}

/// 两台不会同时开始、同时停，头尾差几分钟很平常。
bool _overlapsMostly(RecordSpan short, RecordSpan long) {
  final both = math.min(_sec(short.end), _sec(long.end)) -
      math.max(_sec(short.start), _sec(long.start));
  final whole = short.duration.inSeconds;
  return whole - both <= math.max(300, whole ~/ 10);
}

Future<Set<RecordSpan>> Function(AppDb) _job(
        List<(RecordSpan, RecordSpan)> pairs) =>
    (db) async {
      final again = <RecordSpan>{};
      // 一条语句查一批：几千次记录各查各的，光是来回就要一秒。
      for (var i = 0; i < pairs.length; i += 200) {
        final part = pairs.sublist(i, math.min(i + 200, pairs.length));
        final same = await _together(db, part);
        for (final (n, (long, short)) in part.indexed) {
          if (same.contains(n) && !again.contains(long)) again.add(short);
        }
      }
      return again;
    };

/// 每一对挑五个时刻看，两次记录那会儿是不是都在一起，返回第几对是。偶尔一处定位飘了不要紧。
Future<Set<int>> _together(
    AppDb db, List<(RecordSpan, RecordSpan)> pairs) async {
  final looks = <String>[];
  for (final (n, (long, short)) in pairs.indexed) {
    final from = math.max(_sec(short.start), _sec(long.start));
    final both = math.min(_sec(short.end), _sec(long.end)) - from;
    for (var i = 1; i < 10; i += 2) {
      looks.add(
          '($n, ${short.layerId}, ${long.layerId}, ${from + both * i ~/ 10})');
    }
  }
  String nearest(String layer, String when, [String order = '']) =>
      '(SELECT id FROM track_points WHERE layer_id = $layer AND time $when '
      'AND flags & ${PointFlags.anomaly} = 0 ORDER BY time $order LIMIT 1)';
  final rows = await db.customSelect('''
WITH look(n, short, long, t) AS (VALUES ${looks.join(', ')})
SELECT n, p.time AS pt, p.lat AS plat, p.lng AS plng,
       a.time AS at, a.lat AS alat, a.lng AS alng,
       b.time AS bt, b.lat AS blat, b.lng AS blng
FROM look
CROSS JOIN track_points p ON p.id = ${nearest('short', '>= t')}
CROSS JOIN track_points a ON a.id = ${nearest('long', '<= p.time', 'DESC')}
CROSS JOIN track_points b ON b.id = ${nearest('long', '>= p.time')}
''').get();
  TrackFix fix(QueryRow r, String at) => (
        tMs: (r.data['${at}t'] as int) * 1000,
        lat: r.data['${at}lat'] as double,
        lng: r.data['${at}lng'] as double,
        flags: 0,
        accuracy: null,
      );
  final looked = <int, int>{}, near = <int, int>{};
  for (final r in rows) {
    final n = r.data['n'] as int;
    looked[n] = (looked[n] ?? 0) + 1;
    if (passedBetween(fix(r, 'a'), fix(r, 'p'), fix(r, 'b'))) {
      near[n] = (near[n] ?? 0) + 1;
    }
  }
  return {
    for (final MapEntry(key: n, value: hits) in near.entries)
      if (hits * 4 >= looked[n]! * 3) n
  };
}

/// 画得出来的点比这还少的，多半是误按了一下，不列。
const _minPoints = 10;

DateTime _date(int sec) => DateTime.fromMillisecondsSinceEpoch(sec * 1000);
int _sec(DateTime t) => t.millisecondsSinceEpoch ~/ 1000;
