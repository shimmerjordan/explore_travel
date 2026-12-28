import 'dart:async';
import 'dart:math' as math;
import 'dart:ui';
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter_localizations/flutter_localizations.dart';
import 'package:flutter_quill/flutter_quill.dart' as quill;
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';
import 'ui/home/home_screen.dart';
import 'ui/map/map_screen.dart';
import 'ui/globe/globe_screen.dart';
import 'ui/layers/layers_screen.dart';
import 'ui/settings/settings_screen.dart';
import 'ui/settings/ai_settings_screen.dart';
import 'ui/settings/update_prompt.dart';
import 'ui/settings/update_screen.dart';
import 'ui/settings/storage_screen.dart';
import 'ui/journal/journal_screen.dart';
import 'ui/playback/playback_screen.dart';
import 'ui/explore/explore_screen.dart';
import 'ui/timeline/timeline_screen.dart';
import 'ui/ai_planner/ai_planner_screen.dart';
import 'ui/group/group_screen.dart';
import 'ui/music/music_screen.dart';
import 'ui/backup/backup_screen.dart';
import 'ui/imghost/imghost_settings_screen.dart';
import 'ui/leaderboard/leaderboard_screen.dart';
import 'ui/about/about_screen.dart';
import 'ui/permissions/permissions_screen.dart';
import 'app/startup_maintenance.dart'
    show runStartupDbMaintenance, thinLegacyFog;
import 'app/device_controller.dart';
import 'app/providers.dart'
    show groupLifecycleProvider, dbProvider, fogRefreshProvider,
        visitEngineProvider, settingsProvider, updateProvider,
        uploadQueueProvider;
import 'services/device/device_bridge.dart';
import 'services/device/device_profile.dart';
import 'services/device/app_update.dart'
    show AppRelease, UpdateState, UpdateStep;
import 'services/fog/fow_link.dart' show fowLinkServiceProvider;
import 'services/map/tile_loader.dart' show tileLoader;
import 'services/vault/auth_controller.dart';
import 'ui/auth/login_screen.dart';
import 'services/debug/error_log.dart';
import 'services/debug/log_buffer.dart';
import 'ui/debug/debug_screen.dart';
import 'main_native.dart' if (dart.library.js_interop) 'main_web.dart'
    as platform;
import 'ui/common/adaptive.dart';
import 'ui/common/app_theme.dart';
import 'ui/link/link_gate.dart';

