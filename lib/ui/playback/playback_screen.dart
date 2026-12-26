import 'package:drift/drift.dart' show Value;
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:intl/intl.dart';

import '../../app/providers.dart';
import '../../data/db/database.dart';
import '../../services/playback/merged_trip_model.dart';
import '../../services/playback/replay_source.dart';
import '../../services/stats/record_spans.dart';
import '../common/adaptive.dart';
import '../common/confirm.dart';
import '../common/empty_state.dart';
import '../common/failure.dart';
import '../common/format.dart';
import '../common/pixel.dart';
import '../common/section_header.dart';
import 'replay_player.dart';

/// 回放：左边（窄屏是整页）按月列出每一次记录，点一条就放。也可以挑几次合起来放，或者
/// 存成一条「合并记录」。
///
/// 导入的世界迷雾只有走过哪儿、没有什么时候走的，放不了，所以不在这里。
class PlaybackScreen extends ConsumerStatefulWidget {
  const PlaybackScreen({super.key});
  @override
  ConsumerState<PlaybackScreen> createState() => _PlaybackScreenState();
}

typedef _Playing = ({List<RecordSpan> spans, String title, bool autoplay});

class _PlaybackScreenState extends ConsumerState<PlaybackScreen> {
  /// 列出来的记录，同一趟只有一次。null 是还没读出来。
  List<RecordSpan>? _all;

  /// 每个图层里的每一次。合并记录记的是哪个图层的，要在这里面找。
  List<RecordSpan> _every = const [];
  Object? _error;
  Map<int, TrackLayer> _layers = const {};
  List<MergedTrip> _trips = const [];

  /// 每次记录走了多少米。要把点过一遍才知道，所以按月算，滚到哪个月算哪个月。
  final _meters = <RecordSpan, double>{};
  final _measuring = <DateTime>{};

  int? _year;
  int? _month;

  /// null 是没在挑。
  Set<RecordSpan>? _picked;

  /// 宽屏时右边放着的。
  _Playing? _open;

  Map<int, String> get _uuids =>
      {for (final l in _layers.values) l.id: l.uuid};

  @override
  void initState() {
    super.initState();
    _load();
  }

  Future<void> _load() async {
    final db = ref.read(dbProvider);
    try {
      final layers = await db.allLayers();
      final trips = await db.allMergedTrips();
      final every = await recordedSpans(db);
      final spans = await distinctSpans(db, every);
      if (!mounted) return;
      setState(() {
        _layers = {for (final l in layers) l.id: l};
        _trips = trips;
        _every = every;
        _all = spans;
        if (spans.isNotEmpty) {
          _open = (spans: [spans.first], title: _titleOf(spans.first), autoplay: false);
        }
      });
    } catch (e, st) {
      debugPrint('[回放] 列记录失败: $e\n$st');
      if (mounted) setState(() => _error = e);
    }
  }

  Future<void> _reloadTrips() async {
    final trips = await ref.read(dbProvider).allMergedTrips();
    if (mounted) setState(() => _trips = trips);
  }

  static DateTime _monthOf(RecordSpan s) =>
      DateTime(s.start.year, s.start.month);

  /// 一个月一批地算，前一批没算完不开下一批。
  Future<void> _lane = Future.value();

  void _measure(DateTime month, List<RecordSpan> spans) {
    if (!_measuring.add(month)) return;
    _lane = _lane.then((_) async {
      if (!mounted) return;
      final meters = await measureSpans(ref.read(dbProvider), spans);
      if (!mounted) return;
      setState(() => _meters.addAll(Map.fromIterables(spans, meters)));
    }).catchError((Object e) {
      debugPrint('[回放] 算里程失败: $e');
    });
  }

  // ── 放 ──────────────────────────────────────────────────────────────

  static String _titleOf(RecordSpan s) =>
      DateFormat('yyyy年M月d日 HH:mm').format(s.start);

  void _play(List<RecordSpan> spans, String title) {
    if (context.isWide) {
      setState(() => _open = (spans: spans, title: title, autoplay: true));
      return;
    }
    Navigator.of(context).push(MaterialPageRoute<void>(
      builder: (_) => Scaffold(
        appBar: AppBar(title: Text(title)),
        body: ReplayPlayer(spans: spans, title: title, layers: _layers),
      ),
    ));
  }

  void _playMany(List<RecordSpan> spans) => spans.length == 1
      ? _play(spans, _titleOf(spans.single))
      : _play(spans, '${spans.length} 次记录合起来');

  // ── 合并记录 ────────────────────────────────────────────────────────

