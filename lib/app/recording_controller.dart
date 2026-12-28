import 'dart:async';
import 'package:drift/drift.dart' show Value;
import 'package:flutter/foundation.dart';
import 'package:flutter/widgets.dart'
    show WidgetsBinding, WidgetsBindingObserver, AppLifecycleState;
import 'package:flutter_riverpod/flutter_riverpod.dart';
import '../data/db/database.dart';
import '../services/device/device_bridge.dart';
import '../services/fog/fog_cells.dart';
import '../services/fog/fog_engine.dart';
import '../services/group/group_wire.dart' show GroupFix;
import '../services/location/background_task.dart'
    if (dart.library.js_interop) '../services/location/background_task_stub.dart';
import '../services/location/point_filter.dart';
import '../services/location/sample_buffer.dart';
import '../services/location/track_link.dart';
import '../services/location/trail.dart';
import '../services/map/live_track_point.dart' show LiveTrackPoint;
import 'providers.dart';

final recordingActiveProvider = StateProvider<bool>((ref) => false);

/// 录制在界面这一侧的事：起停，把定位样本记进库、点亮迷雾。
///
/// 样本由录制服务一个个送来，没有服务的平台（桌面）用前台定位。服务同时把每个样本写进
/// [SampleBuffer]，界面没跟上、没开着的那些，回头从那里整批收。两条路都排在同一条队列里，
/// 接着同一条 [Trail] 往下走，所以画出来一样。
///
/// 地图只收增量：新点亮的格子走 [FogEngine.changes]，位置走 [livePoints]。整批收完才让它
/// 整个重读一遍。
class RecordingController with WidgetsBindingObserver {
  final Ref ref;
  StreamSubscription<Map<String, dynamic>>? _bgSub;

  /// 等着听录制服务「起来了」，没在录的时候也听，见 [resumeIfRecording]。
  StreamSubscription<Map<String, dynamic>>? _startedSub;
  StreamSubscription? _fgSub;
  bool _observing = false;

  RecordingController(this.ref) {
    ref.onDispose(() {
      _bgSub?.cancel();
      _startedSub?.cancel();
    });
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    // Coming back to the foreground: the background service may have
    // captured fixes into the durable buffer while the main isolate was
    // suspended (screen off) — fold them into the DB now.
    if (state == AppLifecycleState.resumed &&
        ref.read(recordingActiveProvider)) {
      _ingestBuffer();
    }
  }

  /// 每个图层一条，接着它往下画。
  final Map<int, Trail> _trails = {};

  /// 随缓冲收进库的那些点。它们实时的那一份可能还排着队，轮到时要认得出来，不能再记一遍。
  final _collected = <PointId>{};

  /// 样本一个个来，前一个写完才轮到下一个。排到 [_maxQueue] 个以后的先不要，免得攒下一长串
  /// 把界面卡住几秒。
  Future<void> _inflight = Future.value();

  /// 到此刻为止收到的样本都处理完。
  @visibleForTesting
  Future<void> get settled => _inflight;

  /// 有样本没走成实时这条路：排队的太多，或者没写进库。它们还在缓冲里，下一个样本之前先收
  /// 进来：直接从上一个点连到下一个点，会在弯道上抄近路，点亮没走过的地方。
  bool _skipped = false;

  /// [stop] 正在跑。见那里的幂等注释。
  bool _stopping = false;

  /// 用户已经要求停止，但当时 [start] / [resumeIfRecording] 的接线还没走完。
  ///
  /// 不能用 `recordingActiveProvider` 当这个判据：它要到接线的最后一步才置位，
  /// 而接线中间有权限申请、服务启动、缓冲排空好几个 await——通知按钮恰好落在
  /// 这个窗口里时，停止请求会被守卫吞掉，接线随后还把状态置成"正在记录"，
  /// 用户就卡在"显示在录、其实服务已停"。
  bool _stopRequested = false;

  /// [start] / [resumeIfRecording] 正在接线。两者都会覆盖 `_bgSub`，没有闸门
  /// 时重入会丢掉前一条订阅（插件里的 task-data 回调从此永不注销）。
  bool _wiring = false;
  int _queued = 0;
  static const _maxQueue = 6;

