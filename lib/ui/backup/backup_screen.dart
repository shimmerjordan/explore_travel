import 'package:flutter/foundation.dart' show kIsWeb;
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../app/providers.dart';
import '../common/section_header.dart';
import '../link/link_entry.dart';
import '../widgets/two_columns.dart';
import 'advanced_section.dart';
import 'console_push_section.dart';
import 'fow_sync_section.dart';
import 'sync_section.dart';
import 'transfer_section.dart';

/// 「同步与备份」：经过云端同步、两台设备直接同步、网页版、与世界迷雾互通、导入导出。
///
/// 要填的服务器都直接摆出来，「高级」里只收平时用不着的。
class BackupScreen extends ConsumerWidget {
  const BackupScreen({super.key});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final car = ref.watch(deviceProvider).isCar;
    const link = [SectionHeader('附近的设备'), LinkEntry()];
    return Scaffold(
      appBar: AppBar(title: const Text('同步与备份')),
      body: TwoColumns(
        [
          // 车机上打字费劲，从手机搬过来是第一件该做的事。
          if (car) ...link,
          const SyncSection(),
          if (!kIsWeb) ...[
            if (!car) ...link,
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
