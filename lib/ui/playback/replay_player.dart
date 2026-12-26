import 'dart:async';
import 'dart:math' as math;
import 'dart:ui' as ui;

import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/scheduler.dart' show Ticker;
import 'package:flutter_map/flutter_map.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:intl/intl.dart';
import 'package:latlong2/latlong.dart';

import '../../app/providers.dart';
import '../../core/prefs.dart';
import '../../data/db/database.dart';
import '../../services/geo/coord_converter.dart';
import '../../services/map/tile_providers.dart';
import '../../services/playback/keep_awake.dart';
import '../../services/playback/quick_video_encoder_sink.dart';
import '../../services/playback/replay_model.dart';
import '../../services/playback/replay_source.dart';
import '../../services/playback/replay_video_exporter.dart';
import '../../services/stats/record_spans.dart';
import '../../services/stats/summary_card_builder.dart';
import '../../services/visits/distinct_visits.dart';
import '../common/empty_state.dart';
import '../common/failure.dart';
import '../common/format.dart';
import '../common/map_chrome.dart';
import '../common/trail_lines.dart';
import '../stats/summary_card_screen.dart';
import 'replay_export.dart';

/// 进度条的读屏播报值。`Slider` 默认念的是「37%」——回放里毫无意义；这里念的
/// 是进度条右边那个真实时刻，跨天时带上日期。
String replayProgressSemanticValue(
        {required DateTime real, required bool multiDay}) =>
    '已播放到 ${DateFormat(multiDay ? 'M 月 d 日 HH:mm' : 'HH:mm:ss').format(real)}';

Color layerColor(TrackLayer? l) =>
    Color(l?.pathColor ?? l?.colorValue ?? MapChrome.brand.toARGB32());

/// 放一次记录，或者合起来的几次：上面地图，下面一排控制。不带标题栏，整页用、嵌在列表
/// 右边都行。
///
/// 换一批记录要给一个新的 key，整个重来。
class ReplayPlayer extends ConsumerStatefulWidget {
  const ReplayPlayer({
    super.key,
    required this.spans,
    required this.title,
    required this.layers,
    this.autoplay = true,
  });

  final List<RecordSpan> spans;

  /// 总结卡上用的标题。
  final String title;
  final Map<int, TrackLayer> layers;

  /// 不自动放的话，先把整条路画出来等着。
  final bool autoplay;

  @override
  ConsumerState<ReplayPlayer> createState() => _ReplayPlayerState();
}

