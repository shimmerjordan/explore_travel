import 'dart:async';
import 'package:flutter/foundation.dart' show kIsWeb;
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:latlong2/latlong.dart';
import 'package:uuid/uuid.dart';
import '../core/prefs.dart';
import '../data/db/database.dart';
import '../services/ai/ai_service.dart';
import '../services/ai/chat_session.dart';
import '../services/ai/companion_controller.dart';
import '../services/ai/stt_service.dart';
import '../services/ai/trip_plan.dart';
import '../services/ai/tts_service.dart';
import '../services/fog/fog_engine.dart';
import '../services/location/location_service.dart';
import '../services/map/tile_providers.dart' show normalizeTileTemplate;
import '../services/music/music_service.dart';
import '../services/webdav/webdav_service.dart';
import '../services/sync/sync_storage.dart';
import '../services/sync/onedrive_service.dart';
import '../services/sync/webdav_sync_storage.dart';
import '../services/vault/config_sync_controller.dart';
import '../services/imghost/upload_queue.dart';
import '../services/backup/backup_service.dart';
import '../services/geo/coord_converter.dart';
import '../services/geo/geocoding_service.dart';
import '../services/geo/learned_regions.dart';
import '../services/leaderboard/leaderboard_server.dart';
import '../services/leaderboard/leaderboard_service.dart';
import '../services/leaderboard/leaderboard_sync.dart';
import '../services/visits/visit_engine.dart';
import 'device_controller.dart' show deviceProvider;
import 'package:shared_preferences/shared_preferences.dart';

export '../services/group/group_lifecycle.dart';
export 'device_controller.dart' show deviceProvider;

final prefsStoreProvider = Provider((_) => PrefsStore());

/// Read-only "memory / 回忆" mode. ON for web (the web build is a viewer, not a
/// recorder), OFF for native. When on, recording / capture / P2P affordances
/// are hidden and the recording pipeline refuses to start at the source.
///
/// **Backdoor**: enabling debug mode disables read-only — so a developer can
/// unlock recording/editing on web by toggling debug mode (tap the version
/// label 10× on the menu screen). `&&` short-circuits on native, so this never
/// reads settings there (and stays test-safe).
final viewOnlyProvider =
    Provider<bool>((ref) => kIsWeb && !ref.watch(settingsProvider).debugMode);

final settingsProvider =
    StateNotifierProvider<SettingsNotifier, AppSettings>((ref) {
  return SettingsNotifier(ref.read(prefsStoreProvider));
});

class SettingsNotifier extends StateNotifier<AppSettings> {
  final PrefsStore store;
  SettingsNotifier(this.store) : super(const AppSettings()) {
    ready = reload();
  }

  /// 首次从磁盘读完。
  late final Future<void> ready;

  /// 读和写排成一队：先改的先存完，最后留在盘上的才是最后改的那次。
  Future<void> _queue = Future.value();

  Future<void> _then(Future<void> Function() job) {
    final done = _queue.then((_) => job());
    _queue = done.catchError((Object _) {});
    return done;
  }

  /// 正在读盘。
  Future<void>? _reading;

  /// 重新读一遍。备份和云同步是直接写进文件的，导完要叫它一声。
  Future<void> reload() {
    final done = _then(() async {
      var loaded = await store.load();
      // 组队和排行榜靠这个编号认人。
      if ((loaded.selfPeerId ?? '').isEmpty) {
        loaded = loaded.copyWith(selfPeerId: const Uuid().v4());
        await store.save(loaded, byUser: false);
      }
      if (mounted) _apply(loaded.copyWith(loaded: true));
    });
    final reading = _reading = _queue;
    reading.then((_) {
      if (_reading == reading) _reading = null;
    });
    return done;
  }

  /// 没填奥维地址时画的其实是 OSM（WGS-84），这时再按国内坐标偏移，轨迹和迷雾就会
  /// 整体错开几百米。要赶在通知监听者之前改好，他们马上就会拿新坐标系画图。
  void _apply(AppSettings next) {
    CoordConverter.ovitalUsesGcj02 =
        next.ovitalGcj02 && normalizeTileTemplate(next.ovitalTileUrl) != null;
    state = next;
  }

  /// 用户改了设置。
  Future<void> update(AppSettings Function(AppSettings) f) =>
      _change(f, byUser: true);

  /// 程序自己记下的：换了登录令牌、生成了钥匙。不算用户改过，也就不会盖掉别的设备上
  /// 用户真改过的。
  Future<void> record(AppSettings Function(AppSettings) f) =>
      _change(f, byUser: false);

  Future<void> _change(AppSettings Function(AppSettings) f,
      {required bool byUser}) async {
    // 没读完就改，会拿旧的（刚启动时是出厂默认值）当底子，把盘上的盖回去。
    while (_reading != null) {
      await _reading;
    }
    if (!mounted) return;
    _apply(f(state));
    final next = state;
    await _then(() => store.save(next, byUser: byUser));
  }
}

final dbProvider = Provider<AppDb>((ref) {
  final db = AppDb();
  ref.onDispose(() => db.close());
  return db;
});

