import 'dart:io';

import 'package:file_picker/file_picker.dart';
import 'package:flutter/foundation.dart' show kIsWeb;
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:permission_handler/permission_handler.dart';

import '../../app/providers.dart';
import '../../data/db/database.dart';
import '../../services/fog/fow_link.dart';
import '../common/adaptive.dart';
import '../common/failure.dart';
import '../common/format.dart';
import '../common/section_header.dart';

/// 「世界迷雾互通」：与世界迷雾双向同步。手工导入、导出在「导入与导出」里。
///
/// 自成一体，放进哪个可滚动的页面都行。
class FowSyncSection extends ConsumerStatefulWidget {
  const FowSyncSection({super.key});

  @override
  ConsumerState<FowSyncSection> createState() => _FowSyncSectionState();
}

class _FowSyncSectionState extends ConsumerState<FowSyncSection> {
  FowLinkService get _service => ref.read(fowLinkServiceProvider);

  Future<void> _sync() async {
    try {
      await _service.sync();
    } catch (_) {
      // 原因已经记下来，写在「立即同步」下面。
    }
  }

  Future<void> _setUp(FowLink? link) async {
    final sync = await showAppSheet<bool>(
      context: context,
      title: '与世界迷雾互通',
      builder: (_) => _FowSetup(link),
    );
    if (sync == true && mounted) await _sync();
  }

  @override
  Widget build(BuildContext context) {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        const SectionHeader('世界迷雾互通'),
        ...ref.watch(fowLinkProvider).maybeWhen(
            data: (link) => link == null
                ? [
                    ListTile(
                      leading: const Icon(Icons.link_rounded),
                      title: const Text('与世界迷雾互通'),
                      subtitle: const Text('两边走过的路自动补齐，不用再手工导来导去'),
                      onTap: () => _setUp(null),
                    ),
                  ]
                : _linked(link),
            orElse: () => const []),
      ],
    );
  }

  List<Widget> _linked(FowLink link) {
    final theme = Theme.of(context);
    final progress = ref.watch(fowProgressProvider);
    final layers = ref.watch(layersProvider).valueOrNull ?? const [];
    final joined = layers
        .where((l) => l.uuid == link.landing || link.layers.contains(l.uuid));
    final landing = joined.where((l) => l.uuid == link.landing).firstOrNull;
    return [
      ListTile(
        leading: const Icon(Icons.sync_rounded),
        title: const Text('立即同步'),
        subtitle: progress != null
            ? _Progress(progress.done, progress.total)
            : link.at == null
                ? const Text('还没有同步过')
                : Text('${link.note} · ${fmtRelativeTime(link.at!)}',
                    style: link.failed
                        ? TextStyle(color: theme.colorScheme.error)
                        : null),
        trailing: progress == null
            ? null
            : TextButton(onPressed: _service.cancel, child: const Text('取消')),
        onTap: progress == null ? _sync : null,
      ),
      SwitchListTile(
        secondary: const Icon(Icons.autorenew_rounded),
        title: const Text('打开应用时自动同步'),
        value: link.auto,
        onChanged: (on) => _service.save(link.copyWith(auto: on)),
      ),
      ListTile(
        leading: const Icon(Icons.tune_rounded),
        title: const Text('互通设置'),
        subtitle: layers.isEmpty
            ? null
            : Text(landing == null
                ? '放新足迹的图层已经删掉了，请重新选一个'
                : '${link.place.label} · ${joined.length} 个图层参与 · '
                    '新足迹放进「${landing.name}」'),
        enabled: progress == null,
        onTap: () => _setUp(link),
      ),
      Padding(
        padding: const EdgeInsets.fromLTRB(16, 0, 16, 8),
        child: Text(
          '只添加，不删除：在这里擦掉的足迹，世界迷雾里还在，要到那边再擦一次。'
          '世界迷雾自己同步一次之后，才看得到从这里送过去的足迹；两边不要同时同步。'
          '几台设备之间用云同步的话，只在其中一台上开互通就够了。',
          style: theme.textTheme.bodySmall
              ?.copyWith(color: theme.colorScheme.onSurfaceVariant),
        ),
      ),
    ];
  }
}

