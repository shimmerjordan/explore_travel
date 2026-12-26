import 'dart:async';
import 'dart:math' as math;
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:flutter/foundation.dart' show compute;
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../app/providers.dart';
import '../../core/prefs.dart';
import '../../services/geo/coord_converter.dart';
import '../../services/geo/region_cloud_source.dart';
import '../../services/geo/region_stats.dart';
import '../../services/heat/heat3d_camera.dart';
import '../../services/heat/heat_field.dart';
import '../../services/heat/heat_loader.dart';
import '../../services/heat/heat_palette.dart';
import '../../services/heat/heat_source.dart';
import '../../services/heat/heat_tile_provider.dart';
import '../../services/heat/ridge_mesh.dart';
import '../../services/heat/tile3d_engine.dart';
import '../common/adaptive.dart';
import '../common/failure.dart';
import '../common/flag_badge.dart';
import '../common/pixel.dart';
import 'heat_style_sheet.dart';
import 'region_cloud_layer.dart';

/// 3D「热力山脊」— the map switched into a live 3D mode, Google-Maps style:
/// a perspective camera over a REAL tile plane. Tiles stream in continuously
/// as you move (near ground at native resolution, far ground from coarser
/// pyramid levels, cached ancestors standing in while fetches run), gestures
/// are anchored to the ground like a map — nothing is a frozen snapshot.
///
///   单指平移 · 双指缩放（围绕手指）/ 旋转 / 上下俯仰 · 双击放大 · 指南针回正
///
/// The heat ridges are a world-anchored density field over the visible
/// ground, rebuilt in the background when the camera settles somewhere new.
class Heat3DView extends ConsumerStatefulWidget {
  final Heat3DCamera initialCamera;

  /// Called with the final camera so the 2D map lands where 3D left off.
  final void Function(double lat, double lng, double zoom) onExit;
  const Heat3DView({
    super.key,
    required this.initialCamera,
    required this.onExit,
  });

  @override
  ConsumerState<Heat3DView> createState() => _Heat3DViewState();
}

/// 山脊网，连同它盖住哪块地、一个 world 单位合多少像素、建的时候镜头在几级。
typedef _Ridge = ({RidgeMesh mesh, WorldRect box, double scale, double zoom});

RidgeMesh _buildMesh(
        ({
          double width,
          double height,
          HeatFieldInput input,
          double strokePx,
          double exposure,
        }) spec) =>
    RidgeMesh(buildHeatField(
        width: spec.width,
        height: spec.height,
        input: spec.input,
        strokePx: spec.strokePx,
        exposure: spec.exposure));