final fogEngineProvider =
    Provider<FogEngine>((ref) => FogEngine(ref.watch(dbProvider)));

final locationServiceProvider = Provider((ref) =>
    LocationService(isGcj02: () => ref.read(deviceProvider).gpsIsGcj02));

final aiServiceProvider = Provider((ref) => AiService());

final ttsServiceProvider = Provider((ref) {
  final tts = TtsService();
  ref.onDispose(tts.dispose);
  return tts;
});

/// 地图页的 AI 旅伴。
final companionProvider = ChangeNotifierProvider((ref) => CompanionController(
      ai: ref.read(aiServiceProvider),
      settingsOf: () => ref.read(settingsProvider),
      history: ChatHistory.file('ai_companion_history.json'),
      stt: SttService(),
      tts: ref.read(ttsServiceProvider),
      geocodingOf: () => ref.read(geocodingServiceProvider),
    ));

/// AI 行程规划。
final tripBookProvider = ChangeNotifierProvider((ref) => TripBook(
      ai: ref.read(aiServiceProvider),
      settingsOf: () => ref.read(settingsProvider),
      history: ref.read(plannerHistoryProvider),
    ));

final plannerHistoryProvider = Provider((ref) => ChatHistory.prefs(
      'planner_history_v1',
      onDelete: (ids) =>
          ref.read(dbProvider).recordTombstones('planner_history', ids),
    ));

final musicServiceProvider = Provider((ref) {
  final svc = MusicService('https://music-api.gdstudio.xyz/api.php');
  ref.onDispose(svc.dispose);
  return svc;
});

final learnedRegionsProvider =
    Provider<LearnedRegionsStore>((_) => LearnedRegionsStore());

/// 从轨迹认到访。每个新地点只查一次名字。
final visitEngineProvider = Provider<VisitEngine>((ref) {
  final engine = VisitEngine(
    ref.read(dbProvider),
    lookup: (lat, lng) => ref.read(geocodingServiceProvider).lookup(lat, lng),
  );
  final sub = engine.changes
      .listen((_) => ref.read(visitsRefreshProvider.notifier).state++);
  ref.onDispose(() {
    sub.cancel();
    engine.dispose();
  });
  return engine;
});

/// Bumped whenever visits/places change (detection run, user edit) so the
/// timeline and stats pages refresh.
final visitsRefreshProvider = StateProvider<int>((ref) => 0);

/// 地图接下来要去哪儿：时间轴点了某次到访，或者刚导入的足迹（多半离现在的位置很远，不带
/// 过去就像没导入）。地图页去过一次就清掉。
final mapFocusProvider =
    StateProvider<({double lat, double lng, double zoom})?>((ref) => null);

/// Long-lived. Same shape as [uploadQueueProvider] — settings updates are
/// pushed in instead of rebuilding (cache lives on the instance).
final geocodingServiceProvider = Provider<GeocodingService>((ref) {
  final svc = GeocodingService(
      ref.read(settingsProvider), ref.read(learnedRegionsProvider));
  ref.listen<AppSettings>(settingsProvider, (_, next) => svc.updateSettings(next));
  return svc;
});

/// Long-lived. Settings updates are pushed into the queue via `updateSettings`
/// so we don't recreate it (and lose in-flight uploads) on every prefs tick.
final uploadQueueProvider = Provider<UploadQueue>((ref) {
  final q = UploadQueue(
    ref.read(dbProvider),
    ref.read(settingsProvider),
    geocoding: ref.read(geocodingServiceProvider),
    onJournalChanged: () => ref.read(journalRefreshProvider.notifier).state++,
  );
  ref.listen<AppSettings>(settingsProvider, (_, next) => q.updateSettings(next));
  ref.onDispose(q.dispose);
  return q;
});

final backupServiceProvider = Provider<BackupService>((ref) => BackupService(
      ref.read(dbProvider),
      leaderboard: ref.read(leaderboardServiceProvider),
    ));

/// 只跟着账号那三项变。每次同步完都会重读设置，跟着整份设置重建的话，下次又要重新握手、
/// 重新问一遍怎么认证，高延迟的网络上白等一两秒。
final webdavServiceProvider = Provider<WebDavService>((ref) {
  ref.watch(settingsProvider
      .select((s) => (s.webdavUrl, s.webdavUser, s.webdavPass)));
  return WebDavService()
    ..configure(ref.read(settingsProvider),
        through: kIsWeb ? Uri.base.resolve('/proxy/dav') : null);
});

/// 云同步传到哪儿，在备份页选。认不出的值（旧版 App 留下的）当作 OneDrive。
final syncStorageProvider = Provider<SyncStorage>((ref) =>
    ref.watch(settingsProvider.select((s) => s.syncBackend)) ==
            SyncBackend.webdav
        ? WebdavSyncStorage(ref.watch(webdavServiceProvider).client)
        : ref.watch(oneDriveStorageProvider));

/// App-scoped controller for the console's settings config (login / push /
/// pull). Long-lived so its session token + debounce survive navigation.
final configSyncControllerProvider = Provider<ConfigSyncController>((ref) {
  final c = ConfigSyncController(ref);
  ref.onDispose(c.dispose);
  return c;
});

