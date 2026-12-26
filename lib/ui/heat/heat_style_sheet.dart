import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../app/providers.dart';
import '../../core/prefs.dart';
import '../../services/heat/heat_palette.dart';
import '../common/adaptive.dart';

/// 热图怎么画：颜色、曝光、粗细、3D 高度。看哪段时间在 3D 热图的顶栏上选。
Future<void> showHeatStyleSheet(BuildContext context) => showAppSheet<void>(
      context: context,
      title: '热图样式',
      builder: (_) => const _HeatStyleBody(),
    );

class _HeatStyleBody extends ConsumerWidget {
  const _HeatStyleBody();

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final s = ref.watch(settingsProvider);
    void upd(AppSettings Function(AppSettings) f) =>
        ref.read(settingsProvider.notifier).update(f);
    final cs = Theme.of(context).colorScheme;
    final labelStyle = TextStyle(color: cs.onSurfaceVariant, fontSize: 12);

    return Padding(
      padding: const EdgeInsets.fromLTRB(16, 4, 16, 16),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Text('颜色', style: labelStyle),
          const SizedBox(height: 6),
          Row(
            children: [
              for (var i = 0; i < HeatPalette.all.length; i++) ...[
                Expanded(
                  child: _PaletteSwatch(
                    palette: HeatPalette.all[i],
                    selected: s.heatPalette == i,
                    onTap: () => upd((p) => p.copyWith(heatPalette: i)),
                  ),
                ),
                if (i != HeatPalette.all.length - 1) const SizedBox(width: 8),
              ],
            ],
          ),
          const SizedBox(height: 10),
          _Knob(
            label: '亮度',
            value: s.heatExposure,
            min: 0.3,
            max: 3.0,
            onChanged: (v) => upd((p) => p.copyWith(heatExposure: v)),
          ),
          _Knob(
            label: '粗细',
            value: s.heatWidth,
            min: 0.5,
            max: 3.0,
            onChanged: (v) => upd((p) => p.copyWith(heatWidth: v)),
          ),
          _Knob(
            label: '3D 高度',
            value: s.heatHeight,
            min: 0.3,
            max: 2.0,
            onChanged: (v) => upd((p) => p.copyWith(heatHeight: v)),
          ),
          SwitchListTile.adaptive(
            contentPadding: EdgeInsets.zero,
            title: const Text('导入的迷雾也算'),
            subtitle: const Text('没有轨迹、只有迷雾的地方也带一点热度'),
            value: s.heatFogBaseline,
            onChanged: (v) => upd((p) => p.copyWith(heatFogBaseline: v)),
          ),
        ],
      ),
    );
  }
}

class _PaletteSwatch extends StatelessWidget {
  final HeatPalette palette;
  final bool selected;
  final VoidCallback onTap;
  const _PaletteSwatch(
      {required this.palette, required this.selected, required this.onTap});

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    return InkWell(
      onTap: onTap,
      borderRadius: BorderRadius.circular(6),
      child: Padding(
        padding: const EdgeInsets.symmetric(vertical: 6),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Container(
              height: 22,
              decoration: BoxDecoration(
                borderRadius: BorderRadius.circular(6),
                gradient: LinearGradient(colors: palette.stops),
                border: Border.all(
                  color: selected ? cs.primary : cs.outlineVariant,
                  width: selected ? 2 : 1,
                ),
              ),
            ),
            const SizedBox(height: 4),
            Text(palette.name,
                style: TextStyle(
                    color: selected ? cs.onSurface : cs.onSurfaceVariant,
                    fontSize: 12,
                    fontWeight:
                        selected ? FontWeight.w600 : FontWeight.w400)),
          ],
        ),
      ),
    );
  }
}

/// 松手才算数：每变一次都要把整屏热图重画一遍，还要存盘。
class _Knob extends StatefulWidget {
  final String label;
  final double value, min, max;
  final ValueChanged<double> onChanged;
  const _Knob({
    required this.label,
    required this.value,
    required this.min,
    required this.max,
    required this.onChanged,
  });

  @override
  State<_Knob> createState() => _KnobState();
}

class _KnobState extends State<_Knob> {
  double? _dragging;

  @override
  Widget build(BuildContext context) {
    final style = TextStyle(
        color: Theme.of(context).colorScheme.onSurfaceVariant, fontSize: 12);
    final value = _dragging ?? widget.value;
    final text = '${value.toStringAsFixed(1)}×';
    return Row(
      children: [
        SizedBox(width: 72, child: Text(widget.label, style: style)),
        Expanded(
          child: Slider(
            value: value.clamp(widget.min, widget.max),
            min: widget.min,
            max: widget.max,
            semanticFormatterCallback: (_) => '${widget.label} $text',
            onChanged: (v) => setState(() => _dragging = v),
            onChangeEnd: (v) {
              widget.onChanged(v);
              _dragging = null;
            },
          ),
        ),
        SizedBox(
            width: 44,
            child: Text(text, textAlign: TextAlign.right, style: style)),
      ],
    );
  }
}
