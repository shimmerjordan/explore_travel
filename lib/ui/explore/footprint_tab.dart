import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';

import '../../app/providers.dart';
import '../../data/db/database.dart';
import '../../services/geo/admin_regions.dart';
import '../../services/playback/replay_model.dart';
import '../../services/playback/replay_source.dart';
import '../../services/stats/country_days.dart';
import '../../services/stats/footprint_summary.dart';
import '../../services/stats/record_spans.dart';
import '../../services/stats/summary_card_builder.dart';
import '../../services/visits/distinct_visits.dart';
import '../common/adaptive.dart';
import '../common/empty_state.dart';
import '../common/failure.dart';
import '../common/format.dart';
import '../common/pixel.dart';
import '../common/progress.dart';
import '../stats/summary_card_screen.dart';
import 'figure.dart';

/// 「统计」— distance, recorded days & streaks, an activity calendar,
/// hour-of-day rhythm and your top places. Nothing here is a dashboard of
/// cards for their own sake (see PRODUCT.md) — a few figures with a face.
class FootprintTab extends ConsumerStatefulWidget {
  const FootprintTab({super.key, required this.places});

  /// 去过哪些地方，来自「点亮地图」。
  final AdminMapData places;

  @override
  ConsumerState<FootprintTab> createState() => _FootprintTabState();
}

/// 统计之外还要另外查的几样。
typedef _Details = ({
  Map<String, Set<String>> countryDays,
  List<Place> places,
  List<Visit> visits,
});