  /// 上次收缓冲以来经过了多少样本。应用一直开着时没有别的时机收它，文件会一直长。
  int _sinceDrain = 0;

  /// 上一个样本。系统定位卡住时会把同一个旧位置一遍遍送来。
  PointId? _lastSent;

  /// 我此刻在哪儿：每记下一个点推一次；车机上没记的那些也推（见 `CarTrack.placed`）。
  final _livePoints = StreamController<LiveTrackPoint>.broadcast();
  Stream<LiveTrackPoint> get livePoints => _livePoints.stream;

  /// Returns null on success, or a user-facing error string on failure.
  Future<String?> start() async {
    // Source gate: a read-only (web/回忆) build must never record, even if a
    // record affordance somehow surfaces. Native is viewOnly=false.
    if (ref.read(viewOnlyProvider)) return '展示模式下不可记录轨迹';
    if (_wiring || _stopping) return null; // 接线/收尾进行中，别叠第二次
    _wiring = true;
    _stopRequested = false;
    try {
      final loc = ref.read(locationServiceProvider);
      if (!await loc.askToRecord()) return loc.lastError ?? '无法启动定位';
      await ref.read(activeLayerProvider.notifier).ready;
      return await _wire(resuming: false);
    } finally {
      _wiring = false;
    }
  }

  /// If the user was recording when the app was
  /// last killed (or the service was auto-restarted after a reboot), the
  /// foreground service is already streaming + buffering — re-attach the UI
  /// pipeline and drain whatever it captured while we were gone, so the
  /// trail picks up seamlessly without the user having to tap record again.
  ///
  /// 打开应用、回到前台、录制服务起来时各叫一次。车机多半是睡一觉而不是重开应用：上回手动停了，
  /// 再上车时原生的定时检查会把服务拉起来，不接上的话界面一路都显示没在记录。
  ///
  /// [ask] 为假时没有定位权限就算了，不弹窗：弹窗一关又算回到前台，拒绝了会没完没了地问。
  Future<void> resumeIfRecording({bool ask = true}) async {
    if (ref.read(viewOnlyProvider)) return; // read-only build never records
    _startedSub ??= BackgroundLocation.listen((_) {}, onCommand: (cmd) {
      if (cmd == kServiceStarted) resumeIfRecording(ask: false);
    });
    if (ref.read(recordingActiveProvider)) return; // already wired up
    if (_wiring || _stopping) return;
    // 录制档位在设置里，没读完就接线会拿出厂档位盖掉用户选的；当前图层没读完，轨迹会全记进
    // 默认图层。
    await ref.read(settingsProvider.notifier).ready;
    await ref.read(activeLayerProvider.notifier).ready;
    if (!await BackgroundLocation.wasRecording()) {
      // 上一段录制可能是在应用不在场时结束的（通知上按了停止），主 isolate 的收尾没人做过，
      // 这里补上；缓冲空时是零成本。
      await _ingestBuffer();
      // 车机打开应用就是上了车。这次用车已经手动停过的话不再自作主张。
      if (ref.read(deviceProvider).autoRecord &&
          await DeviceBridge.mayAutoRecord() &&
          (ask || await ref.read(locationServiceProvider).mayRecord())) {
        await start();
      }
      return;
    }
    // 录着的时候定位权限被收回，系统会把应用一起杀掉，标志位还留着。没有权限就起服务，
    // Android 14 起会当场崩：每次打开应用都崩。
    final loc = ref.read(locationServiceProvider);
    if (!await loc.mayRecord()) {
      if (!ask) return;
      await loc.askToRecord();
      if (!await loc.mayRecord()) return stop(); // 还是不给，这一段到此为止
    }
    // 上面等着用户回答的时候，弹窗一关又算回到前台，可能已经接上了。
    if (_wiring || _stopping || ref.read(recordingActiveProvider)) return;
    _wiring = true;
    _stopRequested = false;
    try {
      // 再读一次标志位：上一次读到现在之间，用户可能已经在通知上按了停止
      // （那条路会清标志位并停服）。不复查就会把它重新拉起来。
      if (!await BackgroundLocation.wasRecording()) return;
      await _wire(resuming: true);
    } finally {
      _wiring = false;
    }
  }

