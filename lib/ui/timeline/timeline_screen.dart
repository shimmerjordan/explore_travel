import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';
import 'package:intl/intl.dart';

import '../../app/providers.dart';
import '../../core/geo_math.dart' show haversineMeters;
import '../../data/db/database.dart';
import '../../services/stats/footprint_stats.dart';
import '../../services/visits/distinct_visits.dart';
import '../../services/visits/visit_builder.dart' show kUnnamedPlace;
import '../common/adaptive.dart';
import '../common/empty_state.dart';
import '../common/failure.dart';
import '../common/format.dart';
import '../common/pixel.dart';
import '../journal/journal_page.dart' show openJournalDetail;
import '../widgets/responsive_content.dart';

/// 足迹时间轴：一天里待过哪些地方、中间怎么走的，手账按时间插在里面。到访是从轨迹认出来的
/// （见 `VisitEngine`），在这里确认、起名、归并、删除。
class TimelineScreen extends ConsumerStatefulWidget {
  const TimelineScreen({super.key});
  @override
  ConsumerState<TimelineScreen> createState() => _TimelineScreenState();
}

String _key(DateTime d) => DateFormat('yyyy-MM-dd').format(d);

DateTime _dateOf(DateTime t) => DateTime(t.year, t.month, t.day);

String _weekday(DateTime d) => '一二三四五六日'[d.weekday - 1];

String _clock(DateTime t) => DateFormat('HH:mm').format(t);

class _TimelineScreenState extends ConsumerState<TimelineScreen> {
  /// 选中的日子，第一次读完之前为空。
  DateTime? _day;

  /// 有轨迹或手账的日子。
  Set<String> _days = const {};
  _DayData? _data;
  Object? _error;
  bool _redoing = false;

  /// 连着换几天时，先发出去的那次读可能后到，只认最后一次。
  int _turn = 0;

  @override
  void initState() {
    super.initState();
    _load();
    // 刚录的也要看得到。网页版只展示同步来的，不自己认。
    if (!ref.read(viewOnlyProvider)) {
      unawaited(ref.read(visitEngineProvider).catchUp());
    }
  }

  Future<void> _load() async {
    final turn = ++_turn;
    final db = ref.read(dbProvider);
    try {
      final days = await db.daysWithContent();
      final day = _day ?? _latest(days);
      final data = await _DayData.load(db, day);
      if (!mounted || turn != _turn) return;
      setState(() {
        _days = days;
        _day = day;
        _data = data;
        _error = null;
      });
    } catch (e) {
      if (mounted && turn == _turn) setState(() => _error = e);
    }
  }

  /// 最近有记录的那天，打开就有东西看。
  static DateTime _latest(Set<String> days) {
    final today = _key(DateTime.now());
    final past = days.where((d) => d.compareTo(today) <= 0).toList()..sort();
    return DateTime.parse(past.lastOrNull ?? today);
  }

  void _pick(DateTime d) {
    setState(() => _day = _dateOf(d));
    _load();
  }

  bool _selectable(DateTime d) =>
      d == _day || _days.contains(_key(d)) || _key(d) == _key(DateTime.now());

  Future<void> _pickFromCalendar() async {
    final picked = await showDatePicker(
      context: context,
      initialDate: _day,
      firstDate: _firstDate,
      lastDate: _lastDate,
      selectableDayPredicate: _selectable,
    );
    if (picked != null) _pick(picked);
  }

  /// 导入的老照片、补记的手账，日子可以很早。
  static final _firstDate = DateTime(1900);

  /// 选中的日子可能在今天之后（设备时间走错时记下的手账），日历要够得到它。
  DateTime get _lastDate {
    final today = _dateOf(DateTime.now());
    return _day!.isAfter(today) ? _day! : today;
  }

