import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../../app/providers.dart';
import '../../services/device/app_update.dart';
import '../common/confirm.dart';
import '../common/failure.dart';
import '../widgets/responsive_content.dart';

/// 更新：看有没有新版本，下载，交给系统安装。
class UpdateScreen extends ConsumerStatefulWidget {
  /// 从弹窗的「去更新」「现在安装」进来时直接开始下载（用流量仍会先问）、直接开始装。
  const UpdateScreen({super.key, this.autoStart = false});

  final bool autoStart;

  @override
  ConsumerState<UpdateScreen> createState() => _UpdateScreenState();
}

class _UpdateScreenState extends ConsumerState<UpdateScreen> {
  AppUpdater get _updater => ref.read(updateProvider.notifier);
  Map<String, dynamic> _me = const {};
  bool _daily = true;

  @override
  void initState() {
    super.initState();
    () async {
      final p = await SharedPreferences.getInstance();
      final me = await _updater.self();
      if (!mounted) return;
      setState(() {
        _me = me;
        _daily = p.getBool(AppUpdater.kDaily) ?? true;
      });
      if (!widget.autoStart) return;
      switch (ref.read(updateProvider).step) {
        case UpdateStep.available:
          await _download();
        case UpdateStep.ready:
          await _install();
        default:
      }
    }();
  }

  Future<void> _download() async {
    var ok = true;
    final metered = (await _updater.self())['metered'] == true;
    if (!mounted) return;
    if (metered) {
      final s = ref.read(updateProvider);
      ok = await confirmAction(context,
          title: '现在用的是流量',
          message: '还要下载 ${_mb(s.package!.size - s.received)}。手机热点也算流量。',
          action: '继续下载',
          danger: false);
    }
    if (ok) await _updater.download(onMetered: metered);
  }

  Future<void> _install() async {
    if ((await _updater.self())['mayInstall'] != true) {
      if (!mounted) return;
      final go = await confirmAction(context,
          title: '先允许安装应用',
          message: '下一页打开「允许来自此来源的应用」，再按返回回到这里。只用来装它自己的新版本。',
          action: '去打开',
          danger: false);
      if (!go) return;
      if (!await _updater.askPermission()) {
        if (!mounted) return;
        ScaffoldMessenger.of(context).showSnackBar(
            const SnackBar(content: Text('开关还没有打开，装不了')));
        return;
      }
    }
    await _updater.install();
  }

  @override
  Widget build(BuildContext context) {
    final s = ref.watch(updateProvider);
    final isCar = ref.watch(deviceProvider).isCar;
    final server = ref.watch(settingsProvider.select((s) => s.nasServerUrl)) ?? '';
    final theme = Theme.of(context);
    final muted = theme.textTheme.bodyMedium
        ?.copyWith(color: theme.colorScheme.onSurfaceVariant);
    return Scaffold(
      appBar: AppBar(title: const Text('更新')),
      body: ResponsiveContent(
        child: ListView(
          padding: const EdgeInsets.only(bottom: 32),
          children: [
            ListTile(
              leading: const Icon(Icons.system_update_rounded),
              title: Text(_me.isEmpty
                  ? '这台设备上的版本'
                  : '现在装着 ${_me['version']}（${_me['build']}）'),
              subtitle: Text(switch (s.step) {
                UpdateStep.checking => '正在看有没有新版本…',
                UpdateStep.latest => '已经是最新的了',
                _ when s.hasNew => '有新版本',
                _ => '还没有检查过',
              }),
              trailing: FilledButton.tonal(
                style: _tall,
                onPressed: s.busy ? null : _updater.check,
                child: const Text('检查更新'),
              ),
            ),
            if (s.hasNew) _release(theme, s, isCar),
            if (s.error != null)
              Padding(
                padding: const EdgeInsets.fromLTRB(16, 8, 16, 8),
                child: Text(describeFailure(s.error) ?? '没有做成，再试一次',
                    style: theme.textTheme.bodyMedium
                        ?.copyWith(color: theme.colorScheme.error)),
              ),
            SwitchListTile(
              secondary: const Icon(Icons.event_repeat_rounded),
              title: const Text('打开应用时自动检查新版本'),
              subtitle: const Text('只看不下载，不会带上这台设备的任何信息'),
              value: _daily,
              onChanged: (v) async {
                setState(() => _daily = v);
                final p = await SharedPreferences.getInstance();
                await p.setBool(AppUpdater.kDaily, v);
              },
            ),
            Padding(
              padding: const EdgeInsets.fromLTRB(16, 8, 16, 0),
              child: Text(
                server.isEmpty
                    ? '从 GitHub 更新，国内可能连不上。在「同步与备份 → 网页版服务器」里登录过自己的服务器，就会先从那里更新。'
                    : '先从自己的服务器更新，那里没有时再用 GitHub。\n$server',
                style: muted,
              ),
            ),
          ],
        ),
      ),
    );
  }

  Widget _release(ThemeData theme, UpdateState s, bool isCar) {
    final r = s.release!, size = s.package!.size;
    final working = s.step == UpdateStep.downloading;
    return Card(
      margin: const EdgeInsets.fromLTRB(16, 8, 16, 8),
      child: Padding(
        padding: const EdgeInsets.all(16),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text('${r.version}（${r.build}）', style: theme.textTheme.titleLarge),
            const SizedBox(height: 8),
            if (r.notes.isNotEmpty) ...[
              Text(r.notes, style: theme.textTheme.bodyMedium),
              const SizedBox(height: 12),
            ],
            if (s.received > 0 && s.step != UpdateStep.ready) ...[
              LinearProgressIndicator(
                  value: s.step == UpdateStep.verifying ? null : s.received / size),
              const SizedBox(height: 8),
            ],
            Text(
              switch (s.step) {
                UpdateStep.verifying => '下载完了，正在核对…',
                UpdateStep.ready => '已经下载好。装的时候应用会关掉几秒，'
                    '记下的路都在${isCar ? '，装好后会自己接着记录' : ''}。',
                _ when s.received > 0 => '${_mb(s.received)} / ${_mb(size)}',
                _ => '要下载 ${_mb(size)}',
              },
              style: theme.textTheme.bodyMedium,
            ),
            const SizedBox(height: 12),
            Wrap(
              spacing: 12,
              runSpacing: 8,
              children: [
                if (s.step == UpdateStep.ready)
                  FilledButton(
                      style: _tall, onPressed: _install, child: const Text('安装'))
                else if (working && s.package!.url.hasScheme)
                  FilledButton.tonal(
                      style: _tall,
                      onPressed: _updater.pause,
                      child: const Text('暂停'))
                else if (!working)
                  FilledButton(
                      style: _tall,
                      onPressed: s.step == UpdateStep.available ? _download : null,
                      child: Text(s.received > 0 ? '继续下载' : '下载')),
                if (!s.busy && s.received > 0)
                  TextButton(
                      style: _tall,
                      onPressed: _updater.discard,
                      child: const Text('不装了，删掉')),
              ],
            ),
          ],
        ),
      ),
    );
  }
}

final _tall = ButtonStyle(
    minimumSize: WidgetStateProperty.all(const Size(96, 48)));

String _mb(int bytes) {
  final mb = bytes / (1 << 20);
  return mb < 10 ? '${mb.toStringAsFixed(1)} MB' : '${mb.round()} MB';
}
