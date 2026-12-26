import 'dart:convert';
import 'dart:io';

import 'package:drift/drift.dart' show Variable;

import '../../data/db/database.dart';
import '../location/point_filter.dart' show PointFlags;
import '../location/track_link.dart';
import '../stats/off_main.dart';

/// 把一个图层的轨迹写成 GPX 1.1 或 KML 2.2，返回写了几个点。
///
/// 分段与地图上画出来的线一致（[TrackLink]）：断开的地方另起一段，不会把昨天的终点和今天的
/// 起点连成一条直线；瞬移点和精度太差的点不导出。所以导进世界迷雾或导回本应用，点亮的格子
/// 与原来相同。手机和车机一起录的，各写成一条轨迹。
///
/// 一边从库里读一边往文件里写：记了一年的图层有上百万个点，先都读进内存手机就闪退了。
Future<int> exportTrack(AppDb db, TrackLayer layer, File to,
        {required bool kml}) =>
    offMain(db, _job(layer, to.path, kml));

Future<int> Function(AppDb) _job(TrackLayer layer, String path, bool kml) =>
    (db) async {
      final text = StringBuffer();
      final doc = kml ? _Kml(text, layer) : _Gpx(text, layer);
      final file = await File(path).open(mode: FileMode.write);
      const source = '(flags >> 8 & ${PointFlags.maxSource})';
      var count = 0;
      try {
        final tracks = await db.customSelect(
            'SELECT $source AS source, MIN(time) AS first, MAX(time) AS last '
            'FROM track_points WHERE layer_id = ? GROUP BY 1 ORDER BY 2, 1',
            variables: [Variable(layer.id)]).get();
        for (final t in tracks) {
          doc.begin();
          final cutter = TrackCutter();
          var sec = t.data['first'] as int, id = -1;
          while (true) {
            final rows = await db.customSelect(
                'SELECT id, time, lat, lng, altitude, accuracy, flags '
                'FROM track_points WHERE layer_id = ? AND (time, id) > (?, ?) '
                'AND time <= ? AND $source = ? '
                'AND flags & ${PointFlags.anomaly} = 0 '
                'ORDER BY time, id LIMIT 5000',
                variables: [
                  Variable(layer.id),
                  Variable(sec),
                  Variable(id),
                  Variable(t.data['last'] as int),
                  Variable(t.data['source'] as int),
                ]).get();
            if (rows.isEmpty) break;
            for (final r in rows) {
              sec = r.data['time'] as int;
              id = r.data['id'] as int;
              final fix = (
                lat: r.data['lat'] as double,
                lng: r.data['lng'] as double,
                tMs: sec * 1000,
                flags: r.data['flags'] as int,
                accuracy: r.data['accuracy'] as double?,
              );
              final joined = cutter.next(fix);
              if (joined == null) continue;
              count++;
              doc.point(fix, r.data['altitude'] as double?, joined: joined);
            }
            await file.writeString('$text');
            text.clear();
          }
          doc.end();
        }
        doc.close();
        await file.writeString('$text');
      } finally {
        await file.close();
      }
      return count;
    };

abstract class _Doc {
  _Doc(this.out);
  final StringSink out;

  /// 开始一条轨迹。
  void begin();
  void point(TrackFix p, double? altitude, {required bool joined});
  void end();
  void close();
}

class _Gpx extends _Doc {
  _Gpx(super.out, TrackLayer layer) : _name = _esc(layer.name) {
    out.write('<?xml version="1.0" encoding="UTF-8"?>\n'
        '<gpx version="1.1" creator="Explore Journal" '
        'xmlns="http://www.topografix.com/GPX/1/1">\n');
  }

  final String _name;
  bool _open = false;

  @override
  void begin() => out.write('<trk><name>$_name</name>\n');

  @override
  void point(TrackFix p, double? altitude, {required bool joined}) {
    if (!joined) {
      _endSegment();
      out.write('<trkseg>\n');
      _open = true;
    }
    final time = DateTime.fromMillisecondsSinceEpoch(p.tMs, isUtc: true);
    out.write('<trkpt lat="${p.lat}" lon="${p.lng}">');
    if (altitude != null) out.write('<ele>$altitude</ele>');
    out.write('<time>${time.toIso8601String()}</time></trkpt>\n');
  }

  void _endSegment() {
    if (_open) out.write('</trkseg>\n');
    _open = false;
  }

  @override
  void end() {
    _endSegment();
    out.write('</trk>\n');
  }

  @override
  void close() => out.write('</gpx>\n');
}

class _Kml extends _Doc {
  _Kml(super.out, TrackLayer layer) : _name = _esc(layer.name) {
    // KML 的颜色是 aabbggrr，与 ARGB 的红蓝相反。
    final color = layer.pathColor ?? layer.colorValue;
    String hex(int shift) =>
        ((color >> shift) & 0xFF).toRadixString(16).padLeft(2, '0');
    out.write('<?xml version="1.0" encoding="UTF-8"?>\n'
        '<kml xmlns="http://www.opengis.net/kml/2.2"><Document>'
        '<name>$_name</name>\n'
        '<Style id="trk"><LineStyle>'
        '<color>${hex(24)}${hex(0)}${hex(8)}${hex(16)}</color>'
        '<width>4</width></LineStyle></Style>\n');
  }

  final String _name;

  /// 这一段的第一个点，等第二个来了才知道写成线还是点：只有一个点的 LineString 不合法。
  String? _first;
  bool _line = false;

  @override
  void begin() => out.write('<Placemark><name>$_name</name>'
      '<styleUrl>#trk</styleUrl><MultiGeometry>\n');

  @override
  void point(TrackFix p, double? altitude, {required bool joined}) {
    final at = '${p.lng},${p.lat}';
    if (!joined) {
      _endSegment();
      _first = at;
      return;
    }
    if (!_line) {
      out.write('<LineString><tessellate>1</tessellate><coordinates>$_first');
      _line = true;
    }
    out.write(' $at');
  }

  void _endSegment() {
    if (_line) {
      out.write('</coordinates></LineString>\n');
    } else if (_first != null) {
      out.write('<Point><coordinates>$_first</coordinates></Point>\n');
    }
    _line = false;
    _first = null;
  }

  @override
  void end() {
    _endSegment();
    out.write('</MultiGeometry></Placemark>\n');
  }

  @override
  void close() => out.write('</Document></kml>\n');
}

String _esc(String s) => const HtmlEscape(HtmlEscapeMode.element)
    .convert(s.replaceAll(RegExp(r'[\x00-\x08\x0B\x0C\x0E-\x1F]'), ''));
