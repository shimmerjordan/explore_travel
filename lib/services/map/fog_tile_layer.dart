import 'dart:async';
import 'dart:math' as math;
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:flutter/foundation.dart' show kIsWeb;
import 'package:flutter/scheduler.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_map/flutter_map.dart';

import '../../data/db/database.dart';
import '../../models/models.dart';
import '../fog/fog_cells.dart';
import '../fog/fog_engine.dart';
import '../geo/coord_converter.dart';
import 'fog_raster.dart';
import 'fog_regions.dart';
import 'fog_tile_baker.dart';
import 'fog_tile_worker.dart';

/// 迷雾图层：盖住整张地图，走过的路露出底图，着色的图层再染上自己的颜色。放在底图
/// 正上方。
///
/// 画面切成和底图一样的瓦片，由 [FogTileWorker] 在后台画好，这里只负责贴：平移缩放时
/// 和底图一起动，界面线程不做任何逐像素的事。屏幕上每一处只归一张瓦片管，互不重叠
/// ——半透明的雾叠两层就是一块块近黑的斑。还没画好的地方铺整片的雾，所以地图跳到
/// 多远的地方都不会闪出没盖住的底图。
class FogTileLayer extends StatefulWidget {
  final AppDb db;
  final List<int> layerIds;

  /// 迷雾颜色（透明度即浓度）。
  final Color veil;

  /// 着色的图层 → 颜色（含透明度）。没列出的图层只露出底图。
  final Map<int, Color> tints;

  /// 粗细档，见 [TrailWidth.levels]。
  final int trailLevel;
  final MapProvider mapProvider;

  /// 变了就整个重读：导入、恢复备份、图层增删。
  final Object? refreshKey;

  /// 录制与手动编辑刚改过的行（[FogEngine.changes]），只重画受影响的那几张。
  final Stream<List<FogTile>>? changes;

  const FogTileLayer({
    super.key,
    required this.db,
    required this.layerIds,
    required this.veil,
    required this.mapProvider,
    this.tints = const {},
    this.trailLevel = 2,
    this.refreshKey,
    this.changes,
  });

  @override
  State<FogTileLayer> createState() => _FogTileLayerState();

  /// 手指是否按在地图上。按着的时候，录制引起的重画先攒着。
  static void setGestureActive(bool active) =>
      _FogTileLayerState._gesture.value = active;
}

/// 画好的像素变成能贴上屏的图。整张一个颜色的（[FogPicture.pixels] 为 null）不用变。
Future<ui.Image> fogImageOf(FogPicture p) {
  final c = Completer<ui.Image>();
  ui.decodeImageFromPixels(
      p.pixels!, p.width, p.height, ui.PixelFormat.rgba8888, c.complete);
  return c.future;
}

/// 一张画好的瓦片。
class _Tile {
  _Tile(this.cells, this.magnify, this.tilePx, this.image, this.flat,
      {this.stale = false});

  /// 见 [FogWindow.cells]。
  final FogRange cells;
  final double magnify;
  final int tilePx;

  /// 整张一个颜色时为 null，颜色在 [flat]。
  final ui.Image? image;
  final Color flat;

  /// 画完之后数据又变了：还能先顶着用，等重画。
  bool stale;
  int used = 0;

  /// 整张一个颜色的也算上一点：开一天车会攒下几万张，不丢的话每帧都要把它们翻一遍。
  int get bytes =>
      image == null ? 32 << 10 : image!.width * image!.height * 4;
}

/// 当前要显示的那一屏瓦片（闭区间），以及每张怎么画（见 [FogWindow.tile]）。
typedef _View = ({int z, int x0, int y0, int x1, int y1, double magnify, int px});

class _FogTileLayerState extends State<FogTileLayer> {
  static final ValueNotifier<bool> _gesture = ValueNotifier(false);

  /// 同时交给后台的张数。多了，换缩放级时来不及取消；少了，后台会等界面线程派活。
  static const int _maxBusy = 4;

  /// 瓦片图的内存上限；眼前这一屏用着的不受限。
  static const int _maxBytes = 64 << 20;

  final FogTileWorker _worker = FogTileWorker();
  late FogRegions _regions;
  StreamSubscription<List<FogTile>>? _changesSub;

  late FogTileStyle _applied = _style;

  /// 整片的雾。换算成和瓦片图同样的精度，挨在一起时才不会差一级灰度。
  late Color _fog = _colorOf(FogTileBaker.flatOf(_applied.veil));

