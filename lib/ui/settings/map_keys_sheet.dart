import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../app/providers.dart';
import '../common/adaptive.dart';
import '../common/setting_field.dart';

/// 打开「地图地址与密钥」弹层（设置页与首页底图切换共用）。
Future<void> showMapKeysSheet(BuildContext context) => showAppSheet<void>(
      context: context,
      title: '地图地址与密钥',
      builder: (_) => const _MapKeysSheet(),
    );

/// 各底图的地址与密钥。全是可选项，所以收在弹层里。
class _MapKeysSheet extends ConsumerWidget {
  const _MapKeysSheet();

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final s = ref.watch(settingsProvider);
    final n = ref.read(settingsProvider.notifier);
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Padding(
          padding: const EdgeInsets.fromLTRB(20, 4, 20, 10),
          child: Text(
            '不填也能正常看地图，高德密钥用来搜地名、给到过的地方起名。\n'
            'OpenStreetMap 在国内常打不开，可以填一个能访问的镜像。\n'
            '奥维要先在电脑版「系统设置 → 高级 → 第三方接口 → Web 接口」里'
            '打开瓦块服务，再把它给的地址粘到下面。',
            style: TextStyle(
                fontSize: 12,
                height: 1.5,
                color: Theme.of(context).colorScheme.onSurfaceVariant),
          ),
        ),
        SettingField(
          'OpenStreetMap 镜像地址',
          s.customOsmTileUrl,
          (p, v) => p.copyWith(customOsmTileUrl: v),
          icon: Icons.link_rounded,
          hint: 'https://…/{z}/{x}/{y}.png',
        ),
        SettingField(
          '奥维地图地址',
          s.ovitalTileUrl,
          (p, v) => p.copyWith(ovitalTileUrl: v),
          icon: Icons.link_rounded,
          hint: 'http://192.168.1.2:9999/getomap_202_{z}_{x}_{y}_0_0.png',
        ),
        SwitchListTile(
          secondary: const Icon(Icons.gps_fixed_rounded),
          title: const Text('奥维用国内坐标'),
          subtitle: const Text('奥维底图和轨迹对不上时，切换这个开关'),
          value: s.ovitalGcj02,
          onChanged: (v) => n.update((p) => p.copyWith(ovitalGcj02: v)),
        ),
        SettingField(
          '高德密钥',
          s.amapApiKey,
          (p, v) => p.copyWith(amapApiKey: v),
          icon: Icons.key_rounded,
          hint: '可选，用来搜地名',
          secret: true,
        ),
        const SizedBox(height: 20),
      ],
    );
  }
}
