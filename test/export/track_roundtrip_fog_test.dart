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
import 'package:explore_journal/services/location/point_filter.dart';
import 'package:explore_journal/services/location/track_link.dart';
import 'package:explore_journal/services/map/fog_tile_baker.dart';
import 'package:explore_journal/services/playback/replay_source.dart';
import 'package:explore_journal/services/stats/record_spans.dart';
import 'package:flutter/foundation.dart' show listEquals;
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../support/imported.dart';

/// 用户要的那条保证：**自己录的、导出再导入的、导进世界迷雾再拿回来的，迷雾逐格相同，
/// 画到地图上逐像素相同。**
///
/// 样本走真实的录制控制器（缓冲文件 → 排空 → 噪点过滤 → 入库 + 画线），再各导一圈
/// 回到新图层，拿每个块的位图逐字节比，再各画几张地图瓦片逐像素比。
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  // SampleBuffer 只在第一次用时解析缓冲文件的路径，所以整个文件共用一个目录。
  final tmp = Directory.systemTemp.createTempSync('ej_rt_');
  tearDownAll(() => tmp.deleteSync(recursive: true));
  late AppDb db;
  late FogEngine fog;
  late ProviderContainer container;

  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    final messenger =
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(
        const MethodChannel('plugins.flutter.io/path_provider'),
        (_) async => tmp.path);
    messenger.setMockMethodCallHandler(
        const MethodChannel('flutter_foreground_task/methods'),
        (call) async => call.method == 'isRunningService' ? false : null);
    messenger.setMockMethodCallHandler(
        const MethodChannel('flutter.baseflow.com/geolocator'),
        (_) async => null);
    db = AppDb.forTesting(NativeDatabase.memory());
    container =
        ProviderContainer(overrides: [dbProvider.overrideWithValue(db)]);
    fog = container.read(fogEngineProvider);
  });

  tearDown(() async {
    container.dispose();
    await db.close();
  });

  Future<int> newLayer(String name, {int color = 0xFF1188EE}) => db.insertLayer(
      TrackLayersCompanion.insert(
          name: name, colorValue: color, createdAt: DateTime.now()));

  Future<TrackLayer> layerOf(int id) async =>
      (await db.allLayers()).firstWhere((l) => l.id == id);

  Future<File> export(int layer, {required bool kml}) async {
    final file = File('${tmp.path}/$layer.$kml');
    expect(await exportTrack(db, await layerOf(layer), file, kml: kml),
        greaterThan(0));
    return file;
  }

  Future<Map<int, String>> bits(int layer) async => {
        for (final t in await db.fogTilesForLayers([layer], FogEngine.tileZoom))
          if (FogCells.popcount(t.bitmap) > 0)
            FogCells.keyOf(t.tileX, t.tileY): base64Encode(t.bitmap),
      };

  /// 一段会踩到所有规则的行程：步行、高速（30 秒一个点）、精度差的点、瞬移点、
  /// 长时间停顿、隔天再出发、横跨瓦片边界。
  List<Map<String, dynamic>> trip() {
    final rnd = math.Random(3);
    final out = <Map<String, dynamic>>[];
    var lat = 30.6571, lng = 104.0658;
    var t = DateTime(2026, 9, 5, 8).millisecondsSinceEpoch;
    void fix(double la, double ln, {double acc = 6}) => out.add({
          'lat': la,
          'lng': ln,
          'timeMs': t,
          'accuracy': acc,
          'altitude': 500.0,
          'speed': 1.0,
        });
    for (var i = 0; i < 200; i++) {
      lat += (rnd.nextDouble() - 0.3) * 0.0002;
      lng += (rnd.nextDouble() - 0.4) * 0.0003;
      t += 3000 + rnd.nextInt(900);
      if (i == 50) {
        fix(lat + 0.01, lng, acc: 300); // 室内基站定位
      } else if (i == 90) {
        fix(lat + 1.0, lng); // 瞬移
      } else {
        fix(lat, lng);
      }
    }
    for (var i = 0; i < 60; i++) {
      lat += 0.0061; // 约 120 km/h，30 秒一个点
      lng += 0.0085;
      t += 30000;
      fix(lat, lng);
    }
    t += 45 * 60000; // 服务区停 45 分钟，换个位置再出发
    lat += 0.004;
    for (var i = 0; i < 80; i++) {
      lng += 0.0002;
      t += 5000;
      fix(lat, lng);
    }
    t += 26 * 3600000; // 第二天，从 40 km 外开始
    lat += 0.4;
    for (var i = 0; i < 120; i++) {
      lat -= 0.0003;
      lng -= 0.0001;
      t += 4000;
      fix(lat, lng);
    }
    return out;
  }

  Future<int> record() async {
    final layer = container.read(effectiveActiveLayerIdProvider);
    await File('${tmp.path}/pending_track.jsonl')
        .writeAsString(trip().map(jsonEncode).join('\n'));
    container.read(recordingActiveProvider.notifier).state = true;
    await container.read(recordingControllerProvider).stop();
    return layer;
  }

  /// 把 [layer] 单独画成行程各处、各级缩放的地图瓦片。
  Future<List<FogPicture>> pictures(int layer) async {
    final cells = await fogCellsOfLayers(fog, [layer]);
    final out = <FogPicture>[];
    for (final gcj02 in [false, true]) {
      final baker = FogTileBaker()
        ..style = FogTileStyle(veil: 0x8C0B0B0B, gcj02: gcj02)
        ..putCells(cells, layer: layer);
      for (final (lat, lng) in [(30.657, 104.066), (30.85, 104.33)]) {
        final gx = FogEngine.lngToGlobalX(lng), gy = FogEngine.latToGlobalY(lat);
        for (final z in [5, 9, 12, 14, 15, 17]) {
          out.add(baker.bake((
            z: z,
            x: gx >> (22 - z),
            y: gy >> (22 - z),
            tilePx: math.min(512, 4 << (22 - z)),
            magnify: 1.0
          )));
        }
      }
    }
    return out;
  }

  test('自录 = 导出 GPX 再导入 = 导出 KML 再导入 = 世界迷雾往返，逐格、逐像素相同', () async {
    final own = await record();
    final copies = <String, int>{};
    final want = await bits(own);
    expect(want.length, greaterThan(30));
    // 真的是线，不是一串孤立点：高速那段每两个点之间也要亮。
    final cells = await fogCellsOfLayers(fog, [own]);
    expect(cells.count, greaterThan(2500));

    for (final kml in [false, true]) {
      final file = await export(own, kml: kml);
      final layer = copies[kml ? 'KML' : 'GPX'] = await newLayer('$kml');
      await TrackImport.ingest(db, await TrackImport.parseFile(file), layer);
      expect(await bits(layer), want, reason: kml ? 'KML' : 'GPX');
    }

    // 用历史轨迹点整层重画，也是同一个结果。
    final pts = await (db.select(db.trackPoints)
          ..where((t) => t.layerId.equals(own))
          ..orderBy([
            (t) => OrderingTerm.asc(t.time),
            (t) => OrderingTerm.asc(t.id),
          ]))
        .get();
    final rebuilt = FogCells();
    for (final run in TrackLink.runs(
        pts,
        (p) => (
              lat: p.lat,
              lng: p.lng,
              tMs: p.time.millisecondsSinceEpoch,
              flags: p.flags,
              accuracy: p.accuracy
            ))) {
      FogEngine.tracePath(rebuilt, run.map((p) => (p.lat, p.lng)));
    }
    final again = await newLayer('rebuilt');
    await fog.mergeCells(rebuilt, again);
    expect(await bits(again), want);

    // 世界迷雾格式往返两圈，既不变粗也不丢格子。
    var from = own;
    for (var round = 0; round < 2; round++) {
      final zip = await exportFowArchive(engine: fog, layerIds: [from]);
      final parsed = parseFowInputs([(name: 'Sync.zip', bytes: zip)]);
      final layer = copies['世界迷雾'] = await newLayer('fow$round');
      await fog.mergeCells(parsed.cells, layer);
      expect(await bits(layer), want, reason: '第 ${round + 1} 圈');
      from = layer;
    }

    final drawn = await pictures(own);
    expect(drawn.where((p) => p.pixels != null).length, greaterThan(15),
        reason: '多数瓦片上要真的有路，比较才有意义');
    for (final MapEntry(key: source, value: layer) in copies.entries) {
      final got = await pictures(layer);
      for (final (i, p) in got.indexed) {
        expect(p.flat, drawn[i].flat, reason: '$source，第 $i 张');
        expect(listEquals(p.pixels, drawn[i].pixels), isTrue,
            reason: '$source，第 $i 张');
      }
    }
  });

  test('停在车库又开出来、断开的两段：导出再导入还是断开的，别的点不多记什么', () async {
    final t = DateTime(2026, 8, 1, 9);
    await db.insertPoints([
      for (final (lat, minute, flags) in [
        (30.0, 0, 0),
        (30.001, 1, 0),
        (30.008, 4, PointFlags.segmentStart), // 按时间和距离看是连得上的
        (30.009, 5, 0),
        (30.010, 60, 0),
      ])
        TrackPointsCompanion.insert(
            lat: lat,
            lng: 104,
            time: t.add(Duration(minutes: minute)),
            layerId: 1,
            flags: Value(flags)),
    ]);
    Future<List<(double, int)>> points(int layer) async => [
          for (final p in await (db.select(db.trackPoints)
                ..where((p) => p.layerId.equals(layer))
                ..orderBy([(p) => OrderingTerm.asc(p.time)]))
              .get())
            (p.lat, p.flags & 0xFF)
        ];
    final copy = await newLayer('copy');
    await TrackImport.ingest(
        db, await TrackImport.parseFile(await export(1, kml: false)), copy);
    expect(await points(copy), await points(1));
  });

  test('车机睡醒处的断开：导出再导入几代都还断着，回放也不连', () async {
    final t0 = DateTime(2026, 9, 5, 8).millisecondsSinceEpoch;
    Map<String, dynamic> at(int sec, double lat, double lng) => {
          'lat': lat,
          'lng': lng,
          'timeMs': t0 + sec * 1000,
          'accuracy': 5.0,
        };
    final own = container.read(effectiveActiveLayerIdProvider);
    await File('${tmp.path}/pending_track.jsonl').writeAsString([
      for (var i = 0; i < 20; i++) at(i * 5, 30, 100 + i * 0.0005),
      // 熄火一分钟，醒来时已经在一公里外。
      for (var i = 0; i < 20; i++)
        {...at(160 + i * 5, 30.005, 100.02 + i * 0.0005), if (i == 0) 'brk': true},
    ].map(jsonEncode).join('\n'));
    container.read(recordingActiveProvider.notifier).state = true;
    await container.read(recordingControllerProvider).stop();
    final want = await bits(own);

    var from = own;
    for (var round = 1; round <= 3; round++) {
      final file = await export(from, kml: false);
      from = await newLayer('第 $round 代');
      await TrackImport.ingest(db, await TrackImport.parseFile(file), from);
      expect(await bits(from), want, reason: '第 $round 代');
    }
    final spans = [
      for (final s in await recordedSpans(db))
        if (s.layerId == from) s
    ];
    final replay = await loadReplay(db, spans, gcj: false);
    expect(replay.own.single.runs, hasLength(2));
  });

  test('重复导入同一个文件：不加点、不加格、不刷新任何一行的时间', () async {
    final own = await record();
    final track = await TrackImport.parseFile(await export(own, kml: false));
    final layer = await newLayer('x');
    final first = await TrackImport.ingest(db, track, layer);
    expect(first.inserted, greaterThan(400));
    final before = await db.fogTilesForLayers([layer], FogEngine.tileZoom);
    await db.customStatement('UPDATE fog_tiles SET updated_at = 1000');
    final second = await TrackImport.ingest(db, track, layer);
    expect(second.inserted, 0);
    expect(second.duplicates, first.inserted + first.duplicates);
    final after = await db.fogTilesForLayers([layer], FogEngine.tileZoom);
    expect(after.length, before.length);
    expect(after.map((t) => t.updatedAt.millisecondsSinceEpoch).toSet(),
        {1000 * 1000});
  });

  test('没有时间戳的 KML：相距几百米的顶点连成整条线，段与段之间不连', () async {
    const kml = '<kml><Placemark><LineString><coordinates>'
        '104.0,30.0 104.005,30.0 104.010,30.002'
        '</coordinates></LineString></Placemark>'
        '<Placemark><LineString><coordinates>'
        '104.012,30.01 104.016,30.01'
        '</coordinates></LineString></Placemark></kml>';
    final layer = await newLayer('kml');
    final r =
        await TrackImport.ingest(db, await parseTrack(tmp, kml), layer);
    expect((r.inserted, r.dropped), (5, 0));
    int x(double lng) => FogEngine.lngToGlobalX(lng);
    int y(double lat) => FogEngine.latToGlobalY(lat);
    final want = FogCells()
      ..addLine(x(104.0), y(30.0), x(104.005), y(30.0))
      ..addLine(x(104.005), y(30.0), x(104.010), y(30.002))
      ..addLine(x(104.012), y(30.01), x(104.016), y(30.01));
    final got = await fogCellsOfLayers(fog, [layer]);
    expect(got.count, want.count);
    for (final k in want.blocks.keys) {
      expect(got.blocks[k], want.blocks[k]);
    }
    // 补出来的时钟也要让「导出分段」得出同样两段。
    final gpx = await (await export(layer, kml: false)).readAsString();
    expect('<trkseg>'.allMatches(gpx).length, 2);
  });

  test('KML 颜色按 aabbggrr 写；孤立点写成 Point；名字转义', () async {
    final layer = await newLayer('早餐 & <豆浆>', color: 0xCC112233);
    final t0 = DateTime.utc(2026, 9, 5);
    await db.insertPoints([
      for (final (lat, sec) in [(30.0, 0), (30.001, 30), (31.0, 60)])
        TrackPointsCompanion.insert(
            lat: lat,
            lng: 104,
            time: t0.add(Duration(seconds: sec)),
            layerId: layer),
    ]);
    final kml = await (await export(layer, kml: true)).readAsString();
    expect(kml, contains('<color>cc332211</color>'));
    expect(kml, contains('早餐 &amp; &lt;豆浆&gt;'));
    expect('<LineString>'.allMatches(kml).length, 1);
    expect('<Point>'.allMatches(kml).length, 1);
  });

  test('上万个点一批批读出来写：段不会断在两批之间，瞬移的点不写', () async {
    final layer = await newLayer('long');
    final t0 = DateTime.utc(2026, 9, 5);
    const n = 12000;
    await db.insertPoints([
      for (var i = 0; i < n; i++)
        TrackPointsCompanion.insert(
            lat: 30 + i * 1e-5,
            lng: 104,
            // 每三个点同一秒，正好会跨在两批的边上。
            time: t0.add(Duration(seconds: i ~/ 3)),
            flags: Value(i == 6000 ? PointFlags.anomaly : 0),
            layerId: layer),
    ]);
    for (final kml in [false, true]) {
      final file = await export(layer, kml: kml);
      final got = segmentsOf(await TrackImport.parseFile(file));
      expect(got.length, 1);
      expect([for (final p in got.single) (p.lat * 1e5).round()],
          [for (var i = 0; i < n; i++) if (i != 6000) 3000000 + i]);
    }
    final empty = await newLayer('empty');
    expect(await exportTrack(db, await layerOf(empty), File('${tmp.path}/e'),
        kml: true), 0);
  });

  test('擦除只动选中的图层；手动补画只加迷雾，不伪造轨迹点', () async {
    final a = await newLayer('a'), b = await newLayer('b');
    for (final l in [a, b]) {
      await db.insertPoints([
        for (var i = 0; i < 10; i++)
          TrackPointsCompanion.insert(
              layerId: l,
              lat: 30 + i * 0.0001,
              lng: 104,
              time: DateTime(2026, 9, 5, 8, 0, i)),
      ]);
    }
    final removed = await db.erasePointsAround(30, 104, 40, layerId: a);
    expect(removed, 4); // 0、11、22、33 m
    expect((await db.cleanPoints([a])).length, 6);
    expect((await db.cleanPoints([b])).length, 10);

    await fog.revealDisc(lat: 30, lng: 104, radiusMeters: 50, layerId: b);
    expect((await db.cleanPoints([b])).length, 10);
    expect((await fogCellsOfLayers(fog, [b])).count, greaterThan(50));
  });
}
