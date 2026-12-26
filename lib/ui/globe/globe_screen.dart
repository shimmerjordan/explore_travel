import 'dart:async';
import 'dart:convert';
import 'dart:math' as math;
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:flutter/material.dart';
import 'package:flutter/services.dart' show rootBundle;
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:geolocator/geolocator.dart' show Position;

import '../../app/providers.dart';
import '../../services/heat/globe_lights.dart';
import '../common/location_help.dart';
import '../common/map_chrome.dart';

/// A 3D globe (Google-Earth style) reached by trying to zoom the 2D map out
/// past its minimum. Real day (Blue-Marble) + night (city-lights) textures
/// blended along the current day/night terminator, visited places glowing on
/// top like city lights from orbit ([GlobeLights]). Drag to spin (surface
/// follows the finger), pinch to zoom. No auto-rotation.
class GlobeScreen extends ConsumerStatefulWidget {
  const GlobeScreen({super.key});
  @override
  ConsumerState<GlobeScreen> createState() => _GlobeScreenState();
}

/// 眼睛对着哪儿（弧度）、放大几倍。
typedef _View = ({double lng, double lat, double scale});

/// 要画的东西。贴图、光点各自准备好了就先画上，不互相等。
typedef _Scene = ({
  _Texture? day,
  _Texture? night,
  List<Float32List> coasts,
  ui.Image? glow,
  _Lights? lights,
  (double, double, double)? me,
});

