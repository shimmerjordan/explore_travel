import 'dart:io';

import 'package:file_picker/file_picker.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';
import 'package:share_plus/share_plus.dart';

import 'adaptive.dart';
import 'format.dart';

/// 把刚生成的文件交到用户手里：先走系统分享；分享用不了（车机、精简系统没有能接的
/// 应用）就存到用户用文件管理器找得到的目录，并说清楚在哪。
Future<void> shareFile(BuildContext context, File file, {String? subject}) async {
  try {
    final r = await Share.shareXFiles([XFile(file.path)], subject: subject);
    if (r.status != ShareResultStatus.unavailable) return;
  } catch (e) {
    debugPrint('[share] ${file.path}: $e');
  }
  if (context.mounted) await keepFile(context, file);
}

const _saver = MethodChannel('explorejournal/save_file');

/// 让用户挑个地方存；系统的保存窗口用不了，就替他存好并说清楚在哪。
Future<void> saveFile(BuildContext context, File file) async {
  final name = p.basename(file.path);
  try {
    if (Platform.isAndroid) {
      if (await _saver.invokeMethod<bool>('save', file.path) != true) return;
    } else {
      final path = await FilePicker.platform.saveFile(
        dialogTitle: '保存',
        fileName: name,
        bytes: Platform.isIOS ? await file.readAsBytes() : null,
      );
      if (path == null) return;
      // iPhone 上由系统写好了；电脑上只给了个路径。
      if (!Platform.isIOS) await file.copy(path);
    }
    if (!context.mounted) return;
    ScaffoldMessenger.of(context)
        .showSnackBar(SnackBar(content: Text('已保存「$name」')));
  } catch (e) {
    debugPrint('[share] 系统的保存窗口用不了: $e');
    if (context.mounted) await keepFile(context, file);
  }
}

/// 文件导好了，问一句存下还是分享。车机上没有能接文件的应用，分享面板点开是空的，
/// 直接存好。
Future<void> handOver(BuildContext context, File file,
    {required String what, required bool car}) async {
  if (car) return keepFile(context, file);
  final size = fmtBytes(await file.length());
  if (!context.mounted) return;
  final save = await showAppSheet<bool>(
    context: context,
    title: '$what导好了（$size）',
    builder: (context) => Column(children: [
      ListTile(
        leading: const Icon(Icons.save_alt),
        title: const Text('保存到手机'),
        onTap: () => Navigator.of(context).pop(true),
      ),
      ListTile(
        leading: const Icon(Icons.share),
        title: const Text('分享'),
        onTap: () => Navigator.of(context).pop(false),
      ),
      const SizedBox(height: 8),
    ]),
  );
  if (save == null || !context.mounted) return;
  await (save ? saveFile(context, file) : shareFile(context, file));
}

/// 存到用户用文件管理器找得到的目录，说清楚在哪。
Future<void> keepFile(BuildContext context, File file) async {
  final dir = Platform.isAndroid
      ? await getExternalStorageDirectory() ??
          await getApplicationDocumentsDirectory()
      : await getApplicationDocumentsDirectory();
  final kept = await file.copy(p.join(dir.path, p.basename(file.path)));
  if (!context.mounted) return;
  // 路径长，还得照着去找，不能几秒就没了。
  await showDialog<void>(
    context: context,
    builder: (context) => AlertDialog(
      title: const Text('存好了'),
      content: SingleChildScrollView(
          child: SelectableText('用文件管理器打开：\n${kept.path}')),
      actions: [
        TextButton(
            onPressed: () => Navigator.of(context).pop(),
            child: const Text('知道了')),
      ],
    ),
  );
}

/// 给要导出的文件在临时目录里腾个地方。每次导出前清掉上一份：分享出去之后就用不着了，
/// 留着只会越攒越多。
Future<File> exportFile(String name) async {
  final dir = Directory(p.join((await getTemporaryDirectory()).path, 'exports'));
  if (await dir.exists()) await dir.delete(recursive: true);
  await dir.create(recursive: true);
  return File(p.join(dir.path, name));
}
