import 'dart:ui' as ui;

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../app/providers.dart';
import '../../models/models.dart';
import '../../services/fog/fog_cells.dart';
import '../../services/map/fog_raster.dart';
import '../../services/map/fog_tile_baker.dart';
import '../../services/map/fog_tile_layer.dart' show fogImageOf;

/// 设置页的「迷雾」一节：示意图 + 样式 + 粗细。颜色和浓度只在选了「自定义」时出现，
/// 大多数人用不着。
class FogStyleSection extends ConsumerStatefulWidget {
  const FogStyleSection({super.key});

  @override
  ConsumerState<FogStyleSection> createState() => _FogStyleSectionState();
}

class _FogStyleSectionState extends ConsumerState<FogStyleSection> {
  static final Map<int, String> _palette = {
    FogStyle.black.color: '黑',
    FogStyle.white.color: '白',
    0xFF37474F: '青灰',
    0xFF1A237E: '靛蓝',
    0xFF4A148C: '紫',
    0xFF1B5E20: '绿',
    0xFFB71C1C: '红',
    0xFFE65100: '橙',
    0xFF3E2723: '棕',
  };

  /// 点了「自定义」但还没动过颜色和浓度：它们仍等于某个现成样式，光看设置认不出来。
  bool _custom = false;

  /// 用着的颜色不在色板里（老版本存下的）：留着让人能选回去。
  final Set<int> _own = {};

  /// 正在拖的浓度，松手才存；示意图跟着手走。
  double? _dragging;

  @override
  Widget build(BuildContext context) {
    final s = ref.watch(settingsProvider);
    final n = ref.read(settingsProvider.notifier);
    final style = _custom ? null : FogStyle.of(s.fogColor, s.fogOpacity);
    final title = Theme.of(context).textTheme.bodyLarge;
    final opacity = _dragging ?? s.fogOpacity;
    if (!_palette.containsKey(s.fogColor)) _own.add(s.fogColor);

    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: 16),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          _Preview(
            veil:
                Color(s.fogColor).withValues(alpha: opacity.clamp(0.0, 1.0)),
            level: s.trailLevel,
          ),
          const SizedBox(height: 16),
          Text('样式', style: title),
          _Choices<FogStyle?>(
            choices: {
              for (final f in FogStyle.values) f: f.label,
              null: '自定义',
            },
            selected: style,
            onChanged: (f) {
              setState(() => _custom = f == null);
              if (f == null) return;
              n.update((p) =>
                  p.copyWith(fogColor: f.color, fogOpacity: f.opacity));
            },
          ),
          if (style == null) ...[
            const SizedBox(height: 12),
            Text('颜色', style: title),
            Wrap(
              children: [
                for (final c in {..._palette.keys, ..._own})
                  _ColorDot(
                    color: Color(c),
                    name: _palette[c] ?? '原来的颜色',
                    selected: c == s.fogColor,
                    onTap: () => n.update((p) => p.copyWith(fogColor: c)),
                  ),
              ],
            ),
            const SizedBox(height: 8),
            _OpacitySlider(
              value: opacity,
              onChanged: (v) => setState(() => _dragging = v),
              onChangeEnd: (v) {
                setState(() => _dragging = null);
                n.update((p) => p.copyWith(fogOpacity: v));
              },
            ),
          ],
          const SizedBox(height: 12),
          Text('轨迹粗细', style: title),
          _Choices<int>(
            choices: const {0: '最细', 1: '较细', 2: '标准', 3: '较粗', 4: '最粗'},
            selected: s.trailLevel,
            onChanged: (v) => n.update((p) => p.copyWith(trailLevel: v)),
          ),
        ],
      ),
    );
  }
}

/// 占满一行的单选。内边距收窄，360 dp 的窄屏上五个选项也各占一行字。
class _Choices<T> extends StatelessWidget {
  final Map<T, String> choices;
  final T selected;
  final ValueChanged<T> onChanged;
  const _Choices(
      {required this.choices, required this.selected, required this.onChanged});

