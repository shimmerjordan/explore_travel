import 'dart:io';

import 'package:explore_journal/services/location/recorder_log.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test('断电留下的乱码不挡后面：照样读得出、写得进、太长了照样截短', () async {
    final tmp = Directory.systemTemp.createTempSync('ej_log_');
    addTearDown(() => tmp.deleteSync(recursive: true));
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(
            const MethodChannel('plugins.flutter.io/path_provider'),
            (_) async => tmp.path);
    final file = File('${tmp.path}/recorder_log.txt');
    await RecorderLog.add('开始记录');
    await file.writeAsBytes([0xff, 0xfe, 0, 0, 0x0a], mode: FileMode.append);
    await RecorderLog.add('自动恢复记录');
    expect((await RecorderLog.read()).first, endsWith('自动恢复记录'));

    await file.writeAsString('旧的一行\n' * 4000, mode: FileMode.append);
    await RecorderLog.add('停止记录');
    expect(await file.length(), lessThan(40 * 1024));
    expect((await RecorderLog.read()).first, endsWith('停止记录'));
  });
}