class _GlobeScreenState extends ConsumerState<GlobeScreen>
    with SingleTickerProviderStateMixin {
  _Scene _scene = (
    day: null,
    night: null,
    coasts: const [],
    glow: null,
    lights: null,
    me: null,
  );
  final _nightAlpha = _nightNow();

  /// 一开始朝着手机时区那边，多半就是人在的地方。
  late final _view = ValueNotifier<_View>((
    lng: -DateTime.now().timeZoneOffset.inMinutes / 4 * math.pi / 180,
    lat: 0.4,
    scale: 1,
  ));

  late final AnimationController _fly;
  bool _touched = false;

  bool _showMe = true;
  bool _locating = false;

  double _startScale = 1;
  Offset _lastFocal = Offset.zero;

  // "Zoom in 3× at max → back to the 2D map" (mirror of the 2D→globe gesture).
  static const _maxScale = 6.0;
  bool _atMaxAtStart = false;
  bool _counted = false;
  int _zoomInTries = 0;
  Timer? _zoomInReset;

  @override
  void initState() {
    super.initState();
    _fly = AnimationController(
        vsync: this, duration: const Duration(milliseconds: 700));
    unawaited(_loadPictures());
    unawaited(_loadLights());
  }

  @override
  void dispose() {
    _fly.dispose();
    _view.dispose();
    _zoomInReset?.cancel();
    _scene.day?.dispose();
    _scene.night?.dispose();
    _scene.glow?.dispose();
    super.dispose();
  }

  void _put({
    _Texture? day,
    _Texture? night,
    List<Float32List>? coasts,
    ui.Image? glow,
    _Lights? lights,
    (double, double, double)? me,
  }) =>
      setState(() => _scene = (
            day: day ?? _scene.day,
            night: night ?? _scene.night,
            coasts: coasts ?? _scene.coasts,
            glow: glow ?? _scene.glow,
            lights: lights ?? _scene.lights,
            me: me ?? _scene.me,
          ));

  Future<void> _loadPictures() async {
    // Decode the day map at full native resolution (5400×2700) for the
    // sharpest detail when zoomed in; the night lights stay 2048.
    final day = await _Texture.load('assets/textures/earth.jpg');
    if (!mounted) return day?.dispose();
    if (day == null) {
      final coasts = await _loadCoasts();
      if (mounted) _put(coasts: coasts);
      return;
    }
    _put(day: day);
    final night =
        await _Texture.load('assets/textures/earth_night.jpg', width: 2048);
    if (!mounted) return night?.dispose();
    _put(night: night);
  }

  Future<void> _loadLights() async {
    final glow = await _glowSprite();
    if (!mounted) return glow.dispose();
    _put(glow: glow);
    final lights = await GlobeLights.load(ref.read(dbProvider));
    if (!mounted) return;
    _put(lights: _Lights(lights));
    // 光点亮起来时转过去给人看；人已经自己在转了就不抢。
    if (lights.center case (final lat, final lng) when !_touched) {
      _flyTo(lat, lng);
    }
  }

  void _flyTo(double lat, double lng) {
    final from = _view.value;
    final toLat = (lat * math.pi / 180).clamp(-1.3, 1.3);
    // Shortest angular path for the spin (don't wind the long way round).
    final turn = -lng * math.pi / 180 - from.lng;
    final byLng = math.atan2(math.sin(turn), math.cos(turn));
    final curve = CurvedAnimation(parent: _fly, curve: Curves.easeInOut);
    void step() => _view.value = (
          lng: from.lng + byLng * curve.value,
          lat: from.lat + (toLat - from.lat) * curve.value,
          scale: _view.value.scale,
        );
    _fly
      ..reset()
      ..addListener(step);
    _fly.forward().whenCompleteOrCancel(() {
      _fly.removeListener(step);
      curve.dispose();
    });
  }

  /// Fetch the current GPS fix, drop a marker on the globe and spin it so
  /// that point faces the viewer.
  Future<void> _locate() async {
    if (_locating) return;
    setState(() => _locating = true);
    final location = ref.read(locationServiceProvider);
    Position? pos;
    try {
      pos = await location.currentOnce();
    } catch (_) {}
    if (!mounted) return;
    setState(() => _locating = false);
    if (pos == null) return explainNoFix(context, location);
    _showMe = true;
    _put(me: onSphere(pos.latitude, pos.longitude));
    _flyTo(pos.latitude, pos.longitude);
  }

  void _onScaleStart(ScaleStartDetails d) {
    _touched = true;
    _fly.stop();
    _startScale = _view.value.scale;
    _lastFocal = d.focalPoint;
    _atMaxAtStart = _startScale >= _maxScale - 0.05;
    _counted = false;
  }

  void _onScaleUpdate(ScaleUpdateDetails d) {
    final v = _view.value;
    final scale = d.scale == 1
        ? v.scale
        : (_startScale * d.scale).clamp(0.6, _maxScale);
    final delta = (d.focalPoint - _lastFocal) * 0.005 / scale;
    _lastFocal = d.focalPoint;
    const pole = math.pi / 2 - 0.05;
    _view.value = (
      lng: v.lng + delta.dx,
      lat: (v.lat + delta.dy).clamp(-pole, pole),
      scale: scale,
    );
    // Already fully zoomed in and still pinching out → counts toward exiting
    // to the 2D map (one count per gesture).
    if (_atMaxAtStart && !_counted && d.scale > 1.2) {
      _counted = true;
      _countZoomIn();
    }
    // Zooming the globe back out cancels the streak.
    if (scale < 5 && _zoomInTries != 0) {
      _zoomInReset?.cancel();
      setState(() => _zoomInTries = 0);
    }
  }

  void _countZoomIn() {
    _zoomInReset?.cancel();
    setState(() => _zoomInTries++);
    if (_zoomInTries >= 3) {
      _zoomInTries = 0;
      Navigator.of(context).maybePop(); // back to the 2D map
      return;
    }
    _zoomInReset = Timer(const Duration(seconds: 4), () {
      if (mounted) setState(() => _zoomInTries = 0);
    });
  }

  @override
  Widget build(BuildContext context) {
    final lights = _scene.lights;
    final ready = _scene.day != null || _scene.coasts.isNotEmpty;
    return Scaffold(
      backgroundColor: const Color(0xFF02060E),
      body: Stack(
        fit: StackFit.expand,
        children: [
          GestureDetector(
            onScaleStart: _onScaleStart,
            onScaleUpdate: _onScaleUpdate,
            child: CustomPaint(
              painter: _GlobePainter(
                  _showMe ? _scene : _hideMe(_scene), _view, _nightAlpha),
            ),
          ),
          if (!ready)
            // 地球画布是**固定深色**（#02060E，跟主题无关，和地图浮层同一类），
            // 所以颜色取地图浮层那一套，不能用主题里的。
            const Center(
                child: CircularProgressIndicator(
                    color: MapChrome.onChromeMuted)),
          if (lights?.data.length == 0)
            const Center(
              child: Padding(
                padding: EdgeInsets.all(40),
                child: Text(
                  '还没有任何足迹。\n开始记录后，走过的地方会在这里点亮地球。',
                  textAlign: TextAlign.center,
                  style: TextStyle(color: Colors.white70, fontSize: 14),
                ),
              ),
            ),
          SafeArea(
            child: Stack(
              children: [
                Padding(
                  padding: const EdgeInsets.all(8),
                  child: Row(
                    children: [
                      Material(
                        color: Colors.white12,
                        shape: const CircleBorder(),
                        child: IconButton(
                          tooltip: '返回地图',
                          icon: const Icon(Icons.close_rounded,
                              color: Colors.white),
                          onPressed: () => Navigator.of(context).maybePop(),
                        ),
                      ),
                      const SizedBox(width: 12),
                      Text(
                        lights == null ? '正在点亮走过的地方…' : '越常去的地方越亮',
                        style: const TextStyle(
                            color: Colors.white70, fontSize: 13),
                      ),
                    ],
                  ),
                ),
                if (_zoomInTries > 0)
                  Align(
                    alignment: const Alignment(0, 0.8),
                    child: Container(
                      padding: const EdgeInsets.symmetric(
                          horizontal: 14, vertical: 8),
                      decoration: BoxDecoration(
                        color: Colors.black.withValues(alpha: 0.62),
                        borderRadius: BorderRadius.circular(6),
                      ),
                      child: Text(
                        '再放大 ${3 - _zoomInTries} 次回到平面地图',
                        style:
                            const TextStyle(color: Colors.white, fontSize: 13),
                      ),
                    ),
                  ),
                Positioned(
                  right: 16,
                  bottom: 24,
                  child: Column(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      // Toggle visibility of the "you are here" dot — only
                      // once we actually have a location.
                      if (_scene.me != null) ...[
                        _round(
                          tooltip: _showMe ? '隐藏当前位置' : '显示当前位置',
                          onTap: () => setState(() => _showMe = !_showMe),
                          child: Icon(
                              _showMe
                                  ? Icons.location_on_rounded
                                  : Icons.location_off_rounded,
                              color: _showMe
                                  ? const Color(0xFF00B0FF)
                                  : Colors.white70),
                        ),
                        const SizedBox(height: 10),
                      ],
                      _round(
                        tooltip: '定位当前位置',
                        onTap: _locate,
                        child: _locating
                            ? const Padding(
                                padding: EdgeInsets.all(14),
                                child: CircularProgressIndicator(
                                    strokeWidth: 2, color: Colors.white))
                            : const Icon(Icons.my_location_rounded,
                                color: Color(0xFF00B0FF)),
                      ),
                    ],
                  ),
                ),
              ],
            ),
          ),
        ],
      ),
    );
  }

  static _Scene _hideMe(_Scene s) => (
        day: s.day,
        night: s.night,
        coasts: s.coasts,
        glow: s.glow,
        lights: s.lights,
        me: null,
      );

  static Widget _round(
          {required String tooltip,
          required VoidCallback onTap,
          required Widget child}) =>
      Tooltip(
        message: tooltip,
        child: Material(
          color: MapChrome.panel,
          shape: const CircleBorder(),
          elevation: 3,
          child: InkWell(
            customBorder: const CircleBorder(),
            onTap: onTap,
            child: SizedBox.square(dimension: 48, child: child),
          ),
        ),
      );
}