  Future<void> _redo() async {
    final day = _day!;
    setState(() => _redoing = true);
    try {
      await ref.read(visitEngineProvider).detectRange(
          day, DateTime(day.year, day.month, day.day + 1));
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
            const SnackBar(content: Text('这一天去过的地方重新认过了')));
      }
    } catch (e, st) {
      if (mounted) showFailure(context, action: '重新识别', error: e, stack: st);
    }
    if (mounted) setState(() => _redoing = false);
  }

  @override
  Widget build(BuildContext context) {
    ref.listen(visitsRefreshProvider, (_, __) => _load());
    ref.listen(journalRefreshProvider, (_, __) => _load());
    final day = _day, data = _data;
    final wide = context.isWide;
    return Scaffold(
      appBar: AppBar(
        title: Text('足迹时间轴',
            style: PixelText.headline
                .copyWith(color: Theme.of(context).colorScheme.onSurface)),
        actions: [
          if (!wide)
            IconButton(
              tooltip: '选择日期',
              icon: const Icon(Icons.calendar_month_rounded),
              onPressed: day == null ? null : _pickFromCalendar,
            ),
          if (!ref.watch(viewOnlyProvider))
            IconButton(
              tooltip: '重新识别这一天去过的地方',
              icon: const Icon(Icons.refresh_rounded),
              onPressed: day == null || _redoing ? null : _redo,
            ),
        ],
      ),
      body: _error != null
          ? EmptyState(
              title: failureMessage('读取时间轴', _error),
              sprite: PixelSprites.map,
              actionLabel: '重试',
              onAction: _load,
            )
          : day == null || data == null
              ? const LoadingState()
              : wide
                  ? Row(children: [
                      SizedBox(
                        width: 340,
                        child: SingleChildScrollView(
                          child: Column(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: [
                              CalendarDatePicker(
                                key: ValueKey(day),
                                initialDate: day,
                                firstDate: _firstDate,
                                lastDate: _lastDate,
                                selectableDayPredicate: _selectable,
                                onDateChanged: _pick,
                              ),
                              Padding(
                                padding: const EdgeInsets.all(16),
                                child: _Summary(data),
                              ),
                            ],
                          ),
                        ),
                      ),
                      const VerticalDivider(width: 1),
                      Expanded(
                          child: ResponsiveContent(child: _DayList(data))),
                    ])
                  : Column(children: [
                      _DayStrip(day: day, days: _days, onPick: _pick),
                      const Divider(height: 1),
                      Expanded(child: _DayList(data, header: _Summary(data))),
                    ]),
    );
  }
}

// ─── 一天的内容 ─────────────────────────────────────────────────────────────

sealed class _Item {
  const _Item(this.at);
  final DateTime at;
}

class _Stay extends _Item {
  _Stay(this.visit, this.twins, this.place) : super(visit.startedAt);
  final Visit visit;

  /// 别的图层里认出来的同一次停留。
  final List<Visit> twins;
  final Place? place;

  bool get confirmed => visit.status == 1;
  bool get unsure => !confirmed && visit.confidence < 70;
  String get name => place?.name ?? kUnnamedPlace;
}

class _Leg extends _Item {
  const _Leg(super.at, this.to, this.meters);
  final DateTime to;
  final double meters;
}

class _Note extends _Item {
  _Note(this.entry) : super(entry.time);
  final JournalEntry entry;
}

class _DayData {
  const _DayData(this.date, this.items, this.doubtful, this.points);
  final DateTime date;

  /// 停留、路程、手账，按时间排好。
  final List<_Item> items;

  /// 多半不是停留的，收在最后。
  final List<_Stay> doubtful;
  final int points;

