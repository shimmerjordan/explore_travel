import 'dart:math' as math;
import 'dart:typed_data';

import '../../core/geo_math.dart' as geo;
import '../fog/fog_engine.dart';
import '../geo/coord_converter.dart';
import '../location/track_link.dart';

/// Track-point history turned into drawable line segments in Web-Mercator
/// **world coordinates** (x, y ∈ [0,1)), bucketed by z12 tile so a tile bake
/// only touches the segments near it. Pure data: no Flutter, no DB.
///
/// Consecutive fixes of the SAME layer are connected by the app-wide rule
/// ([TrackLink]), so a road breaks where the fog corridor breaks; anything else
/// is an isolated dot. Fog blocks (imported Fog of World data
/// that never had track points) join as faint dots so those areas aren't
/// blank on the heat map — the "迷雾块做底噪" the user asked for.
class HeatIndex {
  /// n × 4: x0, y0, x1, y1 in world coords. Degenerate (x0==x1, y0==y1) = dot.
  final Float32List segs;

  /// n: how many recorded steps a track segment stands for; 0..1 for fog
  /// blocks, by how busy they are.
  final Float32List weights;

  /// n: 0 = track, 1 = fog block.
  final Uint8List kinds;

  /// z12 bucket key → segment indices. Key = (tx << 12) | ty.
  final Map<int, Int32List> buckets;

  /// 缩小了看用的几份，由粗到细。见 [at]。
  final List<(int maxZoom, HeatIndex)> _coarse;

  const HeatIndex._(this.segs, this.weights, this.kinds, this.buckets,
      [this._coarse = const []]);

  static final HeatIndex empty = HeatIndex._(Float32List(0), Float32List(0),
      Uint8List(0), const <int, Int32List>{});

  /// 画 [zoom] 级该用哪一份。缩小以后一小段路还不到一个像素，几十万段叠着画很慢，也看不出
  /// 区别，所以换成「每个像素走过几次」。
  HeatIndex at(double zoom) {
    for (final (maxZoom, index) in _coarse) {
      if (zoom <= maxZoom) return index;
    }
    return this;
  }

  int get count => kinds.length;
  bool get isEmpty => count == 0;

  static const int bucketZoom = 12;
  static const int _bucketsPerAxis = 1 << bucketZoom;

  /// Visit every segment whose bbox intersects the world rect.
  void forEachIn(double x0, double y0, double x1, double y1,
      void Function(int i) fn) {
    if (isEmpty) return;
    final bx0 = (x0 * _bucketsPerAxis).floor().clamp(0, _bucketsPerAxis - 1);
    final bx1 = (x1 * _bucketsPerAxis).floor().clamp(0, _bucketsPerAxis - 1);
    final by0 = (y0 * _bucketsPerAxis).floor().clamp(0, _bucketsPerAxis - 1);
    final by1 = (y1 * _bucketsPerAxis).floor().clamp(0, _bucketsPerAxis - 1);
    // A segment spanning two buckets is listed in both; dedup only when the
    // query touches more than one bucket.
    final multi = bx0 != bx1 || by0 != by1;
    final seen = multi ? <int>{} : null;
    for (var bx = bx0; bx <= bx1; bx++) {
      for (var by = by0; by <= by1; by++) {
        final list = buckets[(bx << bucketZoom) | by];
        if (list == null) continue;
        for (final i in list) {
          if (seen != null && !seen.add(i)) continue;
          final o = i << 2;
          final sx0 = segs[o], sy0 = segs[o + 1], sx1 = segs[o + 2], sy1 = segs[o + 3];
          final minX = sx0 < sx1 ? sx0 : sx1, maxX = sx0 < sx1 ? sx1 : sx0;
          final minY = sy0 < sy1 ? sy0 : sy1, maxY = sy0 < sy1 ? sy1 : sy0;
          if (maxX < x0 || minX > x1 || maxY < y0 || minY > y1) continue;
          fn(i);
        }
      }
    }
  }

  // ─── Projection helpers（实现在 core/geo_math，这里只是保留调用名） ───

  static double lngToWorldX(double lng) => geo.lngToWorldX(lng);
  static double latToWorldY(double lat) => geo.latToWorldY(lat);
  static double worldXToLng(double x) => geo.worldXToLng(x);
  static double worldYToLat(double y) => geo.worldYToLat(y);
}

/// Packed input for [buildHeatIndex]. Points must already be filtered (clean,
/// in range) and sorted by time within each stretch; [breaks] says where the
/// stretches start. Fog arrays may be empty.
class HeatBuildInput {
  final Float64List lat;
  final Float64List lng;
  final List<int> timeMs;
  final Int32List layer;

  /// 每个点离前一个点原来隔了几步；读的时候跳过了中间几个，画的时候按步数补回亮度。
  final List<int>? steps;

  /// 从这几个点起另算一段，不与前一个点连线。
  final Set<int> breaks;
  final bool gcj02;