class _Heat3DViewState extends ConsumerState<Heat3DView>
    with SingleTickerProviderStateMixin {
  static const double _kRestPitch = 52;

  late final Heat3DCamera _cam = widget.initialCamera;
  late final Tile3DEngine _engine;

  late HeatDataKey _dataKey;
  late HeatStyle _style;
  HeatIndex _index = HeatIndex.empty;
  bool _loading = false;

  /// 又开始读一遍时加一，前一遍读完了也不作数。
  int _loadTicket = 0;

  _Ridge? _ridge;
  Timer? _fieldDebounce;
  bool _buildingField = false, _rebuildAgain = false;

  /// 山脊 (the heat ridges) or 区域 (the administrative point cloud). Both
  /// share this screen's camera, so switching keeps you exactly where you are.
  bool _regionMode = false;
  RegionCloudSource? _cloud;

  /// 入场倾斜（0° → [_kRestPitch]，700 ms）。系统「移除动画」时**根本不建**，
  /// 所以它是可空的：原来写成 `late final … = AnimationController(vsync: this)`，
  /// 而 late final 是懒初始化——省掉动画那条路径下谁都没碰过它，直到 dispose()
  /// 里 `_enter.dispose()` 才第一次构造，此时 element 已经 deactivate，
  /// createTicker 去查 TickerMode 祖先就撞断言（"Looking up a deactivated
  /// widget's ancestor is unsafe"）：开了「移除动画」的用户每退出一次 3D 热图
  /// 就炸一次。
  AnimationController? _enter;
  bool _entered = false;

  // Gesture bookkeeping.
  double _gestureStartZoom = 16;
  double _gestureStartYaw = 0;
  ({double x01, double y01})? _anchor01;
  Offset? _lastFocal;

  @override
  void initState() {
    super.initState();
    final s = ref.read(settingsProvider);
    _dataKey = heatDataKey(s);
    _style = HeatStyle.of(s);
    _engine = Tile3DEngine(
      provider: s.mapProvider,
      style: s.mapStyle,
      heat: _style.paint(_index),
      customOsmUrl: s.customOsmTileUrl,
      ovitalUrl: s.ovitalTileUrl,
    );
    _load();
  }

  /// 换样式只重画，不重读：几十万个点读一遍要好几秒，滑杆拖一下就是几十次。
  void _onSettings(AppSettings s) {
    final data = heatDataKey(s), style = HeatStyle.of(s);
    final reread = data != _dataKey, repaint = style != _style;
    _dataKey = data;
    _style = style;
    if (reread) {
      _load();
      if (_regionMode) _loadCloud();
    } else if (repaint) {
      _show(_index);
    }
  }

  /// 先把最近三个月画出来：几年的记录全读完要好几秒。
  Future<void> _load() async {
    final ticket = ++_loadTicket;
    final s = ref.read(settingsProvider);
    final db = ref.read(dbProvider);
    final (from, to) = heatTimeWindow(s);
    final recent = DateTime.now().subtract(const Duration(days: 90));
    _loading = true;
    try {
      final layers = [
        for (final l in await db.allLayers())
          if (l.visible) l.id
      ];
      for (final since in [
        if (from == null || from.isBefore(recent)) recent,
        from
      ]) {
        final index = await loadHeatIndex(db, layers,
            from: since,
            to: to,
            gcj02: CoordConverter.needsGcj02(s.mapProvider),
            fog: since == from && s.heatFogBaseline);
        if (!mounted || ticket != _loadTicket) return;
        _show(index);
      }
    } catch (e, st) {
      if (mounted && ticket == _loadTicket) {
        showFailure(context,
            action: '读取走过的路', error: e, stack: st, onRetry: _load);
      }
    } finally {
      if (mounted && ticket == _loadTicket) setState(() => _loading = false);
    }
  }

  void _show(HeatIndex index) {
    _index = index;
    _engine.heat = _style.paint(index);
    _rebuildField();
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    if (_entered) return;
    _entered = true;
    final reduce = MediaQuery.maybeDisableAnimationsOf(context) ?? false;
    if (reduce) {
      // 一步到位落到最终俯仰角：不建控制器、不走那 700 ms。
      _cam.pitchDeg = _kRestPitch;
    } else {
      final ctrl = _enter = AnimationController(
          vsync: this, duration: const Duration(milliseconds: 700));
      final curve = CurvedAnimation(parent: ctrl, curve: Curves.easeOutCubic);
      curve.addListener(() {
        if (mounted) setState(() => _cam.pitchDeg = _kRestPitch * curve.value);
      });
      ctrl.forward();
    }
  }

  @override
  void dispose() {
    _fieldDebounce?.cancel();
    _enter?.dispose();
    _engine.dispose();
    _cloud?.dispose();
    super.dispose();
  }

  // ─── 区域点云 ───

  /// Enter/leave the region cloud. The cloud follows the same time window as
  /// the heat map.
  Future<void> _toggleRegionMode() async {
    final on = !_regionMode;
    setState(() => _regionMode = on);
    if (!on) {
      // Back to the ridges: the field went stale while we were away.
      _rebuildField();
      return;
    }
    await _loadCloud();
    if (mounted && _regionMode) _showEverywhere();
  }

  /// 把去过的地方都收进画面，之后照常拖动、放大。只看格子在哪，不等名字：第一次进来名字
  /// 还一个都没有。
  void _showEverywhere() {
    final cells = _cloud?.cells ?? const <CellAgg>[];
    if (cells.isEmpty || _cam.viewport == Size.zero) return;
    var minX = 1.0, maxX = 0.0, minY = 1.0, maxY = 0.0;
    for (final c in cells) {
      final x = HeatIndex.lngToWorldX(c.lng), y = HeatIndex.latToWorldY(c.lat);
      minX = math.min(minX, x);
      maxX = math.max(maxX, x);
      minY = math.min(minY, y);
      maxY = math.max(maxY, y);
    }
    // 斜着看时上半屏都是远处，名字也要留地方，所以只往下面一半里装。四周各多留一格。
    const cell = kRegionCellDeg / 360;
    final vp = _cam.viewport;
    final zx = math.log(vp.width * 0.72 / ((maxX - minX + cell) * 256));
    final zy = math.log(vp.height * 0.45 / ((maxY - minY + cell) * 256));
    final zoom = math.min(zx, zy) / math.ln2;
    setState(() {
      if (zoom < Heat3DCamera.minZoom) {
        // 隔着半个地球，缩到最小也装不下，就对着去得最多的那一格。
        _cam.centerX01 = HeatIndex.lngToWorldX(cells.first.lng);
        _cam.centerY01 = HeatIndex.latToWorldY(cells.first.lat);
      } else {
        _cam.centerX01 = (minX + maxX) / 2;
        _cam.centerY01 = (minY + maxY) / 2;
      }
      _cam.zoom = zoom.clamp(Heat3DCamera.minZoom, 16.0);
      _cam.clampAll();
    });
  }

  Future<void> _loadCloud() async {
    final s = ref.read(settingsProvider);
    final db = ref.read(dbProvider);
    _cloud ??= RegionCloudSource(
      db: db,
      geocoder: ref.read(geocodingServiceProvider),
    )..addListener(() {
        if (mounted) setState(() {});
      });
    final layers = await db.allLayers();
    final win = heatTimeWindow(s);
    await _cloud!.load(
      layerIds: layers.where((l) => l.visible).map((l) => l.id).toList(),
      from: win.$1,
      to: win.$2,
    );
  }

  /// Fly to a region and frame its extent, then hand it to the ridge view —
  /// "点开查看全部" in the small: tap a label, land in its streets.
  void _flyToRegion(RegionStat r) {
    final x0 = HeatIndex.lngToWorldX(r.minLng), x1 = HeatIndex.lngToWorldX(r.maxLng);
    final y0 = HeatIndex.latToWorldY(r.maxLat), y1 = HeatIndex.latToWorldY(r.minLat);
    final spanX = (x1 - x0).abs(), spanY = (y1 - y0).abs();
    final vp = _cam.viewport;
    // Fit the extent into ~70% of the viewport.
    var zoom = 12.0;
    if (spanX > 0 && spanY > 0) {
      final zx = math.log(vp.width * 0.7 / (spanX * 256)) / math.ln2;
      final zy = math.log(vp.height * 0.7 / (spanY * 256)) / math.ln2;
      zoom = math.min(zx, zy);
    }
    setState(() {
      _cam.centerX01 = HeatIndex.lngToWorldX(r.lng);
      _cam.centerY01 = HeatIndex.latToWorldY(r.lat);
      _cam.zoom = zoom.clamp(Heat3DCamera.minZoom, Heat3DCamera.maxZoom);
      _cam.clampAll();
      _regionMode = false;
    });
    _rebuildField();
  }

  /// The country you have the most days in — labels there stay bare
  /// (上海市), everywhere else gets its country appended (东京 · 日本).
  String? _homeCountry(List<RegionStat> regions) {
    final byCountry = <String, int>{};
    for (final r in regions) {
      if (r.country.isEmpty) continue;
      byCountry[r.country] = (byCountry[r.country] ?? 0) + r.dayCount;
    }
    if (byCountry.isEmpty) return null;
    return byCountry.entries.reduce((a, b) => a.value >= b.value ? a : b).key;
  }

  Future<void> _showRegionList() async {
    final cloud = _cloud;
    if (cloud == null) return;
    final picked = await showAppSheet<RegionStat>(
      context: context,
      title: '去过的地方',
      scrollable: false,
      builder: (_) => _RegionList(regions: cloud.regions),
    );
    if (picked != null && mounted) _flyToRegion(picked);
  }

  // ─── World-anchored ridge field ───

  /// Visible ground bbox in world01, padded, far-clamped.
  WorldRect _groundBbox01() {
    double minX = _cam.centerX01, maxX = _cam.centerX01;
    double minY = _cam.centerY01, maxY = _cam.centerY01;
    final w = _cam.viewport.width, h = _cam.viewport.height;
    for (final p in [
      Offset(0, h),
      Offset(w, h),
      Offset.zero,
      Offset(w, 0),
      Offset(w / 2, 0),
      Offset(w / 2, h),
    ]) {
      final g = _cam.unproject(p);
      if (g == null) continue;
      final w01 = _cam.modelToWorld(g.mx, g.my);
      minX = math.min(minX, w01.x01);
      maxX = math.max(maxX, w01.x01);
      minY = math.min(minY, w01.y01);
      maxY = math.max(maxY, w01.y01);
    }
    final padX = (maxX - minX) * 0.15 + 1e-9;
    final padY = (maxY - minY) * 0.15 + 1e-9;
    return (
      x0: (minX - padX).clamp(0.0, 1.0),
      y0: (minY - padY).clamp(0.0, 1.0),
      x1: (maxX + padX).clamp(0.0, 1.0),
      y1: (maxY + padY).clamp(0.0, 1.0),
    );
  }

  /// [settle] = the gesture just ended: rebuild sooner and on a much smaller
  /// zoom drift, so the stretched-ridge window is short and shallow.
  void _scheduleFieldRebuild({bool settle = false}) {
    // The region cloud doesn't use the density field — don't burn CPU on it
    // while panning around the labels.
    if (_regionMode) return;
    _fieldDebounce?.cancel();
    _fieldDebounce =
        Timer(Duration(milliseconds: settle ? 70 : 280), () {
      if (!mounted) return;
      final built = _ridge;
      if (built == null) return _rebuildField().ignore();
      final now = _groundBbox01(), cover = built.box;
      if ((_cam.zoom - built.zoom).abs() > (settle ? 0.08 : 0.35) ||
          now.x0 < cover.x0 ||
          now.y0 < cover.y0 ||
          now.x1 > cover.x1 ||
          now.y1 > cover.y1) {
        _rebuildField();
      }
    });
  }

  Future<void> _rebuildField() async {
    if (_cam.viewport == Size.zero) return;
    if (_buildingField) {
      _rebuildAgain = true;
      return;
    }
    _buildingField = true;
    final box = _groundBbox01();
    // 每格约三个屏幕像素；倾斜得厉害时看得很远，格数封顶。
    const cell = 3.0;
    final width = (box.x1 - box.x0) * _cam.scale;
    final height = (box.y1 - box.y0) * _cam.scale;
    final shrink = math.max(
        1.0, math.max(width / (cell * 420), height / (cell * 700)));
    final fieldZoom = _cam.zoom - math.log(shrink) / math.ln2;
    final spec = (
      width: width / shrink,
      height: height / shrink,
      input: HeatFieldInput.of(_index, box, fieldZoom),
      strokePx: heatStrokePx(fieldZoom, _style.width),
      exposure: _style.exposure,
    );
    final camZoom = _cam.zoom, scale = _cam.scale / shrink;
    final mesh =
        spec.input.isEmpty ? _buildMesh(spec) : await compute(_buildMesh, spec);
    _buildingField = false;
    if (!mounted) return;
    setState(() => _ridge = (mesh: mesh, box: box, scale: scale, zoom: camZoom));
    if (_rebuildAgain) {
      _rebuildAgain = false;
      _rebuildField();
    }
  }

  // ─── Gestures ───

  void _onScaleStart(ScaleStartDetails d) {
    // 手一碰就掐掉入场动画；开了「移除动画」时它根本没建过（null）。
    _enter?.stop();
    _gestureStartZoom = _cam.zoom;
    _gestureStartYaw = _cam.yawDeg;
    _lastFocal = d.focalPoint;
    final g = _cam.unproject(d.focalPoint);
    _anchor01 = g == null ? null : _cam.modelToWorld(g.mx, g.my);
  }

  void _onScaleUpdate(ScaleUpdateDetails d) {
    final last = _lastFocal ?? d.focalPoint;
    final delta = d.focalPoint - last;
    _lastFocal = d.focalPoint;
    setState(() {
      if (d.pointerCount >= 2) {
        _cam.zoom = (_gestureStartZoom + math.log(d.scale) / math.ln2)
            .clamp(Heat3DCamera.minZoom, Heat3DCamera.maxZoom);
        _cam.yawDeg = _gestureStartYaw + d.rotation * 180 / math.pi;
        // Tilt on parallel vertical movement (not while actively pinching).
        if ((d.scale - 1).abs() < 0.08) {
          _cam.pitchDeg = _cam.pitchDeg - delta.dy * 0.25;
        }
        _cam.clampAll();
      }
      final a = _anchor01;
      if (a != null) {
        _cam.anchorWorldToScreen(a.x01, a.y01, d.focalPoint);
        _cam.clampAll();
      }
    });
    _scheduleFieldRebuild();
  }

  void _onScaleEnd(ScaleEndDetails d) {
    _anchor01 = null;
    _scheduleFieldRebuild(settle: true);
  }

  void _onDoubleTapDown(TapDownDetails d) {
    final g = _cam.unproject(d.localPosition);
    setState(() {
      final a = g == null ? null : _cam.modelToWorld(g.mx, g.my);
      _cam.zoom =
          (_cam.zoom + 1).clamp(Heat3DCamera.minZoom, Heat3DCamera.maxZoom);
      if (a != null) _cam.anchorWorldToScreen(a.x01, a.y01, d.localPosition);
      _cam.clampAll();
    });
    _scheduleFieldRebuild(settle: true);
  }

  void _resetView() {
    setState(() {
      _cam.yawDeg = 0;
      _cam.pitchDeg =
          math.min(_kRestPitch, Heat3DCamera.maxPitchForZoom(_cam.zoom));
    });
  }

  void _exit() {
    widget.onExit(
      HeatIndex.worldYToLat(_cam.centerY01),
      HeatIndex.worldXToLng(_cam.centerX01),
      _cam.zoom,
    );
  }

  /// 3D 热图是盖在地图页上的一层，不是路由：不拦的话返回键会直接退出 App。
  @override
  Widget build(BuildContext context) => PopScope(
        canPop: false,
        onPopInvokedWithResult: (didPop, _) {
          if (!didPop) _exit();
        },
        child: _scene(context),
      );

  Widget _scene(BuildContext context) {
    final s = ref.watch(settingsProvider);
    ref.listen(settingsProvider, (_, s) => _onSettings(s));
    final palette = HeatPalette.byIndex(s.heatPalette);
    return Material(
      color: const Color(0xFF0F1923),
      child: Stack(
        fit: StackFit.expand,
        children: [
          LayoutBuilder(builder: (ctx, c) {
            _cam.viewport = Size(c.maxWidth, c.maxHeight);
            final cloud = _cloud;
            final labels = _regionMode && cloud != null
                ? layoutRegionLabels(
                    regions: cloud.regions,
                    cam: _cam,
                    maxDayCount: cloud.maxDayCount,
                    homeCountry: _homeCountry(cloud.regions),
                  )
                : const <PlacedLabel>[];
            return GestureDetector(
              behavior: HitTestBehavior.opaque,
              onScaleStart: _onScaleStart,
              onScaleUpdate: _onScaleUpdate,
              onScaleEnd: _onScaleEnd,
              onDoubleTapDown: _onDoubleTapDown,
              onDoubleTap: () {},
              child: Stack(
                fit: StackFit.expand,
                children: [
                  CustomPaint(
                    painter: _Heat3DPainter(
                      cam: _cam,
                      engine: _engine,
                      ridge: _ridge,
                      palette: palette,
                      heightMul: s.heatHeight,
                      regionCells: _regionMode ? cloud?.cells : null,
                      regionMaxDays: cloud?.maxDayCount ?? 0,
                      camRev: Object.hash(_cam.centerX01, _cam.centerY01,
                          _cam.zoom, _cam.pitchDeg, _cam.yawDeg),
                    ),
                  ),
                  for (final l in labels)
                    Positioned(
                      left: l.rect.left,
                      top: l.rect.top,
                      child: RegionLabelChip(
                        placed: l,
                        onTap: () => _flyToRegion(l.region),
                      ),
                    ),
                ],
              ),
            );
          }),
          // Top scrim + chrome.
          Positioned(
            left: 0,
            right: 0,
            top: 0,
            child: IgnorePointer(
              child: Container(
                height: 120,
                decoration: const BoxDecoration(
                  gradient: LinearGradient(
                    begin: Alignment.topCenter,
                    end: Alignment.bottomCenter,
                    colors: [Color(0xB3000000), Color(0x00000000)],
                  ),
                ),
              ),
            ),
          ),
          Positioned(
            left: 0,
            right: 0,
            top: 0,
            child: SafeArea(
              bottom: false,
              child: Padding(
                padding: const EdgeInsets.fromLTRB(8, 4, 8, 0),
                child: Row(
                  children: [
                    IconButton(
                      tooltip: '回到平面地图',
                      icon: const Icon(Icons.close_rounded, color: Colors.white),
                      onPressed: _exit,
                    ),
                    // The chips take whatever is left after the fixed icon
                    // buttons and shrink to fit rather than overflow — the bar
                    // is tight on a narrow phone once every control is in.
                    Expanded(
                      child: Align(
                        alignment: Alignment.centerLeft,
                        child: FittedBox(
                          fit: BoxFit.scaleDown,
                          alignment: Alignment.centerLeft,
                          child: Row(
                            mainAxisSize: MainAxisSize.min,
                            children: [
                              _ModeToggle(
                                regionMode: _regionMode,
                                onChanged: (want) {
                                  if (want != _regionMode) _toggleRegionMode();
                                },
                              ),
                              const SizedBox(width: 6),
                              _TimeRangeChip(settings: s),
                            ],
                          ),
                        ),
                      ),
                    ),
                    IconButton(
                      tooltip: '朝北',
                      icon: Transform.rotate(
                        angle: -_cam.yawDeg * math.pi / 180,
                        child: const Icon(Icons.explore_outlined,
                            color: Colors.white),
                      ),
                      onPressed: _resetView,
                    ),
                    if (_regionMode)
                      IconButton(
                        tooltip: '查看全部区域',
                        icon: const Icon(Icons.format_list_bulleted_rounded,
                            color: Colors.white),
                        onPressed: _showRegionList,
                      )
                    else
                      IconButton(
                        tooltip: '热图样式',
                        icon:
                            const Icon(Icons.tune_rounded, color: Colors.white),
                        onPressed: () => showHeatStyleSheet(context),
                      ),
                  ],
                ),
              ),
            ),
          ),
          if (!_regionMode && !_loading && _ridge?.mesh.field.isEmpty == true)
            const _Hint('这一片还没有走过的路，拖动地图去别处看看'),
          if (_regionMode &&
              _cloud != null &&
              !_cloud!.loading &&
              _cloud!.regions.isEmpty)
            const _Hint('还没有认出去过哪里，联网后会自动补上'),
          // 顶栏已经很挤，在忙什么写在左下角。
          Positioned(
            left: 12,
            bottom: 12,
            child: IgnorePointer(
              child: AnimatedBuilder(
                animation: _engine,
                builder: (_, __) {
                  final cloud = _regionMode ? _cloud : null;
                  final busy = _loading && !_regionMode
                      ? '正在读记录…'
                      : cloud != null && cloud.loading
                          ? '正在统计…'
                          : cloud != null && cloud.naming
                              ? '正在认城市，还剩 ${cloud.pending} 处'
                              : _engine.inflight > 0
                                  ? '地图加载中…'
                                  : null;
                  return busy == null
                      ? const SizedBox.shrink()
                      : _BusyBadge(busy);
                },
              ),
            ),
          ),
        ],
      ),
    );
  }
}

