import 'package:flutter/foundation.dart' show kIsWeb;
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:intl/intl.dart';

import '../../app/providers.dart';
import '../../services/fog/fow_link.dart';
import '../common/section_header.dart';
import '../common/share_file.dart';
import '../import/import_files.dart';
import 'backup_task.dart';

/// 「导入与导出」。导入认得出各种文件，见 `import_files.dart`。
class TransferSection extends ConsumerWidget {
  const TransferSection({super.key});

  @override
  Widget build(BuildContext context, WidgetRef ref) => Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          const SectionHeader('导入与导出'),
          ListTile(
            leading: const Icon(Icons.file_download_outlined),
            title: const Text('导入'),
            subtitle: const Text(kIsWeb
                ? '本应用的备份，或者世界迷雾的 Sync.zip'
                : '本应用的备份、世界迷雾的 Sync.zip，或者 GPX、KML 这些轨迹文件'),
            onTap: () => importFiles(context, ref),
          ),
          if (!kIsWeb) ...[
            ListTile(
              leading: const Icon(Icons.archive_outlined),
              title: const Text('导出备份'),
              subtitle: const Text('存成一个文件，留底或者换设备用，没传到图床的手账照片也在里面'),
              onTap: () => _export(context, ref),
            ),
            ListTile(
              leading: const Icon(Icons.file_upload_outlined),
              title: const Text('导出给世界迷雾'),
              subtitle: const Text('把看得见的图层存成一个 Sync.zip'),
              onTap: () => _exportFog(context, ref),
            ),
          ],
        ],
      );

  Future<void> _export(BuildContext context, WidgetRef ref) async {
    final backup = ref.read(backupServiceProvider);
    final chosen = chosenModules(ref.read(settingsProvider));
    String? password;
    if (await backup.hasCredentialsToSeal(chosen)) {
      if (!context.mounted) return;
      password = await showDialog<String>(
          context: context, builder: (_) => const _ExportPassword());
      if (password == null) return;
    }
    if (!context.mounted) return;
    final file = await runBackupTask(context, '导出备份', (report, _) async {
      final stamp = DateFormat('yyyyMMdd_HHmm').format(DateTime.now());
      final file = await exportFile('explore_journal_backup_$stamp.zip');
      await backup.exportToFile(file, chosen,
          credentialsPassword: password, onProgress: report);
      return file;
    });
    if (file != null && context.mounted) {
      await handOver(context, file,
          what: '备份', car: ref.read(deviceProvider).isCar);
    }
  }

  Future<void> _exportFog(BuildContext context, WidgetRef ref) async {
    final file = await runBackupTask(context, '导出给世界迷雾', (report, _) async {
      report(0, 0, '正在打包…');
      final bytes = await ref.read(fowLinkServiceProvider).exportZip();
      return (await exportFile('Sync.zip')).writeAsBytes(bytes);
    });
    if (file != null && context.mounted) {
      await handOver(context, file,
          what: '迷雾', car: ref.read(deviceProvider).isCar);
    }
  }
}

/// 导出前要一个口令，给登录和密钥加密。返回空串是不带它们，null 是不导了。
class _ExportPassword extends StatefulWidget {
  const _ExportPassword();

  @override
  State<_ExportPassword> createState() => _ExportPasswordState();
}

class _ExportPasswordState extends State<_ExportPassword> {
  final _password = TextEditingController();

  @override
  void dispose() {
    _password.dispose();
    super.dispose();
  }

  void _done() => Navigator.of(context).pop(_password.text);

  @override
  Widget build(BuildContext context) => AlertDialog(
        title: const Text('登录和密钥要一起带上吗'),
        content: SingleChildScrollView(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              const Text('设一个口令，它们就加密后放进备份，恢复时填同一个口令就能用。'
                  '口令没有别处可查，忘了就只能重新填一遍登录和密钥，别的内容不受影响。'),
              const SizedBox(height: 16),
              PasswordField(_password,
                  label: '口令',
                  helper: '留空就不带。不管带不带，备份里都有你的全部足迹，别发给别人',
                  onSubmitted: (_) => _done()),
            ],
          ),
        ),
        actions: [
          TextButton(
              onPressed: () => Navigator.of(context).pop(),
              child: const Text('取消')),
          FilledButton(onPressed: _done, child: const Text('导出')),
        ],
      );
}
