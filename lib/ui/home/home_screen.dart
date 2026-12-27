import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';

import '../../app/providers.dart';
import '../common/adaptive.dart';
import '../common/pixel.dart';
import '../common/user_avatar.dart';
import '../map/profile_sheet.dart';

/// 「更多」页：底栏放不下的八个入口。
///
/// 每个功能只有一处入口：附近手账、组队、录制、足迹在底栏，排行榜在足迹页，图床在
/// 设置页，网页版、车机互传和导入导出在「同步与备份」。这里不重复它们。
class HomeScreen extends ConsumerWidget {
  const HomeScreen({super.key});

  static const _items = [
    (_Tone.primary, Icons.auto_stories_rounded, '手账', '/journal'),
    (_Tone.primary, Icons.timeline_rounded, '时间轴', '/timeline'),
    (_Tone.primary, Icons.route_rounded, '回放', '/playback'),
    (_Tone.primary, Icons.layers_rounded, '图层', '/layers'),
    (_Tone.tertiary, Icons.auto_awesome_rounded, 'AI 规划', '/ai'),
    (_Tone.tertiary, Icons.headphones_rounded, '歌单', '/music'),
    (_Tone.secondary, Icons.cloud_sync_rounded, '同步与备份', '/backup'),
    (_Tone.secondary, Icons.tune_rounded, '设置', '/settings'),
  ];

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final cs = Theme.of(context).colorScheme;
    final (name, photo, id) = ref.watch(settingsProvider
        .select((s) => (s.displayName, s.avatarBase64, s.selfPeerId)));
    // 品牌时刻：App 名用像素展示字（只有展示层用，正文和标签不用）。
    final title = Text(
      'Explore Journal',
      style: PixelText.headline.copyWith(color: cs.onSurface),
    );
    final actions = [
      Padding(
        padding: const EdgeInsets.only(right: 12),
        child: Semantics(
          button: true,
          label: '$name，个人资料',
          child: InkResponse(
            onTap: () => showProfileSheet(context),
            radius: 24,
            // 头像 36dp，外面撑到 48dp 才够得上触控下限。
            child: SizedBox.square(
              dimension: 48,
              child: Center(
                child: UserAvatar(
                    radius: 18, b64: photo, name: name, id: id),
              ),
            ),
          ),
        ),
      ),
    ];
    return Scaffold(
      body: CustomScrollView(
        slivers: [
          // 矮屏上大标题要占掉四分之一的高度，换成普通标题栏。
          if (context.isShort)
            SliverAppBar(pinned: true, title: title, actions: actions)
          else
            SliverAppBar.large(
                title: title, expandedHeight: 120, actions: actions),
          SliverSafeArea(
            top: false,
            sliver: SliverPadding(
              padding: const EdgeInsets.fromLTRB(16, 8, 16, 24),
              sliver: SliverGrid(
                gridDelegate: SliverGridDelegateWithFixedCrossAxisCount(
                  // 八个入口，两列四列都排得满，不会剩两个孤零零挂在下一行。
                  crossAxisCount: MediaQuery.sizeOf(context).width < 720 ? 2 : 4,
                  mainAxisSpacing: 10,
                  crossAxisSpacing: 10,
                  mainAxisExtent: 72,
                ),
                delegate: SliverChildListDelegate([
                  for (final (tone, icon, label, route) in _items)
                    _Tile(
                      icon: icon,
                      label: label,
                      tone: tone,
                      onTap: () => context.push(route),
                    ),
                ]),
              ),
            ),
          ),
        ],
      ),
    );
  }
}

/// 图标片的颜色：回看走过的（主色）、出发前与路上（第三色）、设置（次色）。
enum _Tone { primary, secondary, tertiary }

class _Tile extends StatelessWidget {
  final IconData icon;
  final String label;
  final _Tone tone;
  final VoidCallback onTap;
  const _Tile({
    required this.icon,
    required this.label,
    required this.tone,
    required this.onTap,
  });

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final (chip, onChip) = switch (tone) {
      _Tone.primary => (cs.primaryContainer, cs.onPrimaryContainer),
      _Tone.secondary => (cs.secondaryContainer, cs.onSecondaryContainer),
      _Tone.tertiary => (cs.tertiaryContainer, cs.onTertiaryContainer),
    };
    return Material(
      color: cs.surfaceContainerHigh,
      borderRadius: BorderRadius.circular(6),
      clipBehavior: Clip.antiAlias,
      child: InkWell(
        onTap: onTap,
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 12),
          child: Row(
            children: [
              Container(
                width: 40,
                height: 40,
                color: chip,
                child: Icon(icon, color: onChip, size: 21),
              ),
              const SizedBox(width: 12),
              Expanded(
                child: Text(
                  label,
                  // 手机把界面调到特大时，「同步与备份」一行写不下。
                  maxLines: 2,
                  overflow: TextOverflow.ellipsis,
                  style: Theme.of(context)
                      .textTheme
                      .titleSmall
                      ?.copyWith(color: cs.onSurface),
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}
