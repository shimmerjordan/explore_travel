import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_map/flutter_map.dart';
import '../../models/models.dart';
import 'cached_tile_provider.dart';

/// Off-screen tile ring of the base map.
///
/// 3/2 instead of the old 5/3: that ring made the working set ~6.6× the
/// viewport (≈99 tiles decoded + laid out per layer), which is what panning
/// paid for every frame.
const int kNativeTileKeepBuffer = 3;
const int kNativeTilePanBuffer = 2;

/// 地图动了以后什么时候去看该加载哪些瓦片。默认是动一次看一次，拖动时每帧都在看；这里
/// 80 毫秒看一次，停下来的地方一定会看到。
///
/// 每次都等这一帧画完再看。瓦片一到齐，flutter_map 就照「现在的镜头」清掉用不着的，而它
/// 手里的镜头要到重建时才换新。跳回刚看过的地方时，图都还在内存里，一开始加载就到齐了，
/// 于是照着旧镜头把新地方的全清掉，整屏灰着，要再拖一下才出来。
///
/// 每个底图层各要一个：里面记着上一次的位置，共用会把一张地图的位置交给另一张。
TileUpdateTransformer baseTileUpdates() {
  TileUpdateEvent? latest;
  var served = Duration.zero;

  void afterFrame(EventSink<TileUpdateEvent> sink) => WidgetsBinding.instance
    ..ensureVisualUpdate()
    ..addPostFrameCallback((now) {
      if (now - served < const Duration(milliseconds: 80)) {
        return afterFrame(sink);
      }
      served = now;
      final event = latest!;
      latest = null;
      sink.add(event);
    });

  return TileUpdateTransformer.fromHandlers(handleData: (event, sink) {
    if (event.wasTriggeredByTap()) return;
    final waiting = latest != null;
    latest = event;
    if (!waiting) afterFrame(sink);
  });
}

/// Fallback when 奥维 is selected but no tile URL has been configured. Ovital
/// has no public tile endpoint (see [MapProvider.ovital]), so the only honest
/// default is a working public map plus the "未配置" hint in settings.
const String _kOsmStandardUrl = 'https://tile.openstreetmap.org/{z}/{x}/{y}.png';

/// Normalise a user-entered tile template to flutter_map's placeholders.
/// Ovital's own dialog writes `{$z}/{$x}/{$y}` and `{$serverpart}`; people
/// paste those verbatim. Returns null when nothing usable remains.
String? normalizeTileTemplate(String? raw) {
  if (raw == null) return null;
  var s = raw.trim();
  if (s.isEmpty) return null;
  s = s
      .replaceAll(r'{$z}', '{z}')
      .replaceAll(r'{$x}', '{x}')
      .replaceAll(r'{$y}', '{y}')
      .replaceAll(r'{$serverpart}', '{s}')
      .replaceAll(r'{$s}', '{s}');
  if (!s.contains('{z}') || !s.contains('{x}') || !s.contains('{y}')) {
    return null;
  }
  return s;
}

/// The raster template + subdomain pool for a provider/style — the single
/// source both the 2D TileLayer and the 3D tile engine resolve URLs from.
({String url, List<String> subdomains}) rasterTileTemplate({
  required MapProvider provider,
  required MapStyle style,
  String? customOsmUrl,
  String? ovitalUrl,
}) {
  const amapSubs = ['1', '2', '3', '4'];
  switch (provider) {
    case MapProvider.amap:
      return switch (style) {
        MapStyle.standard => (
            url:
                'https://wprd0{s}.is.autonavi.com/appmaptile?lang=zh_cn&size=1&style=7&x={x}&y={y}&z={z}',
            subdomains: amapSubs
          ),
        MapStyle.satellite => (
            url:
                'https://webst0{s}.is.autonavi.com/appmaptile?style=6&x={x}&y={y}&z={z}',
            subdomains: amapSubs
          ),
      };
    case MapProvider.google:
      final t = switch (style) {
        MapStyle.standard => 'm',
        MapStyle.satellite => 's',
      };
      return (
        url: 'https://mt{s}.google.com/vt/lyrs=$t&x={x}&y={y}&z={z}',
        subdomains: const ['0', '1', '2', '3'],
      );
    case MapProvider.osm:
      final url = normalizeTileTemplate(customOsmUrl) ??
          switch (style) {
            MapStyle.standard => _kOsmStandardUrl,
            MapStyle.satellite =>
              'https://server.arcgisonline.com/ArcGIS/rest/services/World_Imagery/MapServer/tile/{z}/{y}/{x}',
          };
      return (url: url, subdomains: const []);
    case MapProvider.ovital:
      final url = normalizeTileTemplate(ovitalUrl);
      if (url == null) return (url: _kOsmStandardUrl, subdomains: const []);
      // Ovital's `{s}` (if any) is the user's own server list; we can only
      // hand it one host, so keep a single-element pool.
      return (
        url: url,
        subdomains: url.contains('{s}') ? const ['a'] : const []
      );
  }
}

