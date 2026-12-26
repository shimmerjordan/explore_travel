import 'package:flutter/widgets.dart';
import 'package:flutter_map/flutter_map.dart';
import 'package:latlong2/latlong.dart';

import '../../services/map/fog_raster.dart' show TrailWidth;

/// 地图上随时在变长的轨迹线：回放、队友。和走过的路一样粗，跟着缩放一起变
/// （见 [TrailWidth]）。外面要套一层 [TrailOpacity]。
///
/// 只有缩放会改变粗细，所以拖动地图时交回的是同一个 [PolylineLayer]，不会把所有点
/// 重新投影一遍。
class TrailLines extends StatefulWidget {
  final List<({List<LatLng> points, Color color})> lines;

  /// 粗细档，见 [TrailWidth.levels]。
  final int level;

  const TrailLines({super.key, required this.lines, required this.level});

  @override
  State<TrailLines> createState() => _TrailLinesState();
}

double _widthAt(BuildContext context, int level) =>
    2 * TrailWidth.radiusAt(MapCamera.of(context).zoom, level: level);

class _TrailLinesState extends State<TrailLines> {
  double _width = 0;
  PolylineLayer? _layer;

  @override
  void didUpdateWidget(TrailLines old) {
    super.didUpdateWidget(old);
    _layer = null;
  }

  @override
  Widget build(BuildContext context) {
    final width = _widthAt(context, widget.level);
    final layer = _layer;
    if (layer != null && width == _width) return layer;
    _width = width;
    return _layer = PolylineLayer(
      cullingMargin: width, // 默认只留 10，线比这粗，边上的会提前消失
      polylines: [
        for (final l in widget.lines)
          Polyline(points: l.points, color: l.color, strokeWidth: width),
      ],
    );
  }
}

/// 线细的时候不透明才看得清，放大到能盖住路名时透出底图。所有的线一起调淡：各调各的话，
/// 两段首尾相接、同一条路走了两趟的地方会叠出一块深的。
class TrailOpacity extends StatelessWidget {
  const TrailOpacity({super.key, required this.level, required this.child});

  final int level;
  final Widget child;

  @override
  Widget build(BuildContext context) => Opacity(
      opacity: (4 / _widthAt(context, level)).clamp(0.6, 1.0), child: child);
}
