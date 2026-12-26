import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;

import 'package:drift/drift.dart' show OrderingTerm, Value;
import 'package:drift/native.dart';
import 'package:explore_journal/app/providers.dart';
import 'package:explore_journal/app/recording_controller.dart';
import 'package:explore_journal/data/db/database.dart';
import 'package:explore_journal/services/export/track_export.dart';
import 'package:explore_journal/services/export/track_import.dart';
import 'package:explore_journal/services/fog/fog_cells.dart';
import 'package:explore_journal/services/fog/fog_engine.dart';
import 'package:explore_journal/services/fog/fow_compat.dart';
import 'package:explore_journal/services/location/car_track.dart';
import 'package:explore_journal/services/location/gps_fix.dart';
import 'package:explore_journal/services/location/sample_buffer.dart';
import 'package:explore_journal/services/location/track_link.dart';
import 'package:explore_journal/services/stats/footprint_stats.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart' show AppLifecycleState;
import 'package:flutter_foreground_task/flutter_foreground_task.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

/// 随机对拍：乱走的路（各种速度和间隔、跳点、精度差、睡眠断开、坏坐标、高纬度、跨 180°）
/// 录下来以后，导出再导入的、照着库里的点重画的、经世界迷雾文件往返的，都要逐格相同；
/// 实时一条条来的和整批收进来的也一样。
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final tmp = Directory.systemTemp.createTempSync('ej_fuzz_');
  tearDownAll(() => tmp.deleteSync(recursive: true));
  final buffer = File('${tmp.path}/pending_track.jsonl');
  var serviceRunning = false;

  setUp(() {
    SharedPreferences.setMockInitialValues({});
    final m = TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    void mock(String name, Object? Function(MethodCall) handler) =>
        m.setMockMethodCallHandler(
            MethodChannel(name), (call) async => handler(call));
    mock('plugins.flutter.io/path_provider', (_) => tmp.path);
    mock('flutter_foreground_task/methods',
        (c) => c.method == 'isRunningService' ? serviceRunning : null);
    mock(
        'flutter.baseflow.com/geolocator',
        (c) => switch (c.method) {
              'checkPermission' => 3,
              'isLocationServiceEnabled' => true,
              _ => null,
            });
    FlutterForegroundTask.initCommunicationPort();
  });

  List<Map<String, dynamic>> trip(int seed, {required bool car}) {
    final r = math.Random(seed);
    T pick<T>(List<T> of) => of[r.nextInt(of.length)];
    var lat = pick([0.5, 30.0, 52.0, 70.0, 84.0, -45.0]) + r.nextDouble();
    var lng = r.nextInt(3) == 0 ? 179.99 : r.nextDouble() * 350 - 175;
    var dir = r.nextDouble() * 2 * math.pi;
    const boot = 1788192000000;
    var up = 700 * 1000 + r.nextInt(100000000), slept = 0;
    final track = CarTrack();
    final out = <Map<String, dynamic>>[];
    for (var i = 0; i < 400; i++) {
      final speed = pick([0.0, 0.3, 1.5, 8.0, 17.0, 33.0, 70.0]);
      final step = car ? 1 : pick([1, 1, 5, 5, 10, 30]);
      dir += (r.nextDouble() - 0.5) * 0.6;
      final m = speed * step;
      lat += m * math.cos(dir) / 111320;
      lng += m * math.sin(dir) / (111320 * math.cos(lat * math.pi / 180));
      if (lng.abs() > 180) lng -= 360 * lng.sign;
      up += step * 1000 + r.nextInt(400) - 200;
      if (r.nextInt(40) == 0) up += pick([70, 400, 700, 4000]) * 1000;
      final nap = r.nextInt(car ? 80 : 50) == 0;
      if (nap) {
        slept += 60000;
        up += 60000;
      }
      var (la, ln, acc) = (lat, lng, 3 + r.nextDouble() * 30);
      switch (r.nextInt(60)) {
        case 0:
          la += 0.5;
        case 1:
          la += 0.004;
        case 2:
          acc = 150;
        case 3:
          acc = 800;
        case 4:
          (la, ln) = (0, 0);
        case 5:
          la = 95;
      }
      if (car) {
        out.addAll(track.add(GpsFix(
            lat: la,
            lng: ln,
            timeMs: boot + up,
            elapsedMs: up,
            systemBootMs: boot,
            sleptMs: slept,
            accuracy: acc,
            speed: speed,
            heading: dir * 180 / math.pi % 360)));
      } else {
        out.add({
          'lat': la,
          'lng': ln,
          'timeMs': boot + up,
          'accuracy': acc,
          'speed': speed,
          if (nap) 'brk': true,
        });
      }
    }
    return [for (final (i, s) in out.indexed) {...s, 'uuid': '$seed-$i'}];
  }

  Map<int, String> encode(Map<int, Uint8List> blocks) => {
        for (final e in blocks.entries)
          if (FogCells.popcount(e.value) > 0) e.key: base64Encode(e.value),
      };

  Future<Map<int, String>> lit(AppDb db, int layer) async => encode({
        for (final t in await db.fogTilesForLayers([layer], FogEngine.tileZoom))
          FogCells.keyOf(t.tileX, t.tileY): t.bitmap,
      });

  Future<Map<int, String>> redrawn(AppDb db, int layer) async {
    final points = await (db.select(db.trackPoints)
          ..where((t) => t.layerId.equals(layer))
          ..orderBy([
            (t) => OrderingTerm.asc(t.time),
            (t) => OrderingTerm.asc(t.id),
          ]))
        .get();
    final cells = FogCells();
    final runs = TrackLink.runs(
        points,
        (p) => (
              lat: p.lat,
              lng: p.lng,
              tMs: p.time.millisecondsSinceEpoch,
              flags: p.flags,
              accuracy: p.accuracy
            ));
    for (final run in runs) {
      FogEngine.tracePath(cells, run.map((p) => (p.lat, p.lng)));
    }
    return encode(cells.blocks);
  }

  Future<void> withDb(
      Future<void> Function(ProviderContainer c, AppDb db) body) async {
    final db = AppDb.forTesting(NativeDatabase.memory());
    final c = ProviderContainer(overrides: [dbProvider.overrideWithValue(db)]);
    await body(c, db);
    c.dispose();
    await db.close();
  }

  test('手机和车机一起录、同步到一处：线不串，导出再导入、经世界迷雾都还是那两条', () async {
    for (var seed = 200; seed < 215; seed++) {
      final samples = trip(seed, car: true), r = math.Random(seed);
      final twin = [
        for (final s in samples)
          if (r.nextInt(4) != 0)
            {
              ...s,
              'lat': (s['lat'] as double) + 9e-5,
              'timeMs': (s['timeMs'] as int) + 1000,
              'uuid': 'twin-${s['uuid']}',
            }
      ];
      // 车机那边录好的，点和迷雾一起同步过来。
      late List<TrackPoint> synced;
      late Map<int, Uint8List> syncedFog;
      Future<void> record(ProviderContainer c, List<Map> samples) async {
        await buffer.writeAsString(samples.map(jsonEncode).join('\n'));
        c.read(recordingActiveProvider.notifier).state = true;
        await c.read(recordingControllerProvider).stop();
      }

      await withDb((c, db) async {
        await record(c, samples);
        synced = await db.select(db.trackPoints).get();
        syncedFog = {
          for (final t in await db.select(db.fogTiles).get())
            FogCells.keyOf(t.tileX, t.tileY): t.bitmap
        };
      });
      await withDb((c, db) async {
        final own = c.read(effectiveActiveLayerIdProvider);
        await record(c, twin);
        final want = FogCells();
        for (final t in await db.select(db.fogTiles).get()) {
          want.addBlock(t.tileX, t.tileY, t.bitmap);
        }
        for (final MapEntry(:key, value: bits) in syncedFog.entries) {
          want.addBlock(FogCells.blockXOf(key), FogCells.blockYOf(key), bits);
        }
        await db.insertPoints([
          for (final p in synced)
            p.toCompanion(false).copyWith(
                id: const Value.absent(), layerId: Value(own))
        ]);
        await c.read(fogEngineProvider).mergeCells(want, own);
        final both = encode(want.blocks);
        expect(await redrawn(db, own), both, reason: '第 $seed 条，重画');

        final layer = (await db.allLayers()).firstWhere((l) => l.id == own);
        for (final kml in [false, true]) {
          final file = File('${tmp.path}/export');
          await exportTrack(db, layer, file, kml: kml);
          final to = await db.insertLayer(TrackLayersCompanion.insert(
              name: '$kml', colorValue: 0, createdAt: DateTime.now()));
          await TrackImport.ingest(db, await TrackImport.parseFile(file), to);
          expect(await lit(db, to), both,
              reason: '第 $seed 条，${kml ? 'KML' : 'GPX'}');
          if (kml) continue;
          // 时间重着的两路导进来还分得开：照点重画也一样，里程也对得上。
          expect(await redrawn(db, to), both, reason: '第 $seed 条，导入后重画');
          expect(pathDistanceMeters(await db.cleanPoints([to])),
              closeTo(pathDistanceMeters(await db.cleanPoints([own])), 1),
              reason: '第 $seed 条，里程');
        }
      });
    }
  });

  for (final car in [false, true]) {
    final who = car ? '车机' : '手机';

    test('$who：整批收进来，三种来源逐格相同', () async {
      for (var seed = 0; seed < 25; seed++) {
        await withDb((c, db) async {
          final own = c.read(effectiveActiveLayerIdProvider);
          await buffer
              .writeAsString(trip(seed, car: car).map(jsonEncode).join('\n'));
          c.read(recordingActiveProvider.notifier).state = true;
          await c.read(recordingControllerProvider).stop();
          final want = await lit(db, own);
          expect(want, isNotEmpty);
          expect(await redrawn(db, own), want, reason: '第 $seed 条，重画');

          final layer = (await db.allLayers()).firstWhere((l) => l.id == own);
          for (final kml in [false, true]) {
            final file = File('${tmp.path}/export');
            await exportTrack(db, layer, file, kml: kml);
            final to = await db.insertLayer(TrackLayersCompanion.insert(
                name: '$kml', colorValue: 0, createdAt: DateTime.now()));
            await TrackImport.ingest(db, await TrackImport.parseFile(file), to);
            expect(await lit(db, to), want,
                reason: '第 $seed 条，${kml ? 'KML' : 'GPX'}');
          }
          final zip = await exportFowArchive(
              engine: c.read(fogEngineProvider), layerIds: [own]);
          final fow = parseFowInputs([(name: 'Sync.zip', bytes: zip)]);
          expect(encode(fow.cells.blocks), want, reason: '第 $seed 条，世界迷雾');
        });
      }
    });

    test('$who：实时一条条来，中途跟不上、收几次缓冲，都和整批收的一样', () async {
      for (var seed = 100; seed < 112; seed++) {
        final samples = trip(seed, car: car);
        Future<(Map<int, String>, Map<String, int>)> record(
            Future<void> Function(RecordingController recorder) drive) async {
          late (Map<int, String>, Map<String, int>) got;
          await withDb((c, db) async {
            serviceRunning = true;
            final recorder = c.read(recordingControllerProvider);
            final own = c.read(effectiveActiveLayerIdProvider);
            expect(await recorder.start(), isNull);
            await drive(recorder);
            serviceRunning = false;
            await recorder.stop();
            final points = await db.select(db.trackPoints).get();
            final flags = {for (final p in points) p.uuid: p.flags & 0xFF};
            expect(points, hasLength(flags.length), reason: '有点记了两遍');
            got = (await lit(db, own), flags);
            expect(await redrawn(db, own), got.$1, reason: '第 $seed 条，重画');
          });
          return got;
        }

        Future<void> store(Iterable<Map<String, dynamic>> samples) =>
            buffer.writeAsString(
                [for (final s in samples) '\n${jsonEncode(s)}'].join(),
                mode: FileMode.append);

        // 对照：一打开就整批收。
        await store(samples);
        final (cells, flags) = await record((_) async {});

        for (var round = 0; round < 3; round++) {
          final r = math.Random(seed * 10 + round);
          final (live, liveFlags) = await record((recorder) async {
            Future<void> settle() async {
              Future<void> f;
              do {
                await pumpEventQueue(times: 3);
                await (f = recorder.settled);
                await pumpEventQueue(times: 3);
              } while (!identical(f, recorder.settled));
            }

            for (var i = 0; i < samples.length;) {
              // 多半一个一个来，有时一下子来一串，排不下的只在文件里。
              final n = math.min([1, 1, 1, 1, 2, 4, 9, 14][r.nextInt(8)],
                  samples.length - i);
              for (final s in samples.sublist(i, i += n)) {
                await SampleBuffer.append(s); // 服务先落盘再发给界面
                FlutterForegroundTask.sendDataToMain(s);
              }
              if (r.nextInt(4) != 0) await settle();
              if (r.nextInt(8) == 0) {
                recorder.didChangeAppLifecycleState(AppLifecycleState.resumed);
                if (r.nextBool()) await settle();
              }
            }
            await settle();
          });
          expect(liveFlags, flags, reason: '第 $seed 条，第 $round 种来法');
          expect(live, cells, reason: '第 $seed 条，第 $round 种来法');
        }
      }
    }, timeout: const Timeout(Duration(minutes: 2)));
  }
}
