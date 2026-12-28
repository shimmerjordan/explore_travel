import 'package:flutter/material.dart';

import '../../services/link/link_phone.dart';
import '../common/failure.dart';
import '../common/share_file.dart';

/// 把日志收齐、打成一个压缩包，交到用户手里。连着车机就带上它那一份。
Future<void> exportLogs(BuildContext context, LinkPhone phone) async {
  try {
    final (:name, :bytes, :withCar) = await phone.logs();
    final file = await exportFile(name);
    await file.writeAsBytes(bytes);
    if (!context.mounted) return;
    await handOver(context, file,
        what: withCar ? '两台设备的日志' : '手机的日志', car: false);
  } catch (e, st) {
    if (context.mounted) {
      showFailure(context, action: '导出日志', error: e, stack: st);
    }
  }
}
