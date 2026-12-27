import 'package:flutter/foundation.dart' show kIsWeb;
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../app/providers.dart';
import '../common/section_header.dart';
import '../widgets/two_columns.dart';
import 'advanced_section.dart';
import 'console_push_section.dart';
import 'device_transfer_screen.dart';
import 'fow_sync_section.dart';
import 'sync_section.dart';
import 'transfer_section.dart';

/// 「同步与备份」：几台设备互相补齐、手机和车机互传、网页版、与世界迷雾互通、导入导出。
///
/// 要填的服务器都直接摆出来，「高级」里只收平时用不着的。
class BackupScreen extends ConsumerWidget {
  const BackupScreen({super.key});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final car = ref.watch(deviceProvider).isCar;
    return Scaffold(
      appBar: AppBar(title: const Text('同步与备份')),
      body: TwoColumns(
        [
          // 车机上打字费劲，从手机搬过来是第一件该做的事。
          if (car) const _CarSection(car: true),
          const SyncSection(),
          if (!kIsWeb) ...[
            if (!car) const _CarSection(car: false),
            const FowSyncSection(),
          ],
        ],
        const [
          // 网页版自己的配置就是这么来的，不能反过来再推。
          if (!kIsWeb) ConsolePushSection(),
          TransferSection(),
          AdvancedSection(),
        ],
      ),
    );
  }
}

/// 手机和车机之间：设置、密码和安装包，在同一个 Wi-Fi 里直接传，不经过云端。
class _CarSection extends StatelessWidget {
  const _CarSection({required this.car});

  /// 这台就是车机。
  final bool car;

  @override
  Widget build(BuildContext context) => Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          const SectionHeader('手机和车机'),
          ListTile(
            leading: Icon(car
                ? Icons.phonelink_setup_rounded
                : Icons.directions_car_outlined),
            title: Text(car ? '从手机接收设置' : '把设置发到车机'),
            subtitle: Text(car
                ? '输入手机上的 6 位数字，云同步、组队、图床和 AI 都不用再填一遍'
                : '云同步、组队、图床和 AI 一次搬过去，车机上不用打字'),
            trailing: const Icon(Icons.chevron_right_rounded),
            onTap: () => Navigator.of(context).push(MaterialPageRoute<void>(
                builder: (_) => DeviceTransferScreen(receive: car))),
          ),
        ],
      );
}
