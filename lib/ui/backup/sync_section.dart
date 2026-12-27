import 'package:flutter/material.dart';
import 'package:flutter/services.dart' show PlatformException;
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../app/providers.dart';
import '../../core/prefs.dart';
import '../../services/sync/onedrive_service.dart';
import '../../services/sync/onedrive_sync_engine.dart';
import '../../services/sync/sync_storage.dart';
import '../common/confirm.dart';
import '../common/failure.dart';
import '../common/format.dart';
import '../common/section_header.dart';
import '../common/setting_field.dart';
import 'backup_task.dart';

/// 上次在现在选的位置同步完，是什么时候；没有过是空的。
final _syncedAt = StreamProvider.autoDispose<DateTime?>((ref) => ref
    .watch(dbProvider)
    .watchMeta(SyncEngine.doneKeyOf(ref.watch(syncStorageProvider)))
    .map((at) => DateTime.tryParse(at ?? '')));

/// 「同步」：几台设备之间互相补齐。选传到哪儿、登录、立即同步、从云端恢复。
class SyncSection extends ConsumerWidget {
  const SyncSection({super.key});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final s = ref.watch(settingsProvider);
    final dav = s.syncBackend == SyncBackend.webdav;
    final ready = dav
        ? ref.watch(webdavServiceProvider).client != null
        : (s.oneDriveRefreshToken ?? '').isNotEmpty;
    // 没填好、没登录的时候，还说不出是哪个位置。
    final at = ready ? ref.watch(_syncedAt).valueOrNull : null;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        const SectionHeader('同步'),
        Padding(
          padding: const EdgeInsets.fromLTRB(16, 0, 16, 8),
          child: SegmentedButton<String>(
            showSelectedIcon: false,
            segments: const [
              ButtonSegment(
                  value: SyncBackend.onedrive, label: Text('OneDrive')),
              ButtonSegment(value: SyncBackend.webdav, label: Text('WebDAV')),
            ],
            selected: {dav ? SyncBackend.webdav : SyncBackend.onedrive},
            onSelectionChanged: (picked) => ref
                .read(settingsProvider.notifier)
                .update((p) => p.copyWith(syncBackend: picked.single)),
          ),
        ),
        if (dav) ...[
          SettingField('服务器地址', s.webdavUrl,
              (p, v) => p.copyWith(webdavUrl: v),
              hint: 'https://dav.jianguoyun.com/dav/',
              keyboardType: TextInputType.url),
          SettingField(
              '用户名', s.webdavUser, (p, v) => p.copyWith(webdavUser: v)),
          SettingField(
              '密码', s.webdavPass, (p, v) => p.copyWith(webdavPass: v),
              helper: '坚果云这类网盘要填「应用密码」，不是登录密码', secret: true),
          ListTile(
            leading: const Icon(Icons.network_check_rounded),
            title: const Text('测试连接'),
            onTap: () => _testDav(context, ref),
          ),
        ] else ...[
          if (OneDriveService.defaultClientId.isEmpty)
            SettingField('OneDrive 应用编号', s.oneDriveClientId,
                (p, v) => p.copyWith(oneDriveClientId: v),
                helper: '这个安装包没有自带，申请办法见说明文档'),
          if (ready)
            ListTile(
              leading: const Icon(Icons.cloud_done_rounded),
              title: const Text('已登录微软账号'),
              subtitle: Text([s.oneDriveAccount ?? '', '点一下退出登录']
                  .where((t) => t.isNotEmpty)
                  .join(' · ')),
              onTap: () => _signOut(context, ref),
            ),
        ],
        // 没登录时最该点的是登录，登录了才是同步：同一个位置，永远只有一个主按钮。
        if (dav || ready)
          MainAction(
            icon: const Icon(Icons.sync_rounded),
            label: '立即同步',
            note: !ready
                ? '先把上面三项填好'
                : at == null
                    ? '先拿回别的设备的新内容，再把这台的传上去；只传有变化的'
                    : '上次同步：${fmtRelativeTime(at)}',
            onPressed: ready ? () => _sync(context, ref) : null,
          )
        else
          MainAction(
            icon: const Icon(Icons.login_rounded),
            label: '登录微软账号',
            note: '几台设备登录同一个账号，内容就能互相补齐，存在你自己的 OneDrive 里',
            onPressed: () => _signIn(context, ref),
          ),
        ListTile(
          leading: const Icon(Icons.cloud_download_outlined),
          title: const Text('从云端恢复'),
          subtitle: const Text('云端有的都拿回来，在这台设备上删掉的也算；不往上传'),
          enabled: ready,
          onTap: () => _restore(context, ref),
        ),
        SettingField(
          '密码口令',
          s.syncCredentialsPassphrase,
          (p, v) => p.copyWith(syncCredentialsPassphrase: v),
          helper: '几台设备填同一个，登录和密钥就加密后跟着同步，不用每台再填一遍。留空就不带',
          secret: true,
        ),
      ],
    );
  }

  Future<void> _testDav(BuildContext context, WidgetRef ref) async {
    SettingField.commit();
    final found = await runBackupTask(context, '测试连接',
        (_, __) => ref.read(webdavServiceProvider).testConnection());
    if (found != null && context.mounted) {
      await showBackupResult(context, '连上了', found);
    }
  }

  Future<void> _signIn(BuildContext context, WidgetRef ref) async {
    SettingField.commit();
    final drive = ref.read(oneDriveServiceProvider);
    try {
      // 已经为「世界迷雾互通」同意过的，重新登录时别把那份权限弄丢了。
      await drive.connect(wholeDrive: await drive.hasWholeDrive);
    } on PlatformException catch (e) {
      debugPrint('[UI] 打不开微软登录页: $e');
      if (!context.mounted) return;
      await showBackupResult(
          context,
          '打不开登录页',
          '这台设备可能没有浏览器。可以换成上面的 WebDAV；或者在手机上登录好，'
              '再用「同步与备份 → 从手机接收设置」搬过来。');
    } catch (e, st) {
      if (context.mounted) {
        showFailure(context, action: '登录', error: e, stack: st);
      }
    }
  }

  Future<void> _signOut(BuildContext context, WidgetRef ref) async {
    if (await confirmAction(context,
        title: '退出微软账号？',
        message: '云端和这台设备上的内容都不动，只是不再同步。',
        action: '退出')) {
      await ref.read(oneDriveServiceProvider).disconnect();
    }
  }

  Future<void> _sync(BuildContext context, WidgetRef ref) async {
    SettingField.commit();
    final s = ref.read(settingsProvider);
    final done = await runBackupTask(context, '同步', canStop: true,
        (report, cancel) async {
      try {
        return await ref.read(syncEngineProvider).syncUp(
            modules: chosenModules(s),
            credentialsPassphrase: s.syncCredentialsPassphrase,
            cancelToken: cancel,
            onProgress: report);
      } finally {
        // 断在半路，前面拿回来的也已经并进来了。
        await reloadEverything(ref);
      }
    });
    if (done == null || !context.mounted) return;
    final SyncUpResult(:pulled, :uploaded) = done;
    final forgot = await showBackupResult(
        context,
        doneTitle('同步', pulled),
        '从云端拿回来：\n${pulled.describe()}\n\n'
            '${uploaded == 0 ? '这台没有新内容要传' : '传上去 $uploaded 个文件'}',
        more: _forgotten(s, pulled.locked));
    if (forgot && context.mounted) await _abandon(context, ref);
  }

  Future<void> _restore(BuildContext context, WidgetRef ref) async {
    SettingField.commit();
    final s = ref.read(settingsProvider);
    final how = await askRestore(context,
        title: '从云端恢复',
        message: '云端的内容和这台设备上的合并，在这台设备上删掉的也会回来；同一篇、同一项设置，'
            '留改得晚的那份。不往云端传。',
        source: '云端');
    if (how == null || !context.mounted) return;
    var empty = false;
    final pulled = await runBackupTask(context, '从云端恢复', canStop: true,
        (report, cancel) async {
      try {
        final got = await ref.read(syncEngineProvider).syncDown(
            modules: chosenModules(s),
            clearBeforeImport: how.clear,
            restore: true,
            credentialsPassphrase: s.syncCredentialsPassphrase,
            cancelToken: cancel,
            onProgress: report);
        empty = got == null;
        return got;
      } finally {
        await reloadEverything(ref);
      }
    });
    if (!context.mounted) return;
    if (empty) {
      await showBackupResult(context, '云端还是空的', '先在有内容的那台设备上「立即同步」一次。');
    } else if (pulled != null) {
      final forgot = await showBackupResult(
          context, doneTitle('恢复', pulled), pulled.describe(),
          more: _forgotten(s, pulled.locked));
      if (forgot && context.mounted) await _abandon(context, ref);
    }
  }

  /// 填了口令还打不开，多半是忘了当初那个，给条出路。
  static String? _forgotten(AppSettings s, bool locked) =>
      locked && (s.syncCredentialsPassphrase ?? '').isNotEmpty
          ? '口令忘了'
          : null;

  Future<void> _abandon(BuildContext context, WidgetRef ref) async {
    if (await confirmAction(context,
        title: '不要云端那份密码了？',
        message: '下次同步会用这台设备上的登录和密钥、和现在填的口令，换掉云端那份。'
            '只有别的设备才有的密钥，要在那台设备上填同一个口令再同步一次。',
        action: '换掉')) {
      await ref.read(backupServiceProvider).abandonCloudSecrets();
      if (context.mounted) await _sync(context, ref);
    }
  }
}