  @override
  Widget build(BuildContext context) => SegmentedButton<T>(
        expandedInsets: EdgeInsets.zero,
        showSelectedIcon: false,
        style: const ButtonStyle(
          padding:
              WidgetStatePropertyAll(EdgeInsets.symmetric(horizontal: 4)),
        ),
        segments: [
          for (final e in choices.entries)
            ButtonSegment(value: e.key, label: Text(e.value)),
        ],
        selected: {selected},
        onSelectionChanged: (v) => onChanged(v.first),
      );
}

class _ColorDot extends StatelessWidget {
  final Color color;
  final String name;
  final bool selected;
  final VoidCallback onTap;
  const _ColorDot(
      {required this.color,
      required this.name,
      required this.selected,
      required this.onTap});

  @override
  Widget build(BuildContext context) => IconButton(
        tooltip: name,
        isSelected: selected,
        onPressed: onTap,
        icon: Container(
          width: 36,
          height: 36,
          decoration: BoxDecoration(
            color: color,
            shape: BoxShape.circle,
            border: Border.all(
                width: 1.5, color: Theme.of(context).colorScheme.outline),
          ),
          child: selected
              ? Icon(Icons.check_rounded,
                  size: 20,
                  color: ThemeData.estimateBrightnessForColor(color) ==
                          Brightness.dark
                      ? Colors.white
                      : Colors.black)
              : null,
        ),
      );
}

class _OpacitySlider extends StatelessWidget {
  final double value;
  final ValueChanged<double> onChanged, onChangeEnd;
  const _OpacitySlider({
    required this.value,
    required this.onChanged,
    required this.onChangeEnd,
  });

  /// 滑杆给的是浮点数，凑回整 5%，不然和现成样式比不相等。
  static double _snap(double v) => (v * 100).round() / 100;

  @override
  Widget build(BuildContext context) {
    final text = Theme.of(context).textTheme;
    return Row(
      children: [
        Text('浓度', style: text.bodyLarge),
        Expanded(
          child: Slider(
            value: value.clamp(0.3, 1.0),
            min: 0.3,
            max: 1,
            divisions: 14, // 每档 5%，现成样式的浓度都在档上
            semanticFormatterCallback: (v) => '浓度 ${(v * 100).round()}%',
            onChanged: (v) => onChanged(_snap(v)),
            onChangeEnd: (v) => onChangeEnd(_snap(v)),
          ),
        ),
        // 留够三位数的宽度，拖动时滑杆不会一长一短。
        ConstrainedBox(
          constraints: const BoxConstraints(minWidth: 40),
          child: Text('${(value * 100).round()}%',
              textAlign: TextAlign.end, style: text.bodyLarge),
        ),
      ],
    );
  }
}

/// 示意图：一小片假想的街区，走过的几条街用地图上同一套画法开出来，所以这里看到多粗
/// 多浓，地图上就是多粗多浓。
class _Preview extends StatefulWidget {
  final Color veil;
  final int level;
  const _Preview({required this.veil, required this.level});

  @override
  State<_Preview> createState() => _PreviewState();
}

class _PreviewState extends State<_Preview> {
  /// 按 15 级缩放画：一格正好 [_Streets.cell] 个逻辑像素。
  static const int _zoom = 15;
  static const double _height = 120;

  final FogTileBaker _baker = FogTileBaker()..putCells(_Streets.walkedCells());
  ui.Image? _fog;

  /// 已经画好、或者正在画的那一张：每 256 逻辑像素多少像素、多宽、颜色、粗细。
  (int, int, int, int)? _drawn;

  @override
  void dispose() {
    _fog?.dispose();
    super.dispose();
  }

