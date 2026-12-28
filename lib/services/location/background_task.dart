import 'dart:async';
import 'dart:math' as math;
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart' show PlatformException;
import 'package:flutter_foreground_task/flutter_foreground_task.dart';
import 'package:geolocator/geolocator.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:uuid/uuid.dart';
import '../../models/models.dart';
import '../debug/error_log.dart';
import '../device/device_bridge.dart';
import '../link/link_desk.dart' show LinkPlace;
import '../link/recorder_link.dart';
import 'car_track.dart';
import 'gps_fix.dart';
import 'recorder_log.dart';
import 'sample_buffer.dart';

/// Cross-isolate, persisted flag: were we recording when the process last
/// went away? Set true on start / false on stop. An OS-restarted service
/// (boot, app update, low-memory kill) reads it in [onStart] to decide
/// whether to resume or shut itself back down.
const String _kRecordingFlagKey = 'recording_active';

/// Foreground service entry point. The OS keeps this isolate alive while a
/// persistent notification is shown. We stream GPS samples and forward them
/// back to the UI isolate using the foreground_task `sendDataToMain` channel.
@pragma('vm:entry-point')
void backgroundCallback() {
  PlatformDispatcher.instance.onError = (e, st) {
    ErrorLog.add(e, st);
    return false; // 照旧打到系统日志里
  };
  FlutterForegroundTask.setTaskHandler(_LocationTaskHandler());
}

/// 通知上「停止记录」按钮的 id。按下时后台 isolate 先给主 isolate 发一条
/// [kStoppedFromNotification] 命令再停服，好让 UI 走与手动停止完全相同的收尾。
const String kStopRecordingButtonId = 'stop_recording';

/// 后台 → 主 isolate 的控制命令（与位置样本走同一条 sendDataToMain 通道，
/// 靠 `cmd` 键区分：样本没有 `cmd`，命令没有 lat/lng）。
const String kStoppedFromNotification = 'stopped_from_notification';

/// 录制服务起来了。多半是界面自己叫起来的；车机上也可能是原生的定时检查拉起来的，界面开着
/// 也不知道，得告诉它一声。
const String kServiceStarted = 'service_started';

/// 界面 → 录制服务：把互联的端口让给界面。
const String kLinkAway = 'link_away';

/// 界面来问录制近况时的命令名，答复也用它，见 [BackgroundLocation.status]。
const String _kStatus = 'status';

class _LocationTaskHandler extends TaskHandler {
  StreamSubscription<Object>? _sub;

  /// 车机走自己的一套：直接读 GPS，点先过 [CarTrack]。手机上为空。
  CarTrack? _car;
  GpsFix? _lastFix;

  /// 收到的原始定位数、记下来的点数，给设备信息页看。
  int _fixes = 0, _written = 0;

  /// 录了多久、距上一个车机定位多久。不看系统钟：车机刚上电时它常停在旧日期，校时一跳就
  /// 差出几年。
  final Stopwatch _running = Stopwatch()..start(),
      _sinceFix = Stopwatch()..start();

  /// [onStart] 走完了没有。在那之前还不知道是不是车机，也不知道该不该录。
  bool _ready = false;

  /// 已经记过「丢星」、还没等到恢复。
  bool _lost = false;

  /// 服务开着，却一个点也拿不到的原因，写在通知上。来了定位就清掉。
  String? _problem;
  static const _noPermission = '没有定位权限，点开应用重新允许';
  static const _switchedOff = '系统的定位开关关着，打开就接着记';

  /// 录着的时候被改成了大概位置：点照样来，误差一两公里，一段也画不出来。
  bool _rough = false;
  RecordingMode _mode = RecordingMode.balanced;

  /// When we last forwarded a fix. The repeat-event watchdog uses this to
  /// notice a stalled stream (common after a Doze cycle or an OEM "freeze")
  /// and recover with an active fetch + resubscribe.
  DateTime _lastFixAt = DateTime.fromMillisecondsSinceEpoch(0);

