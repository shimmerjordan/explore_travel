import 'package:flutter/foundation.dart' show kIsWeb;
import 'package:flutter/material.dart';

import '../widgets/responsive_content.dart';
import 'advanced_section.dart';
import 'fow_sync_section.dart';
import 'sync_section.dart';
import 'transfer_section.dart';

/// 「同步与备份」：几台设备互相补齐、与世界迷雾互通、导入导出，少用的收在「高级」里。
class BackupScreen extends StatelessWidget {
  const BackupScreen({super.key});

  @override
  Widget build(BuildContext context) => Scaffold(
        appBar: AppBar(title: const Text('同步与备份')),
        // 不用 ListView：滑出屏幕的会被它拆掉，「高级」就自己收起来，打了一半的字也没了。
        body: const ResponsiveContent(
          child: SingleChildScrollView(
            padding: EdgeInsets.only(bottom: 24),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                SyncSection(),
                if (!kIsWeb) FowSyncSection(),
                TransferSection(),
                AdvancedSection(),
              ],
            ),
          ),
        ),
      );
}
