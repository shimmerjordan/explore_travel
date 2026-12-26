import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/material.dart';

import 'adaptive.dart';

/// 像素天气：慢慢飘的云和小方点，垫在足迹页抬头的文字后面。放进有边界、会裁剪的框里
/// （如 `Positioned.fill`）；透明度很低，不影响上面文字的对比度。
///
/// 一圈 120 秒、按整数圈循环，首尾相接看不出跳变。位置都吸到 3 像素的格子上，一秒动
/// 8 下就够，不用跟着屏幕刷新率空转。
///
/// 它只是装饰，不值得一直耗电：飘一分钟就停住；系统关了动画、又矮又宽的屏（车机）、
/// 页面被盖住、App 在后台时都不动。
class Atmosphere extends StatefulWidget {
  const Atmosphere({super.key, this.intensity = 1});

  /// 整体浓淡，0 到 1。
  final double intensity;

  @override
  State<Atmosphere> createState() => _AtmosphereState();
}

class _AtmosphereState extends State<Atmosphere> with WidgetsBindingObserver {
  static const int _hz = 8;
  static const int _loop = 120 * _hz;
  static const int _restAfter = 60 * _hz;

  // 从一圈的中段起步，静止时也有云有点。
  final _tick = ValueNotifier<int>(_loop ~/ 6);
  Timer? _timer;
  int _ran = 0;
  bool _background = false;
  late final List<_Mote> _motes = _Mote.scatter();

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    _background = state != AppLifecycleState.resumed;
    _sync();
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _sync();
  }

  void _sync() {
    // TickerMode 在别的页面盖上来时变成 false。
    final visible = !_background && TickerMode.of(context);
    if (!visible) _ran = 0;
    final moving = visible &&
        _ran < _restAfter &&
        !MediaQuery.disableAnimationsOf(context) &&
        !(context.isShort && context.isWide);
    if (!moving) {
      _timer?.cancel();
      _timer = null;
      return;
    }
    _timer ??=
        Timer.periodic(const Duration(milliseconds: 1000 ~/ _hz), (_) {
      _tick.value = (_tick.value + 1) % _loop;
      if (++_ran >= _restAfter) _sync();
    });
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    _timer?.cancel();
    _tick.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => RepaintBoundary(
        child: CustomPaint(
          painter: _AtmospherePainter(
              tick: _tick, motes: _motes, intensity: widget.intensity),
        ),
      );
}

class _Mote {
  const _Mote({
    required this.base,
    required this.kx,
    required this.ky,
    required this.depth,
    required this.twinkles,
    required this.phase,
    required this.tint,
  });

  final Offset base;

  /// 一圈里横向、纵向各走几遍，取整数才能首尾相接。
  final int kx, ky;

  /// 0.3 到 1，越近的越大越亮。
  final double depth;

  /// 一圈里闪几次。
  final int twinkles;
  final double phase;

  /// 0 是白，越大越偏青。
  final double tint;

  static List<_Mote> scatter() {
    final rnd = math.Random(7); // 固定种子，每次打开都是同一片天
    int pick(List<int> xs) => xs[rnd.nextInt(xs.length)];
    return [
      for (var i = 0; i < 34; i++)
        _Mote(
          base: Offset(rnd.nextDouble(), rnd.nextDouble()),
          kx: pick(const [-2, -1, 1, 1, 2]),
          ky: pick(const [-2, -1, -1, 1]),
          depth: 0.3 + rnd.nextDouble() * 0.7,
          twinkles: pick(const [1, 2, 3]),
          phase: rnd.nextDouble() * math.pi * 2,
          tint: rnd.nextDouble() < 0.35 ? rnd.nextDouble() * 0.6 : 0,
        ),
    ];
  }
}

/// 三朵大小不一的像素云：'#' 是一格，'o' 是半透明的一格。
const _pixelClouds = <List<String>>[
  [
    '....oo####oo....',
    '..o##########o..',
    '.o############o.',
    'o##############o',
    '.oo##########oo.',
  ],
  [
    '...o####o...',
    '.o########o.',
    'o##########o',
    '.oo######oo.',
  ],
  [
    '..o##o..',
    'o######o',
    '.oo##oo.',
  ],
];

class _AtmospherePainter extends CustomPainter {
  _AtmospherePainter(
      {required this.tick, required this.motes, required this.intensity})
      : super(repaint: tick);

  final ValueNotifier<int> tick;
  final List<_Mote> motes;
  final double intensity;

  static const _grid = 3.0; // 一个「像素」有几个逻辑像素
  static const _accent = Color(0xFF4DD0E1);

  double _snap(double v) => (v / _grid).floorToDouble() * _grid;

  @override
  void paint(Canvas canvas, Size size) {
    if (size.isEmpty) return;
    final p = tick.value / _AtmosphereState._loop;
    final paint = Paint();
    for (final (i, mask) in _pixelClouds.indexed) {
      // 多走一朵云的宽度，完全飘出去再从另一边进来。
      final width = mask[0].length * _grid;
      final laps = i == 1 ? 2 : 1;
      final x = _snap(
          (0.19 + i * 0.37 + p * laps) % 1.0 * (size.width + width * 2) -
              width);
      final y = _snap((0.14 + i * 0.3) * size.height);
      final alpha = (0.05 + i * 0.012) * intensity;
      final color = Color.lerp(Colors.white, _accent, i == 1 ? 0.4 : 0)!;
      for (final (row, cells) in mask.indexed) {
        for (var col = 0; col < cells.length; col++) {
          if (cells[col] == '.') continue;
          paint.color =
              color.withValues(alpha: cells[col] == 'o' ? alpha / 2 : alpha);
          canvas.drawRect(
              Rect.fromLTWH(x + col * _grid, y + row * _grid, _grid, _grid),
              paint);
        }
      }
    }
    for (final m in motes) {
      // 分四档闪，是眨眼不是呼吸。
      final wave =
          0.55 + 0.45 * math.sin(math.pi * 2 * m.twinkles * p + m.phase);
      final alpha = (0.12 + m.depth * 0.30) *
          ((wave * 4).floorToDouble() / 4 + 0.25) *
          intensity;
      paint.color = Color.lerp(Colors.white, _accent, m.tint)!
          .withValues(alpha: alpha.clamp(0.0, 1.0));
      final side = m.depth >= 0.75 ? _grid * 2 : _grid;
      canvas.drawRect(
          Rect.fromLTWH(
              _snap((m.base.dx + p * m.kx) % 1.0 * size.width),
              _snap((m.base.dy + p * m.ky) % 1.0 * size.height),
              side,
              side),
          paint);
    }
  }

  @override
  bool shouldRepaint(_AtmospherePainter old) => old.intensity != intensity;
}
