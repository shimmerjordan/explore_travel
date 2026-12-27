import 'dart:async';
import 'dart:ui' as ui;

import 'package:flutter/foundation.dart';
import 'package:flutter/painting.dart';

import 'tile_http.dart';
import 'tile_store.dart';

/// 谁在等一张图、有多急。
abstract interface class TileWant {
  /// 越小越先下。小于 [kOnScreen] 的在屏幕上，小于 [kNearby] 的在屏幕外一圈；无穷大是此刻
  /// 用不上（缩放路过的那一级），先不下。
  double get rank;
}

const double kOnScreen = 10, kNearby = 20;

/// 没人在等、闲下来顺手下的：旧图换新。
const double _kIdle = 100;

/// 全 App 的底图都从这里取：首页、回放、手账里的小地图、3D 热图。先看磁盘，没有再排队
/// 下载；下好先给界面，再存盘。
///
/// **先下哪张看此刻离屏幕中心多远，不看先来后到。** 从城市一口气缩到全国要路过十来级，
/// 按先来后到，最后停下来的那一屏得等路上几百张全下完，屏幕一空就是好几秒。
///
/// **没人要的图，排着队的撤掉，已经在路上的让它下完存盘。** 掐掉要连连接一起关，重新握手
/// 比等完这十来 KB 还慢。
class TileLoader extends ChangeNotifier {
  TileLoader({this.store, Future<Uint8List> Function(String url)? fetch})
      : _fetch = fetch ?? TileHttp().get;

  /// 磁盘缓存；网页版没有。
  final TileStore? store;
  final Future<Uint8List> Function(String url) _fetch;

  /// 屏幕上的图最多同时下这么多张；屏幕外的只用剩下的，闲时顺手下的更少，好让用户一动
  /// 地图就有空位和带宽。连同路上没人要了的，总共不超过 [_maxFlying]。
  static const int _onScreenSlots = 12, _nearbySlots = 8, _idleSlots = 2;
  static const int _maxFlying = 20;

  final Map<String, List<TileWant>> _wants = {};
  final Map<String, _Load> _loads = {};
  final Map<String, _Job> _jobs = {}; // 排队的和在路上的
  final Set<String> _noMap = {};
  final Set<_Job> _flying = {};
  bool _pumpQueued = false;
  int _reading = 0; // 还在查磁盘的有几张
  Timer? _recheck;

  /// 有人要看 [url] 了；不看了调 [unwant]。
  void want(String url, TileWant by) => (_wants[url] ??= []).add(by);

  void unwant(String url, TileWant by) {
    final wants = _wants[url];
    if (wants == null || !wants.remove(by) || wants.isNotEmpty) return;
    _wants.remove(url);
    // 从图片缓存里也丢掉，再要时会重新认一遍，这里就不用一直记着。
    if (_noMap.remove(url)) {
      PaintingBinding.instance.imageCache.evict(image(url));
    }
    // 取到一半的不会再有结果，图片缓存里那个半成品也要丢，不然再要时等的还是它。
    if (_loads.remove(url) case final load?) {
      load.dropped = true;
      PaintingBinding.instance.imageCache.evict(image(url));
      notifyListeners();
    }
    final job = _jobs[url];
    if (job != null) {
      job.waiter = null;
      if (!job.idle && !_flying.contains(job)) _jobs.remove(url);
    }
    _pumpSoon();
  }

  /// 画在地图上的那张图。要先 [want]：没人要了，取到一半会停下。
  TilePicture image(String url) => TilePicture._(this, url);

  /// 图的原始内容，给自己解码的人（3D 热图）用。
  Future<Uint8List> bytes(String url) async {
    want(url, const _Now());
    try {
      return await _stored(url) ?? await _download(url);
    } finally {
      unwant(url, const _Now());
    }
  }

  /// 还没取回来。
  bool isLoading(String url) => _loads.containsKey(url);

  /// 取回来的是占位图，这家在那里没有地图。
  bool isNoMap(String url) => _noMap.contains(url);

  /// 成功下载过多少张。变了就说明网是通的。
  int get landed => _landed;
  int _landed = 0;

  /// [url] 解不开：别留着它，下次重新下。
  void discard(String url) => unawaited(store?.remove(url));

  Future<ui.Codec> _open(TilePicture key, ImageDecoderCallback decode) async {
    final url = key.url;
    final load = _loads[url] = _Load();
    notifyListeners();
    try {
      final stored = await _stored(url);
      if (load.dropped) return await _never();
      final bytes = stored ?? await _download(url);
      if (isNoMapTile(bytes)) _noMap.add(url);
      return await decode(await ui.ImmutableBuffer.fromUint8List(bytes));
    } catch (_) {
      if (load.dropped) return await _never();
      // 失败的结果不能留在图片缓存里，不然再要一次拿到的还是它。
      scheduleMicrotask(
          () => PaintingBinding.instance.imageCache.evict(key));
      rethrow;
    } finally {
      if (identical(_loads[url], load)) _loads.remove(url);
      notifyListeners();
    }
  }