  /// Fog blocks: FOW global block coords (tileX/tileY of fog_tiles rows) and
  /// popcount (0..4096) of each block's bitmap.
  final Int32List fogBx;
  final Int32List fogBy;
  final Int32List fogPop;

  HeatBuildInput({
    required this.lat,
    required this.lng,
    required this.timeMs,
    required this.layer,
    this.steps,
    this.breaks = const {},
    required this.gcj02,
    Int32List? fogBx,
    Int32List? fogBy,
    Int32List? fogPop,
  })  : fogBx = fogBx ?? Int32List(0),
        fogBy = fogBy ?? Int32List(0),
        fogPop = fogPop ?? Int32List(0);

  int get pointCount => lat.length;
}

HeatIndex buildHeatIndex(HeatBuildInput input) {
  final n = input.pointCount;
  final nf = input.fogBx.length;
  if (n == 0 && nf == 0) return HeatIndex.empty;

  // Project every point once (with the base-map's datum shift baked in).
  final wx = Float64List(n);
  final wy = Float64List(n);
  for (var i = 0; i < n; i++) {
    var lat = input.lat[i], lng = input.lng[i];
    if (input.gcj02) {
      final g = CoordConverter.wgs84ToGcj02(lat, lng);
      lat = g.lat;
      lng = g.lng;
    }
    wx[i] = HeatIndex.lngToWorldX(lng);
    wy[i] = HeatIndex.latToWorldY(lat);
  }

  // Pass 1: decide connections. connected[i] = point i links to i+1.
  final connected = Uint8List(n);
  var segCount = 0;
  for (var i = 0; i + 1 < n; i++) {
    if (input.layer[i] != input.layer[i + 1]) continue;
    if (input.breaks.contains(i + 1)) continue;
    if (!TrackLink.connects(input.lat[i], input.lng[i], input.timeMs[i],
        input.lat[i + 1], input.lng[i + 1], input.timeMs[i + 1])) {
      continue;
    }
    connected[i] = 1;
    segCount++;
  }
  // Isolated points (no link either side) become dots.
  var dotCount = 0;
  for (var i = 0; i < n; i++) {
    final prevLinked = i > 0 && connected[i - 1] == 1;
    final nextLinked = connected[i] == 1;
    if (!prevLinked && !nextLinked) dotCount++;
  }
  final total = segCount + dotCount + nf;
  final segs = Float32List(total * 4);
  final weights = Float32List(total);
  final kinds = Uint8List(total);

  var k = 0;
  for (var i = 0; i < n; i++) {
    final prevLinked = i > 0 && connected[i - 1] == 1;
    final nextLinked = connected[i] == 1;
    if (nextLinked) {
      final o = k << 2;
      segs[o] = wx[i];
      segs[o + 1] = wy[i];
      segs[o + 2] = wx[i + 1];
      segs[o + 3] = wy[i + 1];
      weights[k] = (input.steps?[i + 1] ?? 1).toDouble();
      kinds[k] = 0;
      k++;
    } else if (!prevLinked) {
      final o = k << 2;
      segs[o] = wx[i];
      segs[o + 1] = wy[i];
      segs[o + 2] = wx[i];
      segs[o + 3] = wy[i];
      weights[k] = 1;
      kinds[k] = 0;
      k++;
    }
  }
  // Fog blocks: centre of each 64×64 block in world coords.
  const bw = FogEngine.bitmapWidth;
  const full = FogEngine.full;
  for (var i = 0; i < nf; i++) {
    final o = k << 2;
    var x = (input.fogBx[i] * bw + bw / 2) / full;
    var y = (input.fogBy[i] * bw + bw / 2) / full;
    if (input.gcj02) {
      final g = CoordConverter.wgs84ToGcj02(
          HeatIndex.worldYToLat(y), HeatIndex.worldXToLng(x));
      x = HeatIndex.lngToWorldX(g.lng);
      y = HeatIndex.latToWorldY(g.lat);
    }
    segs[o] = x;
    segs[o + 1] = y;
    segs[o + 2] = x;
    segs[o + 3] = y;
    // 线只有一格宽，一条街穿过一块才点亮六十来格：五条街就算这一块走熟了。按整块
    // 4096 格折算的话，底噪会淡到看不见。
    weights[k] = (input.fogPop[i] / (5 * bw)).clamp(0.0, 1.0);
    kinds[k] = 1;
    k++;
  }

  final fine = _bucketed(segs, weights, kinds);
  final coarse = <(int, HeatIndex)>[];
  for (var z = _coarseZoom; z >= 3; z -= 3) {
    coarse.insert(0, (z, _perPixel(coarse.isEmpty ? fine : coarse.first.$2, z)));
  }
  return HeatIndex._(fine.segs, fine.weights, fine.kinds, fine.buckets, coarse);
}

/// 从这一级往下，一个定位间隔走出的路已经和一个像素差不多长。
const _coarseZoom = 12;

