import 'dart:convert';
import 'dart:io';
import 'dart:isolate';
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:archive/archive.dart';
import 'package:drift/drift.dart' show Value;
import 'package:flutter/foundation.dart' show compute;
import 'package:path/path.dart' as p;
import 'package:xml/xml_events.dart';

import '../../core/geo_math.dart' show haversineMeters;
import '../../data/db/database.dart';
import '../fog/fog_cells.dart';
import '../fog/fog_engine.dart';
import '../location/point_filter.dart';
import '../location/track_link.dart';
import '../location/trail.dart';
import '../stats/off_main.dart';

/// 从轨迹文件或照片里读到的点。挨着放在一整块内存里，上百万个点也只占几十 MB。
class ImportedTrack {
  const ImportedTrack(this.name, this.fixes, this.starts, this.sources);

  final String name;

  /// 每个点四个数：纬度、经度、海拔、时间（毫秒），文件里没写的是 NaN。
  final Float64List fixes;

  /// 每一段从第几个点开始。同一段里的点连成线，段与段之间不连。
  final List<int> starts;

  /// 每一段是哪一路的（[PointFlags.sourceOf]）。一个文件里可能有几条轨迹，时间还重着。
  final List<int> sources;

  int get pointCount => fixes.length ~/ 4;
}

/// 一个点一个点地攒出一条 [ImportedTrack]。
class TrackBuilder {
  var _fixes = Float64List(1 << 12);
  var _n = 0, _source = 0;
  final _starts = <int>[], _sources = <int>[];
  bool _joined = false;

  /// 后面的点另起一段。
  void cut() => _joined = false;

  /// 后面的点是另一条轨迹。
  void cutTrack() {
    cut();
    _source = 0;
  }

  void add(double lat, double lng, {double? altitude, DateTime? time}) {
    if (!_joined) {
      // 编号从头一个点算出来：同一条轨迹不管导几次、在哪台设备上导，都是同一路。
      if (_source == 0) {
        final sec = (time?.millisecondsSinceEpoch ?? 0) ~/ 1000;
        _source = [(lat * 1e6).round(), (lng * 1e6).round()].fold(
                sec, (h, v) => (h * 31 + v) % PointFlags.maxSource) +
            1;
      }
      _starts.add(_n);
      _sources.add(_source);
    }
    _joined = true;
    final at = _n++ * 4;
    if (at == _fixes.length) {
      _fixes = Float64List(at * 2)..setAll(0, _fixes);
    }
    _fixes[at] = lat;
    _fixes[at + 1] = lng;
    _fixes[at + 2] = altitude ?? double.nan;
    _fixes[at + 3] = time?.millisecondsSinceEpoch.toDouble() ?? double.nan;
  }

  ImportedTrack build(String name) =>
      ImportedTrack(name, _fixes.sublist(0, _n * 4), _starts, _sources);
}

/// 写进去几个点、有几个本来就在图层里、几个坐标不成立没有要，地图去哪儿能看到它们。
typedef IngestResult = ({
  int inserted,
  int duplicates,
  int dropped,
  ({double lat, double lng, double zoom})? focus,
});

/// 读常见的轨迹文件（GPX、KML、KMZ、GeoJSON，世界迷雾、两步路、Strava、佳明这些应用导出的
/// 都是），写成自己的轨迹点和迷雾。导出在 `track_export.dart`；世界迷雾的 Sync 文件夹不是
/// 轨迹文件，在 `services/fog/fow_compat.dart`。
abstract final class TrackImport {
  /// 照内容认格式，不看扩展名：从别的应用转过来的文件常常没有扩展名。
  static Future<ImportedTrack> parseFile(File file) =>
      compute(_parse, file.path);