  /// 起服务（已在跑就只是接上）、订阅样本、把缓冲收进库。返回错误文案，成功为空。
  Future<String?> _wire({required bool resuming}) async {
    final mode = ref.read(settingsProvider).recordingMode;
    await BackgroundLocation.start(mode,
        car: ref.read(deviceProvider).isCar, resuming: resuming);
    await _bgSub?.cancel(); // 覆盖前先注销，否则插件里的回调永不解绑
    _bgSub = BackgroundLocation.listen(_enqueueSample,
        onCommand: handleBackgroundCommand);
    _startObserving();
    // 停了又开始是新的一段，中间走过哪儿没人知道，不拉一条直线过来。
    if (!resuming) {
      _trails[ref.read(effectiveActiveLayerIdProvider)] = Trail()..interrupt();
    }
    await _ingestBuffer();

    // 前台服务在跑，样本就从它那里来；再开一条前台定位等于同时开两路 GPS，白费电。只在
    // 没有前台服务的平台（桌面）用。
    if (!await BackgroundLocation.isServiceRunning()) {
      final loc = ref.read(locationServiceProvider);
      if (!await loc.start(mode)) return loc.lastError ?? '无法启动定位';
      await _fgSub?.cancel();
      _fgSub = loc.stream.listen((pos) => _enqueueSample({
            'lat': pos.latitude,
            'lng': pos.longitude,
            'accuracy': pos.accuracy,
            'altitude': pos.altitude,
            'speed': pos.speed,
            // Use the GPS fix's own capture time, not now(). When the OS
            // buffers samples and delivers them in a burst, stamping with
            // now() collapses their times together, so far-apart points end
            // up connected by a long false line on the map.
            'timeMs': pos.timestamp.millisecondsSinceEpoch,
          }));
    }

    // 接线期间用户可能已经在通知上按了停止（见 [_stopRequested]）：那就别把
    // 状态置成"正在记录"，直接走收尾。
    if (_stopRequested ||
        (resuming && !await BackgroundLocation.wasRecording())) {
      _stopRequested = false;
      _wiring = false;
      await stop();
      return null;
    }
    ref.read(recordingActiveProvider.notifier).state = true;
    return null;
  }

  void _startObserving() {
    if (_observing) return;
    _observing = true;
    WidgetsBinding.instance.addObserver(this);
  }

  void _stopObserving() {
    if (!_observing) return;
    _observing = false;
    WidgetsBinding.instance.removeObserver(this);
  }

  /// 手机要来拿这台设备的足迹：服务写下来、还没入库的先收进来。
  Future<void> collect() async {
    await ref.read(activeLayerProvider.notifier).ready;
    await _ingestBuffer();
  }

  /// 把落盘缓冲收进库。
  ///
  /// 排在 [_inflight] 队列里做，不和实时样本交错。入库失败时缓冲文件还在，下次再收。
  Future<void> _ingestBuffer() {
    _sinceDrain = 0;
    _skipped = false;
    return _inflight = _inflight.then((_) async {
      var wrote = false;
      try {
        await SampleBuffer.drain((samples) async {
          if (await _ingest(samples)) wrote = true;
        });
      } catch (e) {
        debugPrint('[Recording] buffer ingest failed: $e');
      }
      if (wrote) ref.read(fogRefreshProvider.notifier).state++;
    });
  }