/// Draws the live tile plane through the ground homography, then the
/// world-anchored heat ridges via per-vertex projection.
class _Heat3DPainter extends CustomPainter {
  final Heat3DCamera cam;
  final Tile3DEngine engine;
  final _Ridge? ridge;
  final HeatPalette palette;
  final double heightMul;

  /// Non-null → draw the 区域点云 instead of the ridges.
  final List<CellAgg>? regionCells;
  final int regionMaxDays;
  final int camRev;

  _Heat3DPainter({
    required this.cam,
    required this.engine,
    required this.ridge,
    required this.palette,
    required this.heightMul,
    required this.regionCells,
    required this.regionMaxDays,
    required this.camRev,
  }) : super(repaint: engine);

  @override
  void paint(Canvas canvas, Size size) {
    canvas.drawRect(
        Offset.zero & size, Paint()..color = const Color(0xFF0F1923));
    if (cam.viewport != size) cam.viewport = size;

    final tiles = selectVisibleTiles(cam);
    engine.markUsed([for (final t in tiles) (z: t.z, x: t.x, y: t.y)]);

    // ── Ground: live tiles under the plane homography. ──
    canvas.save();
    canvas.transform(cam.groundMatrix());
    final tilePaint = Paint()
      ..filterQuality = FilterQuality.medium
      ..isAntiAlias = false;
    final placeholder = Paint()..color = const Color(0xFFEAE6DE);
    var bounds = Rect.zero;
    for (final t in tiles) {
      // A hair of overlap hides the hairline seams perspective sampling
      // opens between neighbouring tiles.
      final dst = t.dstModel.inflate(t.dstModel.width * 0.002);
      bounds = bounds == Rect.zero ? dst : bounds.expandToInclude(dst);
      final got = engine.baseTileOrAncestor(t.z, t.x, t.y);
      if (got == null) {
        canvas.drawRect(dst, placeholder);
      } else {
        canvas.drawImageRect(got.image, got.src, dst, tilePaint);
      }
    }
    final region = regionCells;
    if (bounds != Rect.zero) {
      // Press the ground dark so the glow reads (same intent as the 2D dark
      // veil); the ridges above stay at full brightness. The region cloud
      // wants the map further back still — there the labels are the subject.
      canvas.drawRect(
          bounds,
          Paint()
            ..color = Colors.black
                .withValues(alpha: region != null ? 0.66 : 0.45));
      final heatPaint = Paint()..filterQuality = FilterQuality.medium;
      for (final t in tiles) {
        if (region != null) break; // the cloud replaces the glow
        final img = engine.heatTile(t.z, t.x, t.y);
        if (img != null) {
          canvas.drawImageRect(
              img,
              Rect.fromLTWH(
                  0, 0, img.width.toDouble(), img.height.toDouble()),
              t.dstModel,
              heatPaint);
        }
      }
    }
    canvas.restore();

    if (region != null) {
      paintRegionCloud(canvas, cam, region, regionMaxDays);
    } else {
      _paintRidges(canvas, size);
    }
  }