  static Future<ImportedTrack> _parse(String path) async {
    final out = TrackBuilder();
    final file = File(path);
    final head = await file.openRead(0, 512).expand((b) => b).toList();
    final text = utf8.decode(head, allowMalformed: true).trimLeft();
    if (text.startsWith('PK')) {
      await _readXml(Stream.value(_kmlInside(await file.readAsBytes())), out);
    } else if (text.startsWith('<')) {
      await _readXml(file.openRead(), out);
    } else if (text.startsWith('{') || text.startsWith('[')) {
      _readGeoJson(jsonDecode(await file.readAsString()), out);
    } else {
      throw const FormatException('认不出的格式');
    }
    return out.build(p.basenameWithoutExtension(path));
  }

  static List<int> _kmlInside(Uint8List zip) {
    final kmls = [
      for (final f in ZipDecoder().decodeBytes(zip).files)
        if (f.isFile && f.name.toLowerCase().endsWith('.kml')) f
    ];
    if (kmls.isEmpty) throw const FormatException('压缩包里没有 .kml');
    return kmls
        .firstWhere((f) => p.basename(f.name).toLowerCase() == 'doc.kml',
            orElse: () => kmls.first)
        .content as List<int>;
  }

  /// GPX 和 KML 用的标签不重名，一起认。边读边取，不搭整棵树：几十兆的文件搭成树要一个 GB。
  static Future<void> _readXml(
      Stream<List<int>> bytes, TrackBuilder out) async {
    // 正在攒哪个标签里的字；太长的会分几次来。
    final text = StringBuffer();
    var reading = false;
    double? lat, lng, altitude;
    DateTime? time;
    // KML 的多边形里也有 coordinates，那不是走过的路。
    var inShape = false;
    // gx:Track 里时间和坐标各排各的，按顺序对上。
    final whens = <DateTime?>[], coords = <String>[];

    void end(String tag) {
      reading = false;
      switch (tag) {
        case 'ele':
          altitude = double.tryParse('$text'.trim());
        case 'time':
          time = DateTime.tryParse('$text'.trim());
        case 'trkpt' || 'rtept':
          if ((lat, lng) case (final lat?, final lng?)) {
            out.add(lat, lng, altitude: altitude, time: time);
          }
        case 'when':
          whens.add(DateTime.tryParse('$text'.trim()));
        case 'coord':
          coords.add('$text'.trim());
        case 'Track':
          for (final (i, c) in coords.indexed) {
            _addCoord(c.split(RegExp(r'\s+')), out,
                time: i < whens.length ? whens[i] : null);
          }
        case 'coordinates' when inShape:
          for (final m in RegExp(r'\S+').allMatches('$text')) {
            _addCoord(m[0]!.split(','), out);
          }
        case 'LineString' || 'Point':
          inShape = false;
      }
    }

    final batches = bytes
        .transform(const Utf8Decoder(allowMalformed: true))
        .toXmlEvents();
    await for (final events in batches) {
      for (final e in events) {
        switch (e) {
          case XmlTextEvent() when reading:
            text.write(e.value);
          case XmlStartElementEvent():
            final tag = e.localName;
            switch (tag) {
              case 'trk' || 'rte' || 'Placemark':
                out.cutTrack();
              case 'trkseg':
                out.cut();
              case 'trkpt' || 'rtept':
                double? read(String name) => double.tryParse(e.attributes
                        .where((a) => a.localName == name)
                        .firstOrNull
                        ?.value ??
                    '');
                lat = read('lat');
                lng = read('lon');
                altitude = null;
                time = null;
              case 'LineString' || 'Point':
                inShape = true;
                out.cut();
              case 'Track':
                whens.clear();
                coords.clear();
                out.cut();
              case 'ele' || 'time' || 'when' || 'coord' || 'coordinates':
                reading = true;
                text.clear();
            }
            if (e.isSelfClosing) end(tag);
          case XmlEndElementEvent():
            end(e.localName);
          default:
        }
      }
    }
  }

