import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/foundation.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_map/flutter_map.dart';

import '../../models/models.dart';
import 'tile_backdrop.dart';
import 'tile_loader.dart';
import 'tile_providers.dart';

/// 屏幕上的底图加载到哪了：一共几格，几格正在取，几格取不到（会自己再试），几格这家没有
/// 地图。
typedef TileStatus = ({int total, int waiting, int failed, int noMap});

/// 各页共用的底图：清楚的一层，底下垫着粗图（[TileBackdrop]）。
///
/// 清楚的那层等缩放停稳了再下；路过的那些级，下来了也没人看。
class BaseTileLayer extends StatefulWidget {
  const BaseTileLayer({
    super.key,
    required this.provider,
    required this.style,
    this.customOsmUrl,
    this.ovitalUrl,
    this.small = false,
    this.status,
    @visibleForTesting this.loader,
  });

  final MapProvider provider;
  final MapStyle style;

  /// 自定义的 OSM 镜像地址，国内直连 tile.openstreetmap.org 常打不开。
  final String? customOsmUrl;

  /// 奥维的地址模板（AppSettings.ovitalTileUrl）。
  final String? ovitalUrl;

  /// 卡片里的小地图：看一眼就过，屏幕外的不预先下，也不垫粗图。
  final bool small;

  /// 要给用户看加载进度的话，由这里报出来。
  final ValueNotifier<TileStatus>? status;

  final TileLoader? loader;

  @override
  State<BaseTileLayer> createState() => _BaseTileLayerState();
}

class _BaseTileLayerState extends State<BaseTileLayer>
    with WidgetsBindingObserver {
  /// 取不到的格子过一秒再试，还取不到就翻倍，最多隔一分钟。
  static const Duration _first = Duration(seconds: 1);
  static const Duration _longest = Duration(minutes: 1);

  /// 有别的图下得动了，说明网好了：剩下的空格最多再等这么久。
  static const Duration _online = Duration(seconds: 4);

  late final TileLoader _loader = widget.loader ?? tileLoader;
  late final TileBackdrop _backdrop = TileBackdrop(_loader, onError: _onError);
  late final _TileSource _sharp = _TileSource(this);
  late MapController _map;
  StreamSubscription<MapEvent>? _moves;

  Timer? _retry, _survey;
  Duration _wait = _first;
  late int _landed = _loader.landed;
  bool _background = false;

  @override
  void initState() {
    super.initState();
    _loader.addListener(_onLoader);
    WidgetsBinding.instance.addObserver(this);
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    final map = MapController.of(context);
    if (_moves != null && identical(map, _map)) return;
    _map = map;
    _moves?.cancel();
    _moves = map.mapEventStream.listen((_) => _surveySoon());
  }

  @override
  void dispose() {
    _loader.removeListener(_onLoader);
    WidgetsBinding.instance.removeObserver(this);
    _moves?.cancel();
    _retry?.cancel();
    _survey?.cancel();
    _backdrop.dispose();
    super.dispose();
  }

  void _onLoader() {
    _surveySoon();
    if (_loader.landed == _landed) return;
    _landed = _loader.landed;
    if (_wait <= _online) return;
    _wait = _online;
    if (_retry == null) return;
    _retry!.cancel();
    _retry = Timer(_wait, _tryAgain);
  }

  /// 通知可能来自建界面的途中，也可能一帧来几十次，攒一下再数。
  void _surveySoon() {
    final status = widget.status;
    if (status == null) return;
    _survey ??= Timer(const Duration(milliseconds: 100), () {
      _survey = null;
      status.value = _sharp.status();
    });
  }

  void _onError(TileCoordinates at, String url, Object error) {
    // 失败一律打日志，不然“整页灰”只能靠猜；正常时零输出。网址里可能有密钥，只写哪一格。
    debugPrint('[TILE] $at failed: $error');
    _loader.discard(url);
    if (!_background) _retry ??= Timer(_wait, _tryAgain);
    _surveySoon();
  }

  /// 出了隧道、连上热点之后，屏幕上的空洞要自己补上，不能等用户拖走再拖回来。
  void _tryAgain() {
    _retry?.cancel();
    _retry = null;
    final failed = [..._backdrop.failed, ..._sharp.takeFailed()];
    if (failed.isEmpty) return;
    _wait = _wait * 2 > _longest ? _longest : _wait * 2;
    for (final load in failed) {
      load();
    }
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    _background = state == AppLifecycleState.paused ||
        state == AppLifecycleState.detached;
    if (_background) {
      _retry?.cancel();
      _retry = null;
    } else if (state == AppLifecycleState.resumed) {
      _wait = _first;
      _tryAgain();
    }
  }

  @override
  Widget build(BuildContext context) {
    final from = rasterTileTemplate(
        provider: widget.provider,
        style: widget.style,
        customOsmUrl: widget.customOsmUrl,
        ovitalUrl: widget.ovitalUrl);
    // 网页上每多一张图，每帧就多合成一次，屏幕外的少留些。
    final few = widget.small || kIsWeb;
    return Stack(children: [
      if (!widget.small) TileBackdropLayer(backdrop: _backdrop, from: from),
      _sharp.layer = TileLayer(
        // 换了图源就整层重来。旧图留着等新图的话，新图源连不上时，看到的一直是旧的。
        key: ValueKey(from.url),
        urlTemplate: from.url,
        subdomains: from.subdomains,
        tileProvider: _sharp,
        // 高德 3 级以下只回一张占位图，再往外就拿第 3 级缩小了用。
        minNativeZoom: 3,
        panBuffer: few ? 0 : 2,
        keepBuffer: few ? 1 : 3,
        tileUpdateTransformer: _tileUpdates,
        // 不要淡入：粗图本来就垫在底下，等新图解码好才换；淡入时底色会透出来，看着像闪
        // 了一下。
        tileDisplay: const TileDisplay.instantaneous(),
        // 这些图源都没有 @2x 的图；不写明的话 flutter_map 会告警并自己猜。
        retinaMode: false,
        // 默认会把取不到的格子一直留着，拖走再拖回来还是空的。
        evictErrorTileStrategy: EvictErrorTileStrategy.notVisibleRespectMargin,
        errorTileCallback: (tile, error, _) => _sharp.onError(tile, error),
      ),
    ]);
  }
}

