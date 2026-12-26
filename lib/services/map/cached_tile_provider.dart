import 'dart:async';
import 'dart:typed_data';

import 'package:cached_network_image/cached_network_image.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_cache_manager/flutter_cache_manager.dart';
import 'package:flutter_map/flutter_map.dart';

/// 一张底图下载后多久算旧。高德和谷歌都只给 `max-age=3600`，照它来的话每小时把
/// 看过的地方重下一遍、重解码一遍；道路和楼不会一小时一变。
const Duration kTileFreshFor = Duration(days: 60);

/// 连上服务器、以及传输中途两次来数据之间，最多各等这么久。没有上限时，隧道里一条
/// 挂死的连接会一直占着十个下载位中的一个，占满后整张图都不再加载。
const Duration kTileTimeout = Duration(seconds: 10);

/// 底图的磁盘缓存：最多 10 万张、留一年。通用的图片缓存只留 200 张，
/// 拖几下地图就把前面看过的全挤掉了。
///
/// 过期不等于不能用：先把旧图画出来，再在后台换新；没网时旧图照常显示。
final CacheManager mapTileCacheManager = CacheManager(
  Config(
    'explore_map_tiles',
    stalePeriod: const Duration(days: 365),
    maxNrOfCacheObjects: 100000,
    fileService: TileFileService(),
  ),
);

/// 按 [kTileFreshFor] 和 [kTileTimeout] 下载底图。
class TileFileService extends FileService {
  TileFileService([FileService? http]) : _http = http ?? HttpFileService();
  final FileService _http;

  @override
  Future<FileServiceResponse> get(String url,
          {Map<String, String>? headers}) async =>
      _TileResponse(
          await _http.get(url, headers: headers).timeout(kTileTimeout));
}

class _TileResponse implements FileServiceResponse {
  _TileResponse(this._r);
  final FileServiceResponse _r;
  final DateTime _receivedAt = DateTime.now();

  @override
  Stream<List<int>> get content => _r.content.timeout(kTileTimeout);
  @override
  int? get contentLength => _r.contentLength;
  @override
  int get statusCode => _r.statusCode;
  @override
  DateTime get validTill => _receivedAt.add(kTileFreshFor);
  @override
  String? get eTag => _r.eTag;
  @override
  String get fileExtension => _r.fileExtension;
}

/// 取一张底图的内容：缓存里有就直接给，旧了也先给、后台再换新。
Future<Uint8List> cachedTileBytes(String url, {CacheManager? cache}) async {
  final manager = cache ?? mapTileCacheManager;
  final hit = await manager.getFileFromCache(url);
  if (hit != null) {
    final bytes = await hit.file.readAsBytes();
    if (bytes.isNotEmpty && bytes.first != 0) {
      if (hit.validTill.isBefore(DateTime.now())) {
        unawaited(manager.downloadFile(url).then((_) {}, onError: (_) {}));
      }
      return bytes;
    }
    await manager.removeFile(url); // 见 dropBrokenTile
  }
  return (await manager.downloadFile(url)).file.readAsBytes();
}

/// 画不出来的底图从缓存里丢掉，下次重新下载；没进过缓存的（断网没下到）什么也不做。
///
/// 车机熄火是直接断电，刚下完的图可能索引存好了、内容还没落盘，再开机就是个空文件。
/// 留着它，停车的地方要一直空到 [kTileFreshFor] 之后。
///
/// 由底图层的出错回调来调，不用 [CachedNetworkImageProvider.errorListener]：那会给每张
/// 图挂一个不摘的监听，图片内存就没法及时释放。
void dropBrokenTile(ImageProvider image) {
  if (image case CachedNetworkImageProvider(:final url, :final cacheManager?)) {
    unawaited(cacheManager.removeFile(url).catchError((_) {}));
  }
}

/// 走 [mapTileCacheManager] 的瓦片来源，看过的地方断网也能看。
///
/// `headers` 必须是可变的新 map：父类会往里面加 `User-Agent`，给 `const {}` 会抛错。
class CachedTileProvider extends TileProvider {
  CachedTileProvider({Map<String, String>? headers, CacheManager? cache})
      : _cache = cache ?? mapTileCacheManager,
        super(headers: headers ?? <String, String>{});
  final CacheManager _cache;

  @override
  ImageProvider<Object> getImage(
      TileCoordinates coordinates, TileLayer options) {
    final url = getTileUrl(coordinates, options);
    return CachedNetworkImageProvider(
      url,
      headers: headers,
      cacheKey: url,
      cacheManager: _cache,
    );
  }
}

/// 底图有没加载出来的格子时，隔一会儿自动再试一遍；值是第几轮，底图层拿它当 key。
///
/// 出了隧道、连上热点之后，屏幕上的空洞要自己补上，不能等用户拖走再拖回来。没有失败
/// 就没有定时器，在后台也不试；已经画出来的格子重试时直接用内存里的图，不会闪。
///
/// 不用 `TileLayer.reset`：flutter_map 7.0.2 直到图层销毁时才去订阅它，等于没有。
class TileRetry extends ValueNotifier<int> with WidgetsBindingObserver {
  TileRetry() : super(0);

  /// 一直连不上时，间隔从 5 秒翻倍到 1 分钟。
  static const Duration _first = Duration(seconds: 5);
  static const Duration _longest = Duration(minutes: 1);

  Timer? _timer;
  Duration _wait = _first;
  DateTime? _lastRetry;
  bool _holes = false;
  bool _background = false;

  @override
  void addListener(VoidCallback listener) {
    if (!hasListeners) WidgetsBinding.instance.addObserver(this);
    super.addListener(listener);
  }

  @override
  void removeListener(VoidCallback listener) {
    super.removeListener(listener);
    if (hasListeners) return;
    WidgetsBinding.instance.removeObserver(this);
    _timer?.cancel();
    _timer = null;
    _holes = false;
  }

  /// 有一张没加载出来。
  void onTileError() {
    if (!hasListeners) return;
    _holes = true;
    if (_background || _timer != null) return;
    // 上一轮重试后安静了很久，说明中间网好过，重新从最短的间隔开始。
    if (DateTime.now().difference(_lastRetry ?? DateTime(0)) > _longest * 2) {
      _wait = _first;
    }
    _timer = Timer(_wait, _fire);
  }

  void _fire() {
    _timer?.cancel();
    _timer = null;
    _holes = false;
    _lastRetry = DateTime.now();
    _wait = _wait * 2 > _longest ? _longest : _wait * 2;
    value++;
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    _background = state == AppLifecycleState.paused ||
        state == AppLifecycleState.detached;
    if (_background) {
      _timer?.cancel();
      _timer = null;
    } else if (state == AppLifecycleState.resumed && _holes) {
      _fire();
    }
  }
}

final TileRetry tileRetry = TileRetry();