  Map<int, _Tile> _tiles = {};

  /// 换样式或整个重读之前的瓦片。先由它们顶着，等新的铺满一屏再一起换掉，不会一块
  /// 新一块旧地变。
  Map<int, _Tile>? _before;
  int _generation = 0;

  /// 上一次铺满一屏时的缩放级。换级时同样先用它的瓦片顶着。
  int _shownZoom = -1;
  _View? _view;

  /// 正在画的瓦片 → 它依赖的格子；画的途中数据又变了就记成 null。
  final Map<int, FogRange?> _baking = {};
  int _busy = 0;

  /// 还没轮到的瓦片的取数范围：火星坐标要反推，算一次留着。
  Map<int, FogWindow> _windows = {};

  /// 最近改过的块 → 改后的位图，用来认出下一次改动到底动了哪几格。
  final Map<(int, int), Uint8List> _recent = {};

  bool _onScreen = true, _pumpQueued = false;
  int _clock = 0;
  Timer? _zoomSettle;
  final ValueNotifier<int> _repaint = ValueNotifier(0);

  static const int _axis = 1 << 22;
  static int _key(int z, int x, int y) => (z * _axis + x) * _axis + y;

  FogTileStyle get _style => FogTileStyle(
        veil: widget.veil.toARGB32(),
        tints: {
          for (final e in widget.tints.entries)
            if (e.value.a > 0) e.key: e.value.toARGB32(),
        },
        level: widget.trailLevel,
        gcj02: CoordConverter.needsGcj02(widget.mapProvider),
      );

  @override
  void initState() {
    super.initState();
    _worker.setStyle(_applied);
    _regions = _openRegions();
    _changesSub = widget.changes?.listen(_onChanged);
    _gesture.addListener(_onGesture);
  }

  FogRegions _openRegions() =>
      FogRegions(widget.db, [...widget.layerIds], _worker, _queuePump);

  @override
  void didUpdateWidget(covariant FogTileLayer old) {
    super.didUpdateWidget(old);
    if (!identical(old.changes, widget.changes)) {
      _changesSub?.cancel();
      _changesSub = widget.changes?.listen(_onChanged);
    }
    final style = _style;
    final reread = !identical(old.db, widget.db) ||
        old.refreshKey != widget.refreshKey ||
        old.layerIds.join(',') != widget.layerIds.join(',');
    if (style == _applied && !reread) return;
    _applied = style;
    _fog = _colorOf(FogTileBaker.flatOf(style.veil));
    _worker.setStyle(style);
    if (reread) {
      _regions.close();
      _worker.clear();
      _regions = _openRegions();
      _recent.clear(); // 恢复备份会让格子变少，不能再拿它们和之后的改动比
    }
    _generation++;
    _baking.clear();
    _windows = {};
    if (_before == null) {
      _before = _tiles;
    } else {
      _disposeAll(_tiles);
    }
    _tiles = {};
    _queuePump();
  }

  @override
  void dispose() {
    _generation++;
    _changesSub?.cancel();
    _zoomSettle?.cancel();
    _gesture
      ..removeListener(_onGesture)
      ..value = false;
    _regions.close();
    _worker.close();
    _disposeAll(_tiles);
    _disposeAll(_before ?? const {});
    _repaint.dispose();
    super.dispose();
  }

  static void _disposeAll(Map<int, _Tile> tiles) {
    for (final t in tiles.values) {
      t.image?.dispose();
    }
  }

  void _onGesture() {
    if (!_gesture.value) _queuePump();
  }

  void _onChanged(List<FogTile> rows) {
    final mine = [
      for (final t in rows)
        if (t.zoom == FogEngine.tileZoom && widget.layerIds.contains(t.layerId))
          t,
    ];
    if (mine.isEmpty) return;
    _regions.changed(mine);
    final dirty = [for (final t in mine) _changedCells(t)];
    bool touched(FogRange c) => dirty.any(
        (d) => d.x0 <= c.x1 && d.x1 >= c.x0 && d.y0 <= c.y1 && d.y1 >= c.y0);
    for (final t in _tiles.values) {
      if (!t.stale && touched(t.cells)) t.stale = true;
    }
    _baking.updateAll((_, c) => c == null || touched(c) ? null : c);
    _queuePump();
  }

