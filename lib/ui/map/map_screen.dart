import 'dart:async';
import 'dart:math' as math;
import 'dart:ui' as ui;
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter_foreground_task/flutter_foreground_task.dart'
    show FlutterForegroundTask;
import 'package:flutter_map/flutter_map.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';
import 'package:latlong2/latlong.dart';
import 'package:shared_preferences/shared_preferences.dart';
import '../../app/providers.dart';
import '../../app/recording_controller.dart';
import '../../core/geo_math.dart' show haversineMeters;
import '../../core/journal_content.dart';
import '../../core/prefs.dart' show AppSettings, PeerOverrideX, personOf;
import '../../data/db/database.dart' as db_t
    show JournalEntry, JournalSpot, TrackLayer;
import '../../models/models.dart';
import '../../services/geo/coord_converter.dart';
import '../../services/group/group_session.dart' show GroupPhase;
import '../../services/heat/heat3d_camera.dart';
import '../../services/heat/heat_source.dart';
import '../../services/location/track_link.dart';
import '../../services/map/base_tile_layer.dart';
import '../../services/map/fog_tile_layer.dart';
import '../../services/map/tile_providers.dart';
import '../common/adaptive.dart';
import '../common/setting_field.dart';
import '../common/confirm.dart';
import '../common/format.dart';
import '../common/journal_image.dart';
import '../common/location_help.dart';
import '../common/map_chrome.dart';
import '../common/pixel.dart';
import '../common/trail_lines.dart';
import '../common/user_avatar.dart';
import '../companion/companion_card.dart';
import '../heat/heat_style_sheet.dart';
import '../heat/heat_tilt_screen.dart';
import '../journal/journal_page.dart' as journal_ui;
import '../settings/map_keys_sheet.dart';
import '../widgets/top_toast.dart';
import 'globe_gesture.dart';
import 'map_location.dart';
import 'profile_sheet.dart';

part 'map_sim_panel.dart';
part 'map_markers.dart';
part 'map_controls.dart';
part 'map_journal_pins.dart';
part 'map_nav_bar.dart';
part 'map_nearby_sheet.dart';
part 'map_peers.dart';
part 'map_pins_layer.dart';
part 'map_source.dart';

/// 地图页订阅的路由观察者，由 main.dart 挂到 GoRouter.observers 上。定义在
/// 这里而不是入口文件，是为了让 map_screen 不必反向 import main.dart。
///
/// 泛型用 PageRoute 而不是 ModalRoute：只有整页路由（设置 / 备份 / 歌单 /
/// 手账详情……）才算「盖住了地图」。底部弹层和对话框虽然也是 ModalRoute，
/// 但地图还露在下面，为它们反复停 / 起 GPS 流只会多几次 provider 请求。
final mapRouteObserver = RouteObserver<PageRoute<void>>();

enum _EditMode { none, add, erase }

/// 地图页，也是常驻首页：别的页面都压在它上面，它不会销毁。
///
/// 位置、朝向、旋转角这些一直在变的值都放在各自的 notifier 里，只有用到它们的那一小块
/// 重建。页面自己的 setState 只留给「换模式」：编辑、旅伴卡、3D 热图。来一个定位点就
/// 重建整页的话，底图、迷雾和全部气泡都要跟着重算一遍。
class MapScreen extends ConsumerStatefulWidget {
  const MapScreen({super.key});
  @override
  ConsumerState<MapScreen> createState() => _MapScreenState();
}