/// 清楚的那层的图从哪来：交给 [TileLoader]，并告诉它每一格此刻有多急。
class _TileSource extends TileProvider {
  // 不能用默认的 `const {}`：TileLayer 会往里面加 User-Agent。
  _TileSource(this._owner) : super(headers: {});

  final _BaseTileLayerState _owner;
  late TileLayer layer;
  TileView? _view;
  MapCamera? _viewOf;

  /// 地图上现有的格子，各自的网址。
  final Map<_Want, String> _live = {};

  /// 取不到、还没重试的格子。按对象记：拖走再拖回来是新的一格，坐标却一样，按坐标记会当成
  /// 早就不用管的那个。
  final Set<TileImage> _failed = Set.identity();

  @override
  bool get supportsCancelLoading => true;

  @override
  ImageProvider getImageWithCancelLoadingSupport(TileCoordinates coordinates,
      TileLayer options, Future<void> cancelLoading) {
    final url = getTileUrl(coordinates, options);
    final want = _Want(this, coordinates);
    final loader = _owner._loader;
    _live[want] = url;
    loader.want(url, want);
    cancelLoading.then((_) {
      _live.remove(want);
      loader.unwant(url, want);
    });
    return loader.image(url);
  }

  /// 先垫上眼前的粗图，再轮到这一层；屏幕外的排在往外缩要用的粗图后面。
  double rankOf(TileCoordinates at) {
    final camera = _owner._map.camera;
    var view = _view;
    if (view == null || !identical(_viewOf, camera)) {
      _viewOf = camera;
      view = _view = TileView(camera,
          camera.zoom.round().clamp(layer.minNativeZoom, layer.maxNativeZoom));
    }
    if (at.z != view.z) return double.infinity;
    final far = view.distanceTo(at);
    return 1 + (far < 1 ? far : kOnScreen + math.min(far, 8));
  }

