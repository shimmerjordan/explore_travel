// 地图浮层控件：方按钮、图层胶囊与弹层、信号读数、指北、编辑面板。
part of 'map_screen.dart';

class _MapFab extends StatelessWidget {
  final IconData icon;

  /// 读屏标签。地图上全是纯图标按钮，标签是 TalkBack 唯一的信息来源，所以必填；
  /// 同一颗按钮在不同状态下该给不同的话（如夜间配色的开/关）。
  final String semanticLabel;
  final bool active;
  final Color? activeColor;
  final VoidCallback onTap;

  /// 长按的动作与它的读屏提示（只有热图那颗有）。
  final VoidCallback? onLongPress;
  final String? longPressHint;
  const _MapFab({
    required this.icon,
    required this.semanticLabel,
    this.active = false,
    this.activeColor,
    required this.onTap,
    this.onLongPress,
    this.longPressHint,
  });

  @override
  Widget build(BuildContext context) {
    // Hard-cornered square stack — the pixel take on map controls (the round
    // dots on the map itself keep their physical meaning; chrome goes 8-bit).
    //
    // Tooltip 只留视觉提示（悬停 / 长按），语义交给 Semantics：两边同一句话，
    // 若都进语义树 TalkBack 会把它念两遍（label 一次、tooltip 一次）。
    return Tooltip(
      message: semanticLabel,
      excludeFromSemantics: true,
      // 有长按动作的那颗，提示改由悬停触发，别抢了长按。
      triggerMode:
          onLongPress == null ? null : TooltipTriggerMode.manual,
      child: Semantics(
        button: true,
        label: semanticLabel,
        onLongPressHint: longPressHint,
        child: Material(
          elevation: 3,
          shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(6)),
          color: active ? (activeColor ?? MapChrome.brand) : MapChrome.panel,
          child: InkWell(
            borderRadius: BorderRadius.circular(6),
            onTap: onTap,
            onLongPress: onLongPress,
            child: SizedBox(
              width: 48,
              height: 48,
              child: Icon(icon, color: MapChrome.onChrome, size: 22),
            ),
          ),
        ),
      ),
    );
  }
}

/// 左上的胶囊按钮：一个小图标、一个名字，点开选别的。
class _MapChip extends StatelessWidget {
  const _MapChip({
    required this.label,
    required this.leading,
    required this.text,
    required this.onTap,
  });

  /// 读屏用。光念一个名字听不出这是什么、点了会怎样。
  final String label;
  final Widget leading;
  final String text;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) => Semantics(
        button: true,
        label: label,
        child: Material(
          elevation: 3,
          color: MapChrome.panel,
          borderRadius: BorderRadius.circular(6),
          child: InkWell(
            borderRadius: BorderRadius.circular(6),
            onTap: onTap,
            child: ExcludeSemantics(
              child: SizedBox(
                height: 48,
                child: Padding(
                  padding: const EdgeInsets.symmetric(horizontal: 12),
                  child: Row(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      leading,
                      const SizedBox(width: 8),
                      Flexible(
                        child: ConstrainedBox(
                          constraints: const BoxConstraints(maxWidth: 112),
                          child: Text(
                            text,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: const TextStyle(
                                color: MapChrome.onChrome,
                                fontSize: 13,
                                fontWeight: FontWeight.w600),
                          ),
                        ),
                      ),
                      const Icon(Icons.expand_more_rounded,
                          color: MapChrome.onChrome, size: 18),
                    ],
                  ),
                ),
              ),
            ),
          ),
        ),
      );
}

/// 左上的图层胶囊：显示正在记录的图层，点开选图层、开关显示。
class _LayerChip extends ConsumerWidget {
  const _LayerChip();

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final layers = ref.watch(layersProvider).value ?? const [];
    if (layers.isEmpty) return const SizedBox.shrink();
    final activeId = ref.watch(effectiveActiveLayerIdProvider);
    final active = layers.firstWhere((l) => l.id == activeId,
        orElse: () => layers.first);
    return _MapChip(
      label: '记录到图层：${active.name}，点按切换图层',
      onTap: () => _showLayerSheet(context),
      // 像素方块色标，与「更多」页的分组色标同语言。
      leading: Container(
        width: 10,
        height: 10,
        decoration: BoxDecoration(
          color: Color(active.colorValue),
          border: Border.all(color: MapChrome.chromeBorder, width: 1),
        ),
      ),
      text: active.name,
    );
  }
}

