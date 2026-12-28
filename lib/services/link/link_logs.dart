import 'dart:convert';
import 'dart:typed_data';
import 'dart:ui' show PlatformDispatcher;

import 'package:archive/archive.dart';

import '../../core/app_version.dart';
import '../../core/prefs.dart';
import '../debug/error_log.dart';
import '../debug/log_buffer.dart';
import '../device/device_bridge.dart';
import '../device/device_profile.dart';
import '../device/device_report.dart';
import '../location/recorder_log.dart';
import 'link_log.dart';
import 'link_net.dart';

/// 出了问题要发给开发者的日志：这台设备的情况、几份大事记、系统替应用记下的。手机上导出时，
/// 连着的车机那份也一起拿过来，打成一个压缩包。
abstract final class LinkLogs {
  /// 这台设备上的各份，文件名 → 内容。[recorder] 是录制近况，见 `BackgroundLocation.status`；
  /// [window] 只有界面那一侧才有，见 [LinkLogs.window]。
  static Future<Map<String, String>> gather(DeviceProfile device,
      {Map<String, dynamic>? recorder, WindowFacts? window}) async {
    final now = DateTime.now();
    final sections = deviceReport(
      profile: device,
      window: window,
      info: await DeviceBridge.info(),
      recorder: recorder,
      now: now,
    );
    final all = {
      '设备.txt': [
        'Explore Journal $kAppVersion，${'$now'.substring(0, 19)}（${now.timeZoneName}）',
        for (final s in sections) ...[
          '',
          '【${s.title}】',
          for (final (k, v) in s.rows) '$k：$v',
        ],
      ].join('\n'),
      '录制大事记.txt': await RecorderLog.text(),
      '互联大事记.txt': await LinkLog.text(),
      '出错记录.txt': await ErrorLog.text(),
      '应用日志.txt': LogBuffer.exportText(),
      '系统日志.txt': await const LinkNet().systemLog() ?? '',
    };
    final secrets = await PrefsStore.secrets(skipLost: true);
    return {
      for (final MapEntry(:key, :value) in all.entries)
        if (value.trim().isNotEmpty)
          key: scrubLog(value, [for (final v in secrets.values) '$v']),
    };
  }

  /// 现在的窗口有多大、内容往里收了多少。
  static WindowFacts? window(DeviceProfile device) {
    final view = PlatformDispatcher.instance.implicitView;
    if (view == null) return null;
    final ratio = view.devicePixelRatio, edge = view.viewPadding;
    return (
      width: view.physicalSize.width / ratio,
      height: view.physicalSize.height / ratio,
      pixelRatio: ratio,
      textScale:
          PlatformDispatcher.instance.textScaleFactor * device.textScale,
      top: edge.top / ratio,
      bottom: edge.bottom / ratio,
      left: edge.left / ratio,
      right: edge.right / ratio,
    );
  }

  /// 打成一个压缩包，[folders] 是 文件夹名 → 里面的各份。
  static Uint8List pack(Map<String, Map<String, String>> folders) {
    final zip = Archive();
    for (final MapEntry(key: folder, value: files) in folders.entries) {
      for (final MapEntry(key: name, value: text) in files.entries) {
        final bytes = utf8.encode(text);
        zip.addFile(ArchiveFile('$folder/$name', bytes.length, bytes));
      }
    }
    return Uint8List.fromList(ZipEncoder().encode(zip)!);
  }
}

/// 抹掉日志里不该给人看的：存着的密码、网址里的账号和令牌、位置。
String scrubLog(String text, [Iterable<String> secrets = const []]) {
  for (final s in secrets) {
    // 太短的多半是「1」「on」这类，照着抹会把整份日志抹花。
    if (s.length >= 6) text = text.replaceAll(s, '***');
  }
  return text
      .replaceAll(_login, '://***@')
      .replaceAllMapped(_query, (m) => '${m[1]}***')
      .replaceAllMapped(_token, (m) => '${m[1]}***')
      .replaceAllMapped(_cell, (m) => '${m[1]}***')
      .replaceAll(_place, '***');
}

final _login = RegExp(r'://[^/\s@]+@');

/// 网址问号后面的：令牌、搜过的地名、底图的第几格都在那里。
final _query = RegExp(r'''(://[^\s?"'<>]+\?)[^\s"'<>]+''');
final _token = RegExp(
    r'''((?:key|token|secret|passw(?:or)?d|pass|pwd|authorization|signature)["']?\s*[=:]\s*["']?(?:bearer\s+|basic\s+)?)[^\s"'&,;}\]]+''',
    caseSensitive: false);

/// 底图的第几格也是位置，15 级的一格才一公里见方。只留层级，查问题用得上。列和行不到三位数的
/// 不管：那是几十公里见方的大格子，或者是「12/28/26」这样的日期。
final _cell = RegExp(
    r'((?<!\d)\d{1,2}[/_]|TileCoordinate\()\d{3,}(?:[/_]|, )\d{3,}(?!\d)');

/// 小数点后四位以上，就精确到十来米了。前面是「数字加冒号」的是钟点，留着。
final _place = RegExp(r'(?<!\d:)(?<!\d)\d+\.\d{4,}');
