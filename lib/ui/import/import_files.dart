import 'dart:convert';
import 'dart:io';

import 'package:file_picker/file_picker.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart' show PlatformException;
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:intl/intl.dart';

import '../../app/providers.dart';
import '../../data/db/database.dart';
import '../../services/backup/backup_credentials.dart';
import '../../services/backup/backup_service.dart';
import '../../services/backup/backup_zip.dart';
import '../../services/fog/fow_compat.dart' show fowTileNameOf;
import '../../services/fog/fow_link.dart';
import '../backup/backup_task.dart';
import '../common/adaptive.dart';
import '../common/failure.dart';
import 'track_import_flow.dart';

/// 选文件导入。从哪个入口进来都走这里，自己认出是本应用的备份、世界迷雾的数据，还是别的应用
/// 导出的轨迹文件。
Future<void> importFiles(BuildContext context, WidgetRef ref) async {
  final List<PlatformFile> files;
  try {
    // 不限类型、可以多选：世界迷雾的 Sync 文件夹里是一堆没有后缀的小文件；安卓 10 之前又
    // 不认识 .gpx，限定了它就是灰的，点不动。
    final picked = await FilePicker.platform
        .pickFiles(allowMultiple: true, withData: kIsWeb);
    if (picked == null || picked.files.isEmpty) return;
    files = picked.files;
  } catch (e) {
    // 连点了两下，选择窗口已经开着。
    if (e is PlatformException && e.code == 'already_active') return;
    debugPrint('[UI] 打不开文件选择: $e');
    if (!context.mounted) return;
    await showBackupResult(context, '选不了文件',
        '这台设备上没有文件管理应用。在手机上导入，两台都「立即同步」一次，这里就有了。');
    return;
  }
  try {
    if (context.mounted) await _take(context, ref, files);
  } catch (e, st) {
    if (context.mounted) {
      showFailure(context, action: '导入', error: e, stack: st);
    }
  } finally {
    // 系统给的是一份拷贝，大备份不删就一直占着地方。
    if (!kIsWeb && (Platform.isAndroid || Platform.isIOS)) {
      await FilePicker.platform.clearTemporaryFiles();
    }
  }
}

/// 认出 [files] 是什么，走各自的导入。
Future<void> _take(
    BuildContext context, WidgetRef ref, List<PlatformFile> files) async {
  var fog = files.any((f) => fowTileNameOf(f.name) != null);
  for (final f in files) {
    if (fog || !await _isZip(f)) continue;
    final zip = f.path == null
        ? ZipEntries.bytes(f.bytes!)
        : ZipEntries.file(f.path!);
    try {
      if (files.length == 1 && BackupService.isBackup(zip.keys)) {
        if (context.mounted) await importBackup(context, ref, zip);
        return;
      }
      fog = zip.keys.any((name) => fowTileNameOf(name) != null);
    } finally {
      zip.close();
    }
  }
  if (!context.mounted) return;
  if (fog) return _importFog(context, ref, files);
  final known = !kIsWeb &&
      await TrackImportFlow.fromFiles(
          context, ref, [for (final f in files) File(f.path!)]);
  if (known || !context.mounted) return;
  await showBackupResult(
      context,
      '认不出选的文件',
      '能导入的是本应用导出的备份、世界迷雾的 Sync.zip（或者 Sync 文件夹里的文件）'
          '${kIsWeb ? '' : '，还有 GPX、KML、KMZ、GeoJSON 轨迹文件'}。');
}

Future<bool> _isZip(PlatformFile f) async {
  final head = f.path == null
      ? f.bytes!.take(2)
      : await File(f.path!).openRead(0, 2).expand((b) => b).toList();
  return listEquals([...head], [0x50, 0x4B]);
}

Future<void> _importFog(
    BuildContext context, WidgetRef ref, List<PlatformFile> files) async {
  final how = await showAppSheet<({int layerId, bool replace})>(
    context: context,
    title: '导入世界迷雾数据',
    builder: (_) => const _FogOptions(),
  );
  if (how == null || !context.mounted) return;
  final text = await runBackupTask(context, '导入世界迷雾', (report, _) async {
    report(0, 0, '正在点亮…');
    return ref.read(fowLinkServiceProvider).importFiles([
      for (final f in files)
        (name: f.name, bytes: f.bytes ?? await File(f.path!).readAsBytes()),
    ], layerId: how.layerId, replace: how.replace);
  });
  if (text != null && context.mounted) {
    await showBackupResult(context, '导入好了', text);
  }
}