/// [args] 在安卓上带着这台设备的情况，见 [DeviceProfile.parse]。
Future<void> main([List<String> args = const []]) async {
  WidgetsFlutterBinding.ensureInitialized();
  final (:profile, :nativeCar) = DeviceProfile.parse(args);
  // The base map's tile pyramid lives in the image cache; the 100 MB default
  // thrashes during pinch-zoom and every eviction is a re-decode flash. Modern
  // phones can afford a bigger working set. (The fog layer keeps its own tiles
  // with its own cap, see FogTileLayer.)
  PaintingBinding.instance.imageCache.maximumSizeBytes = 192 << 20;
  // The ENTRY cap (default 1000) is the one that actually bit: map tiles and
  // pin thumbnails evicted each other by count long before the byte budget.
  PaintingBinding.instance.imageCache.maximumSize = 4000;
  // Capture every debugPrint into an in-memory ring so the debug log viewer
  // can show them. Debug builds always; release builds only while the hidden
  // debug mode is on (toggled below, once settings have loaded).
  if (kDebugMode) LogBuffer.install();

  // Catch every unhandled error with full stack trace — without this, Flutter
  // collapses repeated exceptions into "Another exception was thrown" with
  // no detail.
  FlutterError.onError = (details) {
    final lib = details.library ?? '';
    final ex = details.exceptionAsString();
    // Image-decode failures (a broken/unsupported image, common on web for
    // missing or cross-origin sources) are non-fatal — each Image handles them
    // via errorBuilder. Don't dump a full stack per occurrence; it floods the
    // console without telling us anything actionable.
    if (lib.contains('image resource') ||
        ex.contains('EncodingError') ||
        ex.contains('cannot be decoded')) {
      debugPrint('[image] decode failed (non-fatal): $ex');
      return;
    }
    FlutterError.dumpErrorToConsole(details);
    debugPrint('=== FLUTTER ERROR ===');
    debugPrint('library: ${details.library}');
    debugPrint('context: ${details.context}');
    debugPrint('exception: ${details.exceptionAsString()}');
    debugPrint('stack:\n${details.stack}');
    if (!kIsWeb) ErrorLog.add(details.exception, details.stack);
  };
  PlatformDispatcher.instance.onError = (error, stack) {
    debugPrint('=== UNCAUGHT ERROR ===\n$error\n$stack');
    if (!kIsWeb) ErrorLog.add(error, stack);
    return true;
  };
  // Replace the default grey-on-grey ErrorWidget with one that shows the
  // exception text inline — both in debug and release builds. Anything that
  // throws during build (e.g. a misbehaving Quill embed) now leaves a
  // breadcrumb on screen and a copy in the console instead of a blank red
  // rectangle that says only "Assertion failed".
  ErrorWidget.builder = (FlutterErrorDetails details) {
    debugPrint('=== ErrorWidget triggered ===');
    debugPrint(details.exceptionAsString());
    debugPrint('${details.stack}');
    return Material(
      color: const Color(0x33FF0000),
      child: SingleChildScrollView(
        padding: const EdgeInsets.all(8),
        child: Text(
          '⚠️ 组件渲染出错：\n${details.exceptionAsString()}\n\n'
          '${details.stack ?? ''}',
          style: const TextStyle(
              color: Color(0xFFFFEB3B),
              fontSize: 11,
              fontFamily: 'monospace'),
        ),
      ),
    );
  };

  platform.initPlatform(car: profile.isCar);
  if (profile.isCar != nativeCar && profile.relaunchedTo == null) {
    // 在车机上第一次打开：原生这一侧还按手机的大小起的界面。记下结论，重建一次就对了。
    // 只试这一回，不成也照常打开，字小总比白屏强。
    try {
      await DeviceNotifier.saveCar(profile.isCar);
      if (await DeviceBridge.relaunch('/')) return;
    } catch (e) {
      debugPrint('[Device] first-run relaunch failed: $e');
    }
  }
  runApp(ProviderScope(
    overrides: [
      deviceProvider.overrideWith((ref) => DeviceNotifier(ref, profile)),
    ],
    child: const ExploreJournalApp(),
  ));
}

class ExploreJournalApp extends ConsumerStatefulWidget {
  const ExploreJournalApp({super.key});

  @override
  ConsumerState<ExploreJournalApp> createState() => _ExploreJournalAppState();
}

class _ExploreJournalAppState extends ConsumerState<ExploreJournalApp> {
  // Built ONCE (late final) so router rebuilds never drop the navigation stack.
  late final GoRouter _router = _makeRouter();

  /// 不属于哪一页的提示（启动时的后台整理）从这里弹。
  final _messenger = GlobalKey<ScaffoldMessengerState>();

  /// 更新弹窗压在所有页面之上，挂根导航。
  final _navKey = GlobalKey<NavigatorState>();

  @override
  void initState() {
    super.initState();
    // Resolve the initial auth state (web gate) AFTER the first frame —
    // restore() flips the AuthController (a refreshListenable), and notifying
    // a listenable during the initial build would dirty the tree mid-build.
    // Release builds: the in-memory log ring follows the hidden debug switch.
    ref.listenManual<bool>(
      settingsProvider.select((s) => s.debugMode),
      (_, on) {
        if (kDebugMode) return;
        on ? LogBuffer.install() : LogBuffer.uninstall();
      },
      fireImmediately: true,
    );
    WidgetsBinding.instance.addPostFrameCallback((_) {
      ref.read(authControllerProvider).restore();
      if (ref.read(deviceProvider).relaunchedTo case final to? when to != '/') {
        _router.push(to);
      }
      // Self-heal a layer-less DB + log the row-count probe (see
      // runStartupDbMaintenance). Recreating an orphaned layer flips the
      // watchLayers() stream, so the map/trail/journal re-render on their own.
      final db = ref.read(dbProvider);
      runStartupDbMaintenance(db,
              probe: kDebugMode || ref.read(settingsProvider).debugMode)
          .then((_) => thinLegacyFog(db))
          .then((note) {
        if (note == null || !mounted) return;
        ref.read(fogRefreshProvider.notifier).state++;
        _messenger.currentState?.showSnackBar(SnackBar(content: Text(note)));
      });
      // 等地图先画完再开始认到访；网页版只展示，不认。用能取消的 Timer（不用
      // Future.delayed），应用拆掉时（部件测试会）不留尾巴。
      if (!kIsWeb) {
        _visitKick = Timer(const Duration(seconds: 8), () {
          if (mounted) ref.read(visitEngineProvider).start();
        });
        _syncFogSoon();
        _resumed = AppLifecycleListener(onResume: _syncFogSoon);
      }
      if (!kIsWeb && ref.read(deviceProvider).facts.sdk > 0) {
        // 开屏更新提示：一次运行最多弹一回；上次装好更新后的第一次打开报一声。
        final updater = ref.read(updateProvider.notifier);
        ref.listenManual(updateProvider, (_, s) => _offerUpdate(s));
        updater.ready.then((_) {
          if (updater.justUpdated case final v? when mounted) {
            _messenger.currentState
                ?.showSnackBar(SnackBar(content: Text('已更新到 $v')));
          }
        });
        _link = LinkGate(ref, _navKey, _messenger);
      }
    });
  }