void _showLayerSheet(BuildContext context) => showAppSheet<void>(
      context: context,
      title: '图层',
      builder: (_) => const _LayerSheet(),
    );

/// 点一层就记到那一层；右边的眼睛管显不显示。手账气泡的总开关也在这里。
class _LayerSheet extends ConsumerWidget {
  const _LayerSheet();

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final layers = ref.watch(layersProvider).value ?? const [];
    final activeId = ref.watch(effectiveActiveLayerIdProvider);
    final pins = ref.watch(_pinFilterProvider);
    return Column(
      children: [
        for (final l in layers)
          ListTile(
            leading: Container(
              width: 16,
              height: 16,
              decoration: BoxDecoration(
                color: Color(l.colorValue),
                shape: BoxShape.circle,
                border: Border.all(color: MapChrome.shadow),
              ),
            ),
            title: Text(l.name),
            subtitle: l.id == activeId ? const Text('正在记录到这一层') : null,
            selected: l.id == activeId,
            trailing: IconButton(
              tooltip: l.visible ? '隐藏 ${l.name}' : '显示 ${l.name}',
              icon: Icon(l.visible
                  ? Icons.visibility
                  : Icons.visibility_off_outlined),
              onPressed: () async {
                // copyWith 保住这一层自己的样式，新建一行会把它们清空。
                await ref
                    .read(dbProvider)
                    .updateLayer(l.copyWith(visible: !l.visible));
                ref.read(fogRefreshProvider.notifier).state++;
              },
            ),
            onTap: () {
              ref.read(activeLayerProvider.notifier).select(l);
              Navigator.pop(context);
            },
          ),
        const Divider(height: 1),
        SwitchListTile(
          secondary: const Icon(Icons.push_pin_outlined),
          title: const Text('手账气泡'),
          subtitle: !pins.all && pins.ids.isNotEmpty
              ? Text('单独藏了 ${pins.ids.length} 个，关掉再打开就全回来')
              : null,
          value: !pins.all,
          onChanged: (on) => ref.read(_pinFilterProvider.notifier).state =
              (all: !on, ids: const {}),
        ),
        ListTile(
          leading: const Icon(Icons.tune_rounded),
          title: const Text('管理图层'),
          subtitle: const Text('新建、改颜色、合并、导出'),
          trailing: const Icon(Icons.chevron_right_rounded),
          onTap: () {
            Navigator.pop(context);
            context.push('/layers');
          },
        ),
        const SizedBox(height: 8),
      ],
    );
  }
}

/// 信号档位：0 是没有定位，1 到 4 从弱到强。
///
/// 只看有没有定位、精度多少，**不看多久没更新**：人停着不动就不会有新点，不等于没信号。
int gpsSignalBars(UserFix? fix) {
  if (fix == null) return 0;
  final acc = fix.accuracy;
  if (acc == null) return 3; // 有位置，但设备不报精度
  if (acc <= 10) return 4;
  if (acc <= 30) return 3;
  if (acc <= 80) return 2;
  return 1;
}

/// 把「四根格子 + ±24 m」说成一句人话：读屏用户数不了格子。
String gpsSignalSemanticLabel(UserFix? fix) {
  if (fix == null) return 'GPS 无定位';
  final acc = fix.accuracy;
  if (acc == null) return 'GPS 已定位';
  const words = ['', '信号弱', '信号一般', '信号良好', '信号强'];
  return 'GPS ${words[gpsSignalBars(fix)]}，精度正负 ${acc.toStringAsFixed(0)} 米';
}

/// GPS 读数。室内系统会悄悄停报，没有它用户不知道轨迹为什么不动。
class _SignalChip extends StatelessWidget {
  final UserFix? fix;
  const _SignalChip({required this.fix});