  /// [t] 这一块里变了的格子落在哪个范围；没见过它之前的样子就按整块算。
  ///
  /// 走路录制每次只亮一两格，按整块（64 格见方）算的话，街道级别每个新点都要把半屏
  /// 重画一遍。
  FogRange _changedCells(FogTile t) {
    final key = (t.layerId, FogCells.keyOf(t.tileX, t.tileY));
    final was = _recent.remove(key), now = t.bitmap;
    _recent[key] = now;
    if (_recent.length > 64) _recent.remove(_recent.keys.first);
    final ox = t.tileX << 6, oy = t.tileY << 6;
    if (was == null) return (x0: ox, y0: oy, x1: ox + 63, y1: oy + 63);
    var x0 = 64, y0 = 64, x1 = -1, y1 = -1;
    for (var i = 0; i < FogCells.blockBytes; i++) {
      if (was[i] == now[i]) continue;
      final x = (i & 7) << 3, y = i >> 3;
      x0 = math.min(x0, x);
      x1 = math.max(x1, x + 7);
      y0 = math.min(y0, y);
      y1 = y;
    }
    return (x0: ox + x0, y0: oy + y0, x1: ox + x1, y1: oy + y1);
  }

  _View _viewOf(MapCamera camera, double dpr) {
    final z = (camera.zoom + 0.5).floor().clamp(0, 22);
    final size = 256 * math.pow(2.0, camera.zoom - z);
    final o = camera.pixelOrigin;
    final last = (1 << z) - 1;
    // 每逻辑像素最多画两个像素（网页没有后台线程，只画一个）；一格四个像素也就够
    // 圆滑了，再往上放大交给插值。
    final full = kIsWeb ? 256 : (dpr.clamp(1.0, 2.0) * 4).ceil() * 64;
    // 12 级往下，细路已经到了粗细下限，得按屏幕上的实际倍率画；每 1/4 级一档。
    final magnify = z > 12
        ? 1.0
        : math.pow(2.0, ((camera.zoom - z) * 4).round() / 4).toDouble();
    return (
      z: z,
      x0: (o.x / size).floor().clamp(0, last),
      y0: (o.y / size).floor().clamp(0, last),
      x1: ((o.x + camera.size.x) / size).ceil().clamp(1, last + 1) - 1,
      y1: ((o.y + camera.size.y) / size).ceil().clamp(1, last + 1) - 1,
      magnify: magnify,
      px: math.min(full, 4 << (22 - z)),
    );
  }

  void _onCamera(MapCamera camera, double dpr) {
    if (camera.size.x <= 0) return; // 还没排过版
    final view = _viewOf(camera, dpr), old = _view;
    if (view == old) return;
    _view = view;
    if ((view.z, view.magnify, view.px) != (old?.z, old?.magnify, old?.px)) {
      _windows = {};
    }
    if (old == null || view.z == old.z) {
      _queuePump();
    } else {
      // 双指缩放会一路穿过好几级：攒一小会儿再画，中间几级先拿现成的缩放着看。
      _zoomSettle ??= Timer(const Duration(milliseconds: 120), () {
        _zoomSettle = null;
        _queuePump();
      });
    }
  }

  /// 等这一帧画完再派活：建界面的途中不做。应用退到后台时没有帧，也就不会白画。
  void _queuePump() {
    if (_pumpQueued || !mounted) return;
    _pumpQueued = true;
    SchedulerBinding.instance
      ..addPostFrameCallback((_) {
        _pumpQueued = false;
        _pump();
      })
      ..ensureVisualUpdate();
  }

  /// 把还缺的瓦片按离屏幕中心的远近交给后台，屏幕外一圈排在最后。
  void _pump() {
    final v = _view;
    if (!mounted || !_onScreen || v == null || _zoomSettle != null) return;
    _clock++;
    final last = (1 << v.z) - 1;
    final cx = (v.x0 + v.x1) / 2, cy = (v.y0 + v.y1) / 2;
    final missing = <(double, int, int)>[];
    for (var y = math.max(0, v.y0 - 1); y <= math.min(last, v.y1 + 1); y++) {
      for (var x = math.max(0, v.x0 - 1); x <= math.min(last, v.x1 + 1); x++) {
        final key = _key(v.z, x, y), t = _tiles[key];
        if (t != null) {
          t.used = _clock;
          final fits = t.magnify == v.magnify && t.tilePx == v.px;
          if (fits && (!t.stale || _gesture.value)) continue;
        }
        if (_baking.containsKey(key)) continue;
        final outside = x < v.x0 || x > v.x1 || y < v.y0 || y > v.y1;
        final dx = x - cx, dy = y - cy;
        missing.add((dx * dx + dy * dy + (outside ? 1e6 : 0), x, y));
      }
    }
    missing.sort((a, b) => a.$1.compareTo(b.$1));

    final windows = <int, FogWindow>{};
    for (final (_, x, y) in missing) {
      final key = _key(v.z, x, y);
      final w = windows[key] = _windows[key] ??
          FogWindow.tile(v.z, x, y,
              tilePx: v.px,
              level: _applied.level,
              magnify: v.magnify,
              gcj02: _applied.gcj02);
      if (_regions.isEmpty(w.blocks)) {
        _put(key, _Tile(w.cells, v.magnify, v.px, null, _fog));
      } else if (_regions.ready(w.blocks, bitmaps: w.binShift < 3) &&
          _busy < _maxBusy) {
        _bake(key, (z: v.z, x: x, y: y, tilePx: v.px, magnify: v.magnify),
            w.cells);
      }
    }
    _windows = windows;
    _regions.flush();
    _trim();
  }