  static Future<_DayData> load(AppDb db, DateTime date) async {
    final next = DateTime(date.year, date.month, date.day + 1);
    final end = next.subtract(const Duration(seconds: 1));
    final layers = await db.allLayers();
    final points = await db.cleanPoints([for (final l in layers) l.id],
        from: date, to: end);
    final places = {for (final p in await db.allPlaces()) p.id: p};
    final stays = [
      for (final (:visit, :twins) in distinctVisits([
        for (final v in await db.visitsBetween(date, end))
          if (v.status != 2) v
      ]))
        _Stay(visit, twins, places[visit.placeId]),
    ];
    bool sure(_Stay s) => s.confirmed || s.visit.confidence >= 40;
    final shown = stays.where(sure).toList();

    final items = <_Item>[
      ...shown,
      for (final j in await db.journalBetween(date, end)) _Note(j),
    ];
    var from = date;
    void walk(DateTime to) {
      final leg = _legBetween(points, from, to);
      if (leg != null) items.add(leg);
    }

    for (final s in shown) {
      walk(s.at);
      if (s.visit.endedAt.isAfter(from)) from = s.visit.endedAt;
    }
    walk(next);
    items.sort((a, b) => a.at.compareTo(b.at));
    return _DayData(
        date, items, stays.where((s) => !sure(s)).toList(), points.length);
  }

  /// [from] 到 [to] 之间走了多远，不到一百米不算。
  static _Leg? _legBetween(
      List<TrackPoint> points, DateTime from, DateTime to) {
    final part = [
      for (final p in points)
        if (!p.time.isBefore(from) && !p.time.isAfter(to)) p
    ];
    final meters = pathDistanceMeters(part);
    if (meters < 100) return null;
    final times = part.map((p) => p.time);
    return _Leg(times.reduce((a, b) => a.isBefore(b) ? a : b),
        times.reduce((a, b) => a.isAfter(b) ? a : b), meters);
  }
}

// ─── 日期 ───────────────────────────────────────────────────────────────────

/// 一条往回滑不到头的日期，最右边是今天。有记录的日子加粗带点。
class _DayStrip extends StatefulWidget {
  const _DayStrip(
      {required this.day, required this.days, required this.onPick});
  final DateTime day;
  final Set<String> days;
  final ValueChanged<DateTime> onPick;

  @override
  State<_DayStrip> createState() => _DayStripState();
}

class _DayStripState extends State<_DayStrip> {
  static const _width = 52.0;

  late final _scroll = ScrollController(initialScrollOffset: _offset);

  /// 选中的那天左右各露出三天。
  double get _offset {
    DateTime utc(DateTime d) => DateTime.utc(d.year, d.month, d.day);
    final ago = utc(DateTime.now()).difference(utc(widget.day)).inDays;
    return math.max(0, ago - 3) * _width;
  }

  @override
  void didUpdateWidget(_DayStrip old) {
    super.didUpdateWidget(old);
    if (old.day != widget.day) {
      _scroll.animateTo(_offset,
          duration: const Duration(milliseconds: 250), curve: Curves.easeOut);
    }
  }

  @override
  void dispose() {
    _scroll.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final today = DateTime.now();
    return SizedBox(
      height: 28 + MediaQuery.textScalerOf(context).scale(44),
      child: ListView.builder(
        controller: _scroll,
        scrollDirection: Axis.horizontal,
        reverse: true,
        itemExtent: _width,
        itemBuilder: (context, ago) =>
            _chip(DateTime(today.year, today.month, today.day - ago)),
      ),
    );
  }

