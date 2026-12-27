import 'package:flutter/material.dart';

import '../../services/device/app_update.dart';

/// 开屏发现新版本（或上次下好还没装）时弹的窗：没下好的问要不要更新，
/// 下好的问要不要现在装。只负责显示和收三个选择，选择做什么由调用方决定。
/// 「下次再说」只是关窗，下次打开还会问；[onSkip] 是「忽略此版本」，
/// 这一版往后不再问。
Future<void> showUpdatePrompt(
  BuildContext context,
  UpdateState s, {
  required VoidCallback onGo,
  required VoidCallback onSkip,
}) {
  final r = s.release!;
  final ready = s.step == UpdateStep.ready;
  return showDialog<void>(
    context: context,
    builder: (dialog) => AlertDialog(
      title: Text(ready ? '${r.version} 已经下载好' : '发现新版本 ${r.version}'),
      // 车机「特大」字号下正文可能很长，滚动兜底，不裁剪不溢出。
      content: SingleChildScrollView(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            if (r.notes.isNotEmpty)
              Padding(
                padding: const EdgeInsets.only(bottom: 8),
                child: Text(r.notes),
              ),
            Text(switch (s.step) {
              UpdateStep.ready => '现在安装吗？装的时候应用会关掉几秒，记下的路都在。',
              _ when s.received > 0 =>
                '已经下了 ${_mb(s.received)}，还差 ${_mb(s.package!.size - s.received)}。',
              _ => '安装包 ${_mb(s.package!.size)}。',
            }),
          ],
        ),
      ),
      actions: [
        if (!ready)
          TextButton(
              onPressed: () {
                Navigator.pop(dialog);
                onSkip();
              },
              child: const Text('忽略此版本')),
        TextButton(
            onPressed: () => Navigator.pop(dialog), child: const Text('下次再说')),
        FilledButton(
            onPressed: () {
              Navigator.pop(dialog);
              onGo();
            },
            child: Text(ready ? '现在安装' : '去更新')),
      ],
    ),
  );
}

String _mb(int bytes) {
  final mb = bytes / (1 << 20);
  return mb < 10 ? '${mb.toStringAsFixed(1)} MB' : '${mb.round()} MB';
}
