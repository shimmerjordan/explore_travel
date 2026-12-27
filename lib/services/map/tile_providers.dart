import '../../models/models.dart';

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

/// 瓦片地址模板，以及 `{s}` 可以换成哪几个。
typedef TileTemplate = ({String url, List<String> subdomains});

/// The raster template + subdomain pool for a provider/style — the single
/// source both the 2D TileLayer and the 3D tile engine resolve URLs from.
TileTemplate rasterTileTemplate({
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

/// [from] 里 (x, y, z) 那张图的地址，和 flutter_map 自己拼出来的一字不差，缓存才能共用。
/// 相邻的图分给不同的子域名，好同时多开几条连接。
String tileUrl(TileTemplate from, int x, int y, int z) => from.url
    .replaceAll('{z}', '$z')
    .replaceAll('{x}', '$x')
    .replaceAll('{y}', '$y')
    .replaceAll(
        '{s}',
        from.subdomains.isEmpty
            ? ''
            : from.subdomains[(x + y) % from.subdomains.length]);

/// 和 [host] 给同一批图的几个域名，含它自己。它们落在同一批服务器上，查到其中一个的地址，几个
/// 都能用。
List<String> twinHosts(String host) {
  for (final provider in MapProvider.values) {
    for (final style in MapStyle.values) {
      final from = rasterTileTemplate(provider: provider, style: style);
      final hosts = [
        for (final s in from.subdomains)
          Uri.parse(from.url.replaceAll('{s}', s)).host
      ];
      if (hosts.contains(host)) return hosts;
    }
  }
  return [host];
}