final layersProvider = StreamProvider((ref) => ref.watch(dbProvider).watchLayers());

/// 选中的图层（uuid），没选过是 null。要知道往哪层写，读 [effectiveActiveLayerIdProvider]。
final activeLayerProvider =
    StateNotifierProvider<ActiveLayerNotifier, String?>(
        ActiveLayerNotifier.new);

/// 选择存在这台设备自己的键下，不进会同步的 `AppSettings`：车机录进「自驾」，手机照旧录它
/// 自己的。
class ActiveLayerNotifier extends StateNotifier<String?> {
  ActiveLayerNotifier(this._ref) : super(null) {
    ready = _load();
  }
  final Ref _ref;

  static const kActiveLayer = 'device.active_layer';

  /// 图层和上次的选择都读出来了。写轨迹之前先等它：没读完时只能当作默认图层。
  late final Future<void> ready;

  Future<void> _load() async {
    await _ref.read(layersProvider.future);
    final p = await SharedPreferences.getInstance();
    if (mounted) state ??= p.getString(kActiveLayer);
  }

  Future<void> select(TrackLayer layer) async {
    state = layer.uuid;
    final p = await SharedPreferences.getInstance();
    await p.setString(kActiveLayer, layer.uuid);
  }
}

/// 新内容记到哪个图层：选中的那层；它没了，或者藏起来了（记了也看不见），就用第一个看得见的。
final effectiveActiveLayerIdProvider = Provider<int>((ref) {
  final chosen = ref.watch(activeLayerProvider) ?? kDefaultLayerUuid;
  final layers = ref.watch(layersProvider).valueOrNull ?? const <TrackLayer>[];
  final shown = layers.where((l) => l.visible);
  final layer = shown.where((l) => l.uuid == chosen).firstOrNull ??
      shown.firstOrNull ??
      layers.firstOrNull;
  return layer?.id ?? 1;
});

/// Counter that bumps whenever fog tiles are written; used to invalidate cache.
final fogRefreshProvider = StateProvider<int>((ref) => 0);

/// Counter that bumps whenever journal entries are created, imported, edited
/// or deleted. The map listens to this to refresh its journal pins — without
/// it, entries added from another screen (the journal list's photo import, a
/// backup restore) land in the DB but the map's cached pin list goes stale
/// and they silently never appear as pins.
final journalRefreshProvider = StateProvider<int>((ref) => 0);

/// When a FOW import finishes, the centre (WGS-84) of the imported fog. The
/// map watches this and flies there so the freshly-revealed region is on
/// screen. FoW Sync data carries ONLY the fog bitmap (no GPS tracks), so the
/// only visible effect of an import is cleared fog — which is otherwise easy
/// to miss when it's far from the user's current location. Reset to null
/// after the map has moved.
final fogImportFocusProvider = StateProvider<LatLng?>((ref) => null);

/// Last position rendered as the user's "current location pin" on the map.
/// Updated by [MapScreen]'s location-stream listener (and by the debug
/// simulator). Other screens — notably the journal editor — read this so
/// "create at my current location" picks the simulated/walked position
/// instead of forcing a fresh GPS read.
final currentDisplayPositionProvider =
    StateProvider<({double lat, double lng})?>((ref) => null);

/// Singleton — loaded once on first read; subsequent reads share the same
/// in-memory map of entries.
final leaderboardServiceProvider = Provider<LeaderboardService>((ref) {
  final svc = LeaderboardService();
  // Fire load; UI listens via [leaderboardEntriesProvider].
  unawaited(svc.load());
  // Ensure the local device has a keypair. Generated lazily on first run
  // so a fresh install gets one without needing user interaction.
  Future.microtask(() async {
    // 没读完时看到的钥匙总是空的，会把盘上原来那把换掉：服务器和队友就认不出这台设备了。
    await ref.read(settingsProvider.notifier).ready;
    final s = ref.read(settingsProvider);
    if (s.leaderboardPrivateKey.isEmpty || s.leaderboardPublicKey.isEmpty) {
      final kp = await svc.generateKeyPair();
      ref.read(settingsProvider.notifier).record((p) => p.copyWith(
            leaderboardPrivateKey: kp.privateKey,
            leaderboardPublicKey: kp.publicKey,
          ));
    }
  });
  return svc;
});

/// 组队时和队友交换排行榜成绩。
final leaderboardSyncProvider = Provider<LeaderboardSync>((ref) {
  final svc = ref.watch(leaderboardServiceProvider);
  final sync = LeaderboardSync(svc);
  ref.onDispose(sync.detach);
  return sync;
});

/// 排行榜服务器，填了地址才用得上。
final leaderboardServerProvider = Provider<LeaderboardServer>(
    (ref) => LeaderboardServer(ref.watch(leaderboardServiceProvider)));

/// Watchable stream of the merged leaderboard, for UI.
final leaderboardEntriesProvider = StreamProvider((ref) {
  final svc = ref.watch(leaderboardServiceProvider);
  return svc.watch;
});