  /// 只记下是哪个图层、哪段时间，轨迹点一个都不动：图层、迷雾、同步都不受影响。
  Future<void> _saveTrip() async {
    final picked = _picked!.toList()..sort((a, b) => a.start.compareTo(b.start));
    final segments = segmentsForSpans(picked, _uuids);
    if (segments.isEmpty) return;
    final name = await _askName('存成一条记录',
        '${DateFormat('M月d日').format(picked.first.start)}的旅程');
    if (name == null) return;
    await ref.read(dbProvider).insertMergedTrip(MergedTripsCompanion.insert(
          name: name,
          segmentsJson: encodeTripSegments(segments),
          createdAt: DateTime.now(),
          updatedAt: Value(DateTime.now()),
        ));
    if (!mounted) return;
    setState(() => _picked = null);
    await _reloadTrips();
  }

  Future<void> _renameTrip(MergedTrip t) async {
    final name = await _askName('改名', t.name);
    if (name == null || name == t.name) return;
    await ref.read(dbProvider).renameMergedTrip(t.id, name);
    await _reloadTrips();
  }

  Future<void> _deleteTrip(MergedTrip t) async {
    if (!await confirmAction(context,
        title: '拆开「${t.name}」？',
        message: '只是不再合在一起，里面的每次记录都还在。',
        action: '拆开',
        danger: false)) {
      return;
    }
    await ref.read(dbProvider).deleteMergedTrip(t.id);
    await _reloadTrips();
  }

  Future<String?> _askName(String title, String initial) async {
    final name = await showDialog<String>(
      context: context,
      builder: (_) => _NameDialog(title: title, initial: initial),
    );
    return name == null || name.trim().isEmpty ? null : name.trim();
  }

  // ── 界面 ────────────────────────────────────────────────────────────

  @override
  Widget build(BuildContext context) {
    final all = _all;
    final picked = _picked;
    final Widget body;
    if (_error != null) {
      body = EmptyState(
        title: failureMessage('读取记录', _error),
        actionLabel: '重试',
        onAction: () {
          setState(() => _error = null);
          _load();
        },
      );
    } else if (all == null) {
      body = const LoadingState();
    } else if (all.isEmpty) {
      body = const SingleChildScrollView(
        child: EmptyState(
          sprite: PixelSprites.steps,
          title: '还没有可以回放的记录',
          hint: '在地图上点中间的按钮开始记录，走一段就有了。'
              '导入的世界迷雾没有时间，放不了。',
        ),
      );
    } else if (context.isWide) {
      final open = _open!;
      body = Row(children: [
        SizedBox(width: 400, child: _list(all)),
        const VerticalDivider(width: 1),
        Expanded(
          child: ReplayPlayer(
            key: ValueKey(open),
            spans: open.spans,
            title: open.title,
            layers: _layers,
            autoplay: open.autoplay,
          ),
        ),
      ]);
    } else {
      body = _list(all);
    }
    return PopScope(
      canPop: picked == null,
      onPopInvokedWithResult: (popped, _) {
        if (!popped) setState(() => _picked = null);
      },
      child: Scaffold(
        appBar: AppBar(
          title: Text(picked == null ? '回放' : '选了 ${picked.length} 次'),
          leading: picked == null
              ? null
              : IconButton(
                  tooltip: '不选了',
                  icon: const Icon(Icons.close),
                  onPressed: () => setState(() => _picked = null),
                ),
          actions: [
            if (picked == null && (all?.length ?? 0) > 1)
              TextButton(
                onPressed: () => setState(() => _picked = {}),
                child: const Text('选几次合起来'),
              ),
          ],
        ),
        body: SafeArea(child: body),
      ),
    );
  }

  Widget _list(List<RecordSpan> all) {
    final picked = _picked;
    final shown = [
      for (final s in all)
        if ((_year == null || s.start.year == _year) &&
            (_month == null || s.start.month == _month))
          s
    ];
    // 一行一项：月份标题是 DateTime，记录是 RecordSpan。几千次记录也只建看得见的。
    final months = <DateTime, List<RecordSpan>>{};
    for (final s in shown) {
      (months[_monthOf(s)] ??= []).add(s);
    }
    final rows = <Object>[
      for (final MapEntry(key: month, value: spans) in months.entries) ...[
        month,
        ...spans,
      ],
    ];
    return Column(children: [
      Expanded(
        child: CustomScrollView(slivers: [
          SliverToBoxAdapter(child: _filters(all, shown)),
          if (picked == null && _trips.isNotEmpty) ...[
            const SliverToBoxAdapter(child: SectionHeader('合并记录')),
            SliverList.builder(
              itemCount: _trips.length,
              itemBuilder: (_, i) => _tripTile(_trips[i]),
            ),
          ],
          SliverList.builder(
            itemCount: rows.length,
            itemBuilder: (_, i) => switch (rows[i]) {
              final DateTime month => _monthHeader(month, months[month]!),
              final RecordSpan s => _spanTile(s, months[_monthOf(s)]!),
              _ => const SizedBox.shrink(),
            },
          ),
        ]),
      ),
      if (picked != null)
        Padding(
          padding: const EdgeInsets.all(8),
          child: Row(children: [
            Expanded(
              child: OutlinedButton(
                onPressed: picked.length < 2 ? null : _saveTrip,
                child: const Text('存成一条'),
              ),
            ),
            const SizedBox(width: 8),
            Expanded(
              child: FilledButton(
                onPressed: picked.isEmpty
                    ? null
                    : () {
                        final spans = picked.toList();
                        setState(() => _picked = null);
                        _playMany(spans);
                      },
                child: const Text('合起来放'),
              ),
            ),
          ]),
        ),
    ]);
  }