class _MapScreenState extends ConsumerState<MapScreen>
    with WidgetsBindingObserver, RouteAware {
  static const double _minZoom = 3;
  static const double _maxZoom = 19;

  final _mapCtrl = MapController();

  late final MapLocationSource _loc = MapLocationSource(
    isRecording: () => ref.read(recordingActiveProvider),
    livePoints: () => ref.read(recordingControllerProvider).livePoints,
    positions: ref.read(locationServiceProvider).positions,
    currentOnce: ref.read(locationServiceProvider).currentOnce,
    onUnavailable: _explainNoLocationOnWeb,
  );
  late final GlobeGesture _globe = GlobeGesture(onEnter: () {
    if (mounted) context.push('/globe');
  });
  late final _SimWalk _sim = _SimWalk(
    onPlace: _loc.simulate,
    onStep: (lat, lng) {
      _loc.simulate(lat, lng);
      if (ref.read(recordingActiveProvider)) {
        ref.read(recordingControllerProvider).handleSimulatedSample(lat, lng);
      }
    },
    onStop: _loc.stopSimulating,
  );
  ProviderSubscription<bool>? _recSub;

  /// 地图转了多少度。
  final _rotation = ValueNotifier<double>(0);

  /// 录制时相机跟着人走。手一拖就停，点定位键或重新开始录制再恢复；没录制时不起作用。
  final _follow = ValueNotifier<bool>(true);

  /// 屏幕上的底图加载到哪了。
  final _tiles =
      ValueNotifier<TileStatus>((total: 0, waiting: 0, failed: 0, noMap: 0));

  /// 上次的相机位置读回来之前不加载底图，免得先下一屏别处的。
  bool _cameraReady = false;

  /// 用户已经自己挪过地图（或者点名去了某处），首个定位就不该再把镜头拽走。
  bool _cameraTouched = false;
  bool _framedUser = false;
  Timer? _cameraSave;

  _EditMode _editMode = _EditMode.none;

  /// 擦除 / 补画的笔刷半径（米），只属于这一次编辑，不碰全局的轨迹粗细。
  double _brushRadius = 50;

  bool _companionOpen = false;
  final _companionKey = GlobalKey<CompanionCardState>();

  /// 非空时 3D 热图盖在地图上。
  Heat3DCamera? _heat;

  PageRoute<void>? _subscribedRoute;
  bool _explainedWeb = false;

  // ─── 生命周期 ───

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    // 开始 / 停止录制时，蓝点的来源在自己的定位流和录制管线之间切换。提醒也从这里给：
    // 车机是自己开始录的，没人点过「开始记录」。
    _recSub = ref.listenManual<bool>(recordingActiveProvider, (_, on) {
      _loc.restart();
      if (on) _offerPermissionWalkthrough();
    });
    _loc.fix.addListener(_onFix);
    WidgetsBinding.instance.addPostFrameCallback((_) => _open());
  }

  Future<void> _open() async {
    // 上次被系统杀掉时还在录制的话，接回录制管线，补上后台服务攒下的点。
    ref.read(recordingControllerProvider).resumeIfRecording();
    await _restoreCamera();
    if (!mounted) return;
    setState(() => _cameraReady = true);
    // 导入迷雾、时间轴点某次到访，多半发生在地图还没建起来的时候。
    if (ref.read(mapFocusProvider) case final f?) _flyToFocus(f);
    await _loc.begin();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    switch (state) {
      case AppLifecycleState.resumed:
        _loc.background = false;
        ref.read(recordingControllerProvider).resumeIfRecording(ask: false);
      case AppLifecycleState.paused:
      case AppLifecycleState.hidden:
      case AppLifecycleState.detached:
        _loc.background = true;
        if (_cameraSave != null) _saveCamera();
      case AppLifecycleState.inactive:
        break;
    }
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    // 只有整页路由才订阅（见 mapRouteObserver）。ModalRoute.of 会让本页依赖
    // 路由状态，每次被盖 / 露出都会再进一次这里——同一路由不重订。
    final route = ModalRoute.of(context);
    if (route is PageRoute<void> && !identical(route, _subscribedRoute)) {
      if (_subscribedRoute != null) mapRouteObserver.unsubscribe(this);
      _subscribedRoute = route;
      mapRouteObserver.subscribe(this, route);
    }
  }

  /// 整页路由压上来：只停定位，队伍、迷雾、手账的订阅照旧。录制中也一样，录制管线
  /// 自己的 GPS 不受影响，停的只是地图上的镜像。
  @override
  void didPushNext() => _loc.covered = true;

  @override
  void didPopNext() => _loc.covered = false;

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    if (_subscribedRoute != null) mapRouteObserver.unsubscribe(this);
    _recSub?.close();
    _cameraSave?.cancel();
    _sim.dispose();
    _loc.dispose();
    _globe.dispose();
    _rotation.dispose();
    _follow.dispose();
    _tiles.dispose();
    super.dispose();
  }

  // ─── 定位与相机 ───

  LatLng _toDisplay(double lat, double lng) {
    if (!CoordConverter.needsGcj02(ref.read(settingsProvider).mapProvider)) {
      return LatLng(lat, lng);
    }
    final gc = CoordConverter.wgs84ToGcj02(lat, lng);
    return LatLng(gc.lat, gc.lng);
  }

  LatLng _toWgs(double lat, double lng) {
    if (!CoordConverter.needsGcj02(ref.read(settingsProvider).mapProvider)) {
      return LatLng(lat, lng);
    }
    final wgs = CoordConverter.gcj02ToWgs84(lat, lng);
    return LatLng(wgs.lat, wgs.lng);
  }

  void _onFix() {
    final fix = _loc.fix.value;
    if (fix == null) return;
    // 手账、组队、AI 规划都从这里取「我现在在哪」，不必各自再问一遍系统。
    ref.read(currentDisplayPositionProvider.notifier).state =
        (lat: fix.lat, lng: fix.lng);
    if (!_framedUser && !_cameraTouched) {
      _framedUser = true;
      _centerOn(fix, zoom: 15);
    } else if (_follow.value && ref.read(recordingActiveProvider)) {
      _centerOn(fix);
    }
  }

  /// 浏览器只在 HTTPS 或本机地址下给定位，不说清楚的话用户只看到没有蓝点。
  void _explainNoLocationOnWeb() {
    if (!kIsWeb || _explainedWeb || !mounted) return;
    _explainedWeb = true;
    TopToast.show(context, '网页拿不到定位：要用 HTTPS 地址打开，并允许浏览器定位');
  }

  void _centerOn(UserFix fix, {double? zoom}) => _mapCtrl.move(
      _toDisplay(fix.lat, fix.lng), zoom ?? _mapCtrl.camera.zoom);

  Future<void> _locateMe() async {
    _follow.value = true;
    var fix = _loc.fix.value;
    if (fix == null) {
      final pos = await ref.read(locationServiceProvider).currentOnce();
      if (!mounted) return;
      if (pos != null) fix = UserFix(lat: pos.latitude, lng: pos.longitude);
    }
    if (fix == null) {
      final location = ref.read(locationServiceProvider);
      if (!await offerLocationSettings(context, location) && mounted) {
        TopToast.show(context, '还没有定位', background: MapChrome.toastWarning);
      }
      return;
    }
    _framedUser = true;
    _centerOn(fix, zoom: math.max(16, _mapCtrl.camera.zoom));
  }

  /// 去别处看：停下跟随，免得下一个定位点又把镜头拽回来。
  void _flyTo(double lat, double lng, double zoom) {
    _cameraTouched = true;
    _follow.value = false;
    final target = _toDisplay(lat, lng);
    // 可能正处在一次重建当中，等这一帧画完再动相机。
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) _mapCtrl.move(target, zoom);
    });
  }

  void _flyToFocus(({double lat, double lng, double zoom}) f) {
    _flyTo(f.lat, f.lng, f.zoom);
    ref.read(mapFocusProvider.notifier).state = null;
  }

  void _zoomBy(double delta) {
    _cameraTouched = true;
    final cam = _mapCtrl.camera;
    _mapCtrl.move(cam.center, (cam.zoom + delta).clamp(_minZoom, _maxZoom));
  }

  /// 已经缩到最小时，再按「−」就是在往 3D 地球走。桌面和车机没有可靠的双指捏合，
  /// 靠它进去。
  void _zoomOut() {
    if (_mapCtrl.camera.zoom <= _minZoom + 0.05) {
      _globe.attempt();
    } else {
      _zoomBy(-1);
    }
  }

  void _onMapEvent(MapEvent e) {
    _rotation.value = e.camera.rotation;
    final atFloor = e.camera.zoom <= _minZoom + 0.05;
    _globe.atFloor = atFloor;
    // 网页没有双指捏合，拿滚轮代替。
    if (kIsWeb &&
        atFloor &&
        e is MapEventScrollWheelZoom &&
        e.camera.zoom <= e.oldCamera.zoom) {
      _globe.attempt();
    }
    if (_cameraReady) {
      _cameraSave ??= Timer(const Duration(minutes: 1), _saveCamera);
    }
  }

  /// 上次的相机位置只存在这台设备上，不进会同步的设置：手机和车机各看各的。
  static const _cameraPref = 'map_last_camera';

  Future<void> _restoreCamera() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      final saved = prefs.getStringList(_cameraPref);
      if (saved == null || !mounted || _cameraTouched) return;
      final [lat, lng, zoom] = [for (final v in saved) double.parse(v)];
      _mapCtrl.move(LatLng(lat, lng), zoom.clamp(_minZoom, _maxZoom));
    } catch (e) {
      debugPrint('[MAP] 读不到上次的相机位置：$e');
    }
  }

  /// 每分钟最多一次，外加退到后台时：车机熄火是直接断电，等不到退出那一刻。
  Future<void> _saveCamera() async {
    _cameraSave?.cancel();
    _cameraSave = null;
    final cam = _mapCtrl.camera;
    try {
      await (await SharedPreferences.getInstance()).setStringList(_cameraPref, [
        '${cam.center.latitude}',
        '${cam.center.longitude}',
        '${cam.zoom}',
      ]);
    } catch (e) {
      debugPrint('[MAP] 存不下相机位置：$e');
    }
  }

  // ─── 操作 ───

  Future<void> _toggleRecording() async {
    final ctrl = ref.read(recordingControllerProvider);
    if (ref.read(recordingActiveProvider)) {
      await ctrl.stop();
      if (mounted) TopToast.show(context, '已停止记录');
      return;
    }
    final err = await ctrl.start();
    if (!mounted) return;
    if (err != null) {
      final location = ref.read(locationServiceProvider);
      if (!await offerLocationSettings(context, location) && mounted) {
        TopToast.show(context, err, background: MapChrome.toastDanger);
      }
      return;
    }
    // 每次开始录制都先回到自己身上，不管之前把地图拖到了哪。
    _follow.value = true;
    if (_loc.fix.value case final fix?) _centerOn(fix, zoom: 16);
    TopToast.show(context, '已开始记录，走动几步看看迷雾');
  }

  /// 第一次录制时提醒一次后台权限：不设的话国内各家系统锁屏后都会停掉记录，车机熄火再上车
  /// 也不会自己接着记。
  Future<void> _offerPermissionWalkthrough() async {
    if (defaultTargetPlatform != TargetPlatform.android) return;
    final prefs = await SharedPreferences.getInstance();
    if (prefs.getBool('perm_walkthrough_offered_v1') == true) return;
    await prefs.setBool('perm_walkthrough_offered_v1', true);
    if (!mounted) return;
    final car = ref.read(deviceProvider).isCar;
    final go = await confirmAction(
      context,
      title: car ? '熄火再上车也要接着记？' : '锁屏后也要继续记录？',
      message: car
          ? '车机默认不让应用自己在后台跑起来。放行以后，再上车会自动接着记，'
              '不用每次打开应用。只需要设一次。'
          : '系统默认会停掉后台的应用。把定位设成「始终允许」、关掉省电限制，'
              '切到别的应用或锁屏后才不会断。只需要设一次。',
      action: '去设置',
      danger: false,
    );
    if (go && mounted) context.push('/permissions');
  }

  Future<void> _openNearby() async {
    final here = _loc.fix.value;
    if (here == null) {
      TopToast.show(context, '还没有定位', background: MapChrome.toastWarning);
      return;
    }
    final near = await ref.read(dbProvider).journalNear(here.lat, here.lng);
    if (!mounted) return;
    _showNearbyJournals(
      context,
      here: here,
      near: near,
      onNew: _newJournal,
      onOpen: (j) {
        _flyTo(j.lat, j.lng, 16);
        journal_ui.openJournalDetail(context, ref, j);
      },
    );
  }

  Future<void> _newJournal() => journal_ui.showJournalEditor(context, ref);

  Future<void> _onMapTap(LatLng at) async {
    if (_editMode == _EditMode.none) return;
    // 变了的迷雾块由 FogEngine.changes 直接送到地图，不用整表重读。
    final fog = ref.read(fogEngineProvider);
    final layerId = ref.read(effectiveActiveLayerIdProvider);
    final wgs = _toWgs(at.latitude, at.longitude);
    if (_editMode == _EditMode.add) {
      // 只补迷雾：不造轨迹点，否则回放、里程和到访里会多出一个「此刻在那里」。
      await fog.revealDisc(
        lat: wgs.latitude,
        lng: wgs.longitude,
        radiusMeters: _brushRadius,
        layerId: layerId,
      );
    } else {
      await ref.read(dbProvider).erasePointsAround(
          wgs.latitude, wgs.longitude, _brushRadius,
          layerId: layerId);
      await fog.erase(
        lat: wgs.latitude,
        lng: wgs.longitude,
        radiusMeters: _brushRadius,
        layerId: layerId,
      );
    }
  }

  void _toggleCompanion() {
    if (_companionOpen) {
      _companionKey.currentState?.close();
      return;
    }
    setState(() => _companionOpen = true);
    final fix = _loc.fix.value;
    ref.read(companionProvider)
      ..setCardOpen(true)
      ..updatePosition(fix?.lat, fix?.lng);
  }

  /// 「热图」是 3D 地图模式：用现在的相机起步，把整个地图交给 [Heat3DView]，走过的路和
  /// 底图都由它边看边读。
  void _enterHeat() {
    final cam = _mapCtrl.camera;
    setState(() => _heat = Heat3DCamera(
          centerX01: HeatIndex.lngToWorldX(cam.center.longitude),
          centerY01: HeatIndex.latToWorldY(cam.center.latitude),
          zoom: cam.zoom,
          viewport: Size(cam.nonRotatedSize.x, cam.nonRotatedSize.y),
        ));
  }

  /// 退出 3D 时，平面地图落在 3D 相机刚才看的地方。
  void _exitHeat(double lat, double lng, double zoom) {
    if (!mounted) return;
    setState(() => _heat = null);
    _cameraTouched = true;
    _mapCtrl.move(LatLng(lat, lng), zoom.clamp(_minZoom, _maxZoom));
  }

  /// 返回键一层一层退：旅伴卡、编辑模式，最后才离开 App。录制中只退到后台，界面和
  /// 录制都留着；直接退出的话，回来时要重新加载整张地图。
  void _onBack(bool didPop, Object? _) {
    // 3D 热图有自己的 PopScope，同一条路由上的几层会同时收到。
    if (didPop || _heat != null) return;
    if (_companionOpen) {
      _toggleCompanion();
    } else if (_editMode != _EditMode.none) {
      setState(() => _editMode = _EditMode.none);
    } else {
      FlutterForegroundTask.minimizeApp();
    }
  }

  // ─── 界面 ───

  @override
  Widget build(BuildContext context) {
    final recording = ref.watch(recordingActiveProvider);
    ref.listen(mapFocusProvider, (_, f) {
      if (f != null) _flyToFocus(f);
    });
    final size = MediaQuery.sizeOf(context);
    final rail = context.isShort && size.width > size.height;
    final record = ref.watch(viewOnlyProvider)
        ? null
        : _CenterRecFab(recording: recording, onTap: _toggleRecording);
    final nav = _heat != null
        ? null
        : _NavBar(
            rail: rail,
            record: record,
            onJournal: _openNearby,
            onQuickNote: _newJournal,
          );
    return PopScope(
      canPop: _heat == null &&
          !_companionOpen &&
          _editMode == _EditMode.none &&
          !(recording && defaultTargetPlatform == TargetPlatform.android),
      onPopInvokedWithResult: _onBack,
      child: Scaffold(
        // 键盘弹出时不挤压地图，旅伴卡片自己跟着上移。
        resizeToAvoidBottomInset: false,
        extendBody: true,
        floatingActionButtonLocation: FloatingActionButtonLocation.centerDocked,
        // 3D 热图盖不住 Scaffold 自己的底栏和按钮，那时直接不放。
        floatingActionButton: nav == null || rail ? null : record,
        bottomNavigationBar: rail ? null : nav,
        body: Row(
          children: [
            if (rail && nav != null) nav,
            // 有 key，横竖屏切换、进出 3D 时地图本身不重建。
            Expanded(
              key: const ValueKey('map-area'),
              child: Stack(children: [
                _map(context),
                if (_heat case final camera?)
                  Positioned.fill(
                    child: Heat3DView(
                      initialCamera: camera,
                      onExit: _exitHeat,
                    ),
                  )
                else
                  ..._controls(context, rail: rail, recording: recording),
              ]),
            ),
          ],
        ),
      ),
    );
  }

  Widget _map(BuildContext context) {
    final settings = ref.watch(settingsProvider);
    final layersAsync = ref.watch(layersProvider);
    final fogRefresh = ref.watch(fogRefreshProvider);
    final visibleLayers = [
      for (final l in layersAsync.value ?? const <db_t.TrackLayer>[])
        if (l.visible) l
    ];
    // Single fog veil for everyone. Light mode = the global fog colour /
    // opacity; dark mode = a strong dark scrim. The walked corridors are
    // erased out of it to reveal the map.
    final fogVeil = settings.darkMap
        ? const Color(0xFF05070A)
            .withValues(alpha: math.max(settings.fogOpacity, 0.62))
        : Color(settings.fogColor)
            .withValues(alpha: settings.fogOpacity.clamp(0.0, 1.0));
    final simulates = kDebugMode || settings.debugMode;

    // Listener 只旁观手指，不拦手势：数「缩到底后又捏了几次」，并在手指按着时让迷雾
    // 暂缓重烘。RepaintBoundary 把地图的重绘和上面的控件隔开。
    return Listener(
      onPointerDown: (e) {
        _globe.pointerDown(e);
        FogTileLayer.setGestureActive(true);
      },
      onPointerMove: _globe.pointerMove,
      onPointerUp: _onPointerUp,
      onPointerCancel: _onPointerUp,
      child: RepaintBoundary(
        // flutter_map 会往语义树里挂一个带点按 / 滚动的全屏节点，自己却没有标签，
        // 读屏扫到只念一句空白。
        child: Semantics(
          label: '地图',
          child: FlutterMap(
            mapController: _mapCtrl,
            options: MapOptions(
              // 只有第一次打开、又还没定位时才看得到：先看全国，不假装在某座城市。
              initialCenter: const LatLng(35.5, 104),
              initialZoom: 4,
              // Floor the zoom so the map always fills the screen — below
              // this the world is smaller than a tall viewport and the grey
              // backdrop showed through as a full-white screen. Combined with
              // the world cameraConstraint below, zoom-out stops at a filled
              // view (you see most of the world, not blank margins).
              minZoom: _minZoom,
              maxZoom: _maxZoom,
              cameraConstraint: CameraConstraint.contain(
                bounds: LatLngBounds(
                  const LatLng(-85.05, -180),
                  const LatLng(85.05, 180),
                ),
              ),
              // Backdrop for not-yet-fetched tiles. Amap's day-style land
              // beige, NOT a cool grey: the dark fog veil multiplies over
              // whatever shows through, and veil-over-beige lands within a
              // couple of grey levels of veil-over-real-tiles — a cold area
              // reads as "map still sharpening", not a black hole.
              backgroundColor: const Color(0xFFEAE6DE),
              // 旋转默认关：两指手势绝大多数只是缩放。开了也留 25° 的门槛，捏合时
              // 手腕带一点角度不算。
              interactionOptions: InteractionOptions(
                flags: settings.allowMapRotation
                    ? InteractiveFlag.all
                    : InteractiveFlag.all & ~InteractiveFlag.rotate,
                rotationThreshold: 25.0,
              ),
              onPositionChanged: (camera, hasGesture) {
                if (!hasGesture) return;
                _cameraTouched = true;
                _follow.value = false;
              },
              onMapEvent: _onMapEvent,
              onTap: (_, at) => _onMapTap(at),
              onLongPress: simulates
                  ? (_, at) {
                      final wgs = _toWgs(at.latitude, at.longitude);
                      _sim.start(wgs.latitude, wgs.longitude);
                    }
                  : null,
            ),
            children: [
              // 设置没读完时不知道用户选的是哪家底图，先画默认的等于白下一屏。
              //
              // 底图始终按原亮度画：夜间配色压暗的是上面的迷雾，走过的路露出来的
              // 仍是明亮的原图。
              if (settings.loaded && _cameraReady)
                BaseTileLayer(
                  provider: settings.mapProvider,
                  style: settings.mapStyle,
                  customOsmUrl: settings.customOsmTileUrl,
                  ovitalUrl: settings.ovitalTileUrl,
                  status: _tiles,
                ),
              // Cold-start guard: until prefs AND the layer list are loaded
              // we can't know the real veil/visible layers, and the frames
              // in between flashed a bright unfogged map ("闪一下白色地图").
              // Cover the map with the veil (the default one until prefs are
              // in) for those first frames; the real fog takes over the
              // moment the data is in. Never both at once: two veils stacked
              // read as a dark flash.
              if (!settings.loaded || layersAsync.isLoading)
                IgnorePointer(
                  child: ColoredBox(
                    color: fogVeil,
                    child: const SizedBox.expand(),
                  ),
                )
              // Explored-area fog. Rendered whenever there are visible layers
              // OR dark mode is on (empty data → a solid dark scrim).
              else if (visibleLayers.isNotEmpty || settings.darkMap)
                FogTileLayer(
                  db: ref.read(dbProvider),
                  layerIds: [for (final l in visibleLayers) l.id],
                  veil: fogVeil,
                  // 设了颜色的图层，走过的路按那个颜色罩一层；没设的就只是露出底图。
                  tints: {
                    for (final l in visibleLayers)
                      if (l.pathColor != null)
                        l.id: Color(l.pathColor!).withValues(
                            alpha: (l.pathOpacity ?? 0.6).clamp(0.0, 1.0)),
                  },
                  trailLevel: settings.trailLevel,
                  mapProvider: settings.mapProvider,
                  refreshKey: fogRefresh,
                  // Live reveal/erase rows only re-bake the tiles they touch;
                  // fogRefresh (imports, layer ops) still forces a full reload.
                  changes: ref.read(fogEngineProvider).changes,
                ),
              ValueListenableBuilder(
                valueListenable: _loc.fix,
                builder: (_, fix, __) => MarkerLayer(markers: [
                  if (fix != null)
                    Marker(
                      point: _toDisplay(fix.lat, fix.lng),
                      width: 36,
                      height: 36,
                      child: _LocationDot(
                          simulated: fix.simulated, heading: fix.heading),
                    ),
                ]),
              ),
              _PeerTrailsLayer(toDisplay: _toDisplay),
              _JournalPinsLayer(toDisplay: _toDisplay, toWgs: _toWgs),
            ],
          ),
        ),
      ),
    );
  }

  void _onPointerUp(PointerEvent e) {
    _globe.pointerUp(e);
    if (!_globe.touching) FogTileLayer.setGestureActive(false);
  }

  /// 左上角的按钮：底图、夜间、热图，地图转着时还有指南针。
  Widget _mapButtons(AppSettings settings) {
    final satellite = settings.mapStyle == MapStyle.satellite;
    void update(AppSettings Function(AppSettings) f) =>
        ref.read(settingsProvider.notifier).update(f);
    // 手机分屏时只有三百多宽，一行放不下就换行，不然会被资料卡盖住。
    return Wrap(
      spacing: 8,
      runSpacing: 8,
      children: [
        _MapFab(
          icon: satellite ? Icons.satellite_alt : Icons.map_outlined,
          semanticLabel:
              satellite ? '底图：卫星影像，点按切换为标准地图' : '底图：标准地图，点按切换为卫星影像',
          onTap: () => update((p) => p.copyWith(
              mapStyle: satellite ? MapStyle.standard : MapStyle.satellite)),
        ),
        _MapFab(
          icon: settings.darkMap
              ? Icons.dark_mode_rounded
              : Icons.light_mode_outlined,
          semanticLabel: settings.darkMap ? '地图夜间配色已开，点按关闭' : '地图夜间配色已关，点按开启',
          onTap: () => update((p) => p.copyWith(darkMap: !p.darkMap)),
        ),
        _MapFab(
          icon: Icons.local_fire_department_rounded,
          semanticLabel: '进入 3D 热力图',
          longPressHint: '调整热图样式',
          onTap: _enterHeat,
          onLongPress: () => showHeatStyleSheet(context),
        ),
        ValueListenableBuilder(
          valueListenable: _rotation,
          builder: (_, degrees, __) => degrees.abs() <= 0.5
              ? const SizedBox.shrink()
              : _CompassButton(
                  bearingDeg: degrees,
                  onTap: () => _mapCtrl.rotate(0),
                ),
        ),
      ],
    );
  }

  /// 地图上的控件。每颗至少 48dp、两两不重叠，常见的三种屏幕各有一条测试看着。
  ///
  /// 横屏时左上角被竖栏挡开，右上角再让出一块：车机的系统悬浮球就停在最上方两角，
  /// 放在那里的按钮点不到。
  List<Widget> _controls(BuildContext context,
      {required bool rail, required bool recording}) {
    final settings = ref.watch(settingsProvider);
    final viewOnly = ref.watch(viewOnlyProvider);
    final pad = MediaQuery.viewPaddingOf(context);
    final top = pad.top + 8;
    final right = pad.right + (rail ? 24.0 : 16.0);
    final bottom = pad.bottom + (rail ? 16.0 : kNavBarHeight + 12);
    final editing = _editMode != _EditMode.none;
    final width = MediaQuery.sizeOf(context).width;
    // 车机分屏又把界面放大时，横屏也只有五百多宽：图层另起一行，资料卡只留头像。
    final narrow = width < 640;
    // 窄窗里编辑条要占满底下一行，旅伴头像、信号读数和底图的提示先让开。
    final squeezed = editing && rail && narrow;
    // 横屏高度金贵，够宽就把两个胶囊并进按钮那一行。
    final oneRow = rail && width >= 820;
    final editPanel = Center(
      heightFactor: 1,
      child: ConstrainedBox(
        constraints: const BoxConstraints(maxWidth: 440),
        child: _EditPanel(
          mode: _editMode,
          radius: _brushRadius,
          onMode: (m) => setState(() => _editMode = m),
          onRadius: (r) => setState(() => _brushRadius = r),
        ),
      ),
    );

    return [
      Positioned(
        top: top,
        left: 12,
        right: pad.right + (rail ? 88.0 : 12.0),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          spacing: 8,
          children: [
            Row(
              crossAxisAlignment: CrossAxisAlignment.start,
              spacing: 8,
              children: [
                Expanded(
                  child: !oneRow
                      ? _mapButtons(settings)
                      : Row(spacing: 8, children: [
                          _mapButtons(settings),
                          const _MapSourceChip(),
                          // 图层名字长了就截短，不压到资料卡上。
                          const Flexible(child: _LayerChip()),
                        ]),
                ),
                _ProfileCard(
                    compact: rail && narrow,
                    onTap: () => showProfileSheet(context)),
              ],
            ),
            // 另起一行就不用再让着资料卡。竖屏一行放得下，名字太长就截短，免得把下面的
            // 编辑条往下顶；横着的窄窗并排不下，叠起来。
            if (!rail)
              const Row(
                spacing: 8,
                children: [_MapSourceChip(), Flexible(child: _LayerChip())],
              )
            else if (!oneRow)
              const Wrap(
                spacing: 8,
                runSpacing: 8,
                children: [_MapSourceChip(), _LayerChip()],
              ),
            if (editing && !rail) editPanel,
          ],
        ),
      ),
      Positioned(
        right: right,
        bottom: bottom,
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.end,
          spacing: 8,
          children: [
            _MapFab(
              icon: Icons.add_rounded,
              semanticLabel: '放大',
              onTap: () => _zoomBy(1),
            ),
            ValueListenableBuilder(
              valueListenable: _globe,
              builder: (_, tries, __) => _MapFab(
                icon: Icons.remove_rounded,
                // 已经缩到底时，这颗按钮的意思变成「再按几次进地球」。
                semanticLabel:
                    tries == 0 ? '缩小' : '缩小，再按 ${_globe.left} 次进入 3D 地球',
                active: tries > 0,
                onTap: _zoomOut,
              ),
            ),
            if (!viewOnly)
              _MapFab(
                icon: editing ? Icons.close_rounded : Icons.edit_rounded,
                semanticLabel: editing ? '退出编辑' : '编辑足迹',
                active: editing,
                activeColor: MapChrome.brandDeep,
                onTap: () => setState(() => _editMode =
                    editing ? _EditMode.none : _EditMode.erase),
              ),
            ValueListenableBuilder(
              valueListenable: _follow,
              builder: (_, follow, __) => _MapFab(
                // 录制中把地图拖开后换成空心图标，提示点一下就回来继续跟着。
                icon: recording && !follow
                    ? Icons.location_searching_rounded
                    : Icons.my_location_rounded,
                semanticLabel: !recording
                    ? '回到我的位置'
                    : follow
                        ? '正在跟随我的位置'
                        : '回到我的位置并继续跟随',
                active: recording && follow,
                onTap: _locateMe,
              ),
            ),
            if (!squeezed)
              ValueListenableBuilder(
                valueListenable: _loc.fix,
                builder: (_, fix, __) =>
                    IgnorePointer(child: _SignalChip(fix: fix)),
              ),
          ],
        ),
      ),
      if (!squeezed)
        Positioned(
          left: 12,
          bottom: bottom,
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            spacing: 8,
            children: [
              if (kDebugMode || settings.debugMode)
                ListenableBuilder(
                  listenable: _sim,
                  builder: (_, __) => _sim.active
                      ? _SimPanel(sim: _sim)
                      : _MapFab(
                          icon: Icons.bug_report_rounded,
                          semanticLabel: '打开模拟行走面板',
                          onTap: () {
                            final c = _mapCtrl.camera.center;
                            final at = _loc.fix.value;
                            final wgs = _toWgs(c.latitude, c.longitude);
                            _sim.start(at?.lat ?? wgs.latitude,
                                at?.lng ?? wgs.longitude);
                          },
                        ),
                ),
              Semantics(
                button: true,
                label: _companionOpen ? 'AI 旅伴，点按收起' : 'AI 旅伴',
                child: CompanionAvatarButton(onTap: _toggleCompanion),
              ),
            ],
          ),
        ),
      if (editing && rail)
        Positioned(
          bottom: bottom,
          left: narrow ? 12 : 84,
          right: narrow ? right + 56 : 148,
          child: editPanel,
        ),
      // 底部正中的说明：底图还没齐、只读模式，以及「再缩几次进 3D 地球」。
      Positioned(
        left: 84,
        right: 84,
        bottom: bottom + (rail ? 0 : 40),
        child: ValueListenableBuilder(
          valueListenable: _globe,
          builder: (_, tries, __) => Column(
            spacing: 8,
            children: [
              if (!squeezed) _TileNote(_tiles, brief: rail && narrow),
              if (tries > 0)
                IgnorePointer(
                  child: _MapNote(kIsWeb
                      ? '再点 ${_globe.left} 次「−」进入 3D 地球'
                      : '再缩小 ${_globe.left} 次进入 3D 地球'),
                ),
              if (viewOnly)
                const IgnorePointer(child: _MapNote('只读 · 展示模式')),
            ],
          ),
        ),
      ),
      if (_companionOpen)
        Builder(builder: (context) {
          // 只有这一小块跟着键盘动画重建。
          final keyboard = MediaQuery.viewInsetsOf(context).bottom;
          final size = MediaQuery.sizeOf(context);
          final card = CompanionCard(
            key: _companionKey,
            onClosed: () {
              if (mounted) setState(() => _companionOpen = false);
              ref.read(companionProvider).setCardOpen(false);
            },
          );
          // -6 让贴边侧的像素阶梯角滑出屏外，卡片看起来是“吸”在左缘的。
          //
          // 横屏的高度本来就不多，弹出键盘后更是只剩一百多 dp，所以那时贴满整个
          // 高度；竖屏悬在头像上方，把地图尽量让出来。
          if (rail) {
            return Positioned(
              left: -6,
              top: pad.top,
              bottom: math.max(keyboard, pad.bottom),
              width: math.min(400.0, size.width * 0.5),
              child: card,
            );
          }
          final lift = keyboard > 0 ? keyboard + 8 : bottom + 60;
          return Positioned(
            left: -6,
            bottom: lift,
            width: math.min(342.0, size.width * 0.92),
            height: math.min(470.0, size.height - top - lift),
            child: card,
          );
        }),
    ];
  }
}

/// 压在地图上的一句短说明。
class _MapNote extends StatelessWidget {
  final String text;
  final Widget? leading;
  const _MapNote(this.text, {this.leading});
  @override
  Widget build(BuildContext context) => Container(
        padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 8),
        decoration: BoxDecoration(
          color: MapChrome.readout,
          borderRadius: BorderRadius.circular(4),
        ),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          spacing: 8,
          children: [
            if (leading != null) leading!,
            Flexible(
              child: Text(text,
                  textAlign: TextAlign.center,
                  style:
                      const TextStyle(color: MapChrome.onChrome, fontSize: 13)),
            ),
          ],
        ),
      );
}
