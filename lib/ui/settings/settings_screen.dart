import 'package:flutter/foundation.dart' show kIsWeb;
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';
import '../../app/providers.dart';
import '../../models/models.dart';
import '../../services/device/device_profile.dart';
import '../common/section_header.dart';
import 'device_screen.dart';
import 'device_transfer_screen.dart';
import 'fog_style_section.dart';
import 'map_keys_sheet.dart';
import 'update_screen.dart';

/// 设置页。低频又成组的（地图地址与密钥）收进弹层，这里只留一眼可读的当前状态和常用开关。
/// 横屏排成两列，不用滚就看得到好几组。
class SettingsScreen extends ConsumerWidget {
  const SettingsScreen({super.key});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final onAndroid = ref.watch(deviceProvider).facts.sdk > 0;
    final first = [
      const SectionHeader('外观'),
      ..._look(ref, onAndroid),
      // 网页版只能看，不记录。
      if (!kIsWeb) ...[const SectionHeader('记录'), _record(ref)],
      const SectionHeader('迷雾'),
      const FogStyleSection(),
      const SectionHeader('地图'),
      ..._map(context, ref),
    ];
    final second = [
      const SectionHeader('AI'),
      _ai(context, ref),
      const SectionHeader('更多'),
      ..._more(context, ref, onAndroid),
    ];
    return Scaffold(
      appBar: AppBar(title: const Text('设置')),
      body: LayoutBuilder(
        builder: (context, box) => SingleChildScrollView(
          padding: const EdgeInsets.only(bottom: 24),
          child: box.maxWidth < 900
              ? Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [...first, ...second])
              : Row(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    for (final column in [first, second])
                      Expanded(
                        child: Column(
                            crossAxisAlignment: CrossAxisAlignment.stretch,
                            children: column),
                      ),
                  ],
                ),
        ),
      ),
    );
  }

  static List<Widget> _look(WidgetRef ref, bool onAndroid) => [
        _SegmentedTile<String>(
          icon: Icons.palette_outlined,
          title: '主题',
          segments: const [
            ButtonSegment(
                value: 'light',
                icon: Icon(Icons.wb_sunny_outlined, size: 15),
                label: Text('轻快')),
            ButtonSegment(
                value: 'dark',
                icon: Icon(Icons.nightlight_outlined, size: 15),
                label: Text('暗黑')),
            ButtonSegment(
                value: 'system',
                icon: Icon(Icons.hdr_auto_outlined, size: 15),
                label: Text('系统')),
          ],
          selected: ref.watch(settingsProvider.select((s) => s.themePref)),
          onChanged: (v) => ref
              .read(settingsProvider.notifier)
              .update((p) => p.copyWith(themePref: v)),
        ),
        if (onAndroid)
          _SegmentedTile<UiSize>(
            icon: Icons.format_size_rounded,
            title: '界面大小',
            segments: [
              for (final u in UiSize.values)
                ButtonSegment(
                    value: u,
                    label:
                        Text(u.label, style: const TextStyle(fontSize: 12))),
            ],
            selected: ref.watch(deviceProvider).uiSize,
            onChanged: ref.read(deviceProvider.notifier).setUiSize,
          ),
      ];

  static Widget _record(WidgetRef ref) {
    final device = ref.watch(deviceProvider);
    // 车机有电、固定一秒定位一次，没有档位可选。
    return device.isCar
        ? SwitchListTile(
            secondary: const Icon(Icons.play_circle_outline_rounded),
            title: const Text('上车自动记录'),
            subtitle: const Text('车机一开机就开始；手动停止后，下次上车再自动开始'),
            value: device.autoRecord,
            onChanged: ref.read(deviceProvider.notifier).setAutoRecord,
          )
        : _SegmentedTile<RecordingMode>(
            icon: Icons.speed_rounded,
            title: '记录模式',
            segments: [
              for (final m in RecordingMode.values)
                ButtonSegment(value: m, label: Text(m.label)),
            ],
            selected:
                ref.watch(settingsProvider.select((s) => s.recordingMode)),
            onChanged: (v) => ref
                .read(settingsProvider.notifier)
                .update((p) => p.copyWith(recordingMode: v)),
          );
  }

  static List<Widget> _map(BuildContext context, WidgetRef ref) {
    final s = ref.watch(settingsProvider);
    final n = ref.read(settingsProvider.notifier);
    final filled = [s.customOsmTileUrl, s.ovitalTileUrl, s.amapApiKey]
        .where((v) => (v ?? '').isNotEmpty)
        .length;
    return [
      SwitchListTile(
        secondary: const Icon(Icons.screen_rotation_rounded),
        title: const Text('允许地图旋转'),
        subtitle: const Text('开启后可双指旋转，指南针可一键回正北'),
        value: s.allowMapRotation,
        onChanged: (v) => n.update((p) => p.copyWith(allowMapRotation: v)),
      ),
      _Entry(
        Icons.key_rounded,
        '地图地址与密钥',
        Text(filled == 0 ? '可选，不填也能正常用地图' : '填了 $filled 项'),
        () => showMapKeysSheet(context),
      ),
    ];
  }

  static Widget _ai(BuildContext context, WidgetRef ref) {
    final (key, model, voice) = ref.watch(settingsProvider
        .select((s) => (s.aiApiKey ?? '', s.aiModel, s.ttsEngine)));
    return _Entry(
      Icons.smart_toy_rounded,
      'AI 服务',
      Text(key.isEmpty
          ? '还没填密钥。旅伴聊天、语音通话、规划行程都用它'
          : '$model · 语音 ${switch (voice) {
              'volcano' => '火山引擎',
              'openai' => '其他在线',
              _ => '系统自带',
            }}'),
      () => context.push('/settings/ai'),
    );
  }

  static List<Widget> _more(
      BuildContext context, WidgetRef ref, bool onAndroid) {
    final car = ref.watch(deviceProvider).isCar;
    final news =
        onAndroid ? ref.watch(updateProvider.select((u) => u.release)) : null;
    void open(Widget page) => Navigator.of(context)
        .push(MaterialPageRoute<void>(builder: (_) => page));
    return [
      if (!kIsWeb)
        _Entry(
          Icons.phonelink_setup_rounded,
          car ? '从手机接收设置' : '把设置发到车机',
          const Text('云同步、组队、图床、AI 一次搬过去，不用在车机上打字'),
          () => open(DeviceTransferScreen(receive: car)),
        ),
      _Entry(
        Icons.cloud_sync_rounded,
        '同步与备份',
        const Text('几台设备互相补齐，导出留底，和世界迷雾互通'),
        () => context.push('/backup'),
      ),
      _Entry(
        Icons.image_outlined,
        '手账图床',
        const Text('把手账照片传到自己的图床，换设备也能看'),
        () => context.push('/imghost'),
      ),
      _Entry(
        Icons.storage_rounded,
        '存储空间',
        const Text('看看占了多少地方，清掉用不着的'),
        () => context.push('/settings/storage'),
      ),
      if (onAndroid) ...[
        _Entry(
          Icons.shield_outlined,
          '后台记录设置',
          Text(car ? '定位权限、允许后台运行' : '切到后台就不记了？看看这几项开了没有'),
          () => context.push('/permissions'),
        ),
        _Entry(
          Icons.perm_device_information_rounded,
          '设备信息',
          const Text('屏幕、定位、记录是否正常，可复制给开发者'),
          () => open(const DeviceScreen()),
        ),
        _Entry(
          Icons.system_update_rounded,
          '更新',
          news == null
              ? const Text('看看有没有新版本，直接在这里装')
              : Text('有新版本 ${news.version}',
                  style:
                      TextStyle(color: Theme.of(context).colorScheme.primary)),
          () => open(const UpdateScreen()),
        ),
      ],
      _Entry(
        Icons.info_outline_rounded,
        '关于',
        const Text('版本、源代码、文档、许可证'),
        () => context.push('/about'),
      ),
      if (ref.watch(settingsProvider.select((s) => s.debugMode)))
        _Entry(Icons.bug_report_outlined, '调试面板', null,
            () => context.push('/debug')),
    ];
  }
}

