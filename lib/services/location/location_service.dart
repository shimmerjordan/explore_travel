import 'dart:async';
import 'package:flutter/foundation.dart';
import 'package:flutter/widgets.dart';
import 'package:geolocator/geolocator.dart';
import 'package:permission_handler/permission_handler.dart';
import '../../models/models.dart';
import '../geo/coord_converter.dart';

class LocationService {
  LocationService({this.isGcj02 = _never});

  /// 这台设备给的位置其实已经是火星坐标（由用户在设备信息里指明）。应用里一律用 WGS-84，
  /// 所以在入口就换回来。
  final bool Function() isGcj02;
  static bool _never() => false;

  StreamSubscription<Position>? _sub;
  final _controller = StreamController<Position>.broadcast();
  Stream<Position> get stream => _controller.stream;
  RecordingMode _mode = RecordingMode.balanced;
  bool _running = false;
  bool get running => _running;
  String? lastError;

  /// [lastError] 在应用里解决不了时，打开系统里能改的那一页；别的时候为空。
  Future<bool> Function()? openSettings;

  Future<bool>? _asking;

  /// Requests permission and verifies location services are enabled.
  /// Returns true on success. Sets [lastError] with a human-readable message
  /// when it fails so the UI can surface it.
  ///
  /// 同时来问的合成一次：刚打开应用时，地图和接着录制两边都要问，而插件只记得最后来问的那个，
  /// 前面的再也等不到回话。
  Future<bool> ensurePermission() =>
      _asking ??= _ensurePermission().whenComplete(() => _asking = null);

  Future<bool> _ensurePermission() async {
    lastError = null;
    openSettings = null;
    try {
      var permission = await Geolocator.checkPermission();
      if (permission == LocationPermission.denied) {
        permission = await _answered(
            Geolocator.requestPermission(), Geolocator.checkPermission);
      }
      if (permission == LocationPermission.denied) {
        lastError = '定位权限被拒绝';
        return false;
      }
      if (permission == LocationPermission.deniedForever) {
        lastError = kIsWeb ? '浏览器不许这个网页定位' : '没有定位权限，要到系统设置里打开';
        if (!kIsWeb) openSettings = Geolocator.openAppSettings;
        return false;
      }
      if (!kIsWeb) {
        // Web browsers don't expose this and may throw — only check on native.
        final enabled = await Geolocator.isLocationServiceEnabled();
        if (!enabled) {
          lastError = '系统的定位开关关着';
          openSettings = Geolocator.openLocationSettings;
          return false;
        }
      }
      return true;
    } catch (e) {
      lastError = '定位不可用：$e';
      return false;
    }
  }

  /// 记轨迹还得是确切位置。Android 12 起可以只给大概位置，误差有一两公里，照样能开始记，却
  /// 一段都画不出来。再请求一次，系统会问要不要改成确切的。
  Future<bool> askToRecord() async {
    if (!await ensurePermission()) return false;
    if (await _precise()) return true;
    try {
      const fine = Permission.locationWhenInUse;
      await _answered(fine.request(), () => fine.status);
    } catch (e) {
      debugPrint('[Location] 问不了确切位置：$e');
    }
    if (await _precise()) return true;
    lastError = '现在只给了大概位置，误差有一两公里，画不出轨迹。要到系统设置里打开「使用确切位置」';
    openSettings = Geolocator.openAppSettings;
    return false;
  }

  /// 给的权限够不够记轨迹，不弹窗问。
  Future<bool> mayRecord() async => await _granted() && await _precise();

  Future<bool> _granted() async {
    try {
      return switch (await Geolocator.checkPermission()) {
        LocationPermission.always || LocationPermission.whileInUse => true,
        _ => false,
      };
    } catch (_) {
      return false;
    }
  }

  Future<bool> _precise() async {
    try {
      return await Geolocator.getLocationAccuracy() !=
          LocationAccuracyStatus.reduced;
    } catch (_) {
      return true; // 没有这个区分的平台
    }
  }

  /// 弹窗有时会被系统收走（开着弹窗又从别处打开了一次应用），插件等不到结果就一声不吭。
  /// 应用回到前台两秒还没有回话，就以当下给没给为准，不然往后每次要定位都卡在这里。
  ///
  /// 两秒后要再看一眼还在不在前台：刚打开应用时，「回到前台」可能比请求晚到，这时弹窗才刚
  /// 开出来。弹窗开着，应用就不在前台。
  Future<T> _answered<T>(Future<T> asking, Future<T> Function() now) {
    final back = Completer<T>();
    final life = AppLifecycleListener(onResume: () async {
      await Future<void>.delayed(const Duration(seconds: 2));
      final front = WidgetsBinding.instance.lifecycleState;
      if (front == AppLifecycleState.resumed && !back.isCompleted) {
        back.complete(now());
      }
    });
    return Future.any([asking, back.future]).whenComplete(life.dispose);
  }