class _Progress extends StatelessWidget {
  const _Progress(this.done, this.total);
  final int done, total;

  @override
  Widget build(BuildContext context) => Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(total == 0 ? '正在看两边有什么变化…' : '正在同步 $done/$total'),
          const SizedBox(height: 6),
          LinearProgressIndicator(value: total == 0 ? null : done / total),
        ],
      );
}

/// 设置互通：世界迷雾的文件夹在哪儿、哪些图层参与。返回 true 表示接着同步一次。
class _FowSetup extends ConsumerStatefulWidget {
  const _FowSetup(this.link);

  /// 现有的设置，头一次是 null。
  final FowLink? link;

  @override
  ConsumerState<_FowSetup> createState() => _FowSetupState();
}

class _FowSetupState extends ConsumerState<_FowSetup> {
  late FowPlace? _place = widget.link?.place;
  late final _davPath = TextEditingController(
      text: _pathIn(FowPlace.webdav) ?? '/Fog of World/Sync');
  late String? _folder = _pathIn(FowPlace.folder);

  /// 参与的图层；没动过是 null，用看得见的那些。
  late Set<String>? _layers = widget.link?.layers;
  late String _landing = widget.link?.landing ?? FowLinkService.layerUuid;
  bool _busy = false;
  String? _error;

  String? _pathIn(FowPlace place) =>
      widget.link?.place == place ? widget.link!.path : null;

  @override
  void dispose() {
    _davPath.dispose();
    super.dispose();
  }

  Future<void> _pickFolder() async {
    if (!kIsWeb && Platform.isAndroid) await Permission.storage.request();
    try {
      final path = await FilePicker.platform
          .getDirectoryPath(dialogTitle: '选择世界迷雾的 Sync 文件夹');
      if (path != null && mounted) setState(() => _folder = path);
    } catch (e) {
      if (mounted) setState(() => _error = failureMessage('选文件夹', e));
    }
  }

  Future<void> _save(Set<String> joined, {required bool newLayer}) async {
    final service = ref.read(fowLinkServiceProvider);
    final place = _place!;
    setState(() {
      _busy = true;
      _error = null;
    });
    try {
      final path = await service.locate(place,
          near: place == FowPlace.webdav ? _davPath.text : _folder ?? '');
      // 找文件夹的时候用户把面板关掉了，就是不想设了。
      if (!mounted) return;
      await service.save(FowLink(
        place: place,
        path: path,
        layers: joined,
        landing: newLayer ? await service.ensureLayer() : _landing,
        auto: widget.link?.auto ?? true,
      ));
      if (mounted) Navigator.of(context).pop(true);
    } catch (e, st) {
      debugPrint('[UI] 设置世界迷雾互通失败: $e\n$st');
      if (!mounted) return;
      setState(() {
        _busy = false;
        _error = failureMessage('设置', e);
      });
    }
  }

  Future<void> _startOver() async {
    await ref.read(fowLinkServiceProvider).startOver();
    if (mounted) Navigator.of(context).pop(true);
  }