  /// [parts] 是经度、纬度、海拔（可以没有）。
  static void _addCoord(List<String> parts, TrackBuilder out,
      {DateTime? time}) {
    if (parts.length < 2) return;
    final lng = double.tryParse(parts[0]), lat = double.tryParse(parts[1]);
    if (lat == null || lng == null) return;
    out.add(lat, lng,
        altitude: parts.length > 2 ? double.tryParse(parts[2]) : null,
        time: time);
  }

  static void _readGeoJson(Object? node, TrackBuilder out) {
    void line(Object? coords) {
      out.cut();
      if (coords is! List) return;
      for (final c in coords) {
        if (c is! List || c.length < 2) continue;
        if ((c[0], c[1]) case (final num lng, final num lat)) {
          final altitude = c.length > 2 ? c[2] : null;
          out.add(lat.toDouble(), lng.toDouble(),
              altitude: altitude is num ? altitude.toDouble() : null);
        }
      }
    }

    if (node is! Map) return;
    Iterable<Object?> list(String key) =>
        node[key] is List ? node[key] as List : const [];
    switch (node['type']) {
      case 'FeatureCollection':
        for (final f in list('features')) {
          _readGeoJson(f, out);
        }
      case 'Feature':
        out.cutTrack();
        _readGeoJson(node['geometry'], out);
      case 'GeometryCollection':
        for (final g in list('geometries')) {
          _readGeoJson(g, out);
        }
      case 'LineString' || 'MultiPoint':
        line(node['coordinates']);
      case 'MultiLineString':
        list('coordinates').forEach(line);
      case 'Point':
        line([node['coordinates']]);
    }
  }

  /// 没有时间戳的点按这个速度补时间，见 [ingest]。
  static const double _synthSpeedMps = 20;

  /// 把 [track] 写进图层并点亮沿途迷雾，[onProgress] 报写到第几个点。
  ///
  /// 画线规则与世界迷雾导入轨迹一致：同一段里相邻点相距 2 km 以内就连成一格宽的
  /// 直线。App 自己导出的文件已经按录制时的断点分好段，所以导回来的迷雾与原来逐格
  /// 相同。已有的点只是不重复入库，迷雾照样画一遍（并集，画多少次都一样）——清过
  /// 迷雾之后重新导入同一个文件也能恢复。
  ///
  /// 没有时间戳的点（多数 KML / GeoJSON）补一个说得通的时钟：同段内按 20 m/s 推进，
  /// 段与段之间隔开到一定不会被连起来。以前一律隔 1 秒，相距几百米的两个顶点就成了
  /// 「瞬移」，被噪点过滤剔掉，画出来只剩零星几个点。
  static Future<IngestResult> ingest(
      AppDb db, ImportedTrack track, int layerId,
      {void Function(int done)? onProgress}) async {
    final port = onProgress == null ? null : ReceivePort();
    port?.listen((n) => onProgress!(n as int));
    try {
      return await offMain(db, _ingestJob(track, layerId, port?.sendPort));
    } finally {
      port?.close();
    }
  }

  static Future<IngestResult> Function(AppDb) _ingestJob(
          ImportedTrack track, int layerId, SendPort? progress) =>
      (db) => _Ingest(db, track, layerId, progress).run();
}

class _Ingest {
  _Ingest(this.db, this.track, this.layerId, this.progress);

  final AppDb db;
  final ImportedTrack track;
  final int layerId;
  final SendPort? progress;

  late final _fixes = track.fixes;
  final _batch = <({int i, int ms, int flags})>[];
  int _inserted = 0, _duplicates = 0, _dropped = 0;

  double _lat(int i) => _fixes[i * 4];
  double _lng(int i) => _fixes[i * 4 + 1];