  /// Guards against overlapping active polls (a slow fix + the next
  /// repeat tick) and against resubscribing while one is already pending.
  bool _polling = false;

  /// Consecutive active-poll failures (both fused fix AND last-known came
  /// back empty). At 3+ we assume the fused provider itself is wedged on
  /// this ROM (classic MIUI deep-doze symptom: 高德 has fixes, we don't —
  /// their SDK talks to its own network locator, we sit on a dead fused
  /// stream) and flip the stream over to the raw LocationManager.
  int _stallPolls = 0;
  bool _forceLm = false;

  /// Rate-limits stall-triggered resubscribes so a long GPS outage doesn't
  /// churn cancel/subscribe every 9 s heartbeat.
  DateTime _lastResub = DateTime.fromMillisecondsSinceEpoch(0);

  /// Last time we refreshed the notification line (最后定位 HH:mm), and the
  /// problem it showed.
  DateTime _lastNotifUpdate = DateTime.fromMillisecondsSinceEpoch(0);
  String? _shownProblem;

  /// Stationary detection. `distanceFilter` silences the passive stream
  /// when the user stops moving, which the stall watchdog then read as a
  /// dead stream and answered with an active fix every 10–60 s — standing
  /// still cost MORE battery than walking. Track the last fix that actually
  /// moved; after [_kStationaryAfter] without movement the watchdog backs
  /// off to [_kStationaryPoll].
  Position? _lastMovedPos;
  DateTime _lastMovedAt = DateTime.fromMillisecondsSinceEpoch(0);
  static const double _kMoveMeters = 25;
  static const Duration _kStationaryAfter = Duration(minutes: 3);
  static const Duration _kStationaryPoll = Duration(minutes: 2);

  /// 车机上界面没开着时，替它等手机。
  late final _link = RecorderLink(LinkPlace(
    recorder: () async => _status(),
    record: (on) async {
      // 在录才有这个服务，所以「开始」不用做什么。停下来这个 isolate 就没了，先让答复发出去。
      if (!on) Timer(const Duration(seconds: 1), _stopFromNotification);
      return null;
    },
  ));

  bool get _stationary =>
      _lastMovedAt.millisecondsSinceEpoch != 0 &&
      DateTime.now().difference(_lastMovedAt) >= _kStationaryAfter;

  @override
  Future<void> onStart(DateTime timestamp, TaskStarter starter) async {
    // If the OS auto-restarted us (boot / app-update / low-memory) but the
    // user wasn't actually recording when the process died, shut back down
    // instead of silently draining battery and showing a notification.
    final wasRecording =
        await FlutterForegroundTask.getData<bool>(key: _kRecordingFlagKey) ??
            false;
    if (starter != TaskStarter.developer && !wasRecording) {
      // 车机上由开机广播或定时检查拉起来的：开关开着、这次用车没手动停过就开始记。
      if (!await DeviceBridge.mayAutoRecord()) {
        await FlutterForegroundTask.stopService();
        return;
      }
      await FlutterForegroundTask.saveData(
          key: _kRecordingFlagKey, value: true);
    }
    RecorderLog.add(starter == TaskStarter.developer ? '开始记录' : '自动恢复记录');
    // Recover the mode the UI last pushed, so a service auto-restarted by
    // the OS keeps the user's chosen accuracy.
    final saved = await FlutterForegroundTask.getData<int>(key: 'rec_mode');
    if (saved != null && saved >= 0 && saved < RecordingMode.values.length) {
      _mode = RecordingMode.values[saved];
    }
    await _startStream(reload: true);
    _ready = true;
    FlutterForegroundTask.sendDataToMain({'cmd': kServiceStarted});
  }

  Future<void> _loadDevice() async {
    final p = await SharedPreferences.getInstance();
    await p.reload(); // 界面在另一个 isolate 里改的
    _car = p.getBool('device.car') == true
        ? CarTrack(gcj02: p.getBool('device.gcj02') == true)
        : null;
  }