/// Concrete tile URL for the 3D engine (subdomain rotated by coordinates so
/// neighbouring fetches spread across the pool like flutter_map does).
String rasterTileUrl({
  required MapProvider provider,
  required MapStyle style,
  String? customOsmUrl,
  String? ovitalUrl,
  required int z,
  required int x,
  required int y,
}) {
  final t = rasterTileTemplate(
      provider: provider,
      style: style,
      customOsmUrl: customOsmUrl,
      ovitalUrl: ovitalUrl);
  var url = t.url
      .replaceAll('{z}', '$z')
      .replaceAll('{x}', '$x')
      .replaceAll('{y}', '$y');
  if (url.contains('{s}')) {
    final s = t.subdomains.isEmpty
        ? ''
        : t.subdomains[(x + y) % t.subdomains.length];
    url = url.replaceAll('{s}', s);
  }
  return url;
}

/// 各页共用的底图层。
Widget buildTileLayer({
  required MapProvider provider,
  required MapStyle style,
  String? amapKey,
  String? googleKey,

  /// 自定义的 OSM 镜像地址，国内直连 tile.openstreetmap.org 常打不开。
  String? customOsmUrl,

  /// 奥维的地址模板（AppSettings.ovitalTileUrl）。
  String? ovitalUrl,
}) {
  final t = rasterTileTemplate(
      provider: provider,
      style: style,
      customOsmUrl: customOsmUrl,
      ovitalUrl: ovitalUrl);
  return ValueListenableBuilder<int>(
    valueListenable: tileRetry,
    builder: (_, round, __) => TileLayer(
      key: ValueKey(round),
      urlTemplate: t.url,
      subdomains: t.subdomains,
      userAgentPackageName: kIsWeb ? '' : 'com.explorejournal.app',
      // cached_network_image's web path throws "source image cannot be
      // decoded" (EncodingError) for tiles, so on web use flutter_map's
      // plain NetworkTileProvider (the browser HTTP-caches anyway). Native
      // keeps the persistent on-disk CachedTileProvider.
      tileProvider: kIsWeb ? NetworkTileProvider() : CachedTileProvider(),
      // On web every extra tile is another canvaskit composite op per
      // frame, so keep the working set small there.
      keepBuffer: kIsWeb ? 1 : kNativeTileKeepBuffer,
      panBuffer: kIsWeb ? 0 : kNativeTilePanBuffer,
      tileUpdateTransformer: baseTileUpdates(),
      // No fade-in: old-zoom tiles stay underneath until the new ones are
      // decoded anyway, and the 100 ms alpha ramp over the beige backdrop
      // (then multiplied by the dark veil) was the "缩放时底图闪一下". It
      // also delayed pruning by duration+50 ms.
      tileDisplay: const TileDisplay.instantaneous(),
      // Explicit: these sources have no @2x tiles; leaving it unset makes
      // flutter_map warn and guess.
      retinaMode: false,
      // A tile that failed (subdomain hiccup, brief offline) must be
      // re-requested when it scrolls back in — the default keeps the error
      // placeholder alive for the whole session, a permanent "hole" that
      // reads as an unloaded block under the fog veil.
      evictErrorTileStrategy: EvictErrorTileStrategy.notVisibleRespectMargin,
      // 失败一律打日志，不然“整页灰”只能靠猜；正常时零输出。
      errorTileCallback: (tile, error, _) {
        debugPrint('[TILE] ${tile.coordinates} failed: $error');
        dropBrokenTile(tile.imageProvider);
        tileRetry.onTileError();
      },
    ),
  );
}
