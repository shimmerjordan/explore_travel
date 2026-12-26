// 模拟行走（仅调试模式）：放一个假位置，用方向盘走动。
part of 'map_screen.dart';

/// 长按地图或点虫子按钮开始。[onPlace] 只挪蓝点；[onStep] 是走出来的点，录制中也会
/// 记下来。
class _SimWalk extends ChangeNotifier {
  _SimWalk({required this.onPlace, required this.onStep, required this.onStop});
  final void Function(double lat, double lng) onPlace;
  final void Function(double lat, double lng) onStep;
  final VoidCallback onStop;

  static const double _stepMeters = 9.5; // 约一个迷雾格

  bool active = false;
  double bearing = 0; // 度，0 是正北
  double _lat = 0;
  double _lng = 0;
  Timer? _timer;
  bool get walking => _timer != null;

  void start(double lat, double lng) {
    active = true;
    _lat = lat;
    _lng = lng;
    onPlace(lat, lng);
    notifyListeners();
  }

  void step([double? direction]) {
    if (direction != null && direction != bearing) {
      bearing = direction;
      notifyListeners();
    }
    final rad = bearing * math.pi / 180;
    _lat += _stepMeters / 111320 * math.cos(rad);
    _lng += _stepMeters /
        (111320 * math.cos(_lat * math.pi / 180)) *
        math.sin(rad);
    onStep(_lat, _lng);
  }

  void toggleWalk() {
    if (_timer case final t?) {
      t.cancel();
      _timer = null;
    } else {
      _timer = Timer.periodic(const Duration(milliseconds: 500), (_) => step());
    }
    notifyListeners();
  }

  void stop() {
    _timer?.cancel();
    _timer = null;
    active = false;
    onStop();
    notifyListeners();
  }

  @override
  void dispose() {
    _timer?.cancel();
    super.dispose();
  }
}

class _SimPanel extends StatelessWidget {
  final _SimWalk sim;
  const _SimPanel({required this.sim});

  @override
  Widget build(BuildContext context) {
    return Container(
      padding: const EdgeInsets.all(8),
      decoration: BoxDecoration(
        color: MapChrome.simulated.withValues(alpha: 0.85),
        borderRadius: BorderRadius.circular(6),
      ),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          for (final row in const [
            [(Icons.north_west, 315.0), (Icons.north, 0.0), (Icons.north_east, 45.0)],
            [(Icons.west, 270.0), null, (Icons.east, 90.0)],
            [(Icons.south_west, 225.0), (Icons.south, 180.0), (Icons.south_east, 135.0)],
          ])
            Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                for (final cell in row)
                  if (cell case (final icon, final direction))
                    IconButton(
                      icon: Icon(icon,
                          color: sim.bearing == direction
                              ? Colors.amber
                              : Colors.white70),
                      onPressed: () => sim.step(direction),
                    )
                  else
                    IconButton(
                      icon: Icon(
                          sim.walking ? Icons.pause : Icons.play_arrow,
                          color: sim.walking ? Colors.amber : Colors.white),
                      onPressed: sim.toggleWalk,
                    ),
              ],
            ),
          TextButton(
            onPressed: sim.stop,
            child: const Text('关闭模拟',
                style: TextStyle(color: MapChrome.onChromeMuted)),
          ),
        ],
      ),
    );
  }
}