  Widget _filters(List<RecordSpan> all, List<RecordSpan> shown) {
    final years = {for (final s in all) s.start.year}.toList();
    final months = {
      for (final s in all)
        if (s.start.year == _year) s.start.month
    }.toList();
    return Padding(
      padding: const EdgeInsets.fromLTRB(16, 4, 8, 0),
      child: Row(children: [
        DropdownButton<int?>(
          value: _year,
          items: [
            const DropdownMenuItem(value: null, child: Text('全部')),
            for (final y in years) DropdownMenuItem(value: y, child: Text('$y 年')),
          ],
          onChanged: (v) => setState(() {
            _year = v;
            _month = null;
          }),
        ),
        const SizedBox(width: 12),
        if (_year != null)
          DropdownButton<int?>(
            value: _month,
            items: [
              const DropdownMenuItem(value: null, child: Text('全年')),
              for (final m in months)
                DropdownMenuItem(value: m, child: Text('$m 月')),
            ],
            onChanged: (v) => setState(() => _month = v),
          ),
        const Spacer(),
        if (_picked != null)
          TextButton(
            onPressed: () => setState(() => _picked = shown.toSet()),
            child: const Text('全选'),
          ),
      ]),
    );
  }

  Widget _monthHeader(DateTime month, List<RecordSpan> spans) {
    _measure(month, spans);
    final total = spans.every(_meters.containsKey)
        ? ' · ${fmtDistance(spans.fold(0, (m, s) => m + _meters[s]!))}'
        : '';
    return SectionHeader(
        '${DateFormat('yyyy年M月').format(month)} · ${spans.length} 次$total');
  }

  Widget _tripTile(MergedTrip t) {
    final spans =
        resolveTripSpans(decodeTripSegments(t.segmentsJson), _every, _uuids);
    final day = DateFormat('yyyy年M月d日');
    return ListTile(
      leading: const Icon(Icons.bookmark_outline),
      title: Text(t.name, maxLines: 1, overflow: TextOverflow.ellipsis),
      subtitle: Text(
          spans.isEmpty
              ? '里面的记录都已经不在了'
              : '${day.format(spans.last.start)}起 · ${spans.length} 次',
          maxLines: 1,
          overflow: TextOverflow.ellipsis),
      onTap: spans.isEmpty ? null : () => _play(spans, t.name),
      trailing: PopupMenuButton<VoidCallback>(
        tooltip: '「${t.name}」的更多操作',
        onSelected: (run) => run(),
        itemBuilder: (_) => [
          PopupMenuItem(value: () => _renameTrip(t), child: const Text('改名')),
          PopupMenuItem(value: () => _deleteTrip(t), child: const Text('拆开')),
        ],
      ),
    );
  }

  Widget _spanTile(RecordSpan s, List<RecordSpan> month) {
    _measure(_monthOf(s), month);
    final picked = _picked;
    final layer = _layers[s.layerId];
    final when = '${DateFormat('M月d日 HH:mm').format(s.start)}'
        ' – ${DateFormat('HH:mm').format(s.end)}';
    void toggle() => setState(() {
          final set = _picked ??= {};
          if (!set.remove(s)) set.add(s);
        });
    return ListTile(
      selected: picked == null
          ? context.isWide && _open?.spans.length == 1 && _open!.spans.single == s
          : picked.contains(s),
      leading: Icon(Icons.route_rounded, color: layerColor(layer)),
      title: Text(when, maxLines: 1, overflow: TextOverflow.ellipsis),
      subtitle: Text(
          [
            if (_meters[s] case final m?) fmtDistance(m),
            fmtDuration(s.duration),
            if (_layers.length > 1 && layer != null) layer.name,
          ].join(' · '),
          maxLines: 1,
          overflow: TextOverflow.ellipsis),
      trailing: picked == null
          ? null
          : Semantics(
              label: '选 $when',
              child: Checkbox(
                  value: picked.contains(s), onChanged: (_) => toggle())),
      onTap: picked == null ? () => _play([s], _titleOf(s)) : toggle,
      onLongPress: toggle,
    );
  }
}

class _NameDialog extends StatefulWidget {
  const _NameDialog({required this.title, required this.initial});
  final String title, initial;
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

  void _done() => Navigator.of(context).pop(_name.text);

  @override
  Widget build(BuildContext context) => AlertDialog(
        title: Text(widget.title),
        content: TextField(
          controller: _name,
          autofocus: true,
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