  LocationSettings _settings() {
    final accuracy = switch (_mode) {
      RecordingMode.highPerformance => LocationAccuracy.best,
      RecordingMode.balanced => LocationAccuracy.high,
      RecordingMode.batterySaver => LocationAccuracy.medium,
    };
    final distanceFilter = _mode.distanceFilter.toInt();
    // On Android, an explicit interval tells the fused provider the cadence
    // we want even while dozing under a foreground service. We deliberately
    // do NOT set `foregroundNotificationConfig` — flutter_foreground_task
    // already owns the persistent notification + service; a second one
    // would conflict.
    if (defaultTargetPlatform == TargetPlatform.android) {
      return AndroidSettings(
        accuracy: accuracy,
        distanceFilter: distanceFilter,
        intervalDuration: _mode.interval,
        // Escalation: after repeated total stalls we bypass the fused
        // provider and read GPS via the platform LocationManager directly.
        // Slightly more battery, but immune to the fused-provider freezes
        // that some ROMs develop in deep doze. Sticky until service restart.
        forceLocationManager: _forceLm,
      );
    }
    return LocationSettings(accuracy: accuracy, distanceFilter: distanceFilter);
  }

  /// CRITICAL: use the GPS fix's own timestamp, NOT `DateTime.now()`. When
  /// Android suspends the app or buffers samples during a Doze cycle,
  /// several positions can arrive in a rapid burst minutes after capture.
  /// Stamping with `now()` collapses their times together and defeats both
  /// the line-stitching gate in RecordingController and the session-split
  /// logic in FogLayer — that's how far-apart points got joined by a long
  /// false line.
  void _emit(Position pos) {
    _problem = null;
    _lastFixAt = DateTime.now();
    _stallPolls = 0;
    final prev = _lastMovedPos;
    if (prev == null ||
        Geolocator.distanceBetween(prev.latitude, prev.longitude,
                pos.latitude, pos.longitude) >=
            _kMoveMeters) {
      _lastMovedPos = pos;
      _lastMovedAt = _lastFixAt;
    }
    _fixes++;
    _record({
      'lat': pos.latitude,
      'lng': pos.longitude,
      'accuracy': pos.accuracy,
      'altitude': pos.altitude,
      'speed': pos.speed,
      'timeMs': pos.timestamp.millisecondsSinceEpoch,
    });
  }

  void _record(Map<String, dynamic> sample) {
    _written++;
    // 点的身份从这里就定下：界面实时收到的和文件里留的是同一个点，入库后用户擦掉了它，
    // 再收文件时才认得出来。
    sample['uuid'] = const Uuid().v4();
    // 先落盘，再告诉界面。界面没开着、没跟上时都从文件里补，它去收的时候，已经听说过的点
    // 必须都在里面。
    SampleBuffer.append(sample)
        .then((_) => FlutterForegroundTask.sendDataToMain(sample));
  }

  void _onCarFix(CarTrack car, GpsFix fix) {
    _problem = null;
    if (_lost || _fixes == 0) {
      RecorderLog.add('${_fixes == 0 ? '首次定位' : '重新定位'}，'
          '等了 ${_sinceFix.elapsed.inSeconds} 秒');
      _lost = false;
    }
    _sinceFix.reset();
    _fixes++;
    _lastFix = fix;
    _lastFixAt = DateTime.now();
    final slept = car.sleeps;
    final points = car.add(fix);
    points.forEach(_record);
    if (points.isEmpty) {
      if (car.placed(fix) case final at?) {
        FlutterForegroundTask.sendDataToMain({
          'live': true,
          'lat': at.lat,
          'lng': at.lng,
          'accuracy': at.accuracy,
          'timeMs': at.timeMs,
        });
      }
    }
    if (car.sleeps > slept) RecorderLog.add('车机睡醒，另起一段');
  }

  Future<void> _starting = Future.value();