  Timer? _visitKick;

  /// 打开应用、从后台回来，过一会儿与世界迷雾对一次（设置里开了才有动作），没传完的手账
  /// 照片也接着传，整理一次底图缓存，并自动检查新版本（冷启动每次都查，从后台回来隔够
  /// 六个钟头才再查）。等一等是让地图先画完、网络先连上。
  void _syncFogSoon() {
    _fogSync?.cancel();
    _fogSync = Timer(const Duration(seconds: 15), () {
      ref.read(fowLinkServiceProvider).autoSync();
      ref.read(uploadQueueProvider).resume();
      unawaited(tileLoader.store?.tidy());
      if (ref.read(deviceProvider).facts.sdk > 0) {
        ref.read(updateProvider.notifier).checkAuto(resumed: _coldDone);
      }
      _coldDone = true;
    });
  }

  LinkGate? _link;

  bool _coldDone = false;
  bool _prompted = false;
  AppRelease? _handed;

  /// 发现新版本（或上次下好还没装的）弹一次窗。点过「忽略此版本」的那版不弹；
  /// 「下次再说」管到这次运行为止，下次打开还会问。
  ///
  /// 手机送过来的另算：收完才问，每送一次都问，人正等着装。
  void _offerUpdate(UpdateState s) {
    if (!s.hasNew) return;
    final handed = !s.package!.url.hasScheme;
    if (handed) {
      if (s.step != UpdateStep.ready || identical(_handed, s.release)) return;
      _handed = s.release;
    } else {
      if (_prompted) return;
      _prompted = true;
    }
    () async {
      final updater = ref.read(updateProvider.notifier);
      if (!handed && await updater.isSkipped()) return;
      final now = ref.read(updateProvider);
      final context = _navKey.currentContext;
      if (!now.hasNew || context == null || !context.mounted) return;
      await showUpdatePrompt(context, now,
          onGo: () => _navKey.currentState?.push(MaterialPageRoute<void>(
              builder: (_) => const UpdateScreen(autoStart: true))),
          onSkip: updater.skipVersion);
    }();
  }

  Timer? _fogSync;
  AppLifecycleListener? _resumed;

  @override
  void dispose() {
    _visitKick?.cancel();
    _fogSync?.cancel();
    _resumed?.dispose();
    _link?.dispose();
    super.dispose();
  }