  Widget _chip(DateTime d) {
    final cs = Theme.of(context).colorScheme;
    final text = Theme.of(context).textTheme;
    final selected = d == widget.day;
    final has = widget.days.contains(_key(d));
    return Semantics(
      label: '${d.month}月${d.day}日 周${_weekday(d)}${has ? '，有记录' : ''}',
      button: true,
      selected: selected,
      onTap: () => widget.onPick(d),
      excludeSemantics: true,
      child: InkWell(
        onTap: () => widget.onPick(d),
        child: Container(
          margin: const EdgeInsets.symmetric(horizontal: 2, vertical: 6),
          decoration: BoxDecoration(
            color: selected ? cs.primaryContainer : null,
            borderRadius: BorderRadius.circular(8),
          ),
          child: Column(
            mainAxisAlignment: MainAxisAlignment.center,
            children: [
              // 滑远了要知道到了几月。
              Text(d.day == 1 ? '${d.month}月' : _weekday(d),
                  style: text.bodySmall?.copyWith(color: cs.onSurfaceVariant)),
              Text(
                '${d.day}',
                style: text.titleMedium?.copyWith(
                  fontWeight: has ? FontWeight.w800 : FontWeight.w300,
                  color: selected ? cs.onPrimaryContainer : cs.onSurface,
                ),
              ),
              Container(
                width: 4,
                height: 4,
                margin: const EdgeInsets.only(top: 2),
                decoration: BoxDecoration(
                    color: has ? cs.primary : null, shape: BoxShape.circle),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

class _Summary extends StatelessWidget {
  const _Summary(this.data);
  final _DayData data;

  @override
  Widget build(BuildContext context) {
    final d = data.date;
    final text = Theme.of(context).textTheme;
    Widget stat(String value, String label) => Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(value, style: PixelText.headline),
            Text(label,
                style: text.bodySmall?.copyWith(
                    color: Theme.of(context).colorScheme.onSurfaceVariant)),
          ],
        );
    final legs = data.items.whereType<_Leg>();
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Text(
            '${d.year == DateTime.now().year ? '' : '${d.year}年'}'
            '${d.month}月${d.day}日 周${_weekday(d)}',
            style: text.titleMedium),
        const SizedBox(height: 8),
        Wrap(spacing: 20, runSpacing: 8, children: [
          stat(fmtDistance(legs.fold(0, (sum, l) => sum + l.meters)), '路程'),
          stat('${data.items.whereType<_Stay>().length}', '到访'),
          stat('${data.points}', '定位点'),
        ]),
      ],
    );
  }
}

// ─── 列表 ───────────────────────────────────────────────────────────────────

class _DayList extends ConsumerWidget {
  const _DayList(this.data, {this.header});
  final _DayData data;
  final Widget? header;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final doubtful = data.doubtful;
    return ListView(
      padding: const EdgeInsets.fromLTRB(16, 12, 16, 32),
      children: [
        if (header != null) ...[header!, const SizedBox(height: 12)],
        if (data.items.isEmpty && doubtful.isEmpty)
          EmptyState(
            title: data.points == 0 ? '这一天没有记录' : '这一天没有停留，也没走多远',
            hint: '有轨迹或手账的日子，日期会加粗。',
            sprite: PixelSprites.map,
            expand: false,
          ),
        for (final item in data.items)
          switch (item) {
            _Stay() => _StayTile(item, data.date),
            _Leg() => _LegTile(item),
            _Note() => _NoteTile(item.entry),
          },
        if (doubtful.isNotEmpty)
          Theme(
            data: Theme.of(context).copyWith(dividerColor: Colors.transparent),
            child: ExpansionTile(
              tilePadding: EdgeInsets.zero,
              title: Text('还有 ${doubtful.length} 处像是停留，不太确定',
                  style: Theme.of(context).textTheme.bodySmall),
              children: [for (final s in doubtful) _StayTile(s, data.date)],
            ),
          ),
      ],
    );
  }
}

enum _Act { confirm, name, assign, map, delete }

class _StayTile extends ConsumerWidget {
  const _StayTile(this.stay, this.date);
  final _Stay stay;
  final DateTime date;

  Visit get visit => stay.visit;

  /// 不在这一天的写日期：隔夜、连着几天的停留，光写钟点会看成当天的。
  String _short(DateTime t) =>
      _dateOf(t) == date ? _clock(t) : '${t.month}/${t.day}';

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final cs = Theme.of(context).colorScheme;
    final text = Theme.of(context).textTheme;
    final small = text.bodySmall?.copyWith(color: cs.onSurfaceVariant);
    final city = stay.place?.city ?? '';
    final readOnly = ref.watch(viewOnlyProvider);
    return InkWell(
      onTap: () =>
          readOnly ? _showOnMap(context, ref) : _openActions(context, ref),
      borderRadius: BorderRadius.circular(10),
      child: Padding(
        padding: const EdgeInsets.symmetric(vertical: 8),
        child: Row(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            SizedBox(
              width: 48,
              child: Column(children: [
                Text(_short(visit.startedAt), style: text.bodySmall),
                Text(_short(visit.endedAt), style: small),
              ]),
            ),
            const SizedBox(width: 8),
            Container(
              width: 12,
              height: 12,
              margin: const EdgeInsets.only(top: 3),
              decoration: BoxDecoration(
                shape: BoxShape.circle,
                color: stay.confirmed ? cs.primary : null,
                border: Border.all(color: cs.primary, width: 2),
              ),
            ),
            const SizedBox(width: 12),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(stay.name,
                      style: text.titleSmall
                          ?.copyWith(fontWeight: FontWeight.w600)),
                  Text(
                    [
                      fmtDuration(
                          visit.endedAt.difference(visit.startedAt)),
                      if (city.isNotEmpty && !stay.name.contains(city)) city,
                      if (stay.unsure) '不太确定',
                    ].join(' · '),
                    style: small,
                  ),
                ],
              ),
            ),
            if (!readOnly)
              Icon(Icons.more_horiz_rounded, color: cs.outline, size: 20),
          ],
        ),
      ),
    );
  }

  void _showOnMap(BuildContext context, WidgetRef ref) {
    ref.read(mapFocusProvider.notifier).state =
        (lat: visit.lat, lng: visit.lng, zoom: 16);
    context.go('/');
  }

  Future<void> _openActions(BuildContext context, WidgetRef ref) async {
    final act = await showAppSheet<_Act>(
      context: context,
      title: stay.name,
      builder: (context) {
        final error = Theme.of(context).colorScheme.error;
        Widget item(IconData icon, String label, _Act act, [Color? color]) =>
            ListTile(
              leading: Icon(icon, color: color),
              title: Text(label, style: TextStyle(color: color)),
              onTap: () => Navigator.of(context).pop(act),
            );
        final v = visit;
        String full(DateTime t) => '${t.month}月${t.day}日 ${_clock(t)}';
        return Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Padding(
              padding: const EdgeInsets.fromLTRB(16, 0, 16, 8),
              child: Text(
                  '${full(v.startedAt)} 到 '
                  '${_dateOf(v.startedAt) == _dateOf(v.endedAt) ? _clock(v.endedAt) : full(v.endedAt)}',
                  style: Theme.of(context).textTheme.bodySmall),
            ),
            if (!stay.confirmed)
              item(Icons.check_circle_outline_rounded, '确认来过这里',
                  _Act.confirm),
            item(Icons.drive_file_rename_outline_rounded, '给地点起名',
                _Act.name),
            item(Icons.merge_rounded, '归到别的地点', _Act.assign),
            item(Icons.map_outlined, '在地图上看', _Act.map),
            item(Icons.delete_outline_rounded, '删除，以后不再提', _Act.delete,
                error),
          ],
        );
      },
    );
    if (act == null || !context.mounted) return;
    final engine = ref.read(visitEngineProvider);
    switch (act) {
      case _Act.confirm:
        await engine.confirm(visit);
      case _Act.name:
        final name = await showDialog<String>(
            context: context,
            builder: (_) => _NameDialog(
                stay.name.endsWith(kUnnamedPlace) ? '' : stay.name));
        if (name != null) await engine.namePlace(visit, name);
      case _Act.assign:
        final place = await _pickPlace(context, ref);
        if (place != null) await engine.assignPlace(visit, place.id);
      case _Act.map:
        _showOnMap(context, ref);
      case _Act.delete:
        final gone = [visit, ...stay.twins];
        final messenger = ScaffoldMessenger.of(context);
        await engine.remove(gone);
        messenger.showSnackBar(SnackBar(
          content: const Text('删掉了，以后不再提'),
          action: SnackBarAction(
              label: '撤销', onPressed: () => engine.remove(gone, undo: true)),
        ));
    }
  }

  Future<Place?> _pickPlace(BuildContext context, WidgetRef ref) async {
    double away(Place p) =>
        haversineMeters(visit.lat, visit.lng, p.lat, p.lng);
    final near = [
      for (final p in await ref.read(dbProvider).namedPlaces())
        if (p.id != visit.placeId) p
    ]..sort((a, b) => away(a).compareTo(away(b)));
    if (!context.mounted) return null;
    if (near.isEmpty) {
      ScaffoldMessenger.of(context)
          .showSnackBar(const SnackBar(content: Text('还没有别的有名字的地点')));
      return null;
    }
    return showAppSheet<Place>(
      context: context,
      title: '归到哪个地点',
      builder: (context) => Column(children: [
        for (final p in near.take(30))
          ListTile(
            leading: Icon(
                p.source == 1 ? Icons.place_rounded : Icons.place_outlined),
            title: Text(p.name),
            subtitle: Text([
              '${fmtDistance(away(p))} 外',
              if (p.city?.isNotEmpty ?? false) p.city!,
            ].join(' · ')),
            onTap: () => Navigator.of(context).pop(p),
          ),
      ]),
    );
  }
}