class _FootprintTabState extends ConsumerState<FootprintTab>
    with AutomaticKeepAliveClientMixin {
  FootprintSummary? _summary;
  _Details? _details;

  @override
  bool get wantKeepAlive => true;

  @override
  void initState() {
    super.initState();
    unawaited(_start());
  }

  @override
  void didUpdateWidget(FootprintTab old) {
    super.didUpdateWidget(old);
    if (old.places != widget.places) unawaited(_load());
  }

  Future<void> _start() async {
    final saved = await FootprintSummary.saved();
    if (!mounted) return;
    setState(() => _summary = saved);
    await _load();
  }

  Future<void> _load() async {
    final db = ref.read(dbProvider);
    final lit = widget.places;
    final summary = await FootprintSummary.measure(db);
    final details = (
      countryDays: lit.countries.length == 1
          ? {lit.countries.single: summary.dailyMeters.keys.toSet()}
          : await countryDays(db, lit.lit),
      places: await db.allPlaces(),
      visits: await staysBetween(
          db, DateTime(2000), DateTime.now().add(const Duration(days: 1))),
    );
    if (!mounted || lit != widget.places) return;
    setState(() {
      _summary = summary;
      _details = details;
    });
  }

  /// 年度总结卡。数字用页面上已经算好的，只另外读那一年走过的路。
  Future<void> _openYearCard(
      FootprintSummary summary, _Details d, int year) async {
    final db = ref.read(dbProvider);
    final from = DateTime(year), to = DateTime(year + 1);
    final Replay path;
    try {
      path = await withProgress(context, '正在做 $year 年的总结卡', (_) async {
        final spans = await distinctSpans(db, await recordedSpans(db));
        return loadReplay(db,
            [for (final s in spans) if (s.start.year == year) s], gcj: false);
      });
    } catch (e, st) {
      if (mounted) {
        showFailure(context,
            action: '做总结卡',
            error: e,
            stack: st,
            onRetry: () => _openYearCard(summary, d, year));
      }
      return;
    }
    if (!mounted) return;
    await openSummaryCard(
      context,
      SummaryCardBuilder.year(
        year: year,
        summary: summary,
        countryDays: d.countryDays,
        path: path,
        places: SummaryCardBuilder.placesFrom(d.visits, d.places,
            from: from, to: to),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    super.build(context);
    ref.listen(visitsRefreshProvider, (_, __) => _load());
    final s = _summary, d = _details;
    if (s == null && d == null) {
      return const LoadingState(label: '正在统计走过的路，头一回要久一点');
    }
    // 一个轨迹点都没有时，这页每个数字都是 0、日历整片空白：那不像「还没开始」，
    // 更像坏了。所以整页换成一句能照着做的话。
    if (s == null || s.dailyMeters.isEmpty) {
      return const EmptyState(
        title: '还没有走过的路',
        hint: '回地图页点底部中间那个圆按钮开始记录，或者到「图层与标签」里'
            '「导入轨迹文件」，距离、连续天数和活动日历就会在这里长出来。',
        sprite: PixelSprites.steps,
      );
    }
    final wide = context.isWide;
    final walked = _walked(context, s, d, months: wide ? 12 : 6);
    final habits = [..._hours(context, s), if (d != null) ..._been(context, d)];
    return SingleChildScrollView(
      padding: const EdgeInsets.fromLTRB(20, 16, 20, 40),
      child: wide
          ? Row(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Expanded(flex: 3, child: _column(walked)),
                const SizedBox(width: 40),
                Expanded(flex: 2, child: _column(habits)),
              ],
            )
          : _column([...walked, ...habits]),
    );
  }

  static Widget _column(List<Widget> children) => Column(
      crossAxisAlignment: CrossAxisAlignment.stretch, children: children);

  static Widget _label(BuildContext context, String text) => Text(text,
      style: TextStyle(
          fontSize: 12, color: Theme.of(context).colorScheme.onSurfaceVariant));

  static Widget _section(BuildContext context, String text) => Padding(
        padding: const EdgeInsets.only(top: 22, bottom: 8),
        child: Text(text,
            style: TextStyle(
                fontSize: 14,
                fontWeight: FontWeight.w600,
                color: Theme.of(context).colorScheme.onSurfaceVariant)),
      );

  /// 走了多远、哪几天在走。
  List<Widget> _walked(BuildContext context, FootprintSummary s, _Details? d,
      {required int months}) {
    final now = DateTime.now();
    final longest = s.longestDay!;
    return [
      Row(
        children: [
          Expanded(
            child: Text(fmtDistance(s.totalMeters),
                style: PixelText.display
                    .copyWith(color: Theme.of(context).colorScheme.onSurface)),
          ),
          if (d != null)
            IconButton(
              tooltip: '生成 ${now.year} 年总结卡',
              icon: const Icon(Icons.auto_awesome_rounded),
              onPressed: () => _openYearCard(s, d, now.year),
            ),
        ],
      ),
      _label(
          context,
          '今年 ${fmtDistance(s.metersInYear(now.year))} · '
          '本月 ${fmtDistance(s.metersInMonth(now.year, now.month))} · '
          '最长一天 ${fmtDistance(longest.value)}（${longest.key}）'),
      const SizedBox(height: 18),
      Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Figure('${s.recordedDays}', '记录天数'),
          Figure('${s.currentStreak(now)}', '当前连续'),
          Figure('${s.longestStreakDays}', '最长连续'),
          Figure('${now.difference(s.firstDay!).inDays + 1}', '开始至今'),
        ],
      ),
      _section(context, '活动日历 · 近 $months 个月'),
      ActivityCalendar(daily: s.dailyMeters, months: months, now: now),
      const SizedBox(height: 6),
      _label(context, '颜色越深走得越远：2、10、30 公里各深一档'),
    ];
  }

  /// 一天里几点在走。
  List<Widget> _hours(BuildContext context, FootprintSummary s) {
    final cs = Theme.of(context).colorScheme;
    return [
      _section(context, '一天里的节律'),
      SizedBox(
        height: 56,
        child: CustomPaint(
          painter: _HourBarsPainter(
              s.hourly, cs.primary, cs.onSurface.withValues(alpha: 0.08)),
        ),
      ),
      Row(
        mainAxisAlignment: MainAxisAlignment.spaceBetween,
        children: [
          for (final h in const ['0', '6', '12', '18', '24'])
            _label(context, h)
        ],
      ),
    ];
  }

  /// 在哪些国家待过几天、最常去哪儿。
  List<Widget> _been(BuildContext context, _Details d) {
    final countries = d.countryDays.entries.toList()
      ..sort((a, b) => b.value.length.compareTo(a.value.length));
    final seconds = <int, int>{}, times = <int, int>{};
    for (final v in d.visits) {
      final id = v.placeId;
      if (id == null) continue;
      seconds[id] = (seconds[id] ?? 0) +
          v.endedAt.difference(v.startedAt).inSeconds;
      times[id] = (times[id] ?? 0) + 1;
    }
    final top = d.places.where((p) => times.containsKey(p.id)).toList()
      ..sort((a, b) => times[b.id]!.compareTo(times[a.id]!));
    return [
      // 只去过一个国家的话，天数和「记录天数」是同一个数，不用再说一遍。
      if (countries.length > 1) ...[
        _section(context, '各国待了几天'),
        Wrap(
          spacing: 6,
          runSpacing: 6,
          children: [
            for (final MapEntry(key: name, value: days) in countries.take(12))
              Chip(
                visualDensity: VisualDensity.compact,
                label: Text('$name ${days.length} 天'),
              ),
          ],
        ),
      ],
      if (top.isNotEmpty) ...[
        _section(context, '最常去的地方'),
        for (final p in top.take(5))
          ListTile(
            contentPadding: EdgeInsets.zero,
            leading: Icon(
                p.source == 1 ? Icons.place_rounded : Icons.place_outlined,
                color: Theme.of(context).colorScheme.primary),
            title: Text(p.name),
            subtitle: Text(
                '${times[p.id]} 次 · 一共 ${fmtDuration(Duration(seconds: seconds[p.id]!))}'
                '${p.city != null && !p.name.contains(p.city!) ? ' · ${p.city}' : ''}'),
            onTap: () {
              ref.read(mapFocusProvider.notifier).state =
                  (lat: p.lat, lng: p.lng, zoom: 16);
              context.go('/');
            },
          ),
      ],
    ];
  }
}