// ─── 素材 ──────────────────────────────────────────────────────────────

/// 一张贴图。白天那张解开有五十多兆，离开页面要自己放掉，等回收太慢。
class _Texture {
  _Texture._(this.image)
      : paint = Paint()
          ..filterQuality = FilterQuality.high
          ..shader = ui.ImageShader(
              image, TileMode.clamp, TileMode.clamp, Matrix4.identity().storage);

  final ui.Image image;
  final Paint paint;

  static Future<_Texture?> load(String asset, {int? width}) async {
    try {
      final data = await rootBundle.load(asset);
      final codec = await ui.instantiateImageCodec(data.buffer.asUint8List(),
          targetWidth: width);
      final image = (await codec.getNextFrame()).image;
      codec.dispose();
      return _Texture._(image);
    } catch (_) {
      return null;
    }
  }

  void dispose() {
    paint.shader!.dispose();
    image.dispose();
  }
}

/// 光点，连同每一帧算位置要用的地方：帧帧都重新开的话，几万个点一秒要扔掉一百多兆。
class _Lights {
  _Lights(this.data)
      : at = Float32List(data.length * 3),
        place = Float32List(data.length * 4),
        from = Float32List(data.length * 4),
        colors = Int32List(data.length);

  final GlobeLights data;
  final Float32List at, place, from;
  final Int32List colors;
}

