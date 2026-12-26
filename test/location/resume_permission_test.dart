import 'dart:async';
import 'dart:io';

import 'package:drift/native.dart';
import 'package:explore_journal/app/providers.dart';
import 'package:explore_journal/app/recording_controller.dart';
import 'package:explore_journal/data/db/database.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart' show AppLifecycleState;
import 'package:flutter_foreground_task/flutter_foreground_task.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

/// 接着上一段录之前先看定位权限。录着的时候把权限收回，系统会把应用一起杀掉，标志位还留着；
/// Android 14 起没有权限就起服务会当场崩，不看的话应用从此一打开就崩。
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  final tmp = Directory.systemTemp.createTempSync('ej_resume_');
  tearDownAll(() => tmp.deleteSync(recursive: true));
  const flag = 'com.pravera.flutter_foreground_task.prefs.recording_active';
  const denied = 0, whileInUse = 2;

  late AppDb db;
  late ProviderContainer container;
  late int permission;

  /// Android 12 起可以只给大概位置；再问一次时用户答不答应改成确切的。
  late bool precise, willBePrecise;
  late bool running, mayNotify;

  /// 用户在定位弹窗上选了什么；没选之前一直等着。
  late Completer<int> answer;
  late List<String> calls;
  int count(String method) => calls.where((c) => c == method).length;

  setUp(() {
    SharedPreferences.setMockInitialValues({flag: true});
    permission = denied;
    precise = willBePrecise = true;
    running = false;
    mayNotify = true;
    answer = Completer();
    calls = [];
    final channels = <String, Future<Object?> Function(MethodCall)>{
      'flutter_foreground_task/methods': (c) async {
        switch (c.method) {
          case 'isRunningService':
            return running;
          case 'checkNotificationPermission':
            return mayNotify ? 0 : 1;
          case 'requestNotificationPermission':
            return 1;
          case 'startService':
            // 真机上没有权限时这一步不是报错，是整个应用没了。
            expect(permission, isNot(denied), reason: '没有定位权限就起了服务');
            await Future<void>.delayed(const Duration(milliseconds: 30));
            running = true;
          case 'stopService':
            running = false;
        }
        return null;
      },
      'flutter.baseflow.com/geolocator': (c) async {
        switch (c.method) {
          case 'checkPermission':
            return permission;
          case 'requestPermission':
            // 插件只记得最后来问的那个，前面的再也等不到回话。
            final turn = count('requestPermission');
            permission = await answer.future;
            if (turn != count('requestPermission')) {
              await Completer<void>().future;
            }
            return permission;
          case 'getLocationAccuracy':
            return precise ? 1 : 0;
          case 'isLocationServiceEnabled':
            return true;
        }
        return null;
      },
      'flutter.baseflow.com/permissions/methods': (c) async {
        if (c.method != 'requestPermissions') return 0;
        precise = willBePrecise;
        return {for (final p in c.arguments as List) p as int: precise ? 1 : 0};
      },
      'plugins.flutter.io/path_provider': (_) async => tmp.path,
    };
    final m = TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    channels.forEach((name, handler) =>
        m.setMockMethodCallHandler(MethodChannel(name), (call) {
          calls.add(call.method);
          return handler(call);
        }));
    FlutterForegroundTask.initCommunicationPort();
    db = AppDb.forTesting(NativeDatabase.memory());
    container = ProviderContainer(overrides: [dbProvider.overrideWithValue(db)]);
  });

  tearDown(() async {
    await container.read(recordingControllerProvider).stop();
    container.dispose();
    await db.close();
  });

  Future<void> asked() async {
    for (var i = 0; i < 200 && count('requestPermission') == 0; i++) {
      await Future<void>.delayed(const Duration(milliseconds: 5));
    }
    expect(count('requestPermission'), 1);
  }

  void appears(AppLifecycleState s) =>
      TestWidgetsFlutterBinding.instance.handleAppLifecycleStateChanged(s);

  bool recording() => container.read(recordingActiveProvider);
  Future<bool?> flagged() async =>
      (await SharedPreferences.getInstance()).getBool(flag);

  test('打开应用：问一次，给了就接着录', () async {
    final c = container.read(recordingControllerProvider);
    final opening = c.resumeIfRecording();
    await asked();
    expect(count('startService'), 0);

    // 地图这时也要定位，和它共用这一个弹窗，不会因为撞上而当成没给。
    final map = container.read(locationServiceProvider).ensurePermission();
    // 弹窗一关，系统又告诉应用「回到前台了」。
    answer.complete(whileInUse);
    final resumed = c.resumeIfRecording(ask: false);
    await Future.wait([opening, resumed]);

    expect(await map, isTrue);
    expect(recording(), isTrue);
    expect(count('requestPermission'), 1);
    expect(count('startService'), 1);
  });

  test('打开应用：问了还是不给，这一段就结束，下次不再问', () async {
    final c = container.read(recordingControllerProvider);
    final opening = c.resumeIfRecording();
    await asked();
    answer.complete(denied);
    await opening;

    expect(recording(), isFalse);
    expect(count('startService'), 0);
    expect(await flagged(), isFalse);

    calls.clear();
    await c.resumeIfRecording();
    expect(count('requestPermission'), 0);
  });

  test('弹窗被系统收走，没有回话：回到前台就算没给，再点还能问', () async {
    final loc = container.read(locationServiceProvider);
    final c = container.read(recordingControllerProvider);
    final start = c.start();
    await asked();
    appears(AppLifecycleState.inactive);
    appears(AppLifecycleState.resumed);
    expect(await start.timeout(const Duration(seconds: 4)), '定位权限被拒绝');
    expect(loc.openSettings, isNull, reason: '还问得出来，用不着去设置页');

    calls.clear();
    answer = Completer()..complete(whileInUse);
    expect(await c.start(), isNull);
    expect(count('requestPermission'), 1);
    expect(recording(), isTrue);
  });

  test('刚打开应用，「回到前台」比请求晚到：弹窗还开着，接着等', () async {
    final c = container.read(recordingControllerProvider);
    appears(AppLifecycleState.inactive);
    final opening = c.resumeIfRecording();
    await asked();
    appears(AppLifecycleState.resumed);
    appears(AppLifecycleState.inactive); // 弹窗开出来了
    await Future<void>.delayed(const Duration(milliseconds: 2500));
    expect(await flagged(), isTrue, reason: '用户还没回答，不能当成不给');

    answer.complete(whileInUse);
    appears(AppLifecycleState.resumed);
    await opening;
    expect(recording(), isTrue);
  });

  test('只给了大概位置：再问一次，改成确切的才开始记', () async {
    permission = whileInUse;
    precise = willBePrecise = false;
    final c = container.read(recordingControllerProvider);
    expect(await c.start(), contains('大概位置'));
    expect(container.read(locationServiceProvider).openSettings, isNotNull);
    expect(count('requestPermissions'), 1);
    expect(recording(), isFalse);
    expect(count('startService'), 0);

    willBePrecise = true;
    expect(await c.start(), isNull);
    expect(recording(), isTrue);
  });

  test('录着的时候改成大概位置：回到前台不弹窗，下次打开才问', () async {
    permission = whileInUse;
    precise = willBePrecise = false;
    final c = container.read(recordingControllerProvider);
    await c.resumeIfRecording(ask: false);
    expect(count('requestPermissions'), 0);
    expect(await flagged(), isTrue);

    await c.resumeIfRecording();
    expect(count('requestPermissions'), 1);
    expect(recording(), isFalse);
    expect(await flagged(), isFalse);
  });

  test('回到前台：不弹窗，留着下次打开再问', () async {
    await container
        .read(recordingControllerProvider)
        .resumeIfRecording(ask: false);

    expect(recording(), isFalse);
    expect(count('requestPermission'), 0);
    expect(count('startService'), 0);
    expect(await flagged(), isTrue);
  });

  test('不是用户自己要的定位：没给权限就算了，不弹窗', () async {
    final loc = container.read(locationServiceProvider);
    expect(await loc.currentOnce(ask: false), isNull);
    expect(count('requestPermission'), 0);

    answer.complete(denied);
    expect(await loc.currentOnce(), isNull);
    expect(count('requestPermission'), 1);
  });

  test('接着录时不弹通知权限，用户自己点开始才问', () async {
    permission = whileInUse;
    mayNotify = false;
    final c = container.read(recordingControllerProvider);
    await c.resumeIfRecording();
    expect(recording(), isTrue);
    expect(count('requestNotificationPermission'), 0);

    await c.stop();
    expect(await c.start(), isNull);
    expect(count('requestNotificationPermission'), 1);
    expect(count('requestIgnoreBatteryOptimization'), 0);
  });
}