  /// （重新）订阅定位。排队执行：服务刚起来时 [onStart] 和界面发来的档位几乎同时到，两边
  /// 各订一次就会同时开着两路定位，而且有一路再也没人能关。
  Future<void> _startStream({bool reload = false}) =>
      _starting = _starting.then((_) async {
        if (reload) await _loadDevice();
        await _subscribe();
      }).catchError((Object e) {
        // 一次没订上不能堵住后面的，心跳会再试。
        RecorderLog.add('打不开定位：$e');
      });

  Future<void> _subscribe() async {
    await _sub?.cancel();
    _sub = null;
    _problem = null;
    final car = _car;
    if (car != null) {
      _sub = gpsFixes(onSwitch: (on) => _problem = on ? null : _switchedOff)
          .listen((fix) => _onCarFix(car, fix), onError: (Object e) {
        _problem = switch (e) {
          PlatformException(code: 'permission') => _noPermission,
          PlatformException(code: 'missing') => '这台设备没有 GPS',
          _ => '读不到 GPS：$e',
        };
        // 放掉这一路，下次心跳重试：权限给回来了马上接着记。
        _sub?.cancel();
        _sub = null;
      }, cancelOnError: true);
      return;
    }
    try {
      _rough = await Geolocator.getLocationAccuracy() ==
          LocationAccuracyStatus.reduced;
    } catch (_) {
      // 没有权限时问不出来，下面订阅会报。
    }
    _sub = Geolocator.getPositionStream(locationSettings: _settings()).listen(
      _emit,
      // A stream error (provider hiccup, transient GMS failure) used to
      // kill recording permanently because nothing resubscribed. Now we
      // tear down and let the next repeat-event watchdog bring it back.
      onError: (Object e) {
        _problem = switch (e) {
          PermissionDeniedException() => _noPermission,
          LocationServiceDisabledException() => _switchedOff,
          _ => null,
        };
        _sub?.cancel();
        _sub = null;
      },
      // Some OEM ROMs end the stream outright when the screen sleeps;
      // treat completion the same as an error so the watchdog revives it.
      onDone: () {
        _sub = null;
      },
      cancelOnError: true,
    );
  }

  /// Fires on the foreground service's repeat timer (see [ForegroundTaskOptions]).
  /// This is the keep-alive heartbeat: it runs under the service's wakelock
  /// even while the device dozes, so it's our reliable chance to (a) revive
  /// a dead/cancelled stream and (b) actively pull a fresh fix when the
  /// passive stream has gone quiet for too long.
  @override
  void onRepeatEvent(DateTime timestamp) {
    if (_sub == null) _startStream(reload: true);
    if (_car case final car?) {
      // 车机不做下面的主动补定位：没有网络定位可退，GPS 自己会恢复，断流由 GpsSource 看着。
      if (!_lost && _fixes > 0 && _sinceFix.elapsed.inSeconds >= 60) {
        _lost = true;
        RecorderLog.add('一分钟没有定位');
      }
      _refreshNotification(car.parked ? ' · 停车中' : '');
      _link.beat();
      return;
    }
    // Stall threshold: a couple of expected intervals, with a floor so we
    // don't hammer GPS in high-performance mode. If the stream is healthy
    // and the user is moving, this never fires (the stream keeps _lastFixAt
    // fresh); it only kicks in when updates have actually stopped.
    final now = DateTime.now();
    final stationary = _stationary;
    final stallFor = stationary
        ? _kStationaryPoll
        : Duration(
            milliseconds:
                math.max(_mode.interval.inMilliseconds * 2, 10000));
    if (now.difference(_lastFixAt) >= stallFor) {
      _activePoll();
      // 流"假活"（订阅在、回调停）也要治：stall 期间每 30s 重订一次。
      // 静止时流本来就该沉默，不算假活，不重订。
      if (!stationary &&
          now.difference(_lastResub) >= const Duration(seconds: 30)) {
        _lastResub = now;
        _startStream();
      }
    }
    _refreshNotification(
        '${_forceLm ? ' · GPS 直连' : ''}${stationary ? ' · 静止省电' : ''}');
  }

