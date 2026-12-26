import 'dart:math' as math;
import 'dart:typed_data';

import 'package:drift/drift.dart' show QueryRow, Variable;

import '../../core/prefs.dart';
import '../../data/db/database.dart';
import '../fog/fog_engine.dart';
import '../location/point_filter.dart';
import '../location/track_link.dart';
import '../stats/distinct_tracks.dart';
import '../stats/off_main.dart';
import '../stats/record_spans.dart';
import '../stats/sample_points.dart';
import 'heat_source.dart';

/// 热图看的是哪段时间；null 是不限。
(DateTime?, DateTime?) heatTimeWindow(AppSettings s) {
  DateTime? at(int ms) =>
      ms > 0 ? DateTime.fromMillisecondsSinceEpoch(ms) : null;
  final now = DateTime.now();
  return switch (s.heatRange) {
    1 => (DateTime(now.year), null),
    2 => (now.subtract(const Duration(days: 30)), null),
    3 => (at(s.heatRangeFromMs), at(s.heatRangeToMs)),
    _ => (null, null),
  };
}

/// 决定要读哪些记录的几项设置。只有它们变了才值得重读一遍库。
typedef HeatDataKey = ({int range, int fromMs, int toMs, bool fog});

HeatDataKey heatDataKey(AppSettings s) => (
      range: s.heatRange,
      fromMs: s.heatRangeFromMs,
      toMs: s.heatRangeToMs,
      fog: s.heatFogBaseline,
    );

/// 把热图要画的路理成 [HeatIndex]，全程不占界面 isolate。[from]、[to] 只管轨迹；[fog]
/// 决定走过但没有轨迹的迷雾块要不要垫个底。
Future<HeatIndex> loadHeatIndex(
  AppDb db,
  List<int> layerIds, {
  DateTime? from,
  DateTime? to,
  required bool gcj02,
  required bool fog,
}) =>
    offMain(db,
        _job(layerIds, _sec(from) ?? 0, _sec(to) ?? 1 << 40, gcj02, fog));

int? _sec(DateTime? t) => t == null ? null : t.millisecondsSinceEpoch ~/ 1000;

Future<HeatIndex> Function(AppDb) _job(
        List<int> layerIds, int from, int to, bool gcj02, bool fog) =>
    (db) => _Loader(db, layerIds, from, to).load(gcj02, fog);

class _Loader {
  _Loader(this.db, this.layerIds, this.from, this.to);

  final AppDb db;
  final List<int> layerIds;
  final int from, to;

  final _lat = BytesBuilder(copy: false), _lng = BytesBuilder(copy: false);
  final _timeMs = <int>[], _layer = <int>[], _steps = <int>[];
  final _breaks = <int>{};
  final _fogX = <int>[], _fogY = <int>[], _fogPop = <int>[];

  /// 隔这么多秒取一个点就够：光迹二十多米宽，四秒里少画的那点弯看不出来，每秒一个点的
  /// 记录却只用读四分之一。
  static const _gapSec = 4;

  Future<HeatIndex> load(bool gcj02, bool fog) async {
    final again = await _again();
    for (final layer in layerIds) {
      await _points(layer, again[layer] ?? const []);
      if (fog) await _fog(layer);
    }
    return buildHeatIndex(HeatBuildInput(
      lat: _lat.takeBytes().buffer.asFloat64List(),
      lng: _lng.takeBytes().buffer.asFloat64List(),
      timeMs: _timeMs,
      layer: Int32List.fromList(_layer),
      steps: _steps,
      breaks: _breaks,
      gcj02: gcj02,
      fogBx: Int32List.fromList(_fogX),
      fogBy: Int32List.fromList(_fogY),
      fogPop: Int32List.fromList(_fogPop),
    ));
  }

  /// 同一趟记进了两个图层的只算走过一次：每个图层里哪几次不要，按时间排好。
  Future<Map<int, List<RecordSpan>>> _again() async {
    if (layerIds.length < 2) return const {};
    final shown = [
      for (final s in await recordedSpans(db))
        if (layerIds.contains(s.layerId)) s
    ];
    final again = await repeatedSpans(db, shown);
    final out = <int, List<RecordSpan>>{};
    for (final s in shown.reversed) {
      if (again.contains(s)) (out[s.layerId] ??= []).add(s);
    }
    return out;
  }

  Future<void> _points(int layer, List<RecordSpan> again) async {
    var source = -1, lastId = 0, lastSec = 0, skip = 0;
    bool wanted(QueryRow r) {
      final sec = r.data['time'] as int;
      while (skip < again.length && _sec(again[skip].end)! < sec) {
        skip++;
      }
      return skip == again.length || sec < _sec(again[skip].start)!;
    }

    await for (final all
        in samplePoints(db, layer, _gapSec, from: from, to: to)) {
      final rows = again.isEmpty ? all : all.where(wanted).toList();
      for (final (n, track) in distinctTracks(rows, _fixOf).indexed) {
        final flags = track.first.data['flags'] as int;
        // 一批的开头多半接着上一批往下走。
        if (n > 0 || PointFlags.sourceOf(flags) != source) {
          _breaks.add(_timeMs.length);
        }
        source = PointFlags.sourceOf(flags);
        final lat = Float64List(track.length), lng = Float64List(track.length);
        for (final (i, r) in track.indexed) {
          lat[i] = r.data['lat'] as double;
          lng[i] = r.data['lng'] as double;
          if ((r.data['flags'] as int) & PointFlags.segmentStart != 0) {
            _breaks.add(_timeMs.length);
          }
          // 记录时编号是连着的，差几就是跳过了几步。导入和合并过的不连着，当成一步。
          final id = r.data['id'] as int, sec = r.data['time'] as int;
          final n = id - lastId;
          _steps.add(n >= 1 && n <= math.min(sec - lastSec, _gapSec) ? n : 1);
          lastId = id;
          lastSec = sec;
          _timeMs.add(sec * 1000);
          _layer.add(layer);
        }
        _lat.add(lat.buffer.asUint8List());
        _lng.add(lng.buffer.asUint8List());
      }
    }
  }

  static TrackFix _fixOf(QueryRow r) => (
        lat: r.data['lat'] as double,
        lng: r.data['lng'] as double,
        tMs: (r.data['time'] as int) * 1000,
        flags: r.data['flags'] as int,
        accuracy: null,
      );

  Future<void> _fog(int layer) => eachFogBlock(db, layer, (x, y, cells) {
        _fogX.add(x);
        _fogY.add(y);
        _fogPop.add(cells);
      });
}

/// 把一个图层的迷雾一块一块过一遍：在哪儿、点亮了几格。
Future<void> eachFogBlock(
    AppDb db, int layer, void Function(int x, int y, int cells) visit) async {
  var x = -1, y = -1;
  while (true) {
    final rows = await db.customSelect(
        'SELECT tile_x, tile_y, bitmap FROM fog_tiles '
        'WHERE layer_id = ? AND zoom = ? AND (tile_x, tile_y) > (?, ?) '
        'ORDER BY tile_x, tile_y LIMIT 4000',
        variables: [
          for (final v in [layer, FogEngine.tileZoom, x, y]) Variable(v)
        ]).get();
    if (rows.isEmpty) return;
    for (final r in rows) {
      x = r.data['tile_x'] as int;
      y = r.data['tile_y'] as int;
      var cells = 0;
      for (var b in r.data['bitmap'] as Uint8List) {
        for (; b != 0; b &= b - 1) {
          cells++;
        }
      }
      visit(x, y, cells);
    }
  }
}