/// 点了去另一页的一行。
class _Entry extends StatelessWidget {
  const _Entry(this.icon, this.title, this.subtitle, this.onTap);
  final IconData icon;
  final String title;
  final Widget? subtitle;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) => ListTile(
        leading: Icon(icon),
        title: Text(title),
        subtitle: subtitle,
        trailing: const Icon(Icons.chevron_right_rounded),
        onTap: onTap,
      );
}

/// 分段选择行：控件本身就显示当前值，不再放重复的文字副标题。
class _SegmentedTile<T> extends StatelessWidget {
  final IconData icon;
  final String title;
  final List<ButtonSegment<T>> segments;
  final T selected;
  final ValueChanged<T> onChanged;
  const _SegmentedTile({
    required this.icon,
    required this.title,
    required this.segments,
    required this.selected,
    required this.onChanged,
  });

  @override
  Widget build(BuildContext context) => ListTile(
        leading: Icon(icon),
        title: Text(title),
        trailing: SegmentedButton<T>(
          style: const ButtonStyle(
            padding:
                WidgetStatePropertyAll(EdgeInsets.symmetric(horizontal: 8)),
            textStyle: WidgetStatePropertyAll(TextStyle(fontSize: 12)),
          ),
          // 四档再带上勾，窄屏手机放不下。
          showSelectedIcon: segments.length < 4,
          segments: segments,
          selected: {selected},
          onSelectionChanged: (v) => onChanged(v.first),
        ),
      );
}