  Future<void> _disable() async {
    await ref.read(fowLinkServiceProvider).disable();
    if (mounted) Navigator.of(context).pop(false);
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final s = ref.watch(settingsProvider);
    final webdavReady = (s.webdavUrl ?? '').isNotEmpty &&
        (s.webdavUser ?? '').isNotEmpty &&
        (s.webdavPass ?? '').isNotEmpty;
    final List<TrackLayer> layers =
        ref.watch(layersProvider).valueOrNull ?? const [];
    final newLayer = !layers.any((l) => l.uuid == _landing);
    final joined = _layers ??
        {
          for (final l in layers)
            if (l.visible) l.uuid,
        };

    Widget note(String text) => Padding(
          padding: const EdgeInsets.fromLTRB(16, 0, 16, 8),
          child: Text(text,
              style: theme.textTheme.bodySmall
                  ?.copyWith(color: theme.colorScheme.onSurfaceVariant)),
        );
    Widget heading(String text) => Padding(
          padding: const EdgeInsets.fromLTRB(16, 16, 16, 4),
          child: Text(text, style: theme.textTheme.titleSmall),
        );
    Widget option(FowPlace place, String about, {bool enabled = true}) =>
        RadioListTile<FowPlace>(
          value: place,
          groupValue: _place,
          title: Text(place.label),
          subtitle: Text(about),
          onChanged: enabled && !_busy
              ? (p) => setState(() {
                    _place = p;
                    _error = null;
                  })
              : null,
        );

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        note('选世界迷雾把足迹存在哪儿，两边走过的路就会互相补齐：只添加，不删除。'),
        option(FowPlace.oneDrive,
            '要另外同意一次读写整个 OneDrive，因为世界迷雾的文件夹不归我们管；只会动它的 Sync 文件夹'),
        option(
            FowPlace.webdav,
            webdavReady
                ? '用这个应用里已经填好的 WebDAV 账号'
                : '还没有填 WebDAV 的服务器地址、用户名和密码，填好再来选',
            enabled: webdavReady),
        if (_place == FowPlace.webdav)
          Padding(
            padding: const EdgeInsets.fromLTRB(16, 4, 16, 8),
            child: TextField(
              controller: _davPath,
              enabled: !_busy,
              autocorrect: false,
              decoration: const InputDecoration(
                labelText: '世界迷雾的文件夹在服务器上的路径',
                border: OutlineInputBorder(),
              ),
            ),
          ),
        option(FowPlace.folder, '适合安卓 9 和更早的设备；新系统不让应用读别的应用的文件'),
        if (_place == FowPlace.folder)
          ListTile(
            leading: const Icon(Icons.folder_open_outlined),
            title: Text(_folder ?? '选择世界迷雾的 Sync 文件夹'),
            enabled: !_busy,
            onTap: _pickFolder,
          ),
        heading('把这些图层的足迹送过去'),
        for (final l in layers)
          CheckboxListTile(
            value: l.uuid == _landing || joined.contains(l.uuid),
            title: Text(l.name),
            subtitle: l.uuid == _landing ? const Text('新足迹放在这里，一定参与') : null,
            onChanged: _busy || l.uuid == _landing
                ? null
                : (on) => setState(() => _layers = on == true
                    ? {...joined, l.uuid}
                    : ({...joined}..remove(l.uuid))),
          ),
        heading('世界迷雾那边的新足迹放进'),
        Padding(
          padding: const EdgeInsets.fromLTRB(16, 4, 16, 16),
          child: DropdownButtonFormField<String>(
            value: newLayer ? '' : _landing,
            isExpanded: true,
            decoration: const InputDecoration(border: OutlineInputBorder()),
            items: [
              if (newLayer)
                const DropdownMenuItem(
                    value: '', child: Text('单独建一个「世界迷雾」图层')),
              for (final l in layers)
                DropdownMenuItem(
                    value: l.uuid,
                    child: Text(l.name, overflow: TextOverflow.ellipsis)),
            ],
            onChanged: _busy ? null : (v) => setState(() => _landing = v!),
          ),
        ),
        if (_error != null)
          Padding(
            padding: const EdgeInsets.fromLTRB(16, 0, 16, 12),
            child: Text(_error!,
                style: theme.textTheme.bodyMedium
                    ?.copyWith(color: theme.colorScheme.error)),
          ),
        Padding(
          padding: const EdgeInsets.fromLTRB(16, 0, 16, 16),
          child: _busy
              ? const LinearProgressIndicator()
              : FilledButton(
                  onPressed: _place == null ||
                          (_place == FowPlace.folder && _folder == null)
                      ? null
                      : () => _save(joined, newLayer: newLayer),
                  child: const Text('保存并同步'),
                ),
        ),
        if (widget.link != null) ...[
          ListTile(
            leading: const Icon(Icons.restart_alt_rounded),
            title: const Text('从头对一遍'),
            subtitle: const Text('两边看着不一样时用。同样只添加，不删除'),
            enabled: !_busy,
            onTap: _startOver,
          ),
          ListTile(
            leading: const Icon(Icons.link_off_rounded),
            title: const Text('停用'),
            subtitle: const Text('两边已经有的足迹都留着'),
            enabled: !_busy,
            onTap: _disable,
          ),
        ],
      ],
    );
  }
}
