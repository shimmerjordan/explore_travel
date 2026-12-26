import 'dart:convert';

import 'package:drift/drift.dart' show Variable;
import 'package:shared_preferences/shared_preferences.dart';

import '../../data/db/database.dart';
import '../location/point_filter.dart' show PointFlags;
import '../location/track_link.dart';
import 'distinct_tracks.dart';
import 'footprint_stats.dart';
import 'off_main.dart';

/// 每天走了多远、都在几点走。里程按 [legMeters] 的规矩累加，和时间轴上的是同一个数；同一趟
/// 录了两份的只算一份。
class FootprintSummary {
  const FootprintSummary({required this.dailyMeters, required this.hourly});

  factory FootprintSummary._of(_Ledger ledger) {
    final daily = <String, double>{};
    final hourly = List.filled(24, 0);
    for (final m in ledger.values) {
      for (final e in m.days.entries) {
        daily[e.key] = (daily[e.key] ?? 0) + e.value;
      }
      for (var h = 0; h < 24; h++) {
        hourly[h] += m.hours[h];
      }
    }
    return FootprintSummary(dailyMeters: daily, hourly: hourly);
  }

  /// yyyy-mm-dd → 米。有记录但没挪窝的那天是 0。
  final Map<String, double> dailyMeters;

  /// 一天里每个钟头一共走了多少秒，见 [movingSeconds]。
  final List<int> hourly;

  /// 第一版把误差太大的点也算进了里程，存下的不能再用。
  static const _key = 'footprint_stats_v2', _oldKey = 'footprint_stats_v1';

  /// 上次算好的，一打开先显示它。
  static Future<FootprintSummary?> saved() async {
    final ledger = await _savedLedger();
    return ledger.isEmpty ? null : FootprintSummary._of(ledger);
  }

  /// 算到眼下为止，并存下来。
  ///
  /// 三年的轨迹有上千万个点，读一遍要将近一分钟，所以按月记账：点数和最大的编号都没变的
  /// 月份直接用上次的，平时打开只重算正在走的这个月。
  static Future<FootprintSummary> measure(AppDb db) async {
    final ledger = await offMain(db, _job(await _savedLedger()));
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString(
        _key, jsonEncode(ledger.map((k, m) => MapEntry(k, _toJson(m)))));
    await prefs.remove(_oldKey);
    return FootprintSummary._of(ledger);
  }

  static Future<_Ledger> _savedLedger() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      return (jsonDecode(prefs.getString(_key)!) as Map)
          .map((k, m) => MapEntry('$k', _fromJson(m as Map)));
    } catch (_) {
      return {};
    }
  }

  double get totalMeters => dailyMeters.values.fold(0.0, (a, b) => a + b);

  double metersInYear(int year) => _metersIn('$year-');

  double metersInMonth(int year, int month) =>
      _metersIn('$year-${month.toString().padLeft(2, '0')}-');

  double _metersIn(String prefix) => dailyMeters.entries
      .where((e) => e.key.startsWith(prefix))
      .fold(0.0, (s, e) => s + e.value);

  /// 头一天。
  DateTime? get firstDay => dailyMeters.isEmpty
      ? null
      : DateTime.parse(
          dailyMeters.keys.reduce((a, b) => a.compareTo(b) < 0 ? a : b));

  /// Days with any recorded fix (a day with points but 0 m still counts).
  int get recordedDays => dailyMeters.length;

  /// Consecutive recorded days ending today or yesterday (a day that hasn't
  /// produced a fix yet doesn't break the streak).
  int currentStreak(DateTime now) {
    var d = DateTime(now.year, now.month, now.day);
    if (!dailyMeters.containsKey(dayKey(d))) d = _before(d);
    var n = 0;
    while (dailyMeters.containsKey(dayKey(d))) {
      n++;
      d = _before(d);
    }
    return n;
  }

  static DateTime _before(DateTime d) => DateTime(d.year, d.month, d.day - 1);

  int get longestStreakDays =>
      longestStreak(dailyMeters.keys.map(DateTime.parse));

  /// The day with the most distance.
  MapEntry<String, double>? get longestDay => dailyMeters.isEmpty
      ? null
      : dailyMeters.entries.reduce((a, b) => b.value > a.value ? b : a);

  static String dayKey(DateTime d) =>
      '${d.year}-${d.month.toString().padLeft(2, '0')}-${d.day.toString().padLeft(2, '0')}';
}