  void _paintRidges(Canvas canvas, Size size) {
    final r = ridge;
    if (r == null || r.mesh.field.isEmpty) return;
    final mesh = r.mesh, f = mesh.field;
    // 0.22 × viewport = the height of a spot walked HeatField.refPasses
    // times; everything else is an absolute fraction of that.
    //
    // The ridge's aspect ratio must not depend on how far the camera has
    // drifted from the last field rebuild: the cell step below grows with
    // cam.scale, so the height budget grows with it too (clamped, so a wild
    // pinch can't build a wall before the rebuild lands).
    final drift = math.pow(2.0, (cam.zoom - r.zoom).clamp(-1.0, 1.0));
    final hMax = 0.22 * size.height * heightMul * f.heightScale * drift;
    final step = f.cell * cam.scale / r.scale;
    final origin = cam.worldToModel(r.box.x0, r.box.y0);
    final pos = cam.projectGrid(
        origin.mx, origin.my, step, mesh.w, mesh.heights, hMax);
    final colors = mesh.colors(palette, hMax / step);
    for (final b in mesh.bands(cam.yawDeg)) {
      final from = b.row0 * mesh.w, to = from + b.rows * mesh.w;
      final vertices = ui.Vertices.raw(ui.VertexMode.triangles,
          Float32List.sublistView(pos, from * 2, to * 2),
          colors: Int32List.sublistView(colors, from, to), indices: b.indices);
      canvas.drawVertices(vertices, BlendMode.srcOver, Paint());
      vertices.dispose();
    }
  }