  GoRouter _makeRouter() => GoRouter(
    navigatorKey: _navKey,
    // Re-evaluate the redirect whenever auth state flips (login / logout).
    refreshListenable: ref.read(authControllerProvider),
    // 地图页靠它感知「有整页路由压在自己上面」，好把 GPS 流停掉（MapScreen
    // 是常驻首页，push 出去时并不会 dispose）。
    observers: [mapRouteObserver],
    redirect: (context, state) {
      if (!kIsWeb) return null; // native is never gated
      // The whole policy lives in webAuthRedirect (unit-tested there): deny
      // while resolving, and carry the intercepted location through login.
      return webAuthRedirect(
          status: ref.read(authStateProvider).status, uri: state.uri);
    },
    routes: [
      GoRoute(path: '/login', builder: (_, __) => const LoginScreen()),
      // Where `unknown` parks: nothing to query, nothing to render, nothing to
      // flash. It is unreachable once auth resolves.
      GoRoute(path: '/splash', builder: (_, __) => const _AuthSplash()),
      GoRoute(path: '/', builder: (_, __) => const MapScreen()),
      GoRoute(path: '/globe', builder: (_, __) => const GlobeScreen()),
      GoRoute(path: '/menu', builder: (_, __) => const HomeScreen()),
      GoRoute(path: '/layers', builder: (_, __) => const LayersScreen()),
      GoRoute(path: '/settings', builder: (_, __) => const SettingsScreen()),
      GoRoute(
          path: '/settings/ai',
          builder: (_, __) => const AiSettingsScreen()),
      GoRoute(
          path: '/settings/storage',
          builder: (_, __) => const StorageScreen()),
      GoRoute(path: '/journal', builder: (_, __) => const JournalScreen()),
      GoRoute(path: '/playback', builder: (_, __) => const PlaybackScreen()),
      GoRoute(path: '/explore', builder: (_, __) => const ExploreScreen()),
      GoRoute(path: '/timeline', builder: (_, __) => const TimelineScreen()),
      GoRoute(path: '/ai', builder: (_, __) => const AiPlannerScreen()),
      GoRoute(path: '/group', builder: (_, __) => const GroupScreen()),
      GoRoute(path: '/music', builder: (_, __) => const MusicScreen()),
      GoRoute(path: '/backup', builder: (_, __) => const BackupScreen()),
      GoRoute(
          path: '/imghost',
          builder: (_, __) => const ImgHostSettingsScreen()),
      GoRoute(path: '/debug', builder: (_, __) => const DebugScreen()),
      GoRoute(
          path: '/leaderboard',
          builder: (_, __) => const LeaderboardScreen()),
      GoRoute(path: '/about', builder: (_, __) => const AboutScreen()),
      GoRoute(
          path: '/permissions',
          builder: (_, __) => const PermissionsScreen()),
    ],
  );

  ThemeMode get _themeMode =>
      switch (ref.watch(settingsProvider.select((s) => s.themePref))) {
        'light' => ThemeMode.light,
        'system' => ThemeMode.system,
        _ => ThemeMode.dark,
      };

  @override
  Widget build(BuildContext context) {
    // Eagerly instantiate so it begins reacting to settings on launch.
    ref.read(groupLifecycleProvider);
    return kIsWeb
        ? MaterialApp.router(
            title: 'Explore Journal',
            scaffoldMessengerKey: _messenger,
            theme: lightAppTheme,
            darkTheme: darkAppTheme,
            themeMode: _themeMode,
            routerConfig: _router,
            localizationsDelegates: _localizationsDelegates,
            supportedLocales: _supportedLocales,
            builder: (_, child) =>
                CompactSnackBars(child: _withSecurityNotices(child)),
          )
        : _buildWithForegroundTask(context);
  }

  /// Standing security notices above every route.
  ///
  ///  * A console still on `admin/admin` is one open port away from being
  ///    someone else's, and changing the password is what makes that one go
  ///    away — so it can't be dismissed.
  ///  * A logout the server never confirmed leaves a live session (and a live
  ///    `ej_session` cookie) behind; on a shared browser the user needs to
  ///    know that "back at the login page" wasn't the whole story.
  ///
  /// Both ride the router's `builder:`, not the login screen — the router
  /// leaves that the instant login succeeds, so anything drawn there would
  /// flash past unread. See [defaultPasswordWarningProvider] for why this is
  /// wired on web only today.
  Widget _withSecurityNotices(Widget? child) {
    final body = child ?? const SizedBox.shrink();
    final bars = <Widget>[
      if (ref.watch(defaultPasswordWarningProvider))
        _noticeBar('仍在使用默认密码 admin/admin，请尽快修改'),
      if (ref.watch(logoutNoticeProvider) case final t?) _noticeBar(t),
    ];
    if (bars.isEmpty) return body;
    return Column(
      children: [
        // ONE SafeArea for the whole stack — each bar adding its own would
        // inset the status bar height per bar.
        SafeArea(bottom: false, child: Column(children: bars)),
        // The bars eat real height and real top inset. Without rewriting the
        // MediaQuery, everything below is told it has the FULL window height
        // (~37px more than it got) and still has an unconsumed status-bar
        // inset — which is how the companion card, sized as
        // `size.height - padding.top - 56 - 136`, ran off the bottom of a
        // narrow window.
        Expanded(child: ShrunkMediaQuery(child: body)),
      ],
    );
  }