  /// 每个点在补出来的时钟上是第几秒，最后多一个总数。
  Iterable<int> _clock() sync* {
    var sec = 0;
    for (final (first, end, _) in _segments()) {
      for (var i = first; i < end; i++) {
        if (i > first) {
          final gap =
              haversineMeters(_lat(i - 1), _lng(i - 1), _lat(i), _lng(i));
          // 坐标写坏了的点算不出距离，它自己随后也会被丢掉。
          sec += gap.isFinite
              ? math.max(1, (gap / TrackImport._synthSpeedMps).ceil())
              : 1;
        }
        yield sec;
      }
      sec += TrackLink.maxPauseSec * 2;
    }
    yield sec;
  }

  /// 每一段从第几个点起、到第几个点前为止、是哪一路的。
  Iterable<(int, int, int)> _segments() sync* {
    for (final (s, first) in track.starts.indexed) {
      yield (
        first,
        s + 1 < track.starts.length ? track.starts[s + 1] : track.pointCount,
        track.sources[s]
      );
    }
  }

  Future<IngestResult> run() async {
    final base =
        DateTime.now().millisecondsSinceEpoch - _clock().last * 1000;
    final clock = _clock().iterator;
    final cells = FogCells();
    PointSample? before; // 上一段的最后一个点
    for (final (first, end, source) in _segments()) {
      var path = <(double, double)>[];
      final gate = NoiseGate();
      for (var i = first; i < end; i++) {
        clock.moveNext();
        final time = _fixes[i * 4 + 3];
        final ms = time.isNaN ? base + clock.current * 1000 : time.toInt();
        final p = PointSample(_lat(i), _lng(i), ms);
        final opening = gate.last == null;
        var flags = gate.next(p);
        if (flags == null) {
          _dropped++;
          continue;
        }
        if (flags & PointFlags.anomaly == 0) {
          // 文件里分成两段、按时间和距离看却连得上的，记下来：回放、再导出都是照着点
          // 重新分段的，不记就又连成一条线。
          if (opening &&
              before != null &&
              TrackLink.connects(
                  before.lat, before.lng, before.timeMs, p.lat, p.lng, ms)) {
            flags |= PointFlags.segmentStart;
          }
          if (flags & PointFlags.segmentStart != 0) {
            FogEngine.tracePath(cells, path);
            path = [];
          }
          path.add((p.lat, p.lng));
        }
        _batch.add((i: i, ms: ms, flags: flags | PointFlags.ofSource(source)));
        if (_batch.length < 2000) continue;
        await _flush();
        // 画过的只留最后一个点，好和后面的接上。
        FogEngine.tracePath(cells, path);
        path = [if (path.isNotEmpty) path.last];
        progress?.send(i);
      }
      FogEngine.tracePath(cells, path);
      before = gate.last ?? before;
    }
    await _flush();
    await FogEngine(db).mergeCells(cells, layerId);
    return (
      inserted: _inserted,
      duplicates: _duplicates,
      dropped: _dropped,
      focus: FogEngine.focusOn(cells),
    );
  }

  /// 已经在图层里的不再写一遍。文件里自己重复的也算，所以一批里的要互相比。
  Future<void> _flush() async {
    if (_batch.isEmpty) return;
    final had = await db.pointDedupKeys(layerId, {
      for (final p in _batch) p.ms ~/ 1000,
    });
    final rows = [
      for (final p in _batch)
        if (had.add(AppDb.pointDedupKey(p.ms ~/ 1000, _lat(p.i), _lng(p.i))))
          TrackPointsCompanion.insert(
            lat: _lat(p.i),
            lng: _lng(p.i),
            time: DateTime.fromMillisecondsSinceEpoch(p.ms),
            layerId: layerId,
            altitude: Value(switch (_fixes[p.i * 4 + 2]) {
              final a when a.isNaN => null,
              final a => a,
            }),
            flags: Value(p.flags),
          ),
    ];
    if (rows.isNotEmpty) await db.insertPoints(rows);
    _inserted += rows.length;
    _duplicates += _batch.length - rows.length;
    _batch.clear();
  }
}