  @override
  bool shouldRepaint(covariant _Heat3DPainter old) =>
      old.camRev != camRev ||
      old.ridge != ridge ||
      old.palette != palette ||
      old.heightMul != heightMul ||
      old.regionCells != regionCells ||
      old.regionMaxDays != regionMaxDays;
}

class _Hint extends StatelessWidget {
  final String text;
  const _Hint(this.text);

  @override
  Widget build(BuildContext context) => Positioned(
        left: 24,
        right: 24,
        bottom: 48,
        child: IgnorePointer(
          child: Text(text,
              textAlign: TextAlign.center,
              style: const TextStyle(color: Colors.white70)),
        ),
      );
}

class _BusyBadge extends StatelessWidget {
  final String text;
  const _BusyBadge(this.text);

  @override
  Widget build(BuildContext context) => Container(
        padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 3),
        decoration: BoxDecoration(
          color: Colors.black45,
          borderRadius: BorderRadius.circular(4),
        ),
        child: Row(mainAxisSize: MainAxisSize.min, children: [
          const SizedBox.square(
            dimension: 9,
            child: CircularProgressIndicator(
                strokeWidth: 1.6, color: Colors.white54),
          ),
          const SizedBox(width: 6),
          Text(text, style: PixelText.label.copyWith(color: Colors.white70)),
        ]),
      );
}