  Widget _noticeBar(String text) => Material(
        color: const Color(0xFF8C1D18),
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
          child: Row(
            children: [
              const Icon(Icons.warning_amber_rounded,
                  size: 18, color: Colors.white),
              const SizedBox(width: 8),
              Expanded(
                child: Text(
                  text,
                  style: const TextStyle(color: Colors.white, fontSize: 13),
                ),
              ),
            ],
          ),
        ),
      );

  // NOTE (deliberate gap): the native shell's `builder:` only scales text and
  // never calls `_withSecurityNotices` — `defaultPasswordWarningProvider` and
  // `logoutNoticeProvider` are set by AuthController there and silently not
  // rendered. That is only acceptable while the native login screen is
  // unreachable (no entry point exists yet). When that entry point lands, wrap
  // the builder's `child` in `_withSecurityNotices` — that is the whole fix.
  Widget _buildWithForegroundTask(BuildContext context) {
    final textScale = ref.watch(deviceProvider.select((d) => d.textScale));
    return platform.wrapWithForegroundTask(
      child: MaterialApp.router(
        title: 'Explore Journal',
        scaffoldMessengerKey: _messenger,
        theme: lightAppTheme,
        darkTheme: darkAppTheme,
        themeMode: _themeMode,
        routerConfig: _router,
        localizationsDelegates: _localizationsDelegates,
        supportedLocales: _supportedLocales,
        builder: (context, child) {
          final page = CompactSnackBars(child: child!);
          if (textScale == 1) return page;
          final scale = MediaQuery.textScalerOf(context).scale(1) * textScale;
          return MediaQuery(
            data: MediaQuery.of(context)
                .copyWith(textScaler: TextScaler.linear(scale)),
            child: page,
          );
        },
      ),
    );
  }

  // flutter_quill 11.x crashes its toolbar buttons when its Localizations
  // delegate isn't registered. Bundle quill's delegate alongside the
  // standard Material / widget / Cupertino ones.
  static const _localizationsDelegates = <LocalizationsDelegate<Object>>[
    quill.FlutterQuillLocalizations.delegate,
    GlobalMaterialLocalizations.delegate,
    GlobalWidgetsLocalizations.delegate,
    GlobalCupertinoLocalizations.delegate,
  ];
  /// 只有中文：界面文字全是中文，系统是别的语言时，日历和返回键也别冒出英文来。
  static const _supportedLocales = [Locale('zh', 'CN')];

}

/// Re-states the `MediaQuery` to match the box the child was actually given.
///
/// `MaterialApp.builder` can shrink the Navigator (we put notice bars above it)
/// but it cannot shrink `MediaQuery`: the child keeps reading the full window
/// height and the full `padding.top`, even though the bar above already ate
/// both. Anything doing its own arithmetic off `size.height` / `padding.top` —
/// e.g. the map's companion card — then overflows by exactly the bar's height.
///
/// Public so a widget test can pin the rewrite without pumping the whole app.
class ShrunkMediaQuery extends StatelessWidget {
  final Widget child;
  const ShrunkMediaQuery({super.key, required this.child});

  @override
  Widget build(BuildContext context) => LayoutBuilder(
        builder: (ctx, c) {
          final mq = MediaQuery.of(ctx);
          if (!c.hasBoundedHeight) return child;
          // What the bars above consumed, top padding included (they wrap
          // themselves in the SafeArea, so the child needs none of it left).
          final eaten = math.max(0.0, mq.size.height - c.maxHeight);
          if (eaten == 0) return child;
          double inset(double v) => math.max(0.0, v - eaten);
          return MediaQuery(
            data: mq.copyWith(
              size: Size(mq.size.width, c.maxHeight),
              padding: mq.padding.copyWith(top: inset(mq.padding.top)),
              viewPadding:
                  mq.viewPadding.copyWith(top: inset(mq.viewPadding.top)),
            ),
            child: child,
          );
        },
      );
}

/// Shown while the web gate is still deciding. Deliberately inert — no DB
/// reads, no tiles, nothing that would have to be thrown away when the answer
/// turns out to be `/login`.
class _AuthSplash extends StatelessWidget {
  const _AuthSplash();

  @override
  Widget build(BuildContext context) => const Scaffold(
        body: Center(
          child: SizedBox(
            width: 28,
            height: 28,
            child: CircularProgressIndicator(strokeWidth: 2),
          ),
        ),
      );
}