  /// 通知行显示最后定位时间 —— 锁屏丢定位从"玄学"变成一眼可诊断：
  /// 下拉通知就知道后台最后一次定位是什么时候。每分钟刷一次；记不了了、又能记了，马上改。
  void _refreshNotification(String suffix) {
    final problem =
        _problem ?? (_rough ? '只给了大概位置，画不出轨迹。点开应用，改成确切的' : null);
    final now = DateTime.now();
    if (problem != _shownProblem) {
      RecorderLog.add(problem == null ? '又能记了' : '记不了了：$problem');
    } else if (now.difference(_lastNotifUpdate) < const Duration(minutes: 1)) {
      return;
    }
    _shownProblem = problem;
    _lastNotifUpdate = now;
    final fix = _lastFixAt.millisecondsSinceEpoch == 0
        ? '等待定位…'
        : '最后定位 ${_lastFixAt.hour.toString().padLeft(2, '0')}:'
            '${_lastFixAt.minute.toString().padLeft(2, '0')}';
    FlutterForegroundTask.updateService(
      notificationTitle:
          problem == null ? 'Explore Journal 正在记录' : '轨迹没有在记了',
      notificationText: problem ??
          '${_car == null ? '${_mode.label} 模式 · ' : ''}$fix$suffix',
    );
  }

  /// 通知上的按钮。**跑在后台 isolate 里**——这里拿不到 Riverpod 容器，
  /// 所以不能直接调 `RecordingController.stop()`。做法是：先把标志位清掉
  /// （万一进程随后就被杀，下次冷启动的 `wasRecording()` 才不会误恢复），
  /// 再给主 isolate 发一条命令让它走正常收尾，最后停服。
  ///
  /// 发命令必须在 `stopService()` 之前：停服会拆掉这条通道。
  @override
  void onNotificationButtonPressed(String id) {
    if (id != kStopRecordingButtonId) return;
    _stopFromNotification();
  }

  Future<void> _stopFromNotification() async {
    await FlutterForegroundTask.saveData(
        key: _kRecordingFlagKey, value: false);
    FlutterForegroundTask.sendDataToMain({'cmd': kStoppedFromNotification});
    await DeviceBridge.markStopped();
    await _sub?.cancel();
    _sub = null;
    await FlutterForegroundTask.stopService();
  }

  Future<void> _activePoll() async {
    if (_polling) return;
    _polling = true;
    try {
      // Use balanced-power accuracy for the recovery poll, NOT the (often
      // GPS-only) recording accuracy. When the stream has stalled — which
      // indoors usually means no GPS sky view — a Wi-Fi / cell / fused fix
      // is what actually comes back, and quickly. The live stream still
      // uses the higher recording accuracy for quality while moving.
      final pos = await Geolocator.getCurrentPosition(
        locationSettings: const LocationSettings(
          accuracy: LocationAccuracy.medium,
        ),
      ).timeout(const Duration(seconds: 15));
      _emit(pos);
    } catch (_) {
      // Still nothing — fall back to the OS's last-known fix so the trail
      // keeps a heartbeat. It carries its own (older) timestamp, so the
      // session-split logic won't draw a false line, and an unchanged fix
      // dedups away in RecordingController.
      var gotAny = false;
      try {
        final last = await Geolocator.getLastKnownPosition();
        if (last != null) {
          _emit(last);
          gotAny = true;
        }
      } catch (_) {}
      if (!gotAny) {
        _stallPolls++;
        // Fused provider 连 last-known 都掏不出来，连续三次 → 切
        // LocationManager 直连重订（见 _settings 注释）。
        if (_stallPolls >= 3 &&
            !_forceLm &&
            defaultTargetPlatform == TargetPlatform.android) {
          _forceLm = true;
          await _startStream();
        }
      }
    } finally {
      _polling = false;
    }
  }