/// 问地点叫什么，返回去掉首尾空格的名字；没填、取消都是 null。
class _NameDialog extends StatefulWidget {
  const _NameDialog(this.initial);
  final String initial;

  @override
  State<_NameDialog> createState() => _NameDialogState();
}

class _NameDialogState extends State<_NameDialog> {
  late final _name = TextEditingController(text: widget.initial);

  @override
  void dispose() {
    _name.dispose();
    super.dispose();
  }

  void _done() {
    final name = _name.text.trim();
    Navigator.of(context).pop(name.isEmpty ? null : name);
  }

  @override
  Widget build(BuildContext context) => AlertDialog(
        scrollable: true,
        title: const Text('这个地点叫什么'),
        content: TextField(
          controller: _name,
          autofocus: true,
          decoration: const InputDecoration(hintText: '家 / 公司 / 常去的咖啡馆…'),
          onSubmitted: (_) => _done(),
        ),
        actions: [
          TextButton(
              onPressed: () => Navigator.of(context).pop(),
              child: const Text('取消')),
          FilledButton(onPressed: _done, child: const Text('保存')),
        ],
      );
}

class _LegTile extends StatelessWidget {
  const _LegTile(this.leg);
  final _Leg leg;

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final took = leg.to.difference(leg.at);
    final mode = travelModeLabel(leg.meters / 1000 / (took.inSeconds / 3600));
    return Padding(
      padding: const EdgeInsets.fromLTRB(56, 2, 0, 2),
      child: Row(children: [
        Container(
          width: 12,
          alignment: Alignment.center,
          child: Container(width: 2, height: 28, color: cs.outlineVariant),
        ),
        const SizedBox(width: 12),
        Icon(
            switch (mode) {
              '步行' => Icons.directions_walk_rounded,
              '骑行' => Icons.directions_bike_rounded,
              '驾车' => Icons.directions_car_rounded,
              _ => Icons.train_rounded,
            },
            size: 16,
            color: cs.onSurfaceVariant),
        const SizedBox(width: 6),
        Expanded(
          child: Text(
            '$mode ${fmtDistance(leg.meters)} · ${fmtDuration(took)}',
            style: Theme.of(context)
                .textTheme
                .bodySmall
                ?.copyWith(color: cs.onSurfaceVariant),
          ),
        ),
      ]),
    );
  }
}

class _NoteTile extends ConsumerWidget {
  const _NoteTile(this.entry);
  final JournalEntry entry;

  @override
  Widget build(BuildContext context, WidgetRef ref) => InkWell(
        onTap: () => openJournalDetail(context, ref, entry),
        borderRadius: BorderRadius.circular(10),
        child: Container(
          constraints: const BoxConstraints(minHeight: 48),
          padding: const EdgeInsets.only(left: 56),
          child: Row(children: [
            Icon(Icons.auto_stories_rounded,
                size: 16, color: Theme.of(context).colorScheme.tertiary),
            const SizedBox(width: 10),
            Expanded(
              child: Text('${_clock(entry.time)}  ${entry.title}',
                  overflow: TextOverflow.ellipsis),
            ),
          ]),
        ),
      );
}