/// 说清这份备份里有什么、会怎样，问过再导入。
Future<void> importBackup(
    BuildContext context, WidgetRef ref, ZipEntries zip) async {
  bool sealed;
  try {
    sealed = BackupCredentials.isSealed(
        utf8.decode(zip[BackupCredentials.fileName] ?? const []));
  } catch (_) {
    // 就算密钥那一份坏了，别的照样能导入。
    sealed = false;
  }
  final chosen = chosenModules(ref.read(settingsProvider));
  final about = describeBackup(zip, chosen);
  if (about.empty) {
    await showBackupResult(context, '没有可导入的', about.text);
    return;
  }
  final how = await askRestore(
    context,
    title: '导入这份备份',
    message: '${about.text}\n\n'
        '和这台设备上的合并，备份之后删掉的也会回来；同一篇、同一项设置，留改得晚的那份。',
    source: '备份',
    sealed: sealed,
  );
  if (how == null || !context.mounted) return;
  final path = zip.path;
  final summary = await runBackupTask(context, '导入备份', (report, _) async {
    if (how.clear && path != null) {
      report(0, 0, '检查备份是否完整…');
      // 清到一半才发现备份是坏的，本机的就回不来了。
      if (!await compute(zipIntact, path)) {
        throw StateError('这份备份有损坏，先清空会弄丢这台设备上的，所以什么都没动。'
            '不勾「先清空」还能导入没坏的部分');
      }
    }
    try {
      return await ref.read(backupServiceProvider).importFromFiles(zip,
          modules: chosen,
          clearBeforeImport: how.clear,
          restore: true,
          credentialsPassword: how.password,
          onProgress: report);
    } finally {
      await reloadEverything(ref);
    }
  });
  if (summary != null && context.mounted) {
    await showBackupResult(
        context, doneTitle('导入', summary), summary.describe());
  }
}

/// 说清备份是什么时候的、里面有什么；[chosen] 里没有的不会导入。
({String text, bool empty}) describeBackup(
    Map<String, List<int>> zip, Set<String> chosen) {
  String when = '';
  try {
    final manifest = jsonDecode(utf8.decode(zip['manifest.json']!)) as Map;
    final at = DateTime.parse('${manifest['exportedAt']}').toLocal();
    when = '${DateFormat('y年M月d日 HH:mm').format(at)}导出的，';
  } catch (_) {
    // 很早的备份没有清单，不写日期就是。
  }
  String names(Iterable<String> modules) =>
      modules.map((m) => BackupService.moduleLabels[m]).join('、');
  final inside = BackupService.modulesIn(zip.keys)
      .where((m) => !BackupService.requiredModules.contains(m));
  final taken = inside.where(chosen.contains);
  final skipped = inside.where((m) => !chosen.contains(m));
  return (
    empty: taken.isEmpty,
    text: '$when${taken.isEmpty ? '里面没有要导入的内容' : '里面有${names(taken)}'}。'
        '${skipped.isEmpty ? '' : '\n「高级」里没有勾${names(skipped)}，这次不导入。'}',
  );
}

/// 导入世界迷雾前的两个选择：放进哪个图层，要不要以导入的为准。
class _FogOptions extends ConsumerStatefulWidget {
  const _FogOptions();

  @override
  ConsumerState<_FogOptions> createState() => _FogOptionsState();
}

class _FogOptionsState extends ConsumerState<_FogOptions> {
  int? _layerId;
  bool _replace = false;

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final List<TrackLayer> layers =
        ref.watch(layersProvider).valueOrNull ?? const [];
    final chosen = _layerId ?? ref.watch(effectiveActiveLayerIdProvider);
    final layerId = layers.any((l) => l.id == chosen) ? chosen : null;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Padding(
          padding: const EdgeInsets.fromLTRB(16, 8, 16, 8),
          child: DropdownButtonFormField<int>(
            value: layerId,
            isExpanded: true,
            decoration: const InputDecoration(
              labelText: '放进哪个图层',
              border: OutlineInputBorder(),
            ),
            items: [
              for (final l in layers)
                DropdownMenuItem(
                    value: l.id,
                    child: Text(l.name, overflow: TextOverflow.ellipsis)),
            ],
            onChanged: (v) => setState(() => _layerId = v),
          ),
        ),
        SwitchListTile(
          title: const Text('以世界迷雾为准'),
          subtitle: Text(
            _replace
                ? '先清掉这个图层的迷雾再导入。只有这里走过、世界迷雾没有的会丢掉，撤不回来'
                : '关着只添加；打开会先清掉这个图层的迷雾再导入',
            style: _replace ? TextStyle(color: cs.error) : null,
          ),
          value: _replace,
          onChanged: (on) => setState(() => _replace = on),
        ),
        Padding(
          padding: const EdgeInsets.all(16),
          child: FilledButton(
            style: _replace
                ? FilledButton.styleFrom(
                    backgroundColor: cs.error, foregroundColor: cs.onError)
                : null,
            onPressed: layerId == null
                ? null
                : () => Navigator.of(context)
                    .pop((layerId: layerId, replace: _replace)),
            child: Text(_replace ? '清掉再导入' : '导入'),
          ),
        ),
      ],
    );
  }
}
