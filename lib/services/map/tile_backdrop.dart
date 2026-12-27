import 'dart:math' as math;
import 'dart:ui' as ui;

import 'package:flutter/widgets.dart';
import 'package:flutter_map/flutter_map.dart';

import 'tile_loader.dart';
import 'tile_providers.dart';

/// 垫在清楚的底图下面的粗图。
///
/// 从眼前一直到全国，隔一级留一层，每层只要往外缩到那里时铺满屏幕的那几张。手机上一共三四
/// 十张，都在内存里：手势再快、网再慢，往外缩时底下总有图，先糊后清；断了网也一样。
///
/// 只靠 flutter_map 不行。它一次缩两级以上就不再画旧图，新图下来之前整屏都是空的。
class TileBackdrop extends ChangeNotifier {
  TileBackdrop(this._loader, {required this.onError});

  final TileLoader _loader;

  /// 有一张取不到。
  final void Function(TileCoordinates at, String url, Object error) onError;

  /// 最外面一层。高德 3 级以下只回一张占位图。
  static const int _outermost = 3;

  final Map<TileCoordinates, _Patch> _patches = {};
  TileTemplate? _from;
  late MapCamera _camera;

  /// 缩放到 [zoom] 时垫哪一级：比清楚的图低两三级，一张顶它十六张以上。
  static int _levelAt(double zoom) {
    final z = zoom.round() - 2;
    return math.max(_outermost, z.isOdd ? z : z - 1);
  }

  /// 地图动了，或者换了图源：该留哪几张。
  void follow(MapCamera camera, TileTemplate from) {
    if (from.url != _from?.url) _keep((_) => false);
    _from = from;
    _camera = camera;
    final near = _levelAt(camera.zoom);
    final wanted = {
      for (var z = _outermost; z <= near; z += 2)
        ...TileView(camera, z,
                // 这一层最远管到缩成多小。
                atZoom: math.min(camera.zoom,
                    z == _outermost ? camera.minZoom ?? 3 : z + 1.5))
            .tiles(),
    };
    for (final at in wanted) {
      _patches[at] ??= _Patch(this, at, tileUrl(from, at.x, at.y, at.z))
        ..load();
    }
    // 往外缩时，手里更清楚的那几张先留着画，等眼前这层到齐。
    final covered = _covers(near);
    _keep((patch) =>
        wanted.contains(patch.at) ||
        (!covered && patch.at.z > near && patch.image != null));
  }

  void _keep(bool Function(_Patch) test) => _patches.removeWhere((_, patch) {
        if (test(patch)) return false;
        patch.dispose();
        return true;
      });

  /// 第 [z] 级已经铺满屏幕。
  bool _covers(int z) =>
      TileView(_camera, z).tiles().every((at) => _patches[at]?.image != null);

  /// 取不到的那些，调一下再试一次。
  Iterable<VoidCallback> get failed => [
        for (final patch in _patches.values)
          if (patch.failed) patch.load
      ];

  /// 眼前这层最急；往外缩才用得上的，等屏幕上都有图了再下，从近到远。
  double _rankOf(TileCoordinates at) {
    final near = _levelAt(_camera.zoom);
    final far = TileView(_camera, at.z).distanceTo(at);
    if (at.z == near && far < 1) return far;
    return kOnScreen + (near - at.z).abs() / 20 + math.min(far, 9) / 100;
  }

  void _changed() => notifyListeners();

  void _paint(Canvas canvas, MapCamera camera) {
    final levels = {for (final at in _patches.keys) at.z}.toList()..sort();
    // 某一层已经铺满屏幕，比它还粗的就都被挡住了。
    final bottom = math.max(0, levels.lastIndexWhere(_covers));
    final paint = Paint()
      ..isAntiAlias = false // 抗锯齿会在两张图之间留一条缝
      ..filterQuality = FilterQuality.low;
    final origin = camera.pixelOrigin.toOffset();
    for (final z in levels.skip(bottom)) {
      final view = TileView(camera, z);
      // 手里有几张画几张，不能一格一格地找：从城市一口气缩到全国时，手里还留着十来张第 13
      // 级的图，而满屏要几百万格。
      for (final patch in _patches.values) {
        final image = patch.image;
        if (patch.at.z != z || image == null) continue;
        for (final spot in view.spotsOf(patch.at)) {
          canvas.drawImageRect(
              image,
              Offset.zero &
                  Size(image.width.toDouble(), image.height.toDouble()),
              (spot - origin) & Size.square(view.side),
              paint);
        }
      }
    }
  }