/// 最多连着几天都有记录。
int longestStreak(Iterable<DateTime> days) {
  // 换成从某天起的第几天再比：夏令时那天只有 23 小时，按时长算会断开。
  final sorted = [
    for (final d in days)
      DateTime.utc(d.year, d.month, d.day).millisecondsSinceEpoch ~/ 86400000
  ]..sort();
  var best = 0, run = 0;
  for (var i = 0; i < sorted.length; i++) {
    run = i > 0 && sorted[i] == sorted[i - 1] + 1 ? run + 1 : 1;
    if (run > best) best = run;
  }
  return best;
}

/// 一个月的账。[count]、[lastId] 用来看这个月的点有没有变过。
typedef _Month = ({
  int count,
  int lastId,
  Map<String, double> days,
  List<int> hours,
});
typedef _Ledger = Map<String, _Month>;

Map<String, Object> _toJson(_Month m) =>
    {'n': m.count, 'id': m.lastId, 'days': m.days, 'hours': m.hours};

_Month _fromJson(Map m) => (
      count: m['n'] as int,
      lastId: m['id'] as int,
      days: (m['days'] as Map)
          .map((k, v) => MapEntry('$k', (v as num).toDouble())),
      hours: (m['hours'] as List).cast<int>(),
    );

Future<_Ledger> Function(AppDb) _job(_Ledger old) => (db) async {
      final out = <String, _Month>{};
      var from = -1 << 40;
      while (true) {
        final first = (await db.customSelect(
                'SELECT MIN(time) AS t FROM track_points WHERE time >= ?',
                variables: [Variable(from)]).getSingle())
            .data['t'] as int?;
        if (first == null) return out;
        final d = _date(first);
        final month = DateTime(d.year, d.month);
        final next = DateTime(d.year, d.month + 1);
        final now = (await db.customSelect(
                'SELECT COUNT(*) AS n, MAX(id) AS id FROM track_points '
                'WHERE time >= ? AND time < ?',
                variables: [
                  Variable(_sec(month)),
                  Variable(_sec(next))
                ]).getSingle())
            .data;
        final count = now['n'] as int, lastId = now['id'] as int;
        final key = '${month.year}-${month.month}';
        final was = old[key];
        if (was != null && was.count == count && was.lastId == lastId) {
          out[key] = was;
        } else {
          final hours = List.filled(24, 0);
          out[key] = (
            count: count,
            lastId: lastId,
            days: await _days(db, month, next, hours),
            hours: hours,
          );
        }
        from = _sec(next);
      }
    };

/// 从 [month] 到 [next] 每天走了多远，顺便把几点在走记进 [hours]。
Future<Map<String, double>> _days(
    AppDb db, DateTime month, DateTime next, List<int> hours) async {
  final out = <String, double>{};
  for (var day = month; day.isBefore(next);) {
    final tomorrow = DateTime(day.year, day.month, day.day + 1);
    final from = _sec(day);
    // 多往前看一段，半夜那一步才接得上；它算在走到的那天。
    final rows = await db.customSelect(
        'SELECT layer_id, time, lat, lng, accuracy, flags FROM track_points '
        'WHERE time >= ? AND time < ? AND flags & ${PointFlags.anomaly} = 0 '
        'ORDER BY time, id',
        variables: [
          Variable(from - kMaxGapMs ~/ 1000),
          Variable(_sec(tomorrow))
        ]).get();
    if (rows.isNotEmpty && rows.last.data['time'] as int >= from) {
      var meters = 0.0;
      final drawn = [
        for (final r in rows)
          if (TrackLink.drawable(
              flags: 0, accuracy: r.data['accuracy'] as double?))
            (layer: r.data['layer_id'] as int, fix: _fixOf(r.data))
      ];
      for (final track
          in distinctTracks(drawn, (p) => p.fix, layer: (p) => p.layer)) {
        TrackFix? a;
        for (final (:fix, layer: _) in track) {
          final sec = fix.tMs ~/ 1000;
          if (a != null && sec >= from) {
            meters +=
                legMeters(a.lat, a.lng, fix.lat, fix.lng, fix.tMs - a.tMs);
            hours[_date(sec).hour] += movingSeconds(a, fix);
          }
          a = fix;
        }
      }
      out[FootprintSummary.dayKey(day)] = meters;
    }
    day = tomorrow;
  }
  return out;
}

TrackFix _fixOf(Map<String, Object?> row) => (
      lat: row['lat'] as double,
      lng: row['lng'] as double,
      tMs: (row['time'] as int) * 1000,
      flags: row['flags'] as int,
      accuracy: null,
    );

DateTime _date(int sec) => DateTime.fromMillisecondsSinceEpoch(sec * 1000);
int _sec(DateTime t) => t.millisecondsSinceEpoch ~/ 1000;