/// 贴图解不开时（多半是内存不够）退而画海岸线。
Future<List<Float32List>> _loadCoasts() async {
  final raw = await rootBundle.loadString('assets/boundaries/world_land.json');
  return [
    for (final ring in (jsonDecode(raw) as Map)['rings'] as List)
      Float32List.fromList([
        for (var i = 0; i + 1 < (ring as List).length; i += 2)
          ...switch (onSphere(
              (ring[i + 1] as num).toDouble(), (ring[i] as num).toDouble())) {
            (final x, final y, final z) => [x, y, z]
          }
      ])
  ];
}

/// Soft white radial sprite (transparent at the rim). Tinted + accumulated
/// additively per light to build the glow.
Future<ui.Image> _glowSprite() {
  const size = 64.0, c = Offset(size / 2, size / 2);
  final rec = ui.PictureRecorder();
  // Tight core, quick falloff — so even scaled down to a couple of pixels a
  // single footprint reads as a fine point, not a fat blob.
  Canvas(rec).drawCircle(
      c,
      size / 2,
      Paint()
        ..shader = ui.Gradient.radial(
            c,
            size / 2,
            const [Colors.white, Colors.white, Color(0x00FFFFFF)],
            const [0.0, 0.32, 1.0]));
  return rec.endRecording().toImage(size.toInt(), size.toInt());
}

/// 球面切成的网格，三度一格，再细也看不出更圆。
final _mesh = () {
  const step = 3, rows = 180 ~/ step + 1, cols = 360 ~/ step + 1;
  final xyz = Float32List(rows * cols * 3), uv = Float32List(rows * cols * 2);
  for (var i = 0; i < rows * cols; i++) {
    final row = i ~/ cols, col = i % cols;
    final (x, y, z) = onSphere(row * step - 90, col * step - 180);
    xyz.setAll(i * 3, [x, y, z]);
    uv.setAll(i * 2, [col / (cols - 1), 1 - row / (rows - 1)]);
  }
  return (rows: rows, cols: cols, xyz: xyz, uv: uv);
}();

/// 网格上每个点现在有多黑，写成白色的透明度，好盖上夜里那张贴图。
Int32List _nightNow() {
  final now = DateTime.now().toUtc();
  final doy = now.difference(DateTime.utc(now.year)).inDays;
  final hours = now.hour + now.minute / 60;
  final (sx, sy, sz) = onSphere(
      -23.44 * math.cos(2 * math.pi / 365 * (doy + 10)), -15 * (hours - 12));
  final xyz = _mesh.xyz;
  final out = Int32List(xyz.length ~/ 3);
  for (var i = 0; i < out.length; i++) {
    final sun = xyz[i * 3] * sx + xyz[i * 3 + 1] * sy + xyz[i * 3 + 2] * sz;
    var t = ((sun + 0.18) / 0.36).clamp(0.0, 1.0);
    t = t * t * (3 - 2 * t);
    out[i] = ((1 - t) * 255).round() << 24 | 0xFFFFFF;
  }
  return out;
}

