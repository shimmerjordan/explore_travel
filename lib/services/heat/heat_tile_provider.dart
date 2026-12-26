import 'dart:async';
import 'dart:math' as math;
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:flutter/foundation.dart';

import '../../core/prefs.dart';
import '../map/fog_raster.dart' show TrailWidth;
import 'heat_palette.dart';
import 'heat_source.dart';

// Baked "personal heat map" tiles: every walked segment is stroked twice
// (a wide soft halo + a narrow core) with **additive** blending, so streets
// walked ten times glow ten times brighter and saturate to the palette's
// white peak — the Strava / 人生点点 look. The accumulated coverage is then
// pushed through the palette LUT.
//
// 只有 3D 热图（heat_tilt_screen / tile3d_engine）在用。

/// 亮芯在 [zoom] 级、边长 [dim] 的瓦片上画多宽（瓦片像素）。外圈光晕是它的两倍，
/// 正好等于这条路在迷雾里的宽度（[TrailWidth]），两张图上同一条路一样粗。
///
/// 亮芯只占一半：叠加是按定位点一段段加上去的，芯子越宽、相邻两段重叠越多，走过
/// 一次的路就会和走过几十次的一样白。
double heatStrokePx(double zoom, double widthMul, {int dim = 256}) =>
    TrailWidth.radiusAt(zoom) * widthMul * (dim / 256.0);

/// Highest zoom at which fog blocks are drawn as heat baseline (block = 64 px
/// there; one level further they are 128 px slabs).
const int kHeatFogBaselineMaxZoom = 14;

/// Side length in tile px of one fog block (64 fog cells; 1 cell = 1 px @z14).
double heatFogBlockPx(int z, {int dim = 256}) =>
    (64.0 * math.pow(2.0, z - 14).toDouble() * (dim / 256.0)).clamp(1.0, 512.0);

/// Bake one heat tile. Never throws: any failure yields a transparent tile.
Future<ui.Image> bakeHeatTile(
    HeatSnapshot snap, int tx, int ty, int z, int dim) async {
  if (!snap.isEmpty) {
    try {
      final img = await _bakeHeatTile(snap, tx, ty, z, dim);
      if (img != null) return img;
    } catch (e) {
      debugPrint('[HEAT] bake $z/$tx/$ty failed: $e');
    }
  }
  final rec = ui.PictureRecorder();
  ui.Canvas(rec);
  return rec.endRecording().toImage(dim, dim);
}

