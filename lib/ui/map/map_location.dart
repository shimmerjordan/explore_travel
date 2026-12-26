import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/foundation.dart';
import 'package:geolocator/geolocator.dart';

import '../../core/geo_math.dart' show haversineMeters;
import '../../services/map/live_track_point.dart';

/// 「我在哪」的一次读数，坐标是 WGS-84。
@immutable
class UserFix {
  const UserFix({
    required this.lat,
    required this.lng,
    this.accuracy,
    this.heading,
    this.simulated = false,
  });

  final double lat;
  final double lng;

  /// 米。
  final double? accuracy;

  /// 度，0 是正北、顺时针。停着的时候沿用最后一次走动的方向。
  final double? heading;
  final bool simulated;
}

/// 地图上那个蓝点的定位来源。
///
/// 录制时直接用录制管线收下的点，不另开一路 GPS，那比录制本身还费电；没录制时自己订
/// 一路省电的。App 退到后台、或者别的整页盖住地图时全部停掉：地图页是
/// 常驻首页、不会销毁，不停的话高精度定位会在设置页下面、锁屏后面一直开着。
class MapLocationSource {
  MapLocationSource({
    required this.isRecording,
    required this.livePoints,
    required this.positions,
    required this.currentOnce,
    required this.onUnavailable,
  });

  final bool Function() isRecording;
  final Stream<LiveTrackPoint> Function() livePoints;

  /// 走 `LocationService.positions`：有的车机给的位置已经是火星坐标，在那里统一换回来。
  final Stream<Position> Function(LocationSettings) positions;
  final Future<Position?> Function({bool ask}) currentOnce;

  /// 定位拿不到（没权限、浏览器不给）。会自己重试，这里只供页面提示。
  final VoidCallback onUnavailable;

  final ValueNotifier<UserFix?> _fix = ValueNotifier(null);
  ValueListenable<UserFix?> get fix => _fix;

  StreamSubscription<Object?>? _sub;
  Timer? _reopen;
  Timer? _watchdog;
  int _backoffMs = 2000;
  DateTime? _lastAt;
  bool _background = false;
  bool _covered = false;
  bool _simulating = false;
  bool _disposed = false;

  bool get _suspended => _background || _covered || _disposed;

  /// 打开地图：先订流，再单次定位抢一个快的。车库里单次定位十几秒都等不到，
  /// 出库后的第一个点只会从流里来，所以流不能排在它后面。
  Future<void> begin() async {
    restart();
    Position? pos;
    try {
      pos = await currentOnce();
    } catch (_) {}
    if (_disposed) return;
    if (pos != null) {
      // 单次定位可能给的是几分钟前的旧位置，流里已经有新的就不用它。
      if (_fix.value == null) _onPosition(pos);
    } else if (_fix.value == null) {
      onUnavailable();
    }
    // 权限弹窗是单次定位弹的，点了允许之后不必等退避，马上重订。
    if (_sub == null) restart();
  }

  set background(bool v) {
    if (_background == v) return;
    _background = v;
    restart();
  }

  set covered(bool v) {
    if (_covered == v) return;
    _covered = v;
    if (kDebugMode) {
      // 固定格式，方便在 logcat 里 grep 验证起停配对。
      debugPrint(
          '[MAP] location stream ${v ? 'suspended' : 'resumed'} (route covered)');
    }
    restart();
  }

  /// 调试用：放一个假位置，期间真实定位不作数。
  void simulate(double lat, double lng) {
    _simulating = true;
    _fix.value = UserFix(lat: lat, lng: lng, simulated: true);
  }

  void stopSimulating() => _simulating = false;

  /// 按当前状态（录制与否、前后台、有没有被盖住）重新接上来源。
  void restart() {
    _close();
    if (_suspended) {
      _watchdog?.cancel();
      _watchdog = null;
      return;
    }
    if (isRecording()) {
      _sub = livePoints().listen(_onLivePoint);
      // 录制管线自己有看门狗，这里再查只是多问一遍系统。
      _watchdog?.cancel();
      _watchdog = null;
      return;
    }
    try {
      _sub = positions(_idleSettings()).listen(
        (pos) {
          _backoffMs = 2000;
          _onPosition(pos);
        },
        // 流会断：定位服务重启、厂商熄屏杀掉、权限被临时收回。断了就退避重订，
        // 否则蓝点从此不动，回到前台也不会好。
        onError: (_) => _onStreamDown(),
        onDone: _onStreamDown,
        cancelOnError: true,
      );
    } catch (_) {
      _onStreamDown();
    }
    _watchdog ??= Timer.periodic(const Duration(minutes: 1), (_) => _check());
  }

  void _onStreamDown() {
    _close();
    if (_suspended) return;
    onUnavailable();
    _reopen = Timer(Duration(milliseconds: _backoffMs), restart);
    _backoffMs = math.min(_backoffMs * 2, 30000);
  }

  /// 订阅还在、却三分钟没来过点：重订，并主动要一个位置让蓝点先回来。没给权限的不问：用户
  /// 刚拒绝过，不能每分钟再弹一次。
  Future<void> _check() async {
    if (_simulating || kIsWeb) return;
    final last = _lastAt;
    if (last != null &&
        DateTime.now().difference(last) <= const Duration(minutes: 3)) {
      return;
    }
    restart();
    try {
      final pos = await currentOnce(ask: false);
      if (pos != null && !_suspended) _onPosition(pos);
    } catch (_) {}
  }

  void _onPosition(Position pos) {
    if (_simulating || _disposed) return;
    _lastAt = DateTime.now();
    _fix.value = UserFix(
      lat: pos.latitude,
      lng: pos.longitude,
      accuracy: pos.accuracy,
      // 站着不动时系统给的朝向乱转，走起来才采用。
      heading: pos.heading >= 0 && pos.speed > 0.5
          ? pos.heading
          : _fix.value?.heading,
    );
  }

  void _onLivePoint(LiveTrackPoint p) {
    if (_simulating || _disposed) return;
    _lastAt = DateTime.now();
    final prev = _fix.value;
    _fix.value = UserFix(
      lat: p.lat,
      lng: p.lng,
      accuracy: p.accuracy ?? prev?.accuracy,
      heading: prev == null ? null : _bearing(prev, p) ?? prev.heading,
    );
  }

  /// 录制管线的点不带朝向，用前后两点算；挪得太近算不准，返回 null。
  static double? _bearing(UserFix a, LiveTrackPoint b) {
    if (haversineMeters(a.lat, a.lng, b.lat, b.lng) < 5) return null;
    final kx = math.cos(a.lat * math.pi / 180);
    final deg = math.atan2((b.lng - a.lng) * kx, b.lat - a.lat) * 180 / math.pi;
    return (deg + 360) % 360;
  }

  /// 只喂蓝点，不记录：10 秒一次、挪了 10 米才报。
  static LocationSettings _idleSettings() =>
      !kIsWeb && defaultTargetPlatform == TargetPlatform.android
          ? AndroidSettings(
              accuracy: LocationAccuracy.high,
              distanceFilter: 10,
              intervalDuration: const Duration(seconds: 10),
            )
          : const LocationSettings(
              accuracy: LocationAccuracy.high, distanceFilter: 10);

  void _close() {
    _sub?.cancel();
    _sub = null;
    _reopen?.cancel();
    _reopen = null;
  }

  void dispose() {
    _disposed = true;
    _close();
    _watchdog?.cancel();
    _fix.dispose();
  }
}
