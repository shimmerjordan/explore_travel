import 'dart:convert';
import 'dart:io';

import 'package:archive/archive.dart';
import 'package:drift/drift.dart' show Value;
import 'package:drift/native.dart';
import 'package:explore_journal/data/db/database.dart';
import 'package:explore_journal/services/export/track_import.dart';
import 'package:explore_journal/services/fog/fog_cells.dart';
import 'package:explore_journal/services/fog/fog_engine.dart';
import 'package:explore_journal/services/location/point_filter.dart';
import 'package:explore_journal/services/location/track_link.dart';
import 'package:flutter_test/flutter_test.dart';

import '../support/imported.dart';

const _gpx = '''<?xml version="1.0" encoding="UTF-8"?>
<gpx version="1.1" creator="test" xmlns="http://www.topografix.com/GPX/1/1">
  <metadata><time>2020-01-01T00:00:00Z</time></metadata>
  <trk><name>morning</name>
    <trkseg>
      <trkpt lat="30.0001" lon="104.0001"><ele>500.5</ele><time>2026-08-20T01:00:00Z</time></trkpt>
      <trkpt lat="30.0002" lon="104.0002"><ele>501</ele><time>2026-08-20T01:00:10Z</time>
        <extensions><speed>1.2</speed></extensions></trkpt>
      <trkpt lat="bad" lon="104.0003"></trkpt>
    </trkseg>
    <trkseg>
      <trkpt lat="30.1" lon="104.1"><time>2026-08-20T02:00:00Z</time></trkpt>
    </trkseg>
  </trk>
  <rte>
    <rtept lat="31.0" lon="105.0"></rtept>
    <rtept lat="31.1" lon="105.1"/>
  </rte>
</gpx>''';

