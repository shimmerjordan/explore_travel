import 'package:dio/dio.dart' show CancelToken;
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../app/providers.dart';
import '../../core/prefs.dart';
import '../../services/backup/backup_service.dart';
import '../common/failure.dart';

/// 要同步、备份哪几类内容；「高级」里没动过勾选就是全部。
Set<String> chosenModules(AppSettings s) => s.backupSelectedModules.isEmpty
    ? {...BackupService.allModules}
    : {...s.backupSelectedModules, ...BackupService.requiredModules};

/// 导入和同步可能换掉手账、图层、迷雾和设置，让各处重新读一遍。
Future<void> reloadEverything(WidgetRef ref) async {
  ref.read(journalRefreshProvider.notifier).state++;
  ref.read(fogRefreshProvider.notifier).state++;
  await ref.read(settingsProvider.notifier).reload();
}

/// 挡住页面做一件可能很久的事，写明做到哪了。做完返回结果；没做完会说清原因，返回 null。
///
/// [canStop] 只给真能中途停下的事用：停不下来还摆个按钮，用户会以为没做，其实已经做完了。
Future<T?> runBackupTask<T>(
  BuildContext context,
  String title,
  Future<T> Function(BackupProgress report, CancelToken cancel) work, {
  bool canStop = false,
}) async {
  final progress = ValueNotifier<(double?, String)>((null, '准备中…'));
  final cancel = CancelToken();
  final navigator = Navigator.of(context, rootNavigator: true);
  void stop() {
    if (!canStop || cancel.isCancelled) return;
    cancel.cancel();
    progress.value = (progress.value.$1, '正在停下…');
  }

  showDialog<void>(
    context: context,
    barrierDismissible: false,
    builder: (context) => PopScope(
      // 按返回只会关掉弹窗、关不掉正在做的事。
      canPop: false,
      onPopInvokedWithResult: (_, __) => stop(),
      child: AlertDialog(
        title: Text(title),
        content: ValueListenableBuilder(
          valueListenable: progress,
          builder: (_, value, __) => Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              LinearProgressIndicator(value: value.$1),
              const SizedBox(height: 12),
              Text(value.$2, maxLines: 2, overflow: TextOverflow.ellipsis),
            ],
          ),
        ),
        actions: [
          if (canStop) TextButton(onPressed: stop, child: const Text('停下')),
        ],
      ),
    ),
  );
  T? result;
  Object? error;
  try {
    result = await work(
        (done, total, label) =>
            progress.value = (total == 0 ? null : done / total, label),
        cancel);
  } catch (e, st) {
    debugPrint('[UI] $title 没有做完: $e\n$st');
    error = e;
  }
  navigator.pop();
  if (error != null && context.mounted) {
    await (cancel.isCancelled
        ? showBackupResult(context, '已停下', '没做完的，下次再点一次接着来。')
        : showBackupResult(context, '$title失败',
            describeFailure(error) ?? '再试一次；还是不行的话，重启应用再来'));
  }
  return result;
}

/// 结果弹窗的标题：有一部分没成，就别说「好了」。
String doneTitle(String what, ImportSummary summary) =>
    summary.errors.isEmpty ? '$what好了' : '$what完了，有一部分没成';

/// 说清结果。[more] 是多给的一个按钮，点了返回 true。
Future<bool> showBackupResult(BuildContext context, String title, String body,
        {String? more}) async =>
    await showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        title: Text(title),
        content: SingleChildScrollView(child: Text(body)),
        actions: [
          if (more != null)
            TextButton(
                onPressed: () => Navigator.of(context).pop(true),
                child: Text(more)),
          TextButton(
              onPressed: () => Navigator.of(context).pop(false),
              child: const Text('知道了')),
        ],
      ),
    ) ??
    false;

/// 恢复之前问一遍：[message] 说清会怎样，「先清空」只管这一次；[sealed] 时顺便要口令。
/// 返回 null 是不做了。
Future<({bool clear, String password})?> askRestore(
  BuildContext context, {
  required String title,
  required String message,
  required String source,
  bool sealed = false,
}) =>
    showDialog(
      context: context,
      builder: (_) => _RestoreDialog(title, message, source, sealed),
    );