  /// 整批入库：点一次插完，迷雾一次并完。车机可能连着几天只有后台在录，攒下几万个点，
  /// 一个个写要好几分钟。
  ///
  /// 样本可能已经实时写过（应用开着时两条路都走），也可能是上回收到一半断电留下的，所以按
  /// 「哪一秒、在哪儿」认，认出来的不重复写。返回有没有写进新的。
  Future<bool> _ingest(List<Map<String, dynamic>> samples) async {
    // 实时写过之后又被用户擦掉的，文件里还留着，不能让它们回来。
    final erased = await ref.read(dbProvider).tombstonedUuids('track_points');
    samples
      ..removeWhere((s) => erased.contains(s['uuid']))
      ..sort((a, b) => (a['timeMs'] as num).compareTo(b['timeMs'] as num));
    var wrote = false;
    var from = 0;
    for (var i = 1; i <= samples.length; i++) {
      // 时间跳得远就分开收，免得为了查重把中间几个月的点全读出来。
      final split = i == samples.length ||
          i - from >= 2000 ||
          _timeOf(samples[i]) - _timeOf(samples[i - 1]) >
              PointFilter.speedWindowMs;
      if (!split) continue;
      if (await _ingestSpan(samples.sublist(from, i))) wrote = true;
      from = i;
    }
    return wrote;
  }

  /// 看库里有没有和写进去是一个事务：录制服务可能也在收同一批，谁后来谁就认得出来。
  Future<bool> _ingestSpan(List<Map<String, dynamic>> samples) =>
      ref.read(dbProvider).writeLocked(() => _ingestLocked(samples));

  Future<bool> _ingestLocked(List<Map<String, dynamic>> samples) async {
    final db = ref.read(dbProvider);
    final device = await db.deviceTag();
    final layerId = ref.read(effectiveActiveLayerIdProvider);

    // 库里这段时间已有的点。同步来的、别的设备录的、记在别的图层里的只用来认重：手机搁在
    // 家里的话，从它那儿连会从家里拉一条直线到车上。
    final own = <PointId, TrackPoint>{}, others = <PointId>{};
    for (final p in await _storedBetween(
        _timeOf(samples.first), _timeOf(samples.last))) {
      final id = _idOf(_pointOf(p));
      if (p.layerId == layerId && PointFlags.sourceOf(p.flags) == device) {
        own[id] = p;
      } else {
        others.add(id);
      }
    }
    final met = <PointId>{};
    final fromFile =
        <({PointSample at, int? flags, Map<String, dynamic>? sample})>[];
    for (final s in samples) {
      final at = _sampleOf(s), id = _idOf(at);
      if (!met.add(id)) continue;
      final was = own[id];
      if (was == null && others.contains(id)) continue;
      fromFile.add((at: at, flags: was?.flags, sample: s));
    }
    final steps = [
      for (final MapEntry(key: id, value: p) in own.entries)
        if (!met.contains(id)) (at: _pointOf(p), flags: p.flags, sample: null),
      ...fromFile,
    ];
    // 库里只存到秒，同一秒的排在文件里的前头，彼此之间按写进去的先后：要稳定的排序。
    mergeSort(steps, compare: (a, b) => a.at.timeMs.compareTo(b.at.timeMs));

    final trail = Trail();
    final rows = <TrackPointsCompanion>[];
    final cells = FogCells();
    // 刚断开、还没等到能用的点：断在头一个新点上。
    var cut = _trails[layerId]?.cut ?? false;
    var newEnd = false;
    for (final (:at, :flags, :sample) in steps) {
      final TrailStep step;
      if (flags != null) {
        step = trail.resume(at, flags);
      } else {
        if (cut || sample!['brk'] == true) trail.interrupt();
        cut = false;
        final added = trail.add(at);
        if (added == null) continue;
        step = added;
        rows.add(_row(sample!, at,
            step.flags | PointFlags.ofSource(device), layerId));
      }
      if (step.line.isEmpty) continue;
      // 只画新点和它两头的连线。早就画过的不重画：用户可能已经把那里擦掉了。
      if (flags == null || newEnd && step.line.length > 1) {
        FogEngine.tracePath(cells, step.line);
      }
      newEnd = flags == null;
    }
    if (cut) trail.interrupt();
    if (rows.isNotEmpty) {
      await db.insertPoints(rows);
      await ref.read(fogEngineProvider).mergeCells(cells, layerId);
    }
    _collected.addAll(met);
    // 实时样本从这批的末尾接着画。整批都早就入过库也一样：界面刚重建时就是这样。
    if (_timeOf(samples.last) > (_trails[layerId]?.last?.timeMs ?? 0)) {
      _trails[layerId] = trail;
    }
    return rows.isNotEmpty;
  }