/// [zoom] 级下，每个像素走过几次。迷雾块原样带过来。
HeatIndex _perPixel(HeatIndex from, int zoom) {
  final n = (256 << zoom).toDouble();
  final passes = <int, double>{};
  final fog = <int>[];
  for (var i = 0; i < from.count; i++) {
    if (from.kinds[i] == 1) {
      fog.add(i);
      continue;
    }
    final o = i << 2;
    final x0 = from.segs[o] * n, y0 = from.segs[o + 1] * n;
    final dx = from.segs[o + 2] * n - x0, dy = from.segs[o + 3] * n - y0;
    final steps = math.max(1, math.max(dx.abs(), dy.abs()).ceil());
    for (var j = 0; j < steps; j++) {
      final f = (j + 0.5) / steps;
      final cell = (y0 + dy * f).floor() * (256 << zoom) + (x0 + dx * f).floor();
      passes[cell] =
          (passes[cell] ?? 0) + math.max(1, from.weights[i] / steps);
    }
  }
  final total = passes.length + fog.length;
  final segs = Float32List(total * 4);
  final weights = Float32List(total);
  final kinds = Uint8List(total);
  var k = 0;
  void dot(double x, double y, double weight, int kind) {
    segs.setAll(k * 4, [x, y, x, y]);
    weights[k] = weight;
    kinds[k++] = kind;
  }

  for (final MapEntry(key: cell, value: count) in passes.entries) {
    dot((cell % (256 << zoom) + 0.5) / n, (cell ~/ (256 << zoom) + 0.5) / n,
        count, 0);
  }
  for (final i in fog) {
    dot(from.segs[i * 4], from.segs[i * 4 + 1], from.weights[i], 1);
  }
  return _bucketed(segs, weights, kinds);
}

/// Bucket by z12 tile (a segment spanning a bucket edge goes in both).
HeatIndex _bucketed(Float32List segs, Float32List weights, Uint8List kinds) {
  const per = 1 << HeatIndex.bucketZoom;
  final counts = <int, int>{};
  void visitBuckets(int i, void Function(int key) fn) {
    final o = i << 2;
    final x0 = segs[o], y0 = segs[o + 1], x1 = segs[o + 2], y1 = segs[o + 3];
    final bx0 = (math.min(x0, x1) * per).floor().clamp(0, per - 1);
    final bx1 = (math.max(x0, x1) * per).floor().clamp(0, per - 1);
    final by0 = (math.min(y0, y1) * per).floor().clamp(0, per - 1);
    final by1 = (math.max(y0, y1) * per).floor().clamp(0, per - 1);
    for (var bx = bx0; bx <= bx1; bx++) {
      for (var by = by0; by <= by1; by++) {
        fn((bx << HeatIndex.bucketZoom) | by);
      }
    }
  }

  for (var i = 0; i < kinds.length; i++) {
    visitBuckets(i, (key) => counts[key] = (counts[key] ?? 0) + 1);
  }
  final buckets = <int, Int32List>{
    for (final e in counts.entries) e.key: Int32List(e.value),
  };
  final fill = <int, int>{};
  for (var i = 0; i < kinds.length; i++) {
    visitBuckets(i, (key) {
      final at = fill[key] ?? 0;
      buckets[key]![at] = i;
      fill[key] = at + 1;
    });
  }
  return HeatIndex._(segs, weights, kinds, buckets);
}

/// Everything a heat tile bake needs. Immutable; a new instance is published
/// whenever the data or style changes.
class HeatSnapshot {
  final HeatIndex index;

  /// Intensity byte → premultiplied RGBA (see HeatPalette.lut).
  final Uint32List lut;

  /// Per-pass alpha multiplier (人生点点's 「曝光」). 1.0 = default.
  final double exposure;

  /// Stroke width multiplier (「粗细」). 1.0 = default.
  final double width;
  const HeatSnapshot({
    required this.index,
    required this.lut,
    required this.exposure,
    required this.width,
  });

  bool get isEmpty => index.isEmpty;
}

/// Growable Float32List: drawRawPoints wants one, and half a million boxed
/// doubles in a `List<double>` are slow to fill.
class Float32Buf {
  Float32List _buf = Float32List(256);
  int _len = 0;
  bool get isEmpty => _len == 0;
  void _grow(int need) {
    if (_len + need <= _buf.length) return;
    final n = Float32List(math.max(_buf.length * 2, _len + need));
    n.setRange(0, _len, _buf);
    _buf = n;
  }

  void add(double a) {
    _grow(1);
    _buf[_len++] = a;
  }

  void add2(double a, double b) {
    _grow(2);
    _buf[_len++] = a;
    _buf[_len++] = b;
  }

  void add4(double a, double b, double c, double d) {
    _grow(4);
    _buf[_len++] = a;
    _buf[_len++] = b;
    _buf[_len++] = c;
    _buf[_len++] = d;
  }

  Float32List view() => Float32List.sublistView(_buf, 0, _len);
}