// ─── 画 ────────────────────────────────────────────────────────────────

class _GlobePainter extends CustomPainter {
  _GlobePainter(this.scene, this.view, this.nightAlpha) : super(repaint: view);

  final _Scene scene;
  final ValueNotifier<_View> view;
  final Int32List nightAlpha;

  @override
  void paint(Canvas canvas, Size size) {
    final c = size.center(Offset.zero);
    final r = size.shortestSide / 2 * 0.82 * view.value.scale;
    canvas.drawCircle(
        c,
        r * 1.18,
        Paint()
          ..shader = ui.Gradient.radial(c, r * 1.18,
              const [Color(0x5532A8FF), Color(0x0032A8FF)], const [0.82, 1.0]));
    canvas.drawCircle(
        c,
        r,
        Paint()
          ..shader = ui.Gradient.radial(
              c - Offset(r * 0.3, r * 0.3),
              r * 1.35,
              const [Color(0xFF11365F), Color(0xFF0A1C36), Color(0xFF030A18)],
              const [0.0, 0.55, 1.0]));

    canvas.save();
    canvas.clipPath(
        ui.Path()..addOval(Rect.fromCircle(center: c, radius: r)));
    if (scene.day case final day?) {
      _paintSurface(canvas, c, r, day, scene.night);
    } else {
      _paintCoasts(canvas, c, r);
    }
    // Dim veil over the surface BEFORE the footprints. The footprint glows
    // are additive, so over already-bright terrain (snow, desert, cloud)
    // white points would have nothing to rise above and vanish. Darkening
    // the surface gives every glow headroom to stand out.
    canvas.drawCircle(c, r, Paint()..color = const Color(0x9E0A1422));
    if ((scene.lights, scene.glow) case (final lights?, final glow?)) {
      _paintLights(canvas, c, r, lights, glow);
    }
    _paintMe(canvas, c, r);
    canvas.restore();

    canvas.drawCircle(
        c,
        r,
        Paint()
          ..style = PaintingStyle.stroke
          ..strokeWidth = 1.2
          ..color = const Color(0x5562A8FF));
  }

  /// 把球面上的点转到眼前：每三个数是屏幕上的横、竖和朝不朝着人（大于零是朝着）。
  Float32List _turn(Float32List xyz, Offset c, double r, [Float32List? to]) {
    final v = view.value;
    final ca = math.cos(v.lng), sa = math.sin(v.lng);
    final cb = math.cos(v.lat), sb = math.sin(v.lat);
    final out = to ?? Float32List(xyz.length);
    for (var i = 0; i < xyz.length; i += 3) {
      final x = xyz[i], y = xyz[i + 1], z = xyz[i + 2];
      final z1 = z * ca - x * sa;
      out[i] = c.dx + (x * ca + z * sa) * r;
      out[i + 1] = c.dy - (y * cb - z1 * sb) * r;
      out[i + 2] = y * sb + z1 * cb;
    }
    return out;
  }

  void _paintSurface(
      Canvas canvas, Offset c, double r, _Texture day, _Texture? night) {
    final (:rows, :cols, :xyz, :uv) = _mesh;
    final p = _turn(xyz, c, r);
    final index = Uint16List((rows - 1) * (cols - 1) * 6);
    var k = 0;
    for (var row = 0; row < rows - 1; row++) {
      for (var a = row * cols; a < row * cols + cols - 1; a++) {
        final b = a + cols;
        if (p[a * 3 + 2] > 0 &&
            p[a * 3 + 5] > 0 &&
            p[b * 3 + 2] > 0 &&
            p[b * 3 + 5] > 0) {
          index[k++] = a;
          index[k++] = a + 1;
          index[k++] = b;
          index[k++] = a + 1;
          index[k++] = b + 1;
          index[k++] = b;
        }
      }
    }
    final n = rows * cols;
    final at = Float32List(n * 2);
    for (var i = 0; i < n; i++) {
      at[i * 2] = p[i * 3];
      at[i * 2 + 1] = p[i * 3 + 1];
    }
    void draw(_Texture t, BlendMode mode, [Int32List? colors]) {
      final where = Float32List(n * 2);
      for (var i = 0; i < n; i++) {
        where[i * 2] = uv[i * 2] * t.image.width;
        where[i * 2 + 1] = uv[i * 2 + 1] * t.image.height;
      }
      final v = ui.Vertices.raw(ui.VertexMode.triangles, at,
          textureCoordinates: where,
          colors: colors,
          indices: Uint16List.sublistView(index, 0, k));
      canvas.drawVertices(v, mode, t.paint);
      v.dispose();
    }

    draw(day, BlendMode.srcOver);
    if (night != null) draw(night, BlendMode.modulate, nightAlpha);
  }