  Future<void> _bake(int key, FogTileJob job, FogRange cells) async {
    final generation = _generation;
    _baking[key] = cells;
    _busy++;
    final p = await _worker.bake(job);
    _busy--;
    _pump(); // 后台马上接着画下一张，不等这张解码
    if (generation != _generation) return;
    final image = p?.pixels == null ? null : await fogImageOf(p!);
    if (generation != _generation) {
      image?.dispose();
      return;
    }
    final stale = _baking.remove(key) == null;
    _put(
        key,
        _Tile(cells, job.magnify, job.tilePx, image,
            p == null ? _fog : _colorOf(p.flat),
            stale: stale));
    _queuePump();
  }

  /// [FogPicture.flat] → 颜色。
  static Color _colorOf(int rgba) {
    final a = rgba >>> 24;
    if (a == 0) return const Color(0x00000000);
    return Color.from(
        alpha: a / 255,
        red: (rgba & 0xFF) / a,
        green: ((rgba >> 8) & 0xFF) / a,
        blue: ((rgba >> 16) & 0xFF) / a);
  }

  void _put(int key, _Tile tile) {
    _tiles[key]?.image?.dispose();
    _tiles[key] = tile..used = _clock;
    _settle();
    _repaint.value++;
  }

  bool _covers(_View v) {
    for (var y = v.y0; y <= v.y1; y++) {
      for (var x = v.x0; x <= v.x1; x++) {
        if (!_tiles.containsKey(_key(v.z, x, y))) return false;
      }
    }
    return true;
  }

  /// 新的一屏铺满了：从此由它顶着，换样式之前的可以放手。
  void _settle() {
    final v = _view, before = _before;
    if (v == null || !_covers(v)) return;
    _shownZoom = v.z;
    _before = null;
    if (before != null) _disposeAll(before);
  }

  /// 超出内存上限时，从最久没用到的开始丢；要重画又不在眼前的一并丢掉。
  void _trim() {
    if (!_covers(_view!)) return; // 还没铺满，旧的要留着顶
    var total = 0;
    final idle = <MapEntry<int, _Tile>>[];
    for (final e in _tiles.entries) {
      total += e.value.bytes;
      if (e.value.used != _clock) idle.add(e);
    }
    idle.sort((a, b) => a.value.used.compareTo(b.value.used));
    for (final e in idle) {
      if (total <= _maxBytes && !e.value.stale) continue;
      total -= e.value.bytes;
      e.value.image?.dispose();
      _tiles.remove(e.key);
    }
  }

  @override
  Widget build(BuildContext context) {
    final camera = MapCamera.of(context);
    // 被别的页面整个盖住时不画，回来再补。
    final onScreen = TickerMode.of(context);
    if (onScreen && !_onScreen) _queuePump();
    _onScreen = onScreen;
    _onCamera(camera, MediaQuery.devicePixelRatioOf(context));
    _settle();
    return MobileLayerTransformer(
      child: CustomPaint(
        size: Size(math.max(0, camera.size.x), math.max(0, camera.size.y)),
        painter: _FogPainter(this, camera),
      ),
    );
  }
}

class _FogPainter extends CustomPainter {
  _FogPainter(this._layer, this._camera) : super(repaint: _layer._repaint);

  final _FogTileLayerState _layer;
  final MapCamera _camera;

  @override
  void paint(Canvas canvas, Size size) {
    final view = _layer._view;
    if (view != null) _FogPass(_layer, _camera, canvas, view).paint(size);
  }