  /// 界面刚重建、缓冲又正好是空的：从库里接上 [untilMs] 之前画到的地方。
  Future<Trail> _restore(int layerId, int untilMs) async {
    final device = await ref.read(dbProvider).deviceTag();
    final trail = Trail();
    for (final p in await _storedBetween(untilMs, untilMs)) {
      if (p.layerId == layerId && PointFlags.sourceOf(p.flags) == device) {
        trail.resume(_pointOf(p), p.flags);
      }
    }
    return trail;
  }

  /// 这段时间和再往前一小时库里有的点：更早的既影响不到判噪点，也连不上。
  Future<List<TrackPoint>> _storedBetween(int fromMs, int toMs) =>
      ref.read(dbProvider).pointsBetween(
          DateTime.fromMillisecondsSinceEpoch(
              fromMs - PointFilter.speedWindowMs),
          DateTime.fromMillisecondsSinceEpoch(toMs));

  static int _timeOf(Map<String, dynamic> s) => (s['timeMs'] as num).toInt();

  static PointId _idOf(PointSample p) =>
      (p.timeMs ~/ 1000, p.lat, p.lng, p.accuracy);

  static PointSample _sampleOf(Map<String, dynamic> s) => PointSample(
      (s['lat'] as num).toDouble(), (s['lng'] as num).toDouble(), _timeOf(s),
      accuracy: (s['accuracy'] as num?)?.toDouble());

  static PointSample _pointOf(TrackPoint p) =>
      PointSample(p.lat, p.lng, p.time.millisecondsSinceEpoch,
          accuracy: p.accuracy);

  static TrackPointsCompanion _row(
          Map<String, dynamic> s, PointSample at, int flags, int layerId) =>
      TrackPointsCompanion.insert(
        lat: at.lat,
        lng: at.lng,
        time: DateTime.fromMillisecondsSinceEpoch(at.timeMs),
        layerId: layerId,
        accuracy: Value(at.accuracy),
        altitude: Value((s['altitude'] as num?)?.toDouble()),
        speed: Value((s['speed'] as num?)?.toDouble()),
        flags: Value(flags),
        uuid: Value(s['uuid'] as String? ?? ''),
      );

  /// 样本都从这里进来，排进 [_inflight]。
  void _enqueueSample(Map<String, dynamic> s) {
    if (s['live'] == true) {
      _publish(_sampleOf(s), ref.read(effectiveActiveLayerIdProvider));
      return;
    }
    if (s['lat'] is! num || s['lng'] is! num || s['timeMs'] is! num) return;
    if (_queued >= _maxQueue) {
      _skipped = true;
      return;
    }
    if (++_sinceDrain >= 300 || _skipped) _ingestBuffer();
    final id = _idOf(_sampleOf(s));
    if (id == _lastSent) return;
    _lastSent = id;

    _queued++;
    _inflight = _inflight.then((_) async {
      try {
        await _handleSample(s);
      } catch (e, st) {
        // 不能抛出去：整条队列会从此断掉，一个点也记不了。
        debugPrint('[Recording] write failed: $e\n$st');
        _skipped = true;
      } finally {
        _queued--;
      }
    });
  }