/// 顶栏上那两颗按钮的样子：看上去小巧，可点的范围照样有 48。
class _Pill extends StatelessWidget {
  final bool active;
  final Widget child;
  const _Pill({this.active = false, required this.child});

  @override
  Widget build(BuildContext context) => SizedBox(
        height: 48,
        child: Center(
          child: Container(
            padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 7),
            decoration: BoxDecoration(
              color: active ? Colors.white30 : Colors.black38,
              borderRadius: BorderRadius.circular(6),
            ),
            child: child,
          ),
        ),
      );
}

/// 山脊 ↔ 区域 switch in the top bar.
class _ModeToggle extends StatelessWidget {
  final bool regionMode;
  final ValueChanged<bool> onChanged;
  const _ModeToggle({required this.regionMode, required this.onChanged});

  @override
  Widget build(BuildContext context) {
    // 选中态只靠底色深浅表示，读屏得靠 selected 才知道此刻在哪一段。
    // 注意 ExcludeSemantics 只包「画面」，绝不能包住 GestureDetector——那样会
    // 把它的 tap 动作一起排除掉，读屏就只能读、点不动了。
    Widget seg(String label, bool target) {
      final active = regionMode == target;
      return Semantics(
        button: true,
        selected: active,
        label: '$label视图',
        child: GestureDetector(
          behavior: HitTestBehavior.opaque,
          onTap: () => onChanged(target),
          child: ExcludeSemantics(
            child: _Pill(
              active: active,
              child: Text(label,
                  style: TextStyle(
                      fontSize: 12,
                      color: active ? Colors.white : Colors.white70)),
            ),
          ),
        ),
      );
    }

    return Row(mainAxisSize: MainAxisSize.min, children: [
      seg('山脊', false),
      const SizedBox(width: 2),
      seg('区域', true),
    ]);
  }
}