  @override
  void dispose() {
    _keep((_) => false);
    super.dispose();
  }
}

/// 粗图里的一张。
class _Patch implements TileWant {
  _Patch(this._owner, this.at, this._url) {
    _owner._loader.want(_url, this);
  }

  final TileBackdrop _owner;
  final TileCoordinates at;
  final String _url;

  ImageStream? _stream;
  ImageInfo? _info;
  bool failed = false;

  late final ImageStreamListener _listener = ImageStreamListener((info, now) {
    _info?.dispose();
    _info = info;
    // 还在内存里的图当场就到，那时正在搭界面，这一帧本来就要画。
    if (!now) _owner._changed();
  }, onError: (error, _) {
    failed = true;
    _owner.onError(at, _url, error);
  });

  ui.Image? get image => _info?.image;

  void load() {
    failed = false;
    _stream?.removeListener(_listener);
    _stream = _owner._loader.image(_url).resolve(ImageConfiguration.empty)
      ..addListener(_listener);
  }

  @override
  double get rank => _owner._rankOf(at);

  void dispose() {
    _stream?.removeListener(_listener);
    _info?.dispose();
    _info = null;
    _owner._loader.unwant(_url, this);
  }
}

/// 把 [backdrop] 画在地图上。
class TileBackdropLayer extends StatelessWidget {
  const TileBackdropLayer(
      {super.key, required this.backdrop, required this.from});

  final TileBackdrop backdrop;
  final TileTemplate from;

  @override
  Widget build(BuildContext context) {
    final camera = MapCamera.of(context);
    backdrop.follow(camera, from);
    return MobileLayerTransformer(
      child: CustomPaint(
        size: Size(math.max(0, camera.size.x), math.max(0, camera.size.y)),
        painter: _BackdropPainter(backdrop, camera),
      ),
    );
  }
}

class _BackdropPainter extends CustomPainter {
  _BackdropPainter(this._backdrop, this._camera) : super(repaint: _backdrop);

  final TileBackdrop _backdrop;
  final MapCamera _camera;

  @override
  void paint(Canvas canvas, Size size) => _backdrop._paint(canvas, _camera);

  @override
  bool shouldRepaint(_BackdropPainter old) => true;
}

/// 屏幕落在第 [z] 级图的哪一片，单位是格。
class TileView {
  /// [atZoom] 是假设缩放到多少来看，默认就是眼前。
  TileView(MapCamera camera, this.z, {double? atZoom})
      : side = 256 * camera.getZoomScale(atZoom ?? camera.zoom, z.toDouble()),
        _world = math.pow(2, z).toInt() {
    final center = camera.project(camera.center, z.toDouble());
    _x = center.x / 256;
    _y = center.y / 256;
    _halfW = camera.size.x / side / 2;
    _halfH = camera.size.y / side / 2;
  }

  final int z;

  /// 一格在屏幕上多大。
  final double side;

  /// 绕地球一圈有几格。
  final int _world;
  late final double _x, _y, _halfW, _halfH;

  /// 离中心多远，以刚好出屏幕为 1。
  double distanceTo(TileCoordinates at) {
    final dx = (at.x + 0.5 - _x).abs(), dy = (at.y + 0.5 - _y).abs();
    return math.max(math.min(dx, (_world - dx).abs()) / (_halfW + 0.5),
        dy / (_halfH + 0.5));
  }

  int get _left => (_x - _halfW).floor();
  int get _right => (_x + _halfW).floor();

  /// 铺满屏幕要哪几张。横着看得到不止一圈地球时，同一张会出现好几次。
  ///
  /// 一张一张地给，不先攒成一堆：看远处时可能有几百万张，而问的人往往头一张就有了答案。
  Iterable<TileCoordinates> tiles() sync* {
    final top = math.max(0, (_y - _halfH).floor());
    final bottom = math.min(_world - 1, (_y + _halfH).floor());
    for (var y = top; y <= bottom; y++) {
      for (var x = _left; x <= _right; x++) {
        yield TileCoordinates(x % _world, y, z);
      }
    }
  }

  /// [at] 这张在屏幕上的左上角，从地图的原点算起；看得到不止一圈地球时不止一处。
  Iterable<Offset> spotsOf(TileCoordinates at) sync* {
    for (var x = _left + (at.x - _left) % _world; x <= _right; x += _world) {
      yield Offset(x * side, at.y * side);
    }
  }
}