  /// Best-effort one-shot fix. Strategy:
  ///   1. Return the OS's last-known fix immediately if we have one
  ///      AND it's recent enough that it's still useful (≤ 5 min)
  ///   2. Race a high-accuracy GPS fix against a 6 s timeout
  ///   3. Fall back to a low-accuracy (network/Wi-Fi/cell) fix —
  ///      indoors with no sky view, low-accuracy is often the only
  ///      thing that succeeds. Better a 200 m fix than nothing
  ///
  /// Used by:
  ///   • the map's initial centring (returns ASAP so UI feels snappy)
  ///   • the journal "create at my current position" flow
  ///   • the AI planner's locality keyword extraction
  ///
  /// [ask] 是没有权限时弹不弹窗。不是用户自己要的，就别问。
  Future<Position?> currentOnce({bool ask = true}) async {
    if (!await (ask ? ensurePermission() : _granted())) return null;
    final p = await _currentRaw();
    return p == null ? null : _toWgs84(p);
  }

  Future<Position?> _currentRaw() async {
    // 1. Last-known. `getLastKnownPosition` returns whatever the OS
    //    cached during a previous fix, instantly — no GPS warm-up.
    try {
      final last = await Geolocator.getLastKnownPosition();
      if (last != null) {
        final age = DateTime.now().difference(last.timestamp);
        if (age < const Duration(minutes: 5)) return last;
      }
    } catch (_) {}
    // 2. Fast fix FIRST, at balanced-power accuracy. This maps to Android's
    //    PRIORITY_BALANCED_POWER (Wi-Fi / cell / fused), which is exactly
    //    what returns in ~1-2 s indoors — the same path 高德 uses. The old
    //    code led with high-accuracy GPS and sat on a 6 s timeout indoors
    //    before ever trying the network, which is why a fix felt slow even
    //    with a perfectly good Wi-Fi position available.
    try {
      return await Geolocator.getCurrentPosition(
        locationSettings: const LocationSettings(
          accuracy: LocationAccuracy.medium,
          timeLimit: Duration(seconds: 5),
        ),
      );
    } on TimeoutException catch (_) {
      // Fall through.
    } catch (e) {
      lastError = '获取位置失败：$e';
    }
    // 3. Last resort: low accuracy (cell), longer timeout — better a coarse
    //    fix than none.
    try {
      return await Geolocator.getCurrentPosition(
        locationSettings: const LocationSettings(
          accuracy: LocationAccuracy.low,
          timeLimit: Duration(seconds: 8),
        ),
      );
    } catch (e) {
      lastError = '获取位置失败：$e';
      return null;
    }
  }

  Future<bool> start(RecordingMode mode) async {
    if (_running) await stop();
    if (!await ensurePermission()) return false;
    _mode = mode;
    final settings = LocationSettings(
      accuracy: switch (mode) {
        RecordingMode.highPerformance => LocationAccuracy.best,
        RecordingMode.balanced => LocationAccuracy.high,
        RecordingMode.batterySaver => LocationAccuracy.medium,
      },
      distanceFilter: mode.distanceFilter.toInt(),
    );
    try {
      _subscribe(settings);
      _running = true;
      return true;
    } catch (e) {
      lastError = '无法启动位置流：$e';
      return false;
    }
  }

  /// 持续定位。页面自己要订阅位置时也走这里，不直接找 Geolocator，坐标系才一致。
  Stream<Position> positions(LocationSettings settings) =>
      Geolocator.getPositionStream(locationSettings: settings).map(_toWgs84);

  Position _toWgs84(Position p) {
    if (!isGcj02()) return p;
    final w = CoordConverter.gcj02ToWgs84(p.latitude, p.longitude);
    return Position(
      latitude: w.lat,
      longitude: w.lng,
      timestamp: p.timestamp,
      accuracy: p.accuracy,
      altitude: p.altitude,
      altitudeAccuracy: p.altitudeAccuracy,
      heading: p.heading,
      headingAccuracy: p.headingAccuracy,
      speed: p.speed,
      speedAccuracy: p.speedAccuracy,
      floor: p.floor,
      isMocked: p.isMocked,
    );
  }

  void _subscribe(LocationSettings settings) {
    _sub?.cancel();
    _sub = positions(settings).listen(
      _controller.add,
      // 断流自愈：provider 抖一下不该杀掉整个流（3s 后重订，仍在运行时）。
      onError: (e) {
        lastError = '位置流错误：$e';
        _sub = null;
        Future.delayed(const Duration(seconds: 3), () {
          if (_running && _sub == null) _subscribe(settings);
        });
      },
      onDone: () {
        _sub = null;
        Future.delayed(const Duration(seconds: 3), () {
          if (_running && _sub == null) _subscribe(settings);
        });
      },
      cancelOnError: true,
    );
  }

  Future<void> stop() async {
    await _sub?.cancel();
    _sub = null;
    _running = false;
  }

  RecordingMode get mode => _mode;
}