  @override
  Future<void> onDestroy(DateTime timestamp) async {
    await _sub?.cancel();
    // 正替手机写着库的话等它写完：写到一半没人收尾，库会一直锁到进程结束。
    if (_car != null) {
      await _link.close().timeout(const Duration(seconds: 20), onTimeout: () {});
    }
  }

  @override
  void onReceiveData(Object data) {
    if (data is! Map) return;
    switch (data['cmd']) {
      case 'setMode':
        final idx = data['mode'] as int?;
        if (idx == null) return;
        _mode = RecordingMode.values[idx];
        // Persist so an OS-restarted service recovers the right mode.
        FlutterForegroundTask.saveData(key: 'rec_mode', value: idx);
        // 车机固定一秒一个点，换档位用不着重开 GPS（一重开就要重新找星）。
        if (_ready && _car == null) _startStream();
      case 'reload':
        if (_ready) _startStream(reload: true);
      case kLinkAway:
        if (_car != null) _link.away();
      case _kStatus:
        FlutterForegroundTask.sendDataToMain({'cmd': _kStatus, ..._status()});
    }
  }

  Map<String, dynamic> _status() {
    final car = _car, fix = _lastFix;
    return {
      'runningMs': _running.elapsedMilliseconds,
      'source': car != null
          ? 'GPS 直读，每秒一次'
          : '系统定位${_forceLm ? '（GPS 直连）' : ''}，${_mode.label}档',
      'fixes': _fixes,
      'written': _written,
      if (_lastFixAt.millisecondsSinceEpoch > 0)
        'lastFixMs': _lastFixAt.millisecondsSinceEpoch,
      if (fix != null) ...{
        'satellites': fix.satellites,
        'accuracy': fix.accuracy,
        'hasSpeed': fix.speed != null,
        'hasHeading': fix.heading != null,
        'clockSkewMs': fix.systemBootMs - (fix.timeMs - fix.elapsedMs),
      },
      if (car != null) ...{
        'sleeps': car.sleeps,
        'rejected': car.rejected,
        'parked': car.parked,
      },
    };
  }
}

/// UI-side helper that manages the foreground service lifecycle.
class BackgroundLocation {
  static bool _initialized = false;

  /// flutter_foreground_task ships plugin implementations for Android and iOS
  /// ONLY. On desktop (this repo also targets Linux) every one of its calls
  /// hits a MethodChannel with no registered handler and throws
  /// MissingPluginException — which used to escape [start] and kill recording
  /// outright. Gate the whole surface so desktop degrades cleanly to the
  /// foreground geolocator stream instead. (Web never gets here: it compiles
  /// against background_task_stub.dart.)
  static bool get supported =>
      defaultTargetPlatform == TargetPlatform.android ||
      defaultTargetPlatform == TargetPlatform.iOS;

  static void init({bool car = false}) {
    if (_initialized || !supported) return;
    _initialized = true;
    FlutterForegroundTask.init(
      androidNotificationOptions: AndroidNotificationOptions(
        channelId: 'explore_journal_loc',
        channelName: '轨迹记录',
        channelDescription: '在后台记录你的位置以点亮地图迷雾',
        channelImportance: NotificationChannelImportance.LOW,
        priority: NotificationPriority.LOW,
      ),
      iosNotificationOptions: const IOSNotificationOptions(
        showNotification: true,
        playSound: false,
      ),
      foregroundTaskOptions: _taskOptions(car),
    );
  }

  static ForegroundTaskOptions _taskOptions(bool car) => ForegroundTaskOptions(
        // Heartbeat for the keep-alive watchdog in onRepeatEvent. 9 s is
        // frequent enough to revive a stalled stream / pull a fresh fix
        // soon after a Doze cycle, without waking GPS too often itself.
        eventAction: ForegroundTaskEventAction.repeat(9000),
        // Restart the service after a reboot. onStart re-checks the
        // persisted recording flag and stops itself if we weren't actually
        // recording, so this never starts an unwanted background drain.
        autoRunOnBoot: true,
        // If the OS replaces the process on an app update, bring the
        // recording service back automatically.
        autoRunOnMyPackageReplaced: true,
        // Hold a partial wakelock so onRepeatEvent + the GPS callbacks keep
        // firing while the screen is off — without this the foreground
        // service stays alive but its CPU work is deferred during Doze.
        // 车机上绝不能拿：熄火后它会拦着主机睡觉，把蓄电池耗光。
        allowWakeLock: !car,
        // No Wi-Fi lock: GPS recording needs no network, and holding the
        // radio out of its power-save state all night was pure drain.
        allowWifiLock: false,
      );