void main() {
  final tmp = Directory.systemTemp.createTempSync('ej_import_');
  tearDownAll(() => tmp.deleteSync(recursive: true));

  Future<List<List<Fix>>> read(Object content) async =>
      segmentsOf(await parseTrack(tmp, content));

  group('读文件', () {
    test('GPX：每个 trkseg 和 rte 一段，坐标坏了的点跳过', () async {
      final t = await parseTrack(tmp, _gpx, 'morning.gpx');
      expect(t.name, 'morning');
      expect(t.pointCount, 5);
      expect(segmentsOf(t), [
        [
          (
            lat: 30.0001,
            lng: 104.0001,
            altitude: 500.5,
            time: DateTime.utc(2026, 8, 20, 1)
          ),
          (
            lat: 30.0002,
            lng: 104.0002,
            altitude: 501.0,
            time: DateTime.utc(2026, 8, 20, 1, 0, 10)
          ),
        ],
        [
          (
            lat: 30.1,
            lng: 104.1,
            altitude: null,
            time: DateTime.utc(2026, 8, 20, 2)
          ),
        ],
        [
          (lat: 31.0, lng: 105.0, altitude: null, time: null),
          (lat: 31.1, lng: 105.1, altitude: null, time: null),
        ],
      ]);
    });

    test('带命名空间前缀、带 BOM 的 GPX 一样读', () async {
      final plain = await read(_gpx);
      final prefixed = _gpx
          .replaceAllMapped(
              RegExp(r'<(/?)(gpx|trk|trkseg|trkpt|ele|time|rte|rtept)\b'),
              (m) => '<${m[1]}g:${m[2]}')
          .replaceFirst('xmlns=', 'xmlns:g=');
      expect(await read(prefixed), plain);
      expect(await read([0xEF, 0xBB, 0xBF, ...utf8.encode(_gpx)]), plain);
    });

    test('几兆的文件一块一块读进来，一个点也不错', () async {
      final b = StringBuffer(
          '<gpx version="1.1" xmlns="http://www.topografix.com/GPX/1/1"><trk><name>成都</name><trkseg>');
      final want = <Fix>[
        for (var i = 0; i < 30000; i++)
          (
            lat: 30 + i * 1e-5,
            lng: 104 + i * 1e-5,
            altitude: i % 7 == 0 ? null : i % 100 / 1,
            time: DateTime.utc(2026, 8, 20).add(Duration(seconds: i))
          )
      ];
      for (final p in want) {
        b.write('<trkpt lat="${p.lat}" lon="${p.lng}">'
            '${p.altitude == null ? '' : '<ele>${p.altitude}</ele>'}'
            '<time>${p.time!.toIso8601String()}</time></trkpt>');
      }
      b.write('</trkseg></trk></gpx>');
      expect(b.length, greaterThan(2 << 20));
      expect((await read('$b')).single, want);
    });

    test('KML：LineString、gx:Track、Point 各一段，多边形的边不算路', () async {
      const kml = '''<?xml version="1.0"?>
<kml xmlns="http://www.opengis.net/kml/2.2" xmlns:gx="http://www.google.com/kml/ext/2.2">
<Document>
  <Placemark><LineString><coordinates>
    104.0,30.0,10 104.1,30.1,20
  </coordinates></LineString></Placemark>
  <Placemark><Polygon><outerBoundaryIs><LinearRing><coordinates>
    1,1 2,2 3,3 1,1
  </coordinates></LinearRing></outerBoundaryIs></Polygon></Placemark>
  <Placemark><gx:Track>
    <when>2026-08-20T01:00:00Z</when><when>2026-08-20T01:01:00Z</when>
    <gx:coord>105 31 5</gx:coord><gx:coord>105.1 31.1</gx:coord>
  </gx:Track></Placemark>
  <Placemark><Point><coordinates>106,32</coordinates></Point></Placemark>
</Document></kml>''';
      expect(await read(kml), [
        [
          (lat: 30.0, lng: 104.0, altitude: 10.0, time: null),
          (lat: 30.1, lng: 104.1, altitude: 20.0, time: null),
        ],
        [
          (
            lat: 31.0,
            lng: 105.0,
            altitude: 5.0,
            time: DateTime.utc(2026, 8, 20, 1)
          ),
          (
            lat: 31.1,
            lng: 105.1,
            altitude: null,
            time: DateTime.utc(2026, 8, 20, 1, 1)
          ),
        ],
        [(lat: 32.0, lng: 106.0, altitude: null, time: null)],
      ]);
    });

    test('一条线的坐标比一次读进来的还长，断开处的数字不会被切成两半', () async {
      final want = [
        for (var i = 0; i < 20000; i++) (30 + i * 1e-6, 104.123456 + i * 1e-6)
      ];
      final kml = '<kml><LineString><coordinates>'
          '${want.map((p) => '${p.$2},${p.$1}').join('\n')}'
          '</coordinates></LineString></kml>';
      final got = (await read(kml)).single;
      expect([for (final p in got) (p.lat, p.lng)], want);
    });

    test('KMZ：读里面的 doc.kml', () async {
      const kml =
          '<kml><Placemark><LineString><coordinates>104,30 104.1,30.1</coordinates></LineString></Placemark></kml>';
      const other =
          '<kml><Point><coordinates>1,1</coordinates></Point></kml>';
      final archive = Archive()
        ..addFile(ArchiveFile('other.kml', other.length, utf8.encode(other)))
        ..addFile(ArchiveFile('doc.kml', kml.length, utf8.encode(kml)));
      expect((await read(ZipEncoder().encode(archive)!)).single.length, 2);
    });

    test('GeoJSON 各种几何，套几层都认', () async {
      const json = '''{"type":"FeatureCollection","features":[
        {"type":"Feature","geometry":{"type":"LineString","coordinates":[[104,30,1],[104.1,30.1]]}},
        {"type":"Feature","geometry":{"type":"GeometryCollection","geometries":[
          {"type":"MultiPoint","coordinates":[[105,31]]},
          {"type":"MultiLineString","coordinates":[[[1,2],[3,4]],[[5,6]]]}]}},
        {"type":"Feature","geometry":null},
        {"type":"Feature","geometry":{"type":"Point","coordinates":[106,32]}}
      ]}''';
      expect([
        for (final s in await read(json)) [for (final p in s) (p.lat, p.lng)]
      ], [
        [(30, 104), (30.1, 104.1)],
        [(31, 105)],
        [(2, 1), (4, 3)],
        [(6, 5)],
        [(32, 106)],
      ]);
      expect((await read(json)).first.first.altitude, 1);
    });

    test('不是轨迹文件的说认不出；是网页的一个点也没有', () async {
      await expectLater(read('nothing to see here'),
          throwsA(isA<FormatException>()));
      expect((await parseTrack(tmp, '<html><p>404</p></html>')).pointCount, 0);
    });
  });

  group('写进图层', () {
    late AppDb db;
    late int layer;
    setUp(() async {
      db = AppDb.forTesting(NativeDatabase.memory());
      layer = await db.insertLayer(TrackLayersCompanion.insert(
          name: 'a', colorValue: 1, createdAt: DateTime.now()));
    });
    tearDown(() => db.close());

    Future<({int inserted, int duplicates, int dropped})> counts(
        ImportedTrack track) async {
      final r = await TrackImport.ingest(db, track, layer);
      return (
        inserted: r.inserted,
        duplicates: r.duplicates,
        dropped: r.dropped
      );
    }

    test('几千个点分批写：路不断，再导一次全是本来就有的', () async {
      // 一格宽的一条直路，断在哪一批的接头上都看得出来。
      const n = 7001;
      final track = TrackBuilder();
      final start = DateTime.utc(2026, 8, 20);
      for (var i = 0; i < n; i++) {
        track.add(30, 104 + i * 3e-4,
            altitude: 500, time: start.add(Duration(seconds: i * 2)));
      }
      final built = track.build('t');
      expect(await counts(built),
          (inserted: n, duplicates: 0, dropped: 0));

      final want = FogCells()
        ..addLine(FogEngine.lngToGlobalX(104), FogEngine.latToGlobalY(30),
            FogEngine.lngToGlobalX(104 + (n - 1) * 3e-4),
            FogEngine.latToGlobalY(30));
      final tiles = await db.fogTilesForLayers([layer], FogEngine.tileZoom);
      expect({
        for (final t in tiles)
          FogCells.keyOf(t.tileX, t.tileY): base64Encode(t.bitmap)
      }, {
        for (final e in want.blocks.entries) e.key: base64Encode(e.value)
      });
      final points = await db.cleanPoints([layer]);
      expect(points.map((p) => p.altitude).toSet(), {500});
      expect(points.last.time.toUtc(),
          start.add(const Duration(seconds: (n - 1) * 2)));

      expect(await counts(built),
          (inserted: 0, duplicates: n, dropped: 0));
    });

    test('一个文件里几条轨迹时间重着：各是各的，不串成一条', () async {
      String trk(double lng) => '<trk><trkseg>${[
            for (var i = 0; i < 20; i++)
              '<trkpt lat="${30 + i * 1e-4}" lon="$lng">'
                  '<time>2026-08-20T01:00:${'$i'.padLeft(2, '0')}Z</time></trkpt>'
          ].join()}</trkseg><trkseg><trkpt lat="30.01" lon="$lng">'
          '<time>2026-08-20T01:05:00Z</time></trkpt></trkseg></trk>';
      final tmp = Directory.systemTemp.createTempSync('ej_two_tracks_');
      addTearDown(() => tmp.deleteSync(recursive: true));
      final file = '<gpx>${trk(104)}${trk(104.01)}</gpx>';
      final track = await parseTrack(tmp, file);
      expect(track.sources.toSet(), hasLength(2));
      expect(track.sources, [
        track.sources.first, track.sources.first,
        track.sources.last, track.sources.last, //
      ], reason: '一条轨迹里分几段，还是同一路');
      expect((await parseTrack(tmp, file)).sources, track.sources,
          reason: '换台设备、再导一次，也认得是同一路');

      await TrackImport.ingest(db, track, layer);
      final runs = TrackLink.runs(
          await db.cleanPoints([layer]),
          (p) => (
                lat: p.lat,
                lng: p.lng,
                tMs: p.time.millisecondsSinceEpoch,
                flags: p.flags,
                accuracy: p.accuracy,
              ));
      expect(runs.map((r) => r.length), unorderedEquals([20, 20, 1, 1]));
      expect(runs.map((r) => r.map((p) => p.lng).toSet().length),
          everyElement(1));
    });

    test('坐标不成立的不要；瞬移过去的留在库里但不画', () async {
      final t0 = DateTime.utc(2026, 8, 20);
      final track = (TrackBuilder()
            ..add(30, 104, time: t0)
            ..add(0, 0, time: t0.add(const Duration(seconds: 1)))
            ..add(91, 104, time: t0.add(const Duration(seconds: 2)))
            ..add(40, 110, time: t0.add(const Duration(seconds: 3)))
            ..add(30.0001, 104, time: t0.add(const Duration(seconds: 4))))
          .build('t');
      expect(await counts(track),
          (inserted: 3, duplicates: 0, dropped: 2));
      expect((await db.cleanPoints([layer])).map((p) => p.lat), [30, 30.0001]);
      expect([
        for (final p in await db.pointsForLayer(layer))
          if (p.flags & PointFlags.anomaly != 0) p.lat
      ], [40]);

      final at = (await TrackImport.ingest(db, track, layer)).focus!;
      expect((at.lat - 30).abs() + (at.lng - 104).abs(), lessThan(0.02),
          reason: '地图要带到走过的地方，坏掉的坐标不算');
    });

    test('跨好几年的几张照片，只跟那几秒上的点比', () async {
      final days = [for (var y = 2021; y < 2027; y++) DateTime.utc(y, 5, 1)];
      await db.insertPoints([
        for (final d in days)
          TrackPointsCompanion.insert(
              lat: 30, lng: 104, time: d, layerId: layer,
              accuracy: const Value(5)),
      ]);
      final secs = {
        for (final d in days.take(3)) d.millisecondsSinceEpoch ~/ 1000
      };
      expect(await db.pointDedupKeys(layer, secs),
          {for (final s in secs) AppDb.pointDedupKey(s, 30, 104)});
      expect(await db.pointDedupKeys(layer + 1, secs), isEmpty);

      final photos = TrackBuilder();
      for (final d in days) {
        photos
          ..cut()
          ..add(30, d.year == 2021 ? 104 : 105, time: d);
      }
      expect(await counts(photos.build('照片')),
          (inserted: 5, duplicates: 1, dropped: 0));
    });
  });
}