Future<ui.Image?> _bakeHeatTile(
    HeatSnapshot snap, int tx, int ty, int z, int dim) async {
  final scale = (1 << z).toDouble();
  final core = heatStrokePx(z.toDouble(), snap.width, dim: dim);
  final wide = core * 2;
  final blockPx = heatFogBlockPx(z, dim: dim);
  final marginPx = math.max(wide, blockPx) / 2 + 1;
  final tileWorld = 1.0 / scale;
  final mWorld = marginPx / dim * tileWorld;
  final wx0 = tx / scale - mWorld, wx1 = (tx + 1) / scale + mWorld;
  final wy0 = ty / scale - mWorld, wy1 = (ty + 1) / scale + mWorld;

  final lines = Float32Buf();
  // 缩小了看，一个像素顶好多步：按步数分档，每档一次画完。
  final dots = <int, Float32Buf>{};
  // Fog blocks binned by weight (8 alpha steps → 8 draw calls, not 4k).
  final fogBins = List.generate(8, (_) => Float32Buf());
  final index = snap.index.at(z.toDouble());
  final segs = index.segs;
  index.forEachIn(wx0, wy0, wx1, wy1, (i) {
    final o = i << 2;
    final px0 = (segs[o] * scale - tx) * dim;
    final py0 = (segs[o + 1] * scale - ty) * dim;
    final px1 = (segs[o + 2] * scale - tx) * dim;
    final py1 = (segs[o + 3] * scale - ty) * dim;
    if (index.kinds[i] == 1) {
      // Past z14 a fog block is ≥128 px: as a flat square it reads as a grey
      // slab on the map, not "faint heat". The fog veil already shows the
      // explored area at those zooms — leave the baseline to the overview.
      if (z > kHeatFogBaselineMaxZoom) return;
      final w = index.weights[i];
      final bin = (w * 7.999).floor().clamp(0, 7);
      fogBins[bin].add2(px0, py0);
      return;
    }
    final dx = px1 - px0, dy = py1 - py0;
    final steps = index.weights[i];
    if (dx * dx + dy * dy < 0.25) {
      final level = (2 * math.log(steps) / math.ln2).round();
      (dots[level] ??= Float32Buf()).add2(px0, py0);
      return;
    }
    // 读的时候跳过的那几步按直线补上，一步一步叠着画：并成一笔再调亮的话，接头处会亮成
    // 一串珠子。
    for (var j = 0; j < steps; j++) {
      lines.add4(px0 + dx * j / steps, py0 + dy * j / steps,
          px0 + dx * (j + 1) / steps, py0 + dy * (j + 1) / steps);
    }
  });
  if (lines.isEmpty && dots.isEmpty && fogBins.every((b) => b.isEmpty)) {
    return null;
  }

  final rec = ui.PictureRecorder();
  final canvas = ui.Canvas(
      rec, ui.Rect.fromLTWH(0, 0, dim.toDouble(), dim.toDouble()));
  final exp = snap.exposure;
  ui.Paint stroke(double width, double alpha, {ui.StrokeCap cap = ui.StrokeCap.round}) =>
      ui.Paint()
        ..color = ui.Color.fromRGBO(255, 255, 255, alpha.clamp(0.0, 1.0))
        ..strokeWidth = width
        ..strokeCap = cap
        ..style = ui.PaintingStyle.stroke
        ..blendMode = ui.BlendMode.plus
        ..isAntiAlias = true;

  // Fog baseline first (faint, square blocks) so real tracks stack on top.
  for (var b = 0; b < 8; b++) {
    final buf = fogBins[b];
    if (buf.isEmpty) continue;
    final w = (b + 1) / 8.0;
    canvas.drawRawPoints(ui.PointMode.points, buf.view(),
        stroke(blockPx, 0.05 * exp * w, cap: ui.StrokeCap.square));
  }
  for (final (mode, buf, level) in [
    if (!lines.isEmpty) (ui.PointMode.lines, lines, 0),
    for (final MapEntry(key: level, value: buf) in dots.entries)
      (ui.PointMode.points, buf, level),
  ]) {
    final v = buf.view(), glow = exp * math.pow(2, level / 2);
    canvas
      ..drawRawPoints(mode, v, stroke(wide, 0.035 * glow))
      ..drawRawPoints(mode, v, stroke(core, 0.10 * glow));
  }
  final coverage = await rec.endRecording().toImage(dim, dim);
  final bd = await coverage.toByteData(format: ui.ImageByteFormat.rawRgba);
  coverage.dispose();
  if (bd == null) return null;

  // Coverage alpha (top byte of each little-endian RGBA word) → palette.
  final src = bd.buffer.asUint32List(bd.offsetInBytes, dim * dim);
  final out = Uint32List(dim * dim);
  final lut = snap.lut;
  for (var i = 0; i < out.length; i++) {
    out[i] = lut[src[i] >>> 24];
  }
  return _decode(out.buffer.asUint8List(), dim);
}

Future<ui.Image> _decode(Uint8List rgba, int dim) {
  final c = Completer<ui.Image>();
  ui.decodeImageFromPixels(
      rgba, dim, dim, ui.PixelFormat.rgba8888, c.complete);
  return c.future;
}

/// 只管怎么画、不影响读哪些记录的几项设置。
class HeatStyle {
  final int palette;
  final double exposure;
  final double width;
  const HeatStyle(
      {required this.palette, required this.exposure, required this.width});

  HeatStyle.of(AppSettings s)
      : this(
            palette: s.heatPalette,
            exposure: s.heatExposure,
            width: s.heatWidth * TrailWidth.levels[s.trailLevel]);

  @override
  bool operator ==(Object other) =>
      other is HeatStyle &&
      other.palette == palette &&
      other.exposure == exposure &&
      other.width == width;
  @override
  int get hashCode => Object.hash(palette, exposure, width);

  HeatSnapshot paint(HeatIndex index) => HeatSnapshot(
      index: index,
      lut: HeatPalette.byIndex(palette).lut(),
      exposure: exposure,
      width: width);
}
