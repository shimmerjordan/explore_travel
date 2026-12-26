import 'package:flutter/services.dart';

/// 卫星定位芯片给的一个原始定位。
class GpsFix {
  final double lat, lng;

  /// 定位自带的时间（UTC 毫秒）。多数设备取自卫星，个别车机拿系统钟充数。
  final int timeMs;

  /// 定位那一刻的开机计时（毫秒）。睡眠也算在内，只会往前走。
  final int elapsedMs;

  /// 按系统钟倒推的开机时刻。拿来和按定位时间倒推的比，看两边的钟对不对得上。
  final int systemBootMs;

  /// 开机以来一共睡了多久。两个点之间这个数变大，说明中间睡过。
  final int sleptMs;

  /// 以下几项设备没给就是空。
  final double? accuracy, altitude, speed, heading;
  final int satellites;

  const GpsFix({
    required this.lat,
    required this.lng,
    required this.timeMs,
    required this.elapsedMs,
    required this.systemBootMs,
    this.sleptMs = 0,
    this.accuracy,
    this.altitude,
    this.speed,
    this.heading,
    this.satellites = 0,
  });

  factory GpsFix.fromMap(Map<Object?, Object?> m) => GpsFix(
        lat: (m['lat'] as num).toDouble(),
        lng: (m['lng'] as num).toDouble(),
        timeMs: (m['timeMs'] as num).toInt(),
        elapsedMs: (m['elapsedMs'] as num).toInt(),
        systemBootMs: (m['systemBootMs'] as num).toInt(),
        sleptMs: (m['sleptMs'] as num?)?.toInt() ?? 0,
        accuracy: (m['accuracy'] as num?)?.toDouble(),
        altitude: (m['altitude'] as num?)?.toDouble(),
        speed: (m['speed'] as num?)?.toDouble(),
        heading: (m['heading'] as num?)?.toDouble(),
        satellites: (m['satellites'] as num?)?.toInt() ?? 0,
      );
}

/// 直接读系统的 GPS，一秒一个点，不设最小位移（见 GpsSource.kt）。只给车机用：
/// 没有谷歌服务，网络定位一偏几公里；「动够多少米才给」会让丢星后的恢复变成卡住再跳。
///
/// [onSwitch] 在系统定位开关变化时调用。
Stream<GpsFix> gpsFixes({required void Function(bool on) onSwitch}) =>
    const EventChannel('explorejournal/gps').receiveBroadcastStream().expand((e) {
      final m = e as Map<Object?, Object?>;
      if (m['on'] case final bool on) {
        onSwitch(on);
        return const [];
      }
      return [GpsFix.fromMap(m)];
    });
