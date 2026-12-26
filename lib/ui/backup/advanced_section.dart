import 'dart:io';

import 'package:flutter/foundation.dart' show kIsWeb;
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../app/providers.dart';
import '../../services/backup/backup_service.dart';
import '../../services/backup/backup_zip.dart';
import '../common/adaptive.dart';
import '../common/confirm.dart';
import '../common/section_header.dart';
import '../common/setting_field.dart';
import '../common/share_file.dart';
import '../import/import_files.dart';
import 'backup_task.dart';
import 'console_push_section.dart';

/// 「高级」：平时收着。挑哪些内容、清掉这台设备上的、取回旧版 App 的整份备份、网页版。
class AdvancedSection extends ConsumerWidget {
  const AdvancedSection({super.key});

  static final _modules = [
    for (final m in BackupService.allModules)
      if (!BackupService.requiredModules.contains(m)) m,
  ];
  static const _secrets = 'secrets';

  static String _label(String module) => module == _secrets
      ? '登录和密钥'
      : BackupService.moduleLabels[module] ?? module;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final chosen = chosenModules(ref.watch(settingsProvider));
    return ExpansionTile(
      title: const Text('高级'),
      subtitle: const Text('挑选内容、清除本机的、网页版'),
      shape: const Border(),
      expandedCrossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        const SectionHeader('同步和备份哪些内容'),
        for (final m in _modules)
          CheckboxListTile(
            title: Text(_label(m)),
            value: chosen.contains(m),
            onChanged: (on) {
              final next = {...chosen};
              on == true ? next.add(m) : next.remove(m);
              // 空着就是全部：以后新加的内容也会自动带上。
              ref.read(settingsProvider.notifier).update((p) => p.copyWith(
                  backupSelectedModules:
                      next.length == BackupService.allModules.length
                          ? const []
                          : (next.toList()..sort())));
            },
          ),
        const SectionHeader('整理'),
        ListTile(
          leading: const Icon(Icons.delete_sweep_outlined),
          title: const Text('清除这台设备上的内容'),
          subtitle: const Text('一类一类清，云端的不动'),
          onTap: () => _clear(context, ref),
        ),
        if (!kIsWeb && ref.watch(webdavServiceProvider).client != null)
          ListTile(
            leading: const Icon(Icons.restore_rounded),
            title: const Text('恢复旧的整份备份'),
            subtitle: const Text('以前的版本传到 WebDAV 上的那些'),
            onTap: () => _restoreOld(context, ref),
          ),
        // 网页版自己的配置就是这么来的，不能反过来再推。
        if (!kIsWeb) const ConsolePushSection(),
      ],
    );
  }

  Future<void> _clear(BuildContext context, WidgetRef ref) async {
    final what = await showAppSheet<String>(
      context: context,
      title: '清除哪一类',
      builder: (context) => Column(
        children: [
          for (final m in [..._modules, _secrets])
            ListTile(
              title: Text(_label(m)),
              onTap: () => Navigator.of(context).pop(m),
            ),
        ],
      ),
    );
    if (what == null || !context.mounted) return;
    if (!await confirmAction(context,
        title: '清除这台设备上的${_label(what)}？',
        message: switch (what) {
          _secrets => '网盘、图床、AI、组队的登录和密钥都要重新填。云端加密的那份不动。',
          'settings' => '所有设置回到刚装好的样子，登录和密钥留着。',
          _ => '撤不回来。云端的不动，同步过的下次会再拿回来；没同步过的就没了。',
        },
        action: '清除')) {
      return;
    }
    if (!context.mounted) return;
    final done = await runBackupTask(context, '清除', (report, _) async {
      report(0, 0, '正在清除${_label(what)}…');
      final backup = ref.read(backupServiceProvider);
      if (what == _secrets || what == 'settings') {
        // 不然几秒后就把清空的配置推去网页版，那边也跟着没了。
        final web = ref.read(configSyncControllerProvider);
        if (web.isLoggedIn) await web.logout();
      }
      await (what == _secrets
          ? backup.clearSecrets()
          : backup.clearModule(what));
      await reloadEverything(ref);
      return true;
    });
    if (done == true && context.mounted) {
      ScaffoldMessenger.of(context)
          .showSnackBar(SnackBar(content: Text('已清除${_label(what)}')));
    }
  }

  Future<void> _restoreOld(BuildContext context, WidgetRef ref) async {
    SettingField.commit();
    final dav = ref.read(webdavServiceProvider);
    final names = await runBackupTask(context, '找旧备份', (report, _) {
      report(0, 0, '看看服务器上有哪些…');
      return dav.listArchives();
    });
    if (names == null || !context.mounted) return;
    if (names.isEmpty) {
      await showBackupResult(context, '没有旧备份', '服务器上没有以前的版本传的整份备份。');
      return;
    }
    final name = await showAppSheet<String>(
      context: context,
      title: '恢复哪一份',
      builder: (context) => Column(
        children: [
          for (final n in names)
            ListTile(
              title: Text(_when(n)),
              onTap: () => Navigator.of(context).pop(n),
            ),
        ],
      ),
    );
    if (name == null || !context.mounted) return;
    File? file;
    ZipEntries? zip;
    try {
      zip = await runBackupTask(context, '下载', (report, _) async {
        report(0, 0, _when(name));
        final to = file = await exportFile(name);
        await to.writeAsBytes(await dav.downloadArchive(name));
        return ZipEntries.file(to.path);
      });
      if (zip != null && context.mounted) await importBackup(context, ref, zip);
    } finally {
      zip?.close();
      if (await file?.exists() ?? false) await file!.delete();
    }
  }

  /// `explore_journal_backup_2026-03-01T10-20-30.zip` → `2026-03-01 10:20`。
  static String _when(String name) {
    final m = RegExp(r'(\d{4}-\d\d-\d\d)T(\d\d)-(\d\d)').firstMatch(name);
    return m == null ? name : '${m[1]} ${m[2]}:${m[3]}';
  }
}
