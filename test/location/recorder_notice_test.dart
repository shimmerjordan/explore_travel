import 'dart:io';

import 'package:explore_journal/services/location/background_task.dart';
import 'package:explore_journal/services/location/recorder_log.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

/// 录制服务那条通知：记不了的时候要如实说，不能还写着「正在记录」；上面的「停止记录」
/// 真的停得下来。
///
/// 服务跑在后台，这里替插件的后台通道发消息，走的是真代码。
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final messenger =
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
  final tmp = Directory.systemTemp.createTempSync('ej_notice_');
  tearDownAll(() => tmp.deleteSync(recursive: true));

  const gps = EventChannel('explorejournal/gps');
  const phone = EventChannel('flutter.baseflow.com/geolocator_updates');

  /// 通知上现在写着什么，没更新过是空。
  (String, String)? notice;

  /// 服务和原生那边收到了哪些调用。
  final calls = <String>[];
  var running = true, precise = true;

  /// 定位来源这一次怎么答复。
  late void Function(MockStreamHandlerEventSink sink) answer;
  MockStreamHandlerEventSink? source;

  /// 收定位、重新订阅、写日志都是异步的。
  Future<void> settle() =>
      Future<void>.delayed(const Duration(milliseconds: 50));

  Future<void> service(String method, [Object? args]) async {
    await messenger.handlePlatformMessage(
        'flutter_foreground_task/background',
        const StandardMethodCodec().encodeMethodCall(MethodCall(method, args)),
        (_) {});
    await settle();
  }

  Future<void> says(Map<String, Object?> event) {
    source!.success(event);
    return settle();
  }

  setUp(() {
    notice = null;
    source = null;
    calls.clear();
    running = precise = true;
    final methods = <String, Object? Function(MethodCall)>{
      'flutter_foreground_task/methods': (c) {
        calls.add(c.method);
        if (c.method == 'stopService') running = false;
        if (c.method == 'isRunningService') return running;
        if (c.method != 'updateService') return null;
        final a = c.arguments as Map;
        notice = (
          a['notificationContentTitle'] as String,
          a['notificationContentText'] as String
        );
        return null;
      },
      'flutter_foreground_task/background': (_) => null,
      'explorejournal/device': (c) {
        calls.add(c.method);
        return null;
      },
      'flutter.baseflow.com/geolocator': (c) =>
          c.method == 'getLocationAccuracy' ? (precise ? 1 : 0) : null,
      'plugins.flutter.io/path_provider': (_) => tmp.path,
    };
    methods.forEach((name, handler) => messenger.setMockMethodCallHandler(
        MethodChannel(name), (call) async => handler(call)));
    for (final channel in [gps, phone]) {
      messenger.setMockStreamHandler(
          channel,
          MockStreamHandler.inline(onListen: (_, sink) {
            source = sink;
            answer(sink);
          }));
    }
  });

  // 定位插件记着上一路，不关掉下一个用例就接着用它。
  tearDown(() => service('onDestroy', false));

  Future<void> start({required bool car}) async {
    SharedPreferences.setMockInitialValues({
      'device.car': car,
      'com.pravera.flutter_foreground_task.prefs.recording_active': true,
    });
    backgroundCallback();
    await service('onStart', 1);
  }

  const normal = 'Explore Journal 正在记录', stopped = '轨迹没有在记了';
  Map<String, Object?> fix() {
    final now = DateTime.now().millisecondsSinceEpoch;
    return {
      'lat': 30.0,
      'lng': 104.0,
      'timeMs': now,
      'elapsedMs': 100000,
      'systemBootMs': now - 100000,
      'accuracy': 5.0,
    };
  }

  test('车机没有定位权限：说没在记；权限给回来，下次心跳就接着记', () async {
    answer = (sink) => sink.error(code: 'permission', message: '没有定位权限');
    await start(car: true);
    for (var i = 0; i < 3; i++) {
      await service('onRepeatEvent');
      expect(notice, (stopped, '没有定位权限，点开应用重新允许'));
    }
    final log = await RecorderLog.read();
    expect(log.where((l) => l.contains('记不了了')), hasLength(1),
        reason: '每次心跳都重试，没变的不能反复写，会把别的冲掉');

    answer = (_) {};
    await service('onRepeatEvent');
    await says(fix());
    await service('onRepeatEvent');
    expect(notice!.$1, normal, reason: '不能等到下一分钟才改');
    expect((await RecorderLog.read()).take(2),
        [contains('又能记了'), contains('首次定位')]);
  });

  test('车机的系统定位开关关着：说清楚，打开就改回来', () async {
    answer = (_) {};
    await start(car: true);
    await service('onRepeatEvent');
    expect(notice!.$1, normal);

    await says({'on': false});
    await service('onRepeatEvent');
    expect(notice, (stopped, '系统的定位开关关着，打开就接着记'));

    await says({'on': true});
    await service('onRepeatEvent');
    expect(notice!.$1, normal);
  });

  for (final (code, why) in [
    ('PERMISSION_DENIED', '没有定位权限，点开应用重新允许'),
    ('LOCATION_SERVICES_DISABLED', '系统的定位开关关着，打开就接着记'),
  ]) {
    test('手机上也一样：$code', () async {
      answer = (sink) => sink.error(code: code);
      await start(car: false);
      await service('onRepeatEvent');
      expect(notice, (stopped, why));

      // 每次心跳都重新订阅，这回订上了。
      answer = (_) {};
      await service('onRepeatEvent');
      await service('onRepeatEvent');
      expect(notice!.$1, normal);
    });
  }

  test('手机上改成了大概位置：点照样来，也要说没在记', () async {
    precise = false;
    answer = (_) {};
    await start(car: false);
    await service('onRepeatEvent');
    expect(notice, (stopped, '只给了大概位置，画不出轨迹。点开应用，改成确切的'));
  });

  test('点「停止记录」：停下服务，这次用车不再自动开始', () async {
    answer = (_) {};
    await start(car: true);
    await service('onNotificationButtonPressed', kStopRecordingButtonId);
    expect(calls, containsAllInOrder(['markStopped', 'stopService']));
    final prefs = await SharedPreferences.getInstance();
    expect(
        prefs.getBool(
            'com.pravera.flutter_foreground_task.prefs.recording_active'),
        isFalse,
        reason: '进程随后被杀，下次打开也不该误接着记');
  });
}
