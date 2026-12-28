import 'dart:convert';
import 'dart:io';

import 'package:drift/drift.dart' show Value, driftRuntimeOptions;
import 'package:drift/native.dart';
import 'package:explore_journal/app/providers.dart';
import 'package:explore_journal/app/recording_controller.dart';
import 'package:explore_journal/data/db/database.dart';
import 'package:explore_journal/services/fog/fog_cells.dart';
import 'package:explore_journal/services/fog/fog_engine.dart';
import 'package:explore_journal/services/location/point_filter.dart';
import 'package:explore_journal/services/location/sample_buffer.dart';
import 'package:flutter/foundation.dart' show debugPrint;
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

/// 落盘缓冲收进库这条路：断电、重复、迟到、钟错，都不能丢点也不能重点。
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late Directory tmp;
  late File buffer, taken;
  late AppDb db;
  late ProviderContainer container;
  final t0 = DateTime(2026, 12, 25, 8).millisecondsSinceEpoch;

  Map<String, dynamic> sample(int sec,
          {double lat = 30.0, double? lng, bool cut = false}) =>
      {
        'lat': lat,
        'lng': lng ?? 100 + sec * 0.0001,
        'timeMs': t0 + sec * 1000 + 400, // 半秒的零头：库里只存到秒
        'accuracy': 5.0,
        if (cut) 'brk': true,
      };

  Future<void> write(File f, Iterable<Map<String, dynamic>> samples) =>
      f.writeAsString(samples.map((s) => '${jsonEncode(s)}\n').join());

  Future<List<TrackPoint>> points() => (db.select(db.trackPoints)).get();

  /// 打开应用、上次没在录：只做收尾。
  Future<void> open() =>
      container.read(recordingControllerProvider).resumeIfRecording();

  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    // SampleBuffer 记住了第一次拿到的路径，所以整组用例共用一个目录。
    tmp = Directory('${Directory.systemTemp.path}/ej_ingest_$pid')
      ..createSync(recursive: true);
    buffer = File('${tmp.path}/pending_track.jsonl');
    taken = File('${buffer.path}.taken');
    final messenger =
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(
        const MethodChannel('plugins.flutter.io/path_provider'),
        (_) async => tmp.path);
    db = AppDb.forTesting(NativeDatabase.memory());
    container =
        ProviderContainer(overrides: [dbProvider.overrideWithValue(db)]);
  });

  tearDown(() async {
    container.dispose();
    await db.close();
    for (final f in [buffer, taken]) {
      if (await f.exists()) await f.delete();
    }
  });
  tearDownAll(() => tmp.deleteSync(recursive: true));

  test('一次来几十个点：排队写，一个不少', () async {
    await Future.wait([for (var i = 0; i < 60; i++) SampleBuffer.append(sample(i))]);
    final lines = (await buffer.readAsLines()).where((l) => l.isNotEmpty);
    expect(lines, hasLength(60));
    expect(lines.map((l) => (jsonDecode(l) as Map)['timeMs']).toSet(), hasLength(60));
  });

  test('正写着的时候文件被界面收走：这一行不能跟着丢', () async {
    for (var i = 0; i < 30; i++) {
      await write(buffer, [sample(0)]);
      final writing = SampleBuffer.append(sample(1 + i));
      // 打开文件和写进去之间隔着几个事件循环，挨个时机都试到。
      for (var k = 0; k < i % 6; k++) {
        await Future<void>.delayed(Duration.zero);
      }
      buffer.renameSync(taken.path);
      var seen = taken.readAsStringSync();
      taken.deleteSync();
      await writing;
      if (buffer.existsSync()) seen += buffer.readAsStringSync();
      expect(seen, contains(jsonEncode(sample(1 + i))));
      if (buffer.existsSync()) buffer.deleteSync();
    }
  });

  test('整批入库并点亮迷雾，文件随后消失', () async {
    await write(buffer, [for (var i = 0; i < 50; i++) sample(i * 5)]);
    await open();
    expect(await points(), hasLength(50));
    expect(await db.select(db.fogTiles).get(), isNotEmpty);
    expect(await buffer.exists(), isFalse);
    expect(await taken.exists(), isFalse);
  });

  test('上回收到一半断了电：接着收，已经入库的不重复', () async {
    final all = [for (var i = 0; i < 40; i++) sample(i * 5)];
    await write(buffer, all.take(25));
    await open();
    // 断电发生在「入了库、还没删文件」之间；此后服务又写了新的。
    await write(taken, all.take(25));
    await write(buffer, all.skip(25));
    await open();
    final pts = await points();
    expect(pts, hasLength(40));
    expect(pts.map((p) => p.lng.toStringAsFixed(6)).toSet(), hasLength(40));
  });

  test('系统定位卡住，把同一个旧位置送来几百遍：只记一个', () async {
    await write(buffer, [
      sample(0),
      for (var i = 0; i < 300; i++) {...sample(5), 'uuid': 'stuck$i'},
      sample(10),
    ]);
    await open();
    expect(await points(), hasLength(3));
  });

  test('重新上电：攒下的点记进上次选的图层，不是默认图层', () async {
    await db.insertLayer(TrackLayersCompanion.insert(
        name: '自驾', colorValue: 0, createdAt: DateTime(2026)));
    final drive = (await db.allLayers()).last;
    await container.read(activeLayerProvider.notifier).select(drive);
    container.dispose();
    container =
        ProviderContainer(overrides: [dbProvider.overrideWithValue(db)]);
    await write(buffer, [for (var i = 0; i < 5; i++) sample(i * 5)]);
    await open();
    expect((await points()).map((p) => p.layerId).toSet(), {drive.id});
  });

  test('断电留下半行和乱码：只跳过它们，接着写的和别的行照收', () async {
    await buffer.writeAsBytes([
      ...utf8.encode('${jsonEncode(sample(0))}\n'),
      0, 0, 0xff, 0xfe, 0x0a, // 没写完的数据块
      ...utf8.encode('${jsonEncode(sample(5))}\n{"lat":30.0,"lng":100.0'),
    ]);
    await SampleBuffer.append(sample(10));
    await open();
    expect(await points(), hasLength(3));
    expect(await taken.exists(), isFalse, reason: '坏行不能让文件永远留着');
  });

  test('库里混进过一个未来的点，也不挡后面的', () async {
    final layer = container.read(effectiveActiveLayerIdProvider);
    await db.insertPoint(TrackPointsCompanion.insert(
        lat: 30, lng: 99, time: DateTime(2044), layerId: layer));
    await write(buffer, [for (var i = 0; i < 5; i++) sample(i * 5)]);
    await open();
    expect(await points(), hasLength(6));
  });

  test('断开标记存进库，迷雾也不连线', () async {
    // 两段相距约 1 公里，时间只隔 60 秒：没有标记就会连上。
    await write(buffer, [
      sample(0, lng: 100.000),
      sample(5, lng: 100.001),
      sample(65, lng: 100.011, cut: true),
      sample(70, lng: 100.012),
    ]);
    await open();
    final pts = await points();
    expect(pts.map((p) => p.flags & 0xFF), [0, 0, PointFlags.segmentStart, 0]);
    final cut = await _litCells(db);
    await db.delete(db.trackPoints).go();
    await db.delete(db.fogTiles).go();
    await write(buffer, [
      sample(0, lng: 100.000),
      sample(5, lng: 100.001),
      sample(65, lng: 100.011),
      sample(70, lng: 100.012),
    ]);
    await open();
    expect(await _litCells(db), greaterThan(cut * 3));
  });

  test('界面刚重建、整批都早就入过库：下一个实时点仍从末尾画起', () async {
    final last = {
      ...sample(0, lng: 100.0),
      'timeMs': DateTime.now().millisecondsSinceEpoch - 4000,
    };
    await write(buffer, [last]);
    await open();
    // 换界面大小时库先关了，文件还没来得及删。
    container.dispose();
    container = ProviderContainer(overrides: [dbProvider.overrideWithValue(db)]);
    await write(buffer, [last]);
    await open();
    container
        .read(recordingControllerProvider)
        .handleSimulatedSample(30, 100.001);
    for (var i = 0; i < 100 && (await points()).length < 2; i++) {
      await Future<void>.delayed(const Duration(milliseconds: 20));
    }
    expect(await points(), hasLength(2));
    expect(await _lit(db, 30, 100.0005), isTrue, reason: '两点中间不能断一截');
  });

  test('同一秒里有两个点、正好在两批的交界上：从后一个接着画，不抄近路', () async {
    // 库里的时间只到秒，这两个点看起来一样早。
    Map<String, dynamic> at(int ms, double lat, double lng) =>
        {'lat': lat, 'lng': lng, 'timeMs': t0 + ms, 'accuracy': 5.0};
    await write(buffer, [at(10040, 30, 100), at(10937, 30.0006, 100)]);
    await open();
    await write(buffer, [at(30000, 30.0006, 100.005)]);
    await open();
    final want = FogCells();
    FogEngine.tracePath(want, [(30, 100), (30.0006, 100), (30.0006, 100.005)]);
    final rows = await db.select(db.fogTiles).get();
    expect({
      for (final t in rows) FogCells.keyOf(t.tileX, t.tileY): t.bitmap.toList(),
    }, {
      for (final b in want.blocks.entries) b.key: b.value.toList(),
    });
  });

  test('同步来的、别的设备录的点：不从那儿往这儿连线', () async {
    // 手机搁在一公里外的家里，也在录；车机上接着录自己的。
    final layer = container.read(effectiveActiveLayerIdProvider);
    final phone = await db.deviceTag() == 7 ? 8 : 7;
    await write(buffer, [sample(0), sample(5)]);
    await open();
    await db.insertPoint(TrackPointsCompanion.insert(
        lat: 30.01,
        lng: 100.0007,
        time: DateTime.fromMillisecondsSinceEpoch(t0 + 8000),
        layerId: layer,
        accuracy: const Value(5),
        flags: Value(PointFlags.ofSource(phone))));
    await write(buffer, [sample(12), sample(17)]);
    await open();
    expect(await _lit(db, 30.005, 100.0009), isFalse);
    expect(await _lit(db, 30, 100.0008), isTrue, reason: '自己的照样接上');
    final mine = PointFlags.ofSource(await db.deviceTag());
    expect((await points()).map((p) => p.flags),
        unorderedEquals([mine, mine, PointFlags.ofSource(phone), mine, mine]));
  });

  test('边录边擦：擦掉的点和迷雾不会随缓冲回来', () async {
    final all = [
      for (var i = 0; i < 20; i++)
        {...sample(i * 5, lng: 100 + i * 0.001), 'uuid': 'p$i'},
    ];
    await write(buffer, all.take(15));
    await open();
    await db.erasePointsAround(30, 100.005, 150);
    await container.read(fogEngineProvider).erase(
        lat: 30,
        lng: 100.005,
        radiusMeters: 150,
        layerId: container.read(effectiveActiveLayerIdProvider));
    expect(await _lit(db, 30, 100.005), isFalse);
    final left = (await points()).length;
    expect(left, lessThan(15));

    await write(buffer, all); // 文件里前十五个都还在
    await open();
    expect(await points(), hasLength(left + 5));
    expect(await _lit(db, 30, 100.005), isFalse);
    expect(await _lit(db, 30, 100.0145), isTrue, reason: '新的一截要接上旧的末尾');
  });

  test('车机几天没打开过应用：两万个点几秒内收完', () async {
    await write(buffer, [
      for (var d = 0; d < 10; d++)
        for (var i = 0; i < 2000; i++)
          sample(d * 86400 + i * 4, lng: 100 + i * 0.0004),
    ]);
    final clock = Stopwatch()..start();
    await open();
    expect(await points(), hasLength(20000));
    expect(clock.elapsed, lessThan(const Duration(seconds: 20)));
    printOnFailure('${clock.elapsedMilliseconds} ms');
  }, timeout: const Timeout(Duration(minutes: 2)));

  test('界面和录制服务同时来收、服务还在往里写：一个不丢，一个不重', () async {
    // 各开各的库，跟真的一样；录制服务替界面接待手机时就是这样，见 recorder_link.dart。
    driftRuntimeOptions.dontWarnAboutMultipleDatabases = true;
    addTearDown(
        () => driftRuntimeOptions.dontWarnAboutMultipleDatabases = false);
    final said = <String>[], print = debugPrint;
    debugPrint = (text, {wrapWidth}) => said.add('$text');
    addTearDown(() => debugPrint = print);
    final file = File('${tmp.path}/both.sqlite');
    AppDb open() => AppDb.forTesting(NativeDatabase.createInBackground(file,
        setup: (raw) => raw
          ..execute('PRAGMA busy_timeout = 10000')
          ..execute('PRAGMA journal_mode = WAL')));
    final dbs = [open(), open()];
    await dbs.first.allLayers(); // 先由一头把库建好
    final sides = [
      for (final d in dbs)
        ProviderContainer(overrides: [dbProvider.overrideWithValue(d)]),
    ];
    var written = 0;
    var writing = true;
    Future<void> collect(ProviderContainer c) async {
      while (writing) {
        await c.read(recordingControllerProvider).collect();
      }
      await c.read(recordingControllerProvider).collect();
    }

    final collecting = [for (final c in sides) collect(c)];
    for (var i = 0; i < 40; i++) {
      await Future.wait([
        for (var k = 0; k < 10; k++) SampleBuffer.append(sample(written++ * 5)),
      ]);
      await Future<void>.delayed(const Duration(milliseconds: 5));
    }
    writing = false;
    await Future.wait(collecting);

    final got = await dbs.first.select(dbs.first.trackPoints).get();
    expect(got.map((p) => p.lng.toStringAsFixed(4)).toSet(), hasLength(written),
        reason: '一个不丢');
    expect(got, hasLength(written), reason: '一个不重');
    expect(tmp.listSync().where((f) => f.path.endsWith('.taken')), isEmpty);
    expect(said.where((t) => t.contains('failed')), isEmpty,
        reason: '谁也没绊着谁');
    for (final c in sides) {
      c.dispose();
    }
    await Future.wait([for (final d in dbs) d.close()]);
  });
}

Future<bool> _lit(AppDb db, double lat, double lng) async {
  final cells = FogCells();
  for (final t in await db.select(db.fogTiles).get()) {
    cells.blocks[FogCells.keyOf(t.tileX, t.tileY)] = t.bitmap;
  }
  return cells.contains(
      FogEngine.lngToGlobalX(lng), FogEngine.latToGlobalY(lat));
}

Future<int> _litCells(AppDb db) async {
  var n = 0;
  for (final t in await db.select(db.fogTiles).get()) {
    for (final b in t.bitmap) {
      for (var v = b; v != 0; v &= v - 1) {
        n++;
      }
    }
  }
  return n;
}