  /// 不给通知权限也照样能记，所以要不到、系统里根本没有这个页面，都不能拦着录制开始。省电
  /// 白名单不在这里要：头一次录制时会领着去权限页，那里说得清为什么。
  static Future<void> _askToNotify() async {
    try {
      final notif = await FlutterForegroundTask.checkNotificationPermission();
      if (notif != NotificationPermission.granted) {
        await FlutterForegroundTask.requestNotificationPermission();
      }
    } catch (e) {
      debugPrint('[Recording] permission prompt unavailable: $e');
    }
  }

  /// [resuming] 是接着上一段录，不是用户刚点的，不弹窗问东西：没人答就一直接不上。
  static Future<void> start(RecordingMode mode,
      {bool car = false, bool resuming = false}) async {
    if (!supported) return;
    init(car: car);
    if (!car && !resuming) await _askToNotify(); // 车机没有这个权限可要
    // Persist BEFORE startService so the service's onStart sees a true flag
    // (and so a later OS restart knows to resume).
    await FlutterForegroundTask.saveData(
        key: _kRecordingFlagKey, value: true);
    await FlutterForegroundTask.saveData(key: 'rec_mode', value: mode.index);
    if (await FlutterForegroundTask.isRunningService) {
      FlutterForegroundTask.sendDataToTask(
          {'cmd': 'setMode', 'mode': mode.index});
      // 服务已在跑（开机自恢复、应用被替换后自恢复，或本次是改录制模式）——
      // 那次是 OS 拉起的，走的不是下面的 startService，通知上没有按钮。
      // update 路径对按钮是条件写入，所以这里正是把它补齐的钩子；不补的话
      // 那整段会话都只能开应用才停得下来。
      await FlutterForegroundTask.updateService(
        notificationTitle: 'Explore Journal 正在记录',
        notificationText: '${mode.label} 模式 · 点击返回应用',
        notificationIcon: _notificationIcon,
        notificationButtons: _notificationButtons,
      );
      return;
    }
    await FlutterForegroundTask.startService(
      notificationTitle: 'Explore Journal 正在记录',
      notificationText: '${mode.label} 模式 · 点击返回应用',
      notificationIcon: _notificationIcon,
      notificationButtons: _notificationButtons,
      callback: backgroundCallback,
    );
    // After start, push initial mode.
    FlutterForegroundTask.sendDataToTask(
        {'cmd': 'setMode', 'mode': mode.index});
  }

  /// 通知上的操作按钮。不加它，停止记录就必须先打开应用。
  ///
  /// 注：每分钟刷新文案的那处 `updateService` **不必**重传——Android 侧的
  /// 更新路径对按钮字段是条件写入（省略即保留原按钮）。但**服务已在跑**的
  /// 那条早退路径必须显式补一次，见 [start]。
  static const List<NotificationButton> _notificationButtons = [
    NotificationButton(id: kStopRecordingButtonId, text: '停止记录'),
  ];

  /// 清单里登记的那个小图标。不指定就用应用图标，它是一整块方的，在状态栏上只剩一个白方块。
  static const _notificationIcon =
      NotificationIcon(metaDataName: 'com.explorejournal.RECORD_ICON');