  void onError(TileImage tile, Object error) {
    _failed.add(tile);
    _owner._onError(
        tile.coordinates, (tile.imageProvider as TilePicture).url, error);
  }

  /// 还在地图上的才算，拖走了的不管。
  Set<TileImage> get _broken =>
      _failed..removeWhere((tile) => tile.cancelLoading.isCompleted);

  /// 取不到的那些，调一下再试一次；又没取到会重新记上。
  List<VoidCallback> takeFailed() {
    final again = [for (final tile in _broken) tile.load];
    _failed.clear();
    return again;
  }

  TileStatus status() {
    final broken = {
      for (final tile in _broken) (tile.imageProvider as TilePicture).url
    };
    var total = 0, waiting = 0, failed = 0, noMap = 0;
    _live.forEach((want, url) {
      if (want.rank >= kOnScreen) return;
      total++;
      if (broken.contains(url)) {
        failed++;
      } else if (_owner._loader.isLoading(url)) {
        waiting++;
      } else if (_owner._loader.isNoMap(url)) {
        noMap++;
      }
    });
    return (total: total, waiting: waiting, failed: failed, noMap: noMap);
  }
}

class _Want implements TileWant {
  _Want(this._source, this._at);
  final _TileSource _source;
  final TileCoordinates _at;

  @override
  double get rank => _source.rankOf(_at);
}

/// 地图动了以后什么时候去看该加载哪些瓦片。
///
/// 同一级里拖动，最多每 80 毫秒看一次。双指或滚轮缩放到了另一级时先等一等：停下来 0.11 秒，
/// 或者在这一级待够 0.2 秒，才去下。从城市一口气缩到全国要路过十来级，路上那些图下来也没
/// 人看。
///
/// 每次都等这一帧画完，照最新的镜头看。看的同时会清掉这个镜头用不着的格子，早了晚了都不行：
///
/// * 照更早的镜头看，屏幕上刚为新一级摆好的空格子就没了。后来补上的是另一批，地图再动才会
///   换上去；这时松了手，就一直糊着。
/// * 等不到重建就看，图都还在内存里的话当场到齐，flutter_map 接着又照它手里的旧镜头清一
///   遍，刚跳到的地方整屏空着。
final TileUpdateTransformer _tileUpdates = StreamTransformer.fromBind((moves) {
  late final StreamController<TileUpdateEvent> out;
  late final StreamSubscription<TileUpdateEvent> sub;
  late TileUpdateEvent latest;
  var served = Duration.zero;
  var due = false; // 该去看了
  var queued = false; // 等着这一帧画完
  int? level; // 正在看的那一级
  int? passing; // 正路过的那一级
  Timer? still, stayed;

  void stop() {
    still?.cancel();
    stayed?.cancel();
    passing = null;
  }

  void look() {
    stop();
    due = true;
    if (queued) return;
    queued = true;
    WidgetsBinding.instance
      ..ensureVisualUpdate()
      ..addPostFrameCallback((now) {
        queued = false;
        if (!due || out.isClosed || !out.hasListener) return;
        if (now - served < const Duration(milliseconds: 80)) return look();
        due = false;
        served = now;
        level = latest.zoom.round();
        out.add(latest);
      });
  }

  void moved(TileUpdateEvent event) {
    if (event.wasTriggeredByTap()) return;
    latest = event;
    final to = event.zoom.round();
    final byHand = event.mapEvent.source == MapEventSource.onMultiFinger ||
        event.mapEvent.source == MapEventSource.scrollWheel;
    if (!byHand || level == null || to == level) return look();
    due = false;
    still?.cancel();
    still = Timer(const Duration(milliseconds: 110), look);
    if (to == passing) return;
    passing = to;
    stayed?.cancel();
    stayed = Timer(const Duration(milliseconds: 200), look);
  }

  out = StreamController(
    sync: true,
    onListen: () => sub = moves.listen(moved, onDone: () {
      stop();
      out.close();
    }),
    onCancel: () {
      stop();
      return sub.cancel();
    },
  );
  return out.stream;
});