  Future<void> _draw(double width, double dpr) async {
    final tilePx = (256 * dpr.clamp(1.0, 2.0)).round();
    final px = (width * tilePx / 256).round();
    final veil = widget.veil.toARGB32();
    final want = (tilePx, px, veil, widget.level);
    if (want == _drawn) return;
    _drawn = want;
    _baker.style = FogTileStyle(veil: veil);
    const middle = 1 << (_zoom - 1); // 假想街区摆在世界地图正中
    final p = _baker.paint(FogWindow(
      zoom: _zoom,
      tilePx: tilePx,
      x: middle * tilePx - px ~/ 2,
      y: middle * tilePx,
      width: px,
      height: (_height * tilePx / 256).round(),
      level: widget.level,
    ));
    final image =
        await (p.pixels == null ? Future<ui.Image?>.value() : fogImageOf(p));
    if (!mounted || want != _drawn) {
      image?.dispose();
      return;
    }
    setState(() {
      _fog?.dispose();
      _fog = image;
    });
  }

  @override
  Widget build(BuildContext context) => Semantics(
        image: true,
        label: '迷雾效果示意图',
        child: Container(
          height: _height,
          clipBehavior: Clip.antiAlias,
          decoration: BoxDecoration(borderRadius: BorderRadius.circular(8)),
          child: LayoutBuilder(builder: (context, box) {
            _draw(box.maxWidth, MediaQuery.devicePixelRatioOf(context));
            return CustomPaint(
              painter: const _Streets(),
              child: _fog == null
                  ? ColoredBox(color: widget.veil)
                  : RawImage(image: _fog, fit: BoxFit.fill),
            );
          }),
        ),
      );
}

/// 示意图里的假想街区。坐标以格为单位，原点在上边正中。
class _Streets extends CustomPainter {
  const _Streets();

  /// 一格多少逻辑像素。
  static const double cell = 2;

  static const List<List<Offset>> _walked = [
    [Offset(-190, 42), Offset(-58, 42), Offset(-10, 22), Offset(190, 22)],
    [Offset(-58, 42), Offset(-58, -10)],
    [Offset(30, 22), Offset(54, 72)],
    [Offset(122, 22), Offset(122, -10)],
  ];
  static const List<List<Offset>> _others = [
    [Offset(-190, 16), Offset(-30, 16), Offset(6, 1), Offset(190, 1)],
    [Offset(-190, 64), Offset(-46, 64), Offset(2, 44), Offset(190, 44)],
    [Offset(-124, -10), Offset(-124, 72)],
    [Offset(-16, -10), Offset(-16, 72)],
    [Offset(100, -10), Offset(100, 72)],
    [Offset(150, -10), Offset(150, 72)],
  ];

  static FogCells walkedCells() {
    const o = 1 << 21; // 世界地图正中的那一格
    final cells = FogCells();
    for (final way in _walked) {
      for (var i = 1; i < way.length; i++) {
        final a = way[i - 1], b = way[i];
        cells.addLine(o + a.dx.toInt(), o + a.dy.toInt(), o + b.dx.toInt(),
            o + b.dy.toInt());
      }
    }
    return cells;
  }

  @override
  void paint(Canvas canvas, Size size) {
    canvas
      ..drawColor(const Color(0xFFEAE6DE), BlendMode.src)
      ..translate(size.width / 2, 0)
      ..scale(cell);
    Path shape(List<Offset> points) => Path()..addPolygon(points, false);
    canvas
      ..drawRect(const Rect.fromLTRB(-114, 20, -62, 38),
          Paint()..color = const Color(0xFFC8E6BE))
      ..drawPath(
          shape(const [Offset(78, -10), Offset(68, 22), Offset(86, 72)]),
          Paint()
            ..color = const Color(0xFFAAD3DF)
            ..style = PaintingStyle.stroke
            ..strokeWidth = 12);
    final road = Paint()
      ..color = Colors.white
      ..style = PaintingStyle.stroke
      ..strokeJoin = StrokeJoin.round;
    for (final way in _others) {
      canvas.drawPath(shape(way), road..strokeWidth = 1);
    }
    for (final way in _walked) {
      canvas.drawPath(shape(way), road..strokeWidth = 2);
    }
  }

  @override
  bool shouldRepaint(_Streets old) => false;
}
