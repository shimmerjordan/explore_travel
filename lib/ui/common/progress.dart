import 'package:flutter/material.dart';

/// 做一件要等一阵的事：挡住页面，写明在做什么、做到第几个，做完自动收起。
Future<T> withProgress<T>(
  BuildContext context,
  String label,
  Future<T> Function(void Function(int done, int total) report) work,
) async {
  final progress = ValueNotifier<(int, int)?>(null);
  final navigator = Navigator.of(context, rootNavigator: true);
  showDialog<void>(
    context: context,
    barrierDismissible: false,
    builder: (_) => PopScope(
      // 按返回只会关掉弹窗、关不掉正在做的事，做完再收起时就会误关下面那一页。
      canPop: false,
      child: AlertDialog(
        content: ValueListenableBuilder(
          valueListenable: progress,
          builder: (_, value, __) => Row(children: [
            SizedBox.square(
              dimension: 22,
              child: CircularProgressIndicator(
                strokeWidth: 2.5,
                value: value == null ? null : value.$1 / value.$2,
              ),
            ),
            const SizedBox(width: 16),
            Expanded(
              child: Text(value == null
                  ? label
                  : '$label ${value.$1} / ${value.$2}'),
            ),
          ]),
        ),
      ),
    ),
  );
  try {
    return await work((done, total) => progress.value = (done, total));
  } finally {
    navigator.pop();
  }
}