  /// 没人听了，永远不给结果：给错误会被当成没人处理的异常，给张透明图会被当成真图留着。
  static Future<Never> _never() => Completer<Never>().future;

  /// 磁盘上的那张；旧了也先用着，闲下来再换新。
  Future<Uint8List?> _stored(String url) async {
    _reading++;
    try {
      final hit = await store?.read(url);
      if (hit != null && !hit.fresh) _downloadWhenIdle(url);
      return hit?.bytes;
    } finally {
      _reading--;
    }
  }

  Future<Uint8List> _download(String url) {
    final job = _jobs[url] ??= _Job(url);
    _pumpSoon();
    return (job.waiter ??= Completer()).future;
  }

  void _downloadWhenIdle(String url) {
    (_jobs[url] ??= _Job(url)).idle = true;
    _pumpSoon();
  }

  /// 一屏几十张是一起来、一起走的，凑到一处再挑。
  void _pumpSoon() {
    if (_pumpQueued) return;
    _pumpQueued = true;
    scheduleMicrotask(() {
      _pumpQueued = false;
      _pump();
    });
  }

  double _rank(_Job job) {
    // 屏幕上那格已经有旧图了，换新的不能去和还空着的格子抢。
    if (job.waiter == null) return job.idle ? _kIdle : double.infinity;
    var best = double.infinity;
    for (final by in _wants[job.url] ?? const <TileWant>[]) {
      final rank = by.rank;
      if (rank < best) best = rank;
    }
    return best;
  }

  void _pump() {
    _recheck?.cancel();
    _recheck = null;
    final queue = [
      for (final job in _jobs.values)
        if (!_flying.contains(job)) (rank: _rank(job), job: job)
    ]..sort((a, b) => a.rank.compareTo(b.rank));
    var onScreen = _flying.where((job) => _rank(job) < kOnScreen).length;
    for (final (:rank, :job) in queue) {
      final room = _flying.length < _maxFlying &&
          switch (rank) {
            < kOnScreen => onScreen++ < _onScreenSlots,
            // 查磁盘谁先查完说不准。屏幕外的先查完就先下，会把眼前那些挤到后面。
            _ when _reading > 0 => false,
            < kNearby => _flying.length < _nearbySlots,
            < double.infinity => _flying.length < _idleSlots,
            _ => false,
          };
      if (!room) break;
      unawaited(_fly(job));
    }
    // 剩下的都是此刻用不上的：手势一停，要么用得上了，要么会被撤掉。
    if (_flying.isEmpty && _jobs.isNotEmpty) {
      _recheck = Timer(const Duration(milliseconds: 200), _pump);
    }
  }

  Future<void> _fly(_Job job) async {
    _flying.add(job);
    try {
      final bytes = await _fetch(job.url);
      _landed++;
      job.waiter?.complete(bytes);
      unawaited(store?.write(job.url, bytes));
    } catch (e, st) {
      if (job.waiter case final waiter?) {
        waiter.completeError(e, st);
      } else {
        // 没网，闲时要下的那些不必一张张都试一遍。
        _jobs.removeWhere((_, j) => j.waiter == null && !_flying.contains(j));
      }
    } finally {
      _flying.remove(job);
      _jobs.remove(job.url);
      _pump();
    }
  }
}

/// 全 App 共用的一个；测试里会换成假的。
TileLoader tileLoader = TileLoader(store: kIsWeb ? null : TileStore());

/// 正在取的一张图。
class _Load {
  bool dropped = false;
}

/// 一次下载。
class _Job {
  _Job(this.url);
  final String url;

  /// 等着要内容的人；为 null 时下好只存盘。
  Completer<Uint8List>? waiter;

  /// 没人等也要下。
  bool idle = false;
}

class _Now implements TileWant {
  const _Now();
  @override
  double get rank => 0;
}

/// [TileLoader.image]。相等只看网址：两层底图要同一张时，只取一次、只解码一次。
@immutable
class TilePicture extends ImageProvider<TilePicture> {
  const TilePicture._(this._loader, this.url);
  final TileLoader _loader;
  final String url;

  @override
  Future<TilePicture> obtainKey(ImageConfiguration configuration) =>
      SynchronousFuture(this);

  @override
  ImageStreamCompleter loadImage(
          TilePicture key, ImageDecoderCallback decode) =>
      MultiFrameImageStreamCompleter(
          codec: _loader._open(key, decode), scale: 1, debugLabel: url);

  @override
  bool operator ==(Object other) =>
      other is TilePicture &&
      other.url == url &&
      identical(other._loader, _loader);

  @override
  int get hashCode => url.hashCode;
}