class _ReplayPlayerState extends ConsumerState<ReplayPlayer>
    with SingleTickerProviderStateMixin {
  final _map = MapController();

  /// 导出视频时只截这一块，控制条不进画面。
  final _frame = GlobalKey();
  late final Ticker _ticker;

  Replay? _replay;
  Object? _error;
  List<JournalEntry> _journals = const [];

  /// 放到哪儿了。放在 [ValueNotifier] 里：播放时每秒变三十次，只让线、线头和进度条
  /// 跟着重画，底图和整页都不动。
  final _cursor = ValueNotifier(Duration.zero);
  bool _playing = false;
  double _speed = 1;
  bool _follow = false;
  bool _showPeers = true;
  bool _showJournals = true;
  bool _exporting = false;

  static const _speeds = [0.5, 1.0, 2.0, 4.0];

  @override
  void initState() {
    super.initState();
    _ticker = createTicker(_tick);
    _load();
  }

  @override
  void dispose() {
    if (_playing) KeepAwake.hold(false);
    _ticker.dispose();
    _cursor.dispose();
    _map.dispose();
    super.dispose();
  }

  Future<void> _load() async {
    final db = ref.read(dbProvider);
    try {
      final replay = await loadReplay(db, widget.spans,
          gcj: CoordConverter.needsGcj02(
              ref.read(settingsProvider).mapProvider));
      final journals = await _journalsAlong(db);
      if (!mounted) return;
      setState(() {
        _replay = replay;
        _journals = journals;
        _cursor.value = replay.timeline.total;
      });
      if (widget.autoplay && replay.own.isNotEmpty) _play();
    } catch (e, st) {
      debugPrint('[回放] 读取失败: $e\n$st');
      if (mounted) setState(() => _error = e);
    }
  }

  (DateTime, DateTime) get _range => (
        widget.spans.map((s) => s.start).reduce((a, b) => a.isBefore(b) ? a : b),
        widget.spans.map((s) => s.end).reduce((a, b) => a.isAfter(b) ? a : b),
      );

  /// 那几次记录期间写的手账。常常是到了地方坐下来才写，前后各宽限半小时。
  Future<List<JournalEntry>> _journalsAlong(AppDb db) async {
    const pad = Duration(minutes: 30);
    final (from, to) = _range;
    final all = await db.journalBetween(from.subtract(pad), to.add(pad));
    return [
      for (final j in all)
        if (widget.spans.any((s) =>
            j.time.isAfter(s.start.subtract(pad)) &&
            j.time.isBefore(s.end.add(pad))))
          j
    ];
  }

  LatLng _toDisplay(double lat, double lng) {
    if (!CoordConverter.needsGcj02(ref.read(settingsProvider).mapProvider)) {
      return LatLng(lat, lng);
    }
    final g = CoordConverter.wgs84ToGcj02(lat, lng);
    return LatLng(g.lat, g.lng);
  }

  // ── 播放 ────────────────────────────────────────────────────────────

  /// 不管录了多久，一倍速都是半分钟放完；录了不到半分钟的按真实快慢放。
  double get _pace =>
      math.max(1, _replay!.timeline.total.inMilliseconds / 30000) * _speed;

  Duration _lastTick = Duration.zero;

  void _play() {
    if (_cursor.value >= _replay!.timeline.total) _cursor.value = Duration.zero;
    _lastTick = Duration.zero;
    _ticker.start();
    KeepAwake.hold(true);
    setState(() => _playing = true);
  }

  void _pause() {
    if (!_playing) return;
    _ticker.stop();
    KeepAwake.hold(false);
    setState(() => _playing = false);
  }

  void _tick(Duration elapsed) {
    var dt = elapsed - _lastTick;
    // 每秒三十次足够顺，跟满刷新率只是白费电。
    if (dt < const Duration(milliseconds: 30)) return;
    _lastTick = elapsed;
    // 隔得更久是被别的页面盖住过、或者切到后台又回来，别让线一下蹿出去。
    if (dt > const Duration(milliseconds: 100)) {
      dt = const Duration(milliseconds: 100);
    }
    final total = _replay!.timeline.total;
    final next = _cursor.value + dt * _pace;
    _seek(next < total ? next : total);
    if (next >= total) _pause();
  }

  void _seek(Duration to) {
    _cursor.value = to;
    if (_follow) _centerOnHead();
  }

  void _centerOnHead() {
    final at = _replay!.timeline.locate(_cursor.value).at;
    for (final t in _replay!.own) {
      if (t.headAt(at) case final head?) {
        _map.move(head, _map.camera.zoom);
        return;
      }
    }
  }

  void _toggleFollow() {
    setState(() => _follow = !_follow);
    if (!_follow) return _showWhole();
    _map.move(_map.camera.center, math.max(_map.camera.zoom, 14));
    _centerOnHead();
  }

  CameraFit get _whole => CameraFit.coordinates(
      coordinates: _replay!.points.toList(),
      padding: const EdgeInsets.all(32),
      maxZoom: 16);

  void _showWhole() => _map.fitCamera(_whole);

  // ── 界面 ────────────────────────────────────────────────────────────

  @override
  Widget build(BuildContext context) {
    final replay = _replay;
    if (_error != null) {
      return EmptyState(
        title: failureMessage('读取记录', _error),
        actionLabel: '重试',
        onAction: () {
          setState(() => _error = null);
          _load();
        },
      );
    }
    if (replay == null) {
      return LoadingState(
          label: widget.spans.length == 1
              ? '正在读取…'
              : '正在读取 ${widget.spans.length} 次记录…');
    }
    if (replay.own.isEmpty) {
      return const EmptyState(title: '这次记录里没有能画出来的路');
    }
    return Column(children: [
      Expanded(
        child: Stack(children: [
          RepaintBoundary(
              key: _frame,
              child: Semantics(label: '回放地图', child: _mapView(replay))),
          Positioned(
              left: 0, right: 0, bottom: 12, child: Center(child: _skip(replay))),
        ]),
      ),
      _controls(replay),
    ]);
  }

  Widget _mapView(Replay replay) {
    final s = ref.watch(settingsProvider);
    return FlutterMap(
      mapController: _map,
      options: MapOptions(
        initialCameraFit: _whole,
        interactionOptions: const InteractionOptions(
            flags: InteractiveFlag.all & ~InteractiveFlag.rotate),
        onPositionChanged: (_, byHand) {
          if (byHand && _follow) setState(() => _follow = false);
        },
      ),
      children: [
        buildTileLayer(
          provider: s.mapProvider,
          style: s.mapStyle,
          customOsmUrl: s.customOsmTileUrl,
          ovitalUrl: s.ovitalTileUrl,
        ),
        ValueListenableBuilder(
          valueListenable: _cursor,
          builder: (_, cursor, __) =>
              _trails(replay, replay.timeline.locate(cursor).at, s),
        ),
        if (_showJournals && _journals.isNotEmpty)
          MarkerLayer(markers: [
            for (final j in _journals)
              Marker(
                point: _toDisplay(j.lat, j.lng),
                width: 32,
                height: 32,
                child: Tooltip(
                  message: j.title,
                  child: const _Dot(
                      color: MapChrome.journalPin,
                      child: Icon(Icons.menu_book_rounded,
                          size: 16, color: MapChrome.onChrome)),
                ),
              ),
          ]),
        ValueListenableBuilder(
          valueListenable: _cursor,
          builder: (_, cursor, __) =>
              _heads(replay, replay.timeline.locate(cursor).at, s),
        ),
      ],
    );
  }

  Color _colorOf(ReplayTrack t, AppSettings s) => t.peerId == null
      ? layerColor(widget.layers[t.layerId])
      : Color(s.peerColor(t.peerId!) ??
          Colors.primaries[t.peerId!.hashCode % Colors.primaries.length]
              .toARGB32());

  bool _shown(ReplayTrack t) => _showPeers || t.peerId == null;

  /// 走完的线。多走完一条才换新的，其余时候交回同一个部件，地图就不会重算它。
  Widget? _finished;
  Object? _finishedKey;

  Widget _trails(Replay replay, int at, AppSettings s) {
    final done = replay.finishedAt(at);
    final key = (done, _showPeers, s.trailLevel);
    if (key != _finishedKey) {
      _finishedKey = key;
      _finished = TrailLines(level: s.trailLevel, lines: [
        for (final (:track, :run) in replay.finished(done))
          if (_shown(track)) (points: run.points, color: _colorOf(track, s)),
      ]);
    }
    return TrailOpacity(
      level: s.trailLevel,
      child: Stack(clipBehavior: Clip.none, children: [
        _finished!,
        TrailLines(level: s.trailLevel, lines: [
          for (final (:track, :run) in replay.walking(at))
            if (_shown(track))
              (points: run.until(at), color: _colorOf(track, s)),
        ]),
      ]),
    );
  }

  Widget _heads(Replay replay, int at, AppSettings s) => MarkerLayer(markers: [
        if (_showPeers)
          for (final t in replay.peers)
            if (t.headAt(at) case final head?)
              Marker(
                point: head,
                width: 32,
                height: 32,
                child: _Dot(
                  color: _colorOf(t, s),
                  child: Text(_peerName(t, s).characters.first,
                      style: const TextStyle(
                          color: MapChrome.onChrome,
                          fontSize: 14,
                          fontWeight: FontWeight.w700)),
                ),
              ),
        for (final t in replay.own)
          if (t.headAt(at) case final head?)
            Marker(
                point: head,
                width: 24,
                height: 24,
                child: _Dot(color: _colorOf(t, s))),
      ]);

  static String _peerName(ReplayTrack t, AppSettings s) =>
      [s.peerName(t.peerId!) ?? '', t.name, '?']
          .firstWhere((n) => n.isNotEmpty);

  /// 「跳过 1 小时 20 分」，跳过去之后亮一会儿。
  Widget _skip(Replay replay) => ValueListenableBuilder(
        valueListenable: _cursor,
        builder: (_, cursor, __) {
          final p = replay.timeline.locate(cursor);
          if (p.skipped < 60000 ||
              p.since > replay.timeline.total * 0.05 ||
              cursor >= replay.timeline.total) {
            return const SizedBox.shrink();
          }
          return DecoratedBox(
            decoration: BoxDecoration(
                color: MapChrome.readout,
                borderRadius: BorderRadius.circular(8)),
            child: Padding(
              padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
              child: Text('跳过 ${fmtDuration(Duration(milliseconds: p.skipped))}',
                  style: const TextStyle(
                      color: MapChrome.onChrome, fontSize: 14)),
            ),
          );
        },
      );

  Widget _controls(Replay replay) {
    final text = Theme.of(context).textTheme;
    final tools = [
      PopupMenuButton<double>(
        // 名字由里面的 Semantics 连同现在的倍率一起念，这里再给会念两遍。
        tooltip: '',
        initialValue: _speed,
        onSelected: (v) => setState(() => _speed = v),
        itemBuilder: (_) => [
          for (final v in _speeds)
            PopupMenuItem(value: v, child: Text(_speedLabel(v))),
        ],
        child: Semantics(
          button: true,
          label: '播放速度 ${_speedLabel(_speed)}，点按切换',
          excludeSemantics: true,
          child: ConstrainedBox(
            constraints: const BoxConstraints(minWidth: 56, minHeight: 48),
            child: Center(
                widthFactor: 1,
                child: Text(_speedLabel(_speed), style: text.titleMedium)),
          ),
        ),
      ),
      IconButton(
        tooltip: _follow ? '看全程' : '跟着走',
        isSelected: _follow,
        icon: Icon(_follow ? Icons.zoom_out_map : Icons.my_location),
        onPressed: _toggleFollow,
      ),
      PopupMenuButton<VoidCallback>(
        tooltip: '更多',
        onSelected: (run) => run(),
        itemBuilder: (_) => [
          if (replay.peers.isNotEmpty)
            CheckedPopupMenuItem(
              checked: _showPeers,
              value: () => setState(() => _showPeers = !_showPeers),
              child: const Text('队友的路线'),
            ),
          if (_journals.isNotEmpty)
            CheckedPopupMenuItem(
              checked: _showJournals,
              value: () => setState(() => _showJournals = !_showJournals),
              child: const Text('沿途的手账'),
            ),
          PopupMenuItem(value: _openCard, child: const Text('做成总结卡')),
          if (QuickVideoEncoderSink.supported)
            PopupMenuItem(value: _export, child: const Text('导出视频')),
        ],
      ),
    ];
    final play = IconButton.filled(
      tooltip: _playing ? '暂停' : '播放',
      iconSize: 28,
      icon: Icon(_playing ? Icons.pause_rounded : Icons.play_arrow_rounded),
      onPressed: _playing ? _pause : _play,
    );
    return Material(
      color: Theme.of(context).colorScheme.surfaceContainer,
      child: SafeArea(
        top: false,
        child: Padding(
          padding: const EdgeInsets.fromLTRB(8, 4, 4, 4),
          child: LayoutBuilder(
            builder: (context, box) => box.maxWidth >= 600
                ? Row(children: [
                    play,
                    Expanded(child: _progress(replay)),
                    const SizedBox(width: 12),
                    ...tools,
                  ])
                : Column(mainAxisSize: MainAxisSize.min, children: [
                    Row(children: [play, Expanded(child: _progress(replay))]),
                    Row(children: [
                      const SizedBox(width: 8),
                      Expanded(
                        child: Text(
                            '${fmtDistance(replay.meters)} · ${fmtDuration(replay.timeline.total)}',
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: text.bodyMedium),
                      ),
                      ...tools,
                    ]),
                  ]),
          ),
        ),
      ),
    );
  }

  static String _speedLabel(double v) =>
      '${v == v.roundToDouble() ? v.toInt() : v} 倍';

  bool _resumeAfterDrag = false;

  Widget _progress(Replay replay) {
    final line = replay.timeline;
    final total = math.max(1, line.total.inMilliseconds);
    DateTime clockAt(Duration c) =>
        DateTime.fromMillisecondsSinceEpoch(line.locate(c).at);
    final first = clockAt(Duration.zero), last = clockAt(line.total);
    final multiDay = !DateUtils.isSameDay(first, last);
    final clock = DateFormat(multiDay ? 'M月d日 HH:mm' : 'HH:mm');
    return ValueListenableBuilder(
      valueListenable: _cursor,
      builder: (_, cursor, __) => Row(children: [
        Expanded(
          child: Slider(
            value: cursor.inMilliseconds.clamp(0, total).toDouble(),
            max: total.toDouble(),
            semanticFormatterCallback: (v) => replayProgressSemanticValue(
                real: clockAt(Duration(milliseconds: v.round())),
                multiDay: multiDay),
            // 拖的时候先停下，不然会和手指抢。
            onChangeStart: (_) {
              _resumeAfterDrag = _playing;
              _pause();
            },
            onChanged: (v) => _seek(Duration(milliseconds: v.round())),
            onChangeEnd: (v) {
              if (_resumeAfterDrag && v < total) _play();
            },
          ),
        ),
        Text(clock.format(clockAt(cursor)),
            style: Theme.of(context).textTheme.titleMedium?.copyWith(
                fontFeatures: const [ui.FontFeature.tabularFigures()])),
      ]),
    );
  }

  // ── 总结卡、视频 ────────────────────────────────────────────────────

  Future<void> _openCard() async {
    _pause();
    final db = ref.read(dbProvider);
    final (from, to) = _range;
    final visits = await staysBetween(db, from, to);
    final places = await db.allPlaces();
    if (!mounted) return;
    await openSummaryCard(
      context,
      SummaryCardBuilder.trip(
        title: widget.title,
        from: from,
        to: to,
        path: _replay!,
        places:
            SummaryCardBuilder.placesFrom(visits, places, from: from, to: to),
      ),
    );
  }

  Future<void> _export() async {
    if (_exporting) return;
    _pause();
    final choice = await askExportChoice(context);
    if (choice == null || !mounted) return;
    final cursor = _cursor.value, follow = _follow;
    _exporting = true;
    setState(() => _follow = false);
    // 固定画面、整条路都在里面，比镜头追着线头跑好看。
    _showWhole();
    try {
      await exportReplay(
        context,
        choice: choice,
        total: _replay!.timeline.total,
        capture: (t) => _capture(t, choice.longSide),
        onRetry: _export,
      );
    } finally {
      _exporting = false;
      if (mounted) {
        _cursor.value = cursor;
        setState(() => _follow = follow);
        if (follow) _centerOnHead();
      }
    }
  }

  /// 画出放到 [t] 的那一帧，等它真的上了屏再读回来。
  Future<RawFrame?> _capture(Duration t, int longSide) async {
    if (!mounted) return null;
    _cursor.value = t;
    await WidgetsBinding.instance.endOfFrame;
    if (!mounted) return null;
    final box =
        _frame.currentContext?.findRenderObject() as RenderRepaintBoundary?;
    if (box == null) return null;
    if (box.debugNeedsPaint) await WidgetsBinding.instance.endOfFrame;
    final image =
        await box.toImage(pixelRatio: longSide / box.size.longestSide);
    try {
      final data = await image.toByteData(format: ui.ImageByteFormat.rawRgba);
      return data == null
          ? null
          : RawFrame(image.width, image.height, data.buffer.asUint8List());
    } finally {
      image.dispose();
    }
  }
}

/// 地图上的圆点：线头、队友、手账。
class _Dot extends StatelessWidget {
  const _Dot({required this.color, this.child});
  final Color color;
  final Widget? child;

  @override
  Widget build(BuildContext context) => Container(
        alignment: Alignment.center,
        decoration: BoxDecoration(
          color: color,
          shape: BoxShape.circle,
          border: Border.all(color: MapChrome.markerRing, width: 2.5),
          boxShadow: const [BoxShadow(color: MapChrome.shadow, blurRadius: 5)],
        ),
        child: child,
      );
}