/// GitHub-style week columns × 7 rows, most recent week on the right. Cells
/// are crisp squares on the pixel grid; intensity by daily distance.
class ActivityCalendar extends StatelessWidget {
  final Map<String, double> daily;
  final int months;
  final DateTime now;
  const ActivityCalendar(
      {super.key,
      required this.daily,
      required this.months,
      required this.now});

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final text = DefaultTextStyle.of(context).style.copyWith(
        fontSize: MediaQuery.textScalerOf(context).scale(12),
        height: 1.2,
        color: cs.onSurfaceVariant);
    return LayoutBuilder(builder: (context, box) {
      final painter = CalendarPainter(
        daily: daily,
        weeks: (months * 4.4).ceil(),
        width: box.maxWidth,
        now: now,
        on: cs.primary,
        off: cs.onSurface.withValues(alpha: 0.08),
        text: text,
      );
      return CustomPaint(painter: painter, size: painter.size);
    });
  }
}

@visibleForTesting
class CalendarPainter extends CustomPainter {
  CalendarPainter({
    required this.daily,
    required this.weeks,
    required double width,
    required this.now,
    required this.on,
    required this.off,
    required this.text,
  })  : left = text.fontSize! + 8,
        top = text.fontSize! * 1.2 + 4,
        cell = ((width - text.fontSize! - 8) / weeks - _gap).clamp(2.0, 14.0);

  final Map<String, double> daily;
  final int weeks;
  final DateTime now;
  final Color on, off;
  final TextStyle text;

  /// 左边留给星期、上边留给月份。
  final double left, top;
  final double cell;
  static const _gap = 2.0;

  Size get size => Size(left + weeks * (cell + _gap), top + 7 * (cell + _gap));

  /// 倒数第 [weeksAgo] 周、星期 [row]（0 是周一）那一格。
  Rect cellAt(int weeksAgo, int row) => Rect.fromLTWH(
      left + (weeks - 1 - weeksAgo) * (cell + _gap),
      top + row * (cell + _gap),
      cell,
      cell);

  @override
  void paint(Canvas canvas, Size size) {
    void write(String s, Offset at) {
      final p = TextPainter(
          text: TextSpan(text: s, style: text),
          textDirection: TextDirection.ltr)
        ..layout();
      // 月初正好在最后一列时，字会伸到右边外面。
      p.paint(canvas, Offset(math.min(at.dx, size.width - p.width), at.dy));
    }

    for (final (row, name) in const [(0, '一'), (3, '四'), (6, '日')]) {
      write(name,
          Offset(0, cellAt(0, row).center.dy - text.fontSize! * 1.2 / 2));
    }
    final today = DateTime(now.year, now.month, now.day);
    final paint = Paint();
    var month = 0;
    for (var w = weeks - 1; w >= 0; w--) {
      final monday = DateTime(
          today.year, today.month, today.day - (today.weekday - 1) - 7 * w);
      if (monday.month != month && monday.day <= 7) {
        month = monday.month;
        write('$month月', Offset(cellAt(w, 0).left, 0));
      }
      for (var row = 0; row < 7; row++) {
        final day = DateTime(monday.year, monday.month, monday.day + row);
        if (day.isAfter(today)) break;
        final meters = daily[FootprintSummary.dayKey(day)];
        paint.color = meters == null
            ? off
            : on.withValues(
                alpha: meters < 2000
                    ? 0.3
                    : meters < 10000
                        ? 0.55
                        : meters < 30000
                            ? 0.8
                            : 1);
        canvas.drawRect(cellAt(w, row), paint);
      }
    }
  }

  @override
  bool shouldRepaint(CalendarPainter old) =>
      old.daily != daily ||
      old.size != size ||
      old.on != on ||
      old.now.day != now.day;
}

class _HourBarsPainter extends CustomPainter {
  final List<int> hourly;
  final Color on, off;
  _HourBarsPainter(this.hourly, this.on, this.off);
  @override
  void paint(Canvas canvas, Size size) {
    final mx = hourly.fold<int>(0, math.max);
    final w = size.width / 24;
    final p = Paint();
    for (var h = 0; h < 24; h++) {
      final frac = mx == 0 ? 0.0 : hourly[h] / mx;
      final bh = math.max(2.0, frac * size.height);
      p.color = frac == 0 ? off : on.withValues(alpha: 0.35 + 0.65 * frac);
      canvas.drawRect(
          Rect.fromLTWH(h * w + 1, size.height - bh, w - 2, bh), p);
    }
  }

  @override
  bool shouldRepaint(_HourBarsPainter old) =>
      old.hourly != hourly || old.on != on;
}