  static Future<void> stop() async {
    if (!supported) return;
    // Clear the flag first so an OS restart racing with our stop won't
    // resume a recording the user just ended.
    await FlutterForegroundTask.saveData(
        key: _kRecordingFlagKey, value: false);
    await DeviceBridge.markStopped();
    if (await FlutterForegroundTask.isRunningService) {
      await FlutterForegroundTask.stopService();
    }
    await RecorderLog.add('停止记录');
  }

  /// 改当车机或手机用。唤醒锁和定位方式都是服务起步时定的，正在录就带着新选项重起一次。
  static Future<void> switchDevice({required bool car}) async {
    if (!await isServiceRunning()) return;
    await FlutterForegroundTask.updateService(
        foregroundTaskOptions: _taskOptions(car));
    await FlutterForegroundTask.restartService();
  }

  /// 坐标系的设置变了，让正在跑的录制重新读一遍。
  static void reload() {
    if (supported) FlutterForegroundTask.sendDataToTask({'cmd': 'reload'});
  }

  /// 界面来等手机了，请录制服务让开端口，见 recorder_link.dart。
  static void linkAway() {
    if (supported) FlutterForegroundTask.sendDataToTask({'cmd': kLinkAway});
  }

  /// 问录制服务近况。没在录、或者两秒没回话时为空。
  static Future<Map<String, dynamic>?> status() async {
    if (!await isServiceRunning()) return null;
    final reply = Completer<Map<String, dynamic>?>();
    void onData(Object data) {
      if (data is Map && data['cmd'] == _kStatus && !reply.isCompleted) {
        reply.complete({for (final e in data.entries) '${e.key}': e.value});
      }
    }

    FlutterForegroundTask.addTaskDataCallback(onData);
    try {
      FlutterForegroundTask.sendDataToTask({'cmd': _kStatus});
      return await reply.future
          .timeout(const Duration(seconds: 2), onTimeout: () => null);
    } finally {
      FlutterForegroundTask.removeTaskDataCallback(onData);
    }
  }

  /// Whether the user was recording when the process last went away — used
  /// on cold launch to decide whether to auto-resume.
  static Future<bool> wasRecording() async {
    if (defaultTargetPlatform != TargetPlatform.android) return false;
    return await FlutterForegroundTask.getData<bool>(
            key: _kRecordingFlagKey) ??
        false;
  }

  /// Whether the foreground service is currently alive.
  static Future<bool> isServiceRunning() async =>
      supported && await FlutterForegroundTask.isRunningService;

  /// Subscribes to GPS samples coming from the background isolate. The
  /// task-data callback is REMOVED again when the returned subscription is
  /// cancelled — it used to be registered and never unregistered, so every
  /// record start/stop cycle leaked one callback. (The old ReceivePort
  /// round-trip is also gone: the callback already fires on the main
  /// isolate, so a controller forwards directly.)
  /// [onCommand] 收后台发来的控制命令（`{'cmd': ...}`）。位置样本与命令共用
  /// 同一条通道，但 `_enqueueSample` 会静默丢掉没有 lat/lng 的 Map，所以命令
  /// 必须在这里就分流出去，不能混在样本回调里。
  static StreamSubscription<Map<String, dynamic>> listen(
      void Function(Map<String, dynamic>) onSample,
      {void Function(String cmd)? onCommand}) {
    late final StreamController<Map<String, dynamic>> ctrl;
    void forward(Object data) {
      if (data is Map) {
        // Force a fully-modifiable copy. Some Flutter plugin Maps land here
        // as `_ConstMap` or platform-channel-derived unmodifiable views.
        ctrl.add(<String, dynamic>{
          for (final entry in data.entries) entry.key.toString(): entry.value,
        });
      }
    }

    ctrl = StreamController<Map<String, dynamic>>(
      onListen: () => FlutterForegroundTask.addTaskDataCallback(forward),
      onCancel: () => FlutterForegroundTask.removeTaskDataCallback(forward),
    );
    return ctrl.stream.listen((m) {
      final cmd = m['cmd'];
      if (cmd is String) {
        onCommand?.call(cmd);
        return;
      }
      onSample(m);
    });
  }
}