class _RestoreDialog extends StatefulWidget {
  const _RestoreDialog(this.title, this.message, this.source, this.sealed);
  final String title, message, source;
  final bool sealed;

  @override
  State<_RestoreDialog> createState() => _RestoreDialogState();
}

class _RestoreDialogState extends State<_RestoreDialog> {
  final _password = TextEditingController();
  bool _clear = false;

  @override
  void dispose() {
    _password.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    return AlertDialog(
      title: Text(widget.title),
      content: SingleChildScrollView(
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Text(widget.message),
            if (widget.sealed) ...[
              const SizedBox(height: 16),
              PasswordField(
                _password,
                label: '导出时设的口令',
                helper: '不填也能导入，只是登录和密钥要自己再填一遍',
              ),
            ],
            const SizedBox(height: 8),
            CheckboxListTile(
              contentPadding: EdgeInsets.zero,
              controlAffinity: ListTileControlAffinity.leading,
              title: const Text('先清空这台设备上的'),
              subtitle: _clear
                  ? Text('只剩${widget.source}里的，这台设备上独有的会丢掉，撤不回来',
                      style: TextStyle(color: cs.error))
                  : null,
              value: _clear,
              onChanged: (on) => setState(() => _clear = on ?? false),
            ),
          ],
        ),
      ),
      actions: [
        TextButton(
            onPressed: () => Navigator.of(context).pop(),
            child: const Text('取消')),
        FilledButton(
          style: _clear
              ? FilledButton.styleFrom(
                  backgroundColor: cs.error, foregroundColor: cs.onError)
              : null,
          onPressed: () => Navigator.of(context)
              .pop((clear: _clear, password: _password.text)),
          child: Text(_clear ? '清空再恢复' : '恢复'),
        ),
      ],
    );
  }
}

/// 一组里最要紧的那件事：整行宽的按钮，下面一句说现在怎么样了。
class MainAction extends StatelessWidget {
  const MainAction({
    super.key,
    required this.icon,
    required this.label,
    required this.note,
    required this.onPressed,
    this.quiet = false,
  });

  final Widget icon;
  final String label, note;
  final VoidCallback? onPressed;

  /// 一页里只有一个最要紧的，别的用淡一点的颜色。
  final bool quiet;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final button = quiet ? FilledButton.tonalIcon : FilledButton.icon;
    return Padding(
      padding: const EdgeInsets.fromLTRB(16, 8, 16, 8),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          button(
            style: FilledButton.styleFrom(minimumSize: const Size(0, 48)),
            onPressed: onPressed,
            icon: icon,
            label: Text(label),
          ),
          const SizedBox(height: 8),
          Text(note,
              style: theme.textTheme.bodySmall
                  ?.copyWith(color: theme.colorScheme.onSurfaceVariant)),
        ],
      ),
    );
  }
}

/// 口令输入框，默认遮住。
class PasswordField extends StatefulWidget {
  const PasswordField(this.controller,
      {super.key, required this.label, this.helper, this.onSubmitted});

  final TextEditingController controller;
  final String label;
  final String? helper;
  final ValueChanged<String>? onSubmitted;

  @override
  State<PasswordField> createState() => _PasswordFieldState();
}

class _PasswordFieldState extends State<PasswordField> {
  bool _hidden = true;

  @override
  Widget build(BuildContext context) => TextField(
        controller: widget.controller,
        obscureText: _hidden,
        autocorrect: false,
        enableSuggestions: false,
        onSubmitted: widget.onSubmitted,
        decoration: InputDecoration(
          labelText: widget.label,
          helperText: widget.helper,
          helperMaxLines: 3,
          border: const OutlineInputBorder(),
          suffixIcon: IconButton(
            tooltip: _hidden ? '显示' : '遮住',
            icon: Icon(_hidden
                ? Icons.visibility_off_rounded
                : Icons.visibility_rounded),
            onPressed: () => setState(() => _hidden = !_hidden),
          ),
        ),
      );
}