  Future<void> _handleSample(Map<String, dynamic> s) async {
    final at = _sampleOf(s);
    // 排队的时候已经随缓冲入过库了。服务先写文件再发过来，所以轮到一个没收过的，后面的也都
    // 没收过，不用再记着那些。
    if (_collected.contains(_idOf(at))) return;
    _collected.clear();
    final db = ref.read(dbProvider);
    final layerId = ref.read(effectiveActiveLayerIdProvider);
    final trail = _trails[layerId] ??= await _restore(layerId, at.timeMs);
    // 迟到的旧点留给缓冲去收，不倒着往回画。
    final last = trail.last;
    final late = last == null ? -1 : last.timeMs - at.timeMs;
    if (late >= 0 && late < TrackLink.maxPauseSec * 1000) return;
    if (s['brk'] == true) trail.interrupt();
    final step = trail.add(at);
    if (step == null) return;
    final anomaly = step.flags & PointFlags.anomaly != 0;
    // 队友要看的是我现在在哪儿：跳点不给。
    if (!anomaly) {
      ref.read(groupLifecycleProvider).addFix(GroupFix(
            time: DateTime.fromMillisecondsSinceEpoch(at.timeMs),
            lat: at.lat,
            lng: at.lng,
            speed: (s['speed'] as num?)?.toDouble() ?? 0,
            heading: (s['heading'] as num?)?.toDouble() ?? 0,
          ));
    }
    // 点和它点亮的格子一起提交：断电要么都在要么都不在，也只落一次盘。
    await db.transaction(() async {
      final mine = PointFlags.ofSource(await db.deviceTag());
      await db.insertPoint(_row(s, at, step.flags | mine, layerId));
      if (step.line.isEmpty) return;
      await ref.read(fogEngineProvider).revealPath(step.line, layerId: layerId);
    });
    if (!anomaly) _publish(at, layerId); // 界面上的位置不跟着跳
  }

  void _publish(PointSample at, int layerId) {
    if (!_livePoints.hasListener) return;
    _livePoints.add((
      lat: at.lat,
      lng: at.lng,
      time: DateTime.fromMillisecondsSinceEpoch(at.timeMs),
      layerId: layerId,
      accuracy: at.accuracy,
    ));
  }

  /// Called by the debug simulation panel to inject a fake GPS sample.
  void handleSimulatedSample(double lat, double lng) {
    _enqueueSample({
      'lat': lat,
      'lng': lng,
      'accuracy': 5.0,
      'altitude': 0.0,
      'speed': 1.5,
      'timeMs': DateTime.now().millisecondsSinceEpoch,
    });
  }

  /// 后台 isolate 发来的控制命令。目前只有一条：用户在通知上按了「停止记录」。
  /// 后台那边已经清了标志位并停了服务，这里要做的是主 isolate 的收尾——与手动
  /// 停止走**同一个** [stop]，所以清 [_trails]、翻 provider、触发到访检测
  /// 这些都不会漏。
  @visibleForTesting
  void handleBackgroundCommand(String cmd) {
    if (cmd != kStoppedFromNotification) return;
    // 无论此刻在哪个阶段，先把"用户要停"这个意图记下来——接线还没走完时
    // 直接 return 会把请求丢掉（见 [_stopRequested]）。
    _stopRequested = true;
    if (_wiring) return; // 接线的收尾处会看到这个意图并转去 stop()
    if (!ref.read(recordingActiveProvider)) return; // 本来就没在录
    _stopRequested = false;
    unawaited(stop());
  }

  Future<void> stop() async {
    // 幂等：通知按钮与界面按钮可能几乎同时到达。
    if (_stopping) return;
    _stopping = true;
    try {
      _stopObserving();
      await _bgSub?.cancel();
      await _fgSub?.cancel();
      _bgSub = null;
      _fgSub = null;
      _lastSent = null;
      await BackgroundLocation.stop();
      // 只存在于缓冲里的样本（实时那条路没跟上的、写库失败的）在这里补进库。
      await _ingestBuffer();
      await ref.read(locationServiceProvider).stop();
      _trails.clear();
      _collected.clear();
    } finally {
      // 无论中间哪一步抛（停服、收缓冲、关定位都会走平台通道），录制状态都必须
      // 翻掉、闸门都必须放开——否则用户会卡在「界面显示正在录制、再按也没反应」，
      // 因为 _stopping 永久是 true。
      ref.read(recordingActiveProvider.notifier).state = false;
      _stopping = false;
    }
    // 停录多半是刚到地方，马上要看，不等下一趟补算。
    unawaited(ref.read(visitEngineProvider).catchUp());
  }
}

/// 怎么认出同一个点：同一秒、同一处、误差也一样。库里的时间只存到秒，毫秒对不上。
typedef PointId = (int sec, double lat, double lng, double? accuracy);

final recordingControllerProvider = Provider((ref) => RecordingController(ref));
