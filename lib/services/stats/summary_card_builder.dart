/// 把库里的原料装配成一张总结卡的数据。
///
/// 与 [SummaryCardData] 的分工：那边是"卡片需要什么"（纯结构 + 几何），这边是
/// "从这个应用的表里怎么取"。放在 services 而不是 UI 里，是为了两个入口
/// （足迹页的年度卡、回放页的旅程卡）共用同一套口径。
library;

import '../../data/db/database.dart';
import '../playback/replay_model.dart';
import 'footprint_summary.dart';
import 'summary_card_data.dart';

abstract final class SummaryCardBuilder {
  /// 年度卡：里程、天数、连续天数都来自已经算好的 [FootprintSummary]（与足迹页显示的
  /// 是同一份数字，不重算，避免两处对不上）；作息和形状从那一年的记录 [path] 里取。
  /// [countryDays] 是国家 → 在那儿的哪几天。
  static SummaryCardData year({
    required int year,
    required FootprintSummary summary,
    required Map<String, Set<String>> countryDays,
    required Replay path,
    required List<SummaryPlace> places,
  }) {
    final prefix = '$year-';
    final days = [
      for (final k in summary.dailyMeters.keys)
        if (k.startsWith(prefix)) DateTime.parse(k)
    ];
    return _card(SummaryRange.year(year), path,
        meters: summary.metersInYear(year),
        days: days,
        countries: [
          for (final MapEntry(key: country, value: days) in countryDays.entries)
            if (days.any((d) => d.startsWith(prefix))) country
        ],
        places: places);
  }

  /// 旅程卡：一次记录，或者合起来的几次。
  static SummaryCardData trip({
    required String title,
    required DateTime from,
    required DateTime to,
    required Replay path,
    required List<SummaryPlace> places,
  }) =>
      _card(SummaryRange(from: from, to: to, title: title), path,
          meters: path.meters,
          days: path.days,
          countries: const [], // 单段旅程不做国家归属：一次出行通常就一个国家
          places: places);

  static SummaryCardData _card(
    SummaryRange range,
    Replay path, {
    required double meters,
    required Iterable<DateTime> days,
    required List<String> countries,
    required List<SummaryPlace> places,
  }) =>
      SummaryCardData(
        range: range,
        totalMeters: meters,
        recordedDays: days.length,
        longestStreakDays: longestStreak(days),
        countries: countries,
        hourly: SummaryCardData.normalizeHourly(path.hourly),
        places: places,
        shape: SummaryCardData.buildShape(
            path.own.expand((t) => t.runs).map((r) => r.points)),
      );

  /// 由 visits + places 折出「待得最久」的前 [limit] 处。
  /// 只算已确认或自动识别的到访（status 2 = 用户否掉的，排除）。
  static List<SummaryPlace> placesFrom(
    List<Visit> visits,
    List<Place> places, {
    required DateTime from,
    required DateTime to,
    int limit = 3,
  }) {
    final byId = {for (final p in places) p.id: p};
    final dwell = <int, int>{};
    for (final v in visits) {
      if (v.status == 2 || v.placeId == null) continue;
      if (v.startedAt.isBefore(from) || v.startedAt.isAfter(to)) continue;
      dwell[v.placeId!] = (dwell[v.placeId!] ?? 0) +
          v.endedAt.difference(v.startedAt).inSeconds;
    }
    final out = <SummaryPlace>[];
    final ids = dwell.keys.toList()
      ..sort((a, b) => dwell[b]!.compareTo(dwell[a]!));
    for (final id in ids) {
      final name = byId[id]?.name;
      if (name == null || !isNamedPlace(name)) continue;
      out.add(SummaryPlace(name, dwell[id]!));
      if (out.length >= limit) break;
    }
    return out;
  }

  /// 到访引擎给反查不到名字的地点起名「未命名地点」或「<城市> · 未命名地点」
  /// （visit_engine.dart）。这种名字放上要发出去的卡片没有意义——时间轴页
  /// 也是这么判的。
  static bool isNamedPlace(String name) {
    final n = name.trim();
    return n.isNotEmpty && !n.endsWith('未命名地点');
  }
}