  void _paintCoasts(Canvas canvas, Offset c, double r) {
    final path = ui.Path();
    for (final ring in scene.coasts) {
      final p = _turn(ring, c, r);
      var down = false;
      for (var i = 0; i < p.length; i += 3) {
        if (p[i + 2] <= 0) {
          down = false;
        } else if (down) {
          path.lineTo(p[i], p[i + 1]);
        } else {
          path.moveTo(p[i], p[i + 1]);
          down = true;
        }
      }
    }
    canvas.drawPath(
        path,
        Paint()
          ..style = PaintingStyle.stroke
          ..strokeWidth = 1.1
          ..strokeJoin = StrokeJoin.round
          ..color = const Color(0xCC57C98A));
  }

  /// One soft glow sprite per visited cell, sized + tinted by visit density.
  /// Additive blending means overlapping / repeatedly visited areas
  /// accumulate to a white-hot core — the "city lights" look.
  void _paintLights(
      Canvas canvas, Offset c, double r, _Lights lights, ui.Image glow) {
    final _Lights(:data, :place, :from, :colors) = lights;
    final p = _turn(data.xyz, c, r, lights.at);
    final side = glow.width.toDouble();
    var k = 0;
    for (var i = 0; i < data.length; i++) {
      final facing = p[i * 3 + 2];
      if (facing <= 0) continue;
      final t = data.heat[i];
      // Very fine: a lone footprint is well under 1 px; density (many
      // overlapping points), not size, is what builds a big bright area. The
      // low floor lets footprints THIN as you zoom the globe out instead of
      // staying a fixed fat dot.
      final size = (r * (0.0012 + 0.0012 * t)).clamp(0.3, 1.5);
      place[k * 4] = size / side;
      place[k * 4 + 2] = p[i * 3] - size / 2;
      place[k * 4 + 3] = p[i * 3 + 1] - size / 2;
      from[k * 4 + 2] = side;
      from[k * 4 + 3] = side;
      colors[k] =
          ((0.55 + 0.45 * t) * facing * 255).toInt() << 24 | data.rgb[i];
      k++;
    }
    canvas.drawRawAtlas(
        glow,
        Float32List.sublistView(place, 0, k * 4),
        Float32List.sublistView(from, 0, k * 4),
        Int32List.sublistView(colors, 0, k),
        BlendMode.modulate,
        null,
        Paint()
          ..blendMode = BlendMode.plus
          ..filterQuality = FilterQuality.medium);
  }

  /// Distinct cyan "you are here" marker (solid, not additive) so it never
  /// gets confused with the amber footprint heat map.
  void _paintMe(Canvas canvas, Offset c, double r) {
    if (scene.me case (final x, final y, final z)) {
      final p = _turn(Float32List.fromList([x, y, z]), c, r);
      if (p[2] <= 0) return; // on the far side
      final o = Offset(p[0], p[1]);
      final size = (r * 0.013).clamp(4.0, 11.0);
      canvas
        ..drawCircle(o, size * 2.6, Paint()..color = const Color(0x5500E5FF))
        ..drawCircle(o, size + 2.2, Paint()..color = Colors.white)
        ..drawCircle(o, size, Paint()..color = const Color(0xFF00B0FF));
    }
  }

  @override
  bool shouldRepaint(_GlobePainter old) => old.scene != scene;
}
