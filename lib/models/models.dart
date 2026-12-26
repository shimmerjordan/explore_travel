import 'package:latlong2/latlong.dart';

enum RecordingMode { highPerformance, balanced, batterySaver }

extension RecordingModeX on RecordingMode {
  Duration get interval => switch (this) {
        RecordingMode.highPerformance => const Duration(seconds: 1),
        RecordingMode.balanced => const Duration(seconds: 10),
        RecordingMode.batterySaver => const Duration(seconds: 30),
      };

  double get distanceFilter => switch (this) {
        RecordingMode.highPerformance => 2,
        RecordingMode.balanced => 15,
        RecordingMode.batterySaver => 40,
      };

  String get label => switch (this) {
        RecordingMode.highPerformance => '高性能',
        RecordingMode.balanced => '平衡',
        RecordingMode.batterySaver => '省电',
      };
}

/// Base-map raster sources. Persisted by INDEX in AppSettings — only ever
/// append new values, never reorder or insert.
///
/// [ovital] is 奥维互动地图's "WEB 瓦片服务": Ovital publishes no public tile
/// endpoint, so the user's own Ovital instance serves
/// `http://IP:port/getomap_{mapId}_{z}_{x}_{y}_{ext}_{time}.png` and the app
/// points at that template (see AppSettings.ovitalTileUrl).
enum MapProvider { osm, amap, google, ovital }

extension MapProviderX on MapProvider {
  String get label => switch (this) {
        MapProvider.osm => 'OSM',
        MapProvider.amap => '高德',
        MapProvider.google => 'Google',
        MapProvider.ovital => '奥维',
      };
}

enum MapStyle { standard, satellite }

/// 迷雾的现成样式，照世界迷雾来：黑、白两色的标准浓度量自它的官方截图，「浓」按它
/// 官网展示的用户截图估的。
///
/// 只存颜色与浓度（`AppSettings.fogColor` / `fogOpacity`），是哪种样式由它们推出来。
enum FogStyle {
  black('黑雾', 0xFF0B0B0B, 0.55),
  blackThick('浓黑雾', 0xFF0B0B0B, 0.75),
  white('白雾', 0xFFFFFFFF, 0.45),
  whiteThick('浓白雾', 0xFFFFFFFF, 0.65);

  final String label;
  final int color;
  final double opacity;
  const FogStyle(this.label, this.color, this.opacity);

  /// 这组颜色与浓度是哪种样式；哪种都对不上就是用户自己调的，返回 null。
  static FogStyle? of(int color, double opacity) {
    for (final s in values) {
      if (s.color == color && (s.opacity - opacity).abs() < 1e-6) return s;
    }
    return null;
  }
}

/// 队友之间怎么连。
enum GroupTransport {
  /// 同一个 Wi-Fi、热点，或者 ZeroTier / Tailscale 这类虚拟局域网。
  lan(0),

  /// 自己架的中继服务器，各自在哪儿上网都行。
  relay(4);

  const GroupTransport(this.id);

  /// 存进设置里的编号。1～3 曾经是别的连接方式，不能拿来表示新的意思。
  final int id;

  /// 早先的 ZeroTier 就是局域网；WebRTC 和 frp 已经取消，填过中继地址的改用中继。
  static GroupTransport fromId(Object? id, {required bool hasRelay}) =>
      id == relay.id || (hasRelay && retired(id)) ? relay : lan;

  static bool retired(Object? id) => id == 2 || id == 3;
}

class TrackPoint {
  final double lat;
  final double lng;
  final DateTime time;
  final double? accuracy;
  final double? altitude;
  final double? speed;
  final int layerId;
  TrackPoint({
    required this.lat,
    required this.lng,
    required this.time,
    required this.layerId,
    this.accuracy,
    this.altitude,
    this.speed,
  });
  LatLng get latLng => LatLng(lat, lng);
}

class TrackLayer {
  final int id;
  final String name;
  final int colorValue;
  final bool visible;
  final String? tag;
  final DateTime createdAt;
  TrackLayer({
    required this.id,
    required this.name,
    required this.colorValue,
    required this.visible,
    required this.createdAt,
    this.tag,
  });
}

class JournalEntry {
  final int id;
  final DateTime time;
  final double lat;
  final double lng;
  final String title;
  final String richContent; // Quill JSON
  final List<String> mediaPaths;
  final int layerId;
  JournalEntry({
    required this.id,
    required this.time,
    required this.lat,
    required this.lng,
    required this.title,
    required this.richContent,
    required this.mediaPaths,
    required this.layerId,
  });
}
