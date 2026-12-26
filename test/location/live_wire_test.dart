import 'dart:convert';
import 'dart:io';

import 'package:drift/native.dart';
import 'package:explore_journal/app/providers.dart';
import 'package:explore_journal/app/recording_controller.dart';
import 'package:explore_journal/data/db/database.dart';
import 'package:explore_journal/services/fog/fog_cells.dart';
import 'package:explore_journal/services/fog/fog_engine.dart';
import 'package:explore_journal/services/location/background_task.dart';
import 'package:explore_journal/services/location/point_filter.dart';
import 'package:explore_journal/services/location/sample_buffer.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart' show AppLifecycleState;
import 'package:flutter_foreground_task/flutter_foreground_task.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

/// 界面这一侧和录制服务接在一起：服务发来的点、服务自己起来了，界面怎么接。
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  final tmp = Directory.systemTemp.createTempSync('ej_wire_');
  tearDownAll(() => tmp.deleteSync(recursive: true));
  final buffer = File('${tmp.path}/pending_track.jsonl');
  const flag =
      'com.pravera.flutter_foreground_task.prefs.recording_active';
  final t0 = DateTime(2026, 12, 25, 8).millisecondsSinceEpoch;
  late AppDb db;
  late ProviderContainer container;
  var serviceRunning = false;

  setUp(() {
    SharedPreferences.setMockInitialValues({});
    serviceRunning = false;
    final m = TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    final channels = <String, Object? Function(MethodCall)>{
      'flutter_foreground_task/methods': (c) => switch (c.method) {
            'isRunningService' => serviceRunning,
            'checkNotificationPermission' => 0,
            'isIgnoringBatteryOptimizations' => true,
            _ => null,
          },
      'flutter.baseflow.com/geolocator': (c) => switch (c.method) {
            'checkPermission' => 3,
            'isLocationServiceEnabled' => true,
            _ => null,
          },
      'plugins.flutter.io/path_provider': (_) => tmp.path,
    };
    channels.forEach((name, handler) => m.setMockMethodCallHandler(
        MethodChannel(name), (call) async => handler(call)));
    FlutterForegroundTask.initCommunicationPort();
    db = AppDb.forTesting(NativeDatabase.memory());
    container = ProviderContainer(overrides: [dbProvider.overrideWithValue(db)]);
  });

  tearDown(() async {
    serviceRunning = false;
    await container.read(recordingControllerProvider).stop();
    container.dispose();
    await db.close();
    if (await buffer.exists()) await buffer.delete();
  });

  Future<void> until(bool Function() done) async {
    for (var i = 0; i < 200 && !done(); i++) {
      await Future<void>.delayed(const Duration(milliseconds: 10));
    }
    expect(done(), isTrue);
  }

  Map<String, dynamic> at(int i, {double acc = 5, bool cut = false}) => {
        'lat': 30.0 + (i.isOdd ? 0.001 : 0),
        'lng': 100 + i * 0.001,
        'timeMs': t0 + i * 5000,
        'accuracy': acc,
        'uuid': 'q$i',
        if (cut) 'brk': true,
      };

  /// 存够 [points] 个点以后，点亮的正好是这几段路。
  Future<List<TrackPoint>> expectLit(
      int points, List<List<(double, double)>> runs) async {
    var stored = <TrackPoint>[];
    for (var i = 0; i < 100 && stored.length < points; i++) {
      await Future<void>.delayed(const Duration(milliseconds: 20));
      stored = await db.select(db.trackPoints).get();
    }
    expect(stored, hasLength(points));
    final want = FogCells();
    for (final run in runs) {
      FogEngine.tracePath(want, run);
    }
    expect({
      for (final t in await db.select(db.fogTiles).get())
        FogCells.keyOf(t.tileX, t.tileY): base64Encode(t.bitmap),
    }, {
      for (final e in want.blocks.entries) e.key: base64Encode(e.value),
    });
    return stored;
  }

  test('写库跟不上、实时样本排不下时：不抄近路，点亮的正好是走过的路', () async {
    serviceRunning = true;
    final c = container.read(recordingControllerProvider);
    expect(await c.start(), isNull);
    // 先往东一公里再往北一公里，每秒三十米。
    final road = [
      for (var i = 0; i <= 33; i++) (30.0, 100 + i * 0.0003),
      for (var i = 1; i <= 33; i++) (30 + i * 0.00027, 100 + 33 * 0.0003),
    ];
    Future<void> send(int i) async {
      final s = {
        'lat': road[i].$1,
        'lng': road[i].$2,
        'timeMs': t0 + i * 1000,
        'accuracy': 5.0,
        'uuid': 'p$i',
      };
      // 服务那边先落盘再发给界面。
      await SampleBuffer.append(s);
      FlutterForegroundTask.sendDataToMain(s);
    }

    // 库被别的事占住（导入、同步）时，点还一直来。
    await db.transaction(() async {
      for (var i = 0; i < 60; i++) {
        await send(i);
      }
      await Future<void>.delayed(const Duration(milliseconds: 100));
    });
    for (var i = 60; i < road.length; i++) {
      await send(i);
      await Future<void>.delayed(const Duration(milliseconds: 20));
    }
    await expectLit(road.length, [road]);
  });

  test('攒下的点里最后一个精度太差：接着来的实时点从最后画出来的那个连起', () async {
    serviceRunning = true;
    await buffer.writeAsString(
        [at(0), at(1), at(2, acc: 150)].map(jsonEncode).join('\n'));
    expect(await container.read(recordingControllerProvider).start(), isNull);
    FlutterForegroundTask.sendDataToMain(at(3));
    await expectLit(4, [
      [(30.0, 100.0), (30.001, 100.001), (30.001, 100.003)]
    ]);
  });

  test('攒下的点里最后一个带着断开、自己又差得不能用：接着来的实时点照样断开', () async {
    serviceRunning = true;
    await buffer.writeAsString([at(0), at(1), at(2, acc: 900, cut: true)]
        .map(jsonEncode)
        .join('\n'));
    expect(await container.read(recordingControllerProvider).start(), isNull);
    FlutterForegroundTask.sendDataToMain(at(3));
    final stored = await expectLit(3, [
      [(30.0, 100.0), (30.001, 100.001)],
      [(30.001, 100.003)],
    ]);
    expect(stored.last.flags & 0xFF, PointFlags.segmentStart);
  });

  /// 服务那边先落盘再发给界面。
  Future<void> send(Map<String, dynamic> s) async {
    await SampleBuffer.append(s);
    FlutterForegroundTask.sendDataToMain(s);
  }

  RecordingController recorder() => container.read(recordingControllerProvider);

  test('攒下的点里最后一个带着断开、自己画不了：隔一批也不从断开前连过来', () async {
    serviceRunning = true;
    await buffer.writeAsString([at(0), at(1), at(2, acc: 150, cut: true)]
        .map(jsonEncode)
        .join('\n'));
    expect(await recorder().start(), isNull);
    // 这个根本不能用；收它的时候往回看，不能只看见断开前那个画得了的点。
    await buffer.writeAsString(jsonEncode(at(3, acc: 900)));
    recorder().didChangeAppLifecycleState(AppLifecycleState.resumed);
    await recorder().settled;
    await send(at(4));
    await expectLit(4, [
      [(30.0, 100.0), (30.001, 100.001)],
      [(30.0, 100.004)],
    ]);
  });

  test('积压了十几分钟的一串点：随缓冲收过的，排着队的那份不再记一遍', () async {
    serviceRunning = true;
    expect(await recorder().start(), isNull);
    Map<String, dynamic> slow(int i) => {
          'lat': 30.0,
          'lng': 100 + i * 0.001,
          'timeMs': t0 + i * 300000,
          'accuracy': 5.0,
          'uuid': 's$i',
        };
    // 界面卡住时服务一直在写；一缓过来，先收文件，再轮到排着队的那几个。
    await db.transaction(() async {
      for (var i = 0; i < 8; i++) {
        await buffer.writeAsString('\n${jsonEncode(slow(i))}',
            mode: FileMode.append);
      }
      recorder().didChangeAppLifecycleState(AppLifecycleState.resumed);
      for (var i = 0; i < 8; i++) {
        FlutterForegroundTask.sendDataToMain(slow(i));
      }
      await Future<void>.delayed(const Duration(milliseconds: 50));
    });
    await recorder().settled;
    await send(slow(8));
    await expectLit(9, [
      [(30.0, 100.0), (30.0, 100.008)]
    ]);
  });

  test('界面重建时缓冲正好是空的：接着库里最后那个点画', () async {
    serviceRunning = true;
    expect(await recorder().start(), isNull);
    await send(at(0));
    await send(at(1));
    await Future<void>.delayed(const Duration(milliseconds: 100));
    recorder().didChangeAppLifecycleState(AppLifecycleState.resumed);
    await recorder().settled;
    expect(await buffer.exists(), isFalse);

    container.dispose();
    container = ProviderContainer(overrides: [dbProvider.overrideWithValue(db)]);
    await (await SharedPreferences.getInstance()).setBool(flag, true);
    await recorder().resumeIfRecording();
    await send(at(2));
    await expectLit(3, [
      [(30.0, 100.0), (30.001, 100.001), (30.0, 100.002)]
    ]);
  });

  test('停了又马上开始：是新的一段，中间不连，照着库里的点重画也不连', () async {
    serviceRunning = true;
    expect(await recorder().start(), isNull);
    await send(at(0));
    await send(at(1));
    await Future<void>.delayed(const Duration(milliseconds: 100));
    await recorder().stop();

    serviceRunning = true;
    expect(await recorder().start(), isNull);
    await send(at(10));
    await send(at(11));
    final stored = await expectLit(4, [
      [(30.0, 100.0), (30.001, 100.001)],
      [(30.0, 100.01), (30.001, 100.011)],
    ]);
    expect(stored.map((p) => p.flags & 0xFF), [
      PointFlags.segmentStart,
      0,
      PointFlags.segmentStart,
      0,
    ]);
  });

  test('有一个点没写进库：下一个来之前先从文件里补上，不抄近路', () async {
    final flaky = _FlakyDb();
    container.dispose();
    await db.close();
    db = flaky;
    container = ProviderContainer(overrides: [dbProvider.overrideWithValue(db)]);
    serviceRunning = true;
    expect(await recorder().start(), isNull);
    for (var i = 0; i < 6; i++) {
      flaky.broken = i == 3;
      await send(at(i));
      await Future<void>.delayed(const Duration(milliseconds: 40));
      await recorder().settled;
    }
    await expectLit(6, [
      [for (var i = 0; i < 6; i++) (30.0 + (i.isOdd ? 0.001 : 0), 100 + i * 0.001)]
    ]);
  });

  test('服务是原生拉起来的，界面开着也马上接上', () async {
    final c = container.read(recordingControllerProvider);
    await c.resumeIfRecording();
    expect(container.read(recordingActiveProvider), isFalse);

    // 睡了一觉再上车：定时检查把服务拉起来了。
    serviceRunning = true;
    await (await SharedPreferences.getInstance()).setBool(flag, true);
    FlutterForegroundTask.sendDataToMain({'cmd': kServiceStarted});
    await until(() => container.read(recordingActiveProvider));
  });
}

class _FlakyDb extends AppDb {
  _FlakyDb() : super.forTesting(NativeDatabase.memory());
  bool broken = false;

  @override
  Future<int> insertPoint(TrackPointsCompanion p) =>
      broken ? Future.error(StateError('磁盘满了')) : super.insertPoint(p);
}