  @override
  Widget build(BuildContext context) {
    final bars = gpsSignalBars(fix);
    final color =
        bars == 0 ? MapChrome.onChromeMuted : MapChrome.signalRamp[bars - 1];
    final acc = fix?.accuracy;
    // 这是个读数，不是按钮：整句话由外层给，格子与缩写都排除在语义外。
    return Semantics(
      label: gpsSignalSemanticLabel(fix),
      excludeSemantics: true,
      child: Container(
        padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 5),
        decoration: BoxDecoration(
          color: MapChrome.readout,
          borderRadius: BorderRadius.circular(4),
          border: Border.all(color: color.withValues(alpha: 0.6), width: 1),
        ),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            for (int i = 1; i <= 4; i++)
              Container(
                width: 3,
                height: 4.0 + i * 2.5,
                margin: const EdgeInsets.symmetric(horizontal: 1),
                decoration: BoxDecoration(
                  color: i <= bars
                      ? color
                      : MapChrome.onChrome.withValues(alpha: 0.18),
                  borderRadius: BorderRadius.circular(1),
                ),
              ),
            const SizedBox(width: 8),
            Text(
              fix == null
                  ? '无定位'
                  : acc == null
                      ? '已定位'
                      : '±${acc.toStringAsFixed(0)} m',
              style: TextStyle(
                  color: color, fontSize: 12, fontWeight: FontWeight.w600),
            ),
          ],
        ),
      ),
    );
  }
}

/// 指北针，地图转过之后才出现，点一下回正北。
class _CompassButton extends StatelessWidget {
  final double bearingDeg;
  final VoidCallback onTap;
  const _CompassButton({required this.bearingDeg, required this.onTap});
  @override
  Widget build(BuildContext context) {
    return Semantics(
      button: true,
      label: '回正北，当前地图已旋转 ${bearingDeg.abs().round()} 度',
      child: Material(
        elevation: 3,
        color: MapChrome.panel,
        shape: const CircleBorder(),
        child: InkWell(
          onTap: onTap,
          customBorder: const CircleBorder(),
          child: SizedBox(
            width: 48,
            height: 48,
            child: Transform.rotate(
              // flutter_map 的旋转角是逆时针，指针要指向真正的北。
              angle: -bearingDeg * math.pi / 180.0,
              child: const Icon(Icons.navigation_rounded,
                  color: MapChrome.compassNeedle, size: 22),
            ),
          ),
        ),
      ),
    );
  }
}

/// 编辑足迹的面板：先选擦还是补，再定笔刷大小，然后点地图。
///
/// 擦是把走过的痕迹去掉（迷雾重新盖上），补是点亮一块（没带手机走过的地方）。
class _EditPanel extends StatelessWidget {
  final _EditMode mode;
  final double radius;
  final ValueChanged<_EditMode> onMode;
  final ValueChanged<double> onRadius;
  const _EditPanel({
    required this.mode,
    required this.radius,
    required this.onMode,
    required this.onRadius,
  });

  @override
  Widget build(BuildContext context) {
    final erase = mode == _EditMode.erase;
    // 浮在地图影像上、里面是白字，所以用固定的浮层色而不是主题色。
    final color = erase ? MapChrome.toastDanger : MapChrome.brandDeep;
    return Material(
      color: color.withValues(alpha: 0.92),
      borderRadius: BorderRadius.circular(6),
      child: Padding(
        padding: const EdgeInsets.fromLTRB(12, 8, 12, 0),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Row(
              children: [
                for (final (m, label) in const [
                  (_EditMode.erase, '擦掉足迹'),
                  (_EditMode.add, '补上足迹'),
                ])
                  Expanded(
                    child: TextButton(
                      style: TextButton.styleFrom(
                        minimumSize: const Size(0, 48),
                        foregroundColor: MapChrome.onChrome,
                        backgroundColor: m == mode
                            ? Colors.black.withValues(alpha: 0.28)
                            : Colors.transparent,
                        shape: RoundedRectangleBorder(
                            borderRadius: BorderRadius.circular(4)),
                      ),
                      onPressed: () => onMode(m),
                      child: Text(label),
                    ),
                  ),
              ],
            ),
            Row(
              children: [
                Expanded(
                  child: Slider(
                    value: radius,
                    min: 10,
                    max: 200,
                    divisions: 19,
                    activeColor: MapChrome.onChrome,
                    inactiveColor: MapChrome.onChrome.withValues(alpha: 0.3),
                    semanticFormatterCallback: (v) => '半径 ${v.round()} 米',
                    onChanged: onRadius,
                  ),
                ),
                Text('半径 ${radius.round()} 米',
                    style: const TextStyle(
                        color: MapChrome.onChrome, fontSize: 13)),
              ],
            ),
          ],
        ),
      ),
    );
  }
}