/// 看哪段时间。一点就能换，现在是哪段一直写在上面。
class _TimeRangeChip extends ConsumerWidget {
  final AppSettings settings;
  const _TimeRangeChip({required this.settings});

  static const _presets = {0: '全部', 1: '今年', 2: '近 30 天'};

  static String labelOf(AppSettings s) {
    if (s.heatRange != 3) return _presets[s.heatRange] ?? '全部';
    String day(int ms) {
      final d = DateTime.fromMillisecondsSinceEpoch(ms);
      return '${d.month}/${d.day}';
    }

    return '${day(s.heatRangeFromMs)}-${day(s.heatRangeToMs)}';
  }

  Future<void> _pick(BuildContext context, WidgetRef ref, int range) async {
    final settings = ref.read(settingsProvider.notifier);
    if (range != 3) {
      settings.update((p) => p.copyWith(heatRange: range));
      return;
    }
    final s = this.settings, now = DateTime.now();
    final picked = await showDateRangePicker(
      context: context,
      firstDate: DateTime(2000),
      lastDate: now,
      initialDateRange: s.heatRangeFromMs > 0 && s.heatRangeToMs > 0
          ? DateTimeRange(
              start: DateTime.fromMillisecondsSinceEpoch(s.heatRangeFromMs),
              end: DateTime.fromMillisecondsSinceEpoch(s.heatRangeToMs))
          : null,
    );
    if (picked == null) return;
    final end = picked.end;
    settings.update((p) => p.copyWith(
          heatRange: 3,
          heatRangeFromMs: picked.start.millisecondsSinceEpoch,
          // 最后那天也算在内。
          heatRangeToMs: DateTime(end.year, end.month, end.day + 1)
                  .millisecondsSinceEpoch -
              1,
        ));
  }

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    return PopupMenuButton<int>(
      // tooltip 置空（PopupMenuButton 不给就会用英文的 "Show menu"）：语义由下面
      // 的 Semantics 一次给全，否则读屏会先念「全部」再念一遍 tooltip。
      tooltip: '',
      initialValue: settings.heatRange,
      position: PopupMenuPosition.under,
      onSelected: (v) => _pick(context, ref, v),
      itemBuilder: (_) => [
        for (final MapEntry(key: v, value: text) in _presets.entries)
          PopupMenuItem(value: v, child: Text(text)),
        const PopupMenuItem(value: 3, child: Text('自己选日期…')),
      ],
      // 可见的只有「全部」「今年」这类词，听不出它说的是哪一维；标签补上「时间
      // 范围」这个主语，并说清点按会打开菜单。
      child: Semantics(
        button: true,
        label: '时间范围：${labelOf(settings)}，点按切换',
        excludeSemantics: true,
        child: _Pill(
          child: Row(mainAxisSize: MainAxisSize.min, children: [
            Text(labelOf(settings),
                style: const TextStyle(fontSize: 12, color: Colors.white)),
            const Icon(Icons.arrow_drop_down_rounded,
                size: 16, color: Colors.white70),
          ]),
        ),
      ),
    );
  }
}

/// 去过的每个地方，待得久的在前。点一个就飞过去。
class _RegionList extends StatelessWidget {
  final List<RegionStat> regions;
  const _RegionList({required this.regions});

  @override
  Widget build(BuildContext context) {
    if (regions.isEmpty) {
      return const Padding(
        padding: EdgeInsets.fromLTRB(16, 8, 16, 28),
        child: Text('还没有认出去过哪里，联网后会自动补上'),
      );
    }
    return ListView.builder(
      shrinkWrap: true,
      itemCount: regions.length,
      itemBuilder: (_, i) {
        final r = regions[i];
        return ListTile(
          leading: FlagBadge(country: r.country, size: 20),
          title: Text(r.displayName),
          subtitle: switch ({r.province, r.country}
              .where((s) => s.isNotEmpty && s != r.displayName)
              .join(' · ')) {
            '' => null,
            final where => Text(where),
          },
          trailing: Text('${r.dayCount} 天'),
          onTap: () => Navigator.of(context).pop(r),
        );
      },
    );
  }
}