  @override
  bool shouldRepaint(_FogPainter old) => true;

  @override
  bool hitTest(Offset position) => false;
}

/// 画一帧：按目标缩放级的瓦片把屏幕分成格子，每格挑一张最合适的贴上去。
class _FogPass {
  _FogPass(this.layer, this.camera, this.canvas, this.view)
      : whole = layer._covers(view),
        old = layer._before ?? layer._tiles {
    if (whole) return;
    // 正在缩小：记下哪些格子底下有现成的、更细的瓦片。
    for (final k in old.keys) {
      final zx = k ~/ _FogTileLayerState._axis;
      if (zx ~/ _FogTileLayerState._axis != layer._shownZoom) continue;
      var x = zx % _FogTileLayerState._axis, y = k % _FogTileLayerState._axis;
      for (var z = layer._shownZoom - 1; z >= view.z; z--) {
        finer.add(_FogTileLayerState._key(z, x >>= 1, y >>= 1));
      }
    }
  }

  final _FogTileLayerState layer;
  final MapCamera camera;
  final Canvas canvas;
  final _View view;

  /// 目标级已经铺满。没铺满时整屏都优先用旧的，免得新旧两种粗细拼在一起。
  final bool whole;
  final Map<int, _Tile> old;
  final Set<int> finer = {};

  /// 不做抗锯齿：每个屏幕像素只归一张瓦片，边上既不会叠深也不会透出缝。
  final Paint fill = Paint()
    ..isAntiAlias = false
    ..filterQuality = FilterQuality.low;

  void paint(Size size) {
    // 世界地图以外（两极、旋转露出的角）没有瓦片，直接铺雾。
    final world = _rect(view.z, view.x0, view.y0)
        .expandToInclude(_rect(view.z, view.x1, view.y1));
    final fog = layer._fog;
    _flat(Rect.fromLTRB(0, 0, size.width, world.top), fog);
    _flat(Rect.fromLTRB(0, world.bottom, size.width, size.height), fog);
    _flat(Rect.fromLTRB(0, world.top, world.left, world.bottom), fog);
    _flat(Rect.fromLTRB(world.right, world.top, size.width, world.bottom), fog);
    for (var y = view.y0; y <= view.y1; y++) {
      for (var x = view.x0; x <= view.x1; x++) {
        _cell(view.z, x, y);
      }
    }
  }

  Rect _rect(int z, int x, int y) {
    final size = 256 * math.pow(2.0, camera.zoom - z);
    final o = camera.pixelOrigin;
    // 右、下两边按邻居的左、上两边算，两张瓦片用的是同一条线。
    return Rect.fromLTRB(x * size - o.x, y * size - o.y, (x + 1) * size - o.x,
        (y + 1) * size - o.y);
  }

  void _cell(int z, int x, int y) {
    if (!whole) {
      if (finer.contains(_FogTileLayerState._key(z, x, y))) {
        for (var i = 0; i < 4; i++) {
          _cell(z + 1, x * 2 + (i & 1), y * 2 + (i >> 1));
        }
        return;
      }
      final up = z - layer._shownZoom;
      if (layer._shownZoom >= 0 && up >= 0 && _from(old, up, z, x, y)) return;
    }
    for (var up = 0; up <= math.min(z, 6); up++) {
      if (_from(layer._tiles, up, z, x, y)) return;
    }
    _flat(_rect(z, x, y), layer._fog);
  }

  /// 用往上 [up] 级的那张瓦片里对应的一小块画格子 (z, x, y)；没有那张时返回 false。
  bool _from(Map<int, _Tile> tiles, int up, int z, int x, int y) {
    final t = tiles[_FogTileLayerState._key(z - up, x >> up, y >> up)];
    if (t == null) return false;
    final image = t.image;
    if (image == null) {
      _flat(_rect(z, x, y), t.flat);
      return true;
    }
    final parts = 1 << up, part = t.tilePx / parts;
    // 图的四周各多一个像素，见 [FogWindow.tile]。
    canvas.drawImageRect(
        image,
        Rect.fromLTWH(1 + (x % parts) * part, 1 + (y % parts) * part, part, part),
        _rect(z, x, y),
        fill..color = const Color(0xFF000000));
    return true;
  }

  void _flat(Rect r, Color color) {
    if (r.width <= 0 || r.height <= 0 || color.a == 0) return;
    canvas.drawRect(r, fill..color = color);
  }
}
