import 'package:flutter/material.dart';

/// 动手之前问一句，返回用户是否点了确认（点外面、按返回都算取消）。
///
/// [danger] 为真时确认键用错误色，留给删除、清空这类回不来的操作。颜色取成对的
/// `error`/`onError`：白字压在 `Colors.red` 上只有 3.68:1，不够看清。
Future<bool> confirmAction(
  BuildContext context, {
  required String title,
  String? message,
  required String action,
  bool danger = true,
}) async {
  final ok = await showDialog<bool>(
    context: context,
    builder: (context) {
      final cs = Theme.of(context).colorScheme;
      return AlertDialog(
        title: Text(title),
        content: message == null
            ? null
            : SingleChildScrollView(child: Text(message)),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(context).pop(false),
            child: const Text('取消'),
          ),
          FilledButton(
            style: danger
                ? FilledButton.styleFrom(
                    backgroundColor: cs.error, foregroundColor: cs.onError)
                : null,
            onPressed: () => Navigator.of(context).pop(true),
            child: Text(action),
          ),
        ],
      );
    },
  );
  return ok ?? false;
}
