import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../app/device_controller.dart';
import '../../services/device/device_bridge.dart';
import '../../services/device/device_report.dart';
import '../../services/location/background_task.dart'
    if (dart.library.js_interop) '../../services/location/background_task_stub.dart';
import '../../services/location/recorder_log.dart';
import '../common/section_header.dart';
import '../widgets/responsive_content.dart';

/// 设备信息：这台设备被当成什么来用、定位和记录此刻怎样、最近发生过什么。
///
/// 车机上接不了调试线，出了问题全靠这一页，所以能复制，也排得能一张照片拍全。
class DeviceScreen extends ConsumerStatefulWidget {
  const DeviceScreen({super.key});

  @override
  ConsumerState<DeviceScreen> createState() => _DeviceScreenState();
}

class _DeviceScreenState extends ConsumerState<DeviceScreen> {
  Map<String, dynamic> _info = const {};
  Map<String, dynamic>? _recorder;
  List<String> _log = const [];
  late final Timer _tick;

  @override
  void initState() {
    super.initState();
    _refresh();
    _tick = Timer.periodic(const Duration(seconds: 2), (_) => _refresh());
  }

  @override
  void dispose() {
    _tick.cancel();
    super.dispose();
  }

  Future<void> _refresh() async {
    final info = await DeviceBridge.info();
    final recorder = await BackgroundLocation.status();
    final log = await RecorderLog.read();
    if (!mounted) return;
    setState(() {
      _info = info;
      _recorder = recorder;
      _log = log;
    });
  }

  List<ReportSection> _sections(BuildContext context) {
    final mq = MediaQuery.of(context);
    return deviceReport(
      profile: ref.read(deviceProvider),
      window: (
        width: mq.size.width,
        height: mq.size.height,
        pixelRatio: mq.devicePixelRatio,
        textScale: mq.textScaler.scale(1),
        top: mq.viewPadding.top,
        bottom: mq.viewPadding.bottom,
        left: mq.viewPadding.left,
        right: mq.viewPadding.right,
      ),
      info: _info,
      recorder: _recorder,
      now: DateTime.now(),
    );
  }

  Future<void> _copy() async {
    final text = StringBuffer();
    for (final s in _sections(context)) {
      text.writeln('【${s.title}】');
      for (final (k, v) in s.rows) {
        text.writeln('$k：$v');
      }
    }
    text
      ..writeln('【大事记】')
      ..writeAll(_log, '\n');
    await Clipboard.setData(ClipboardData(text: '$text'));
    if (!mounted) return;
    ScaffoldMessenger.of(context)
        .showSnackBar(const SnackBar(content: Text('已复制，不含任何位置')));
  }

  @override
  Widget build(BuildContext context) {
    final device = ref.watch(deviceProvider);
    final n = ref.read(deviceProvider.notifier);
    final theme = Theme.of(context);
    final muted = theme.textTheme.bodyMedium
        ?.copyWith(color: theme.colorScheme.onSurfaceVariant);
    return Scaffold(
      appBar: AppBar(
        title: const Text('设备信息'),
        actions: [
          IconButton(
            tooltip: '全部复制',
            icon: const Icon(Icons.copy_rounded),
            onPressed: _copy,
          ),
        ],
      ),
      body: ResponsiveContent(
        child: ListView(
          padding: const EdgeInsets.only(bottom: 32),
          children: [
            ListTile(
              leading: const Icon(Icons.devices_rounded),
              title: const Text('把这台设备当作'),
              subtitle: const Text('界面大小、定位方式和自动记录跟着变'),
              trailing: DropdownButton<bool?>(
                value: device.carChoice,
                underline: const SizedBox.shrink(),
                items: [
                  DropdownMenuItem(
                    value: null,
                    child: Text(device.carChoice == null
                        ? '自动（${device.isCar ? '车机' : '手机'}）'
                        : '自动'),
                  ),
                  const DropdownMenuItem(value: false, child: Text('手机')),
                  const DropdownMenuItem(value: true, child: Text('车机')),
                ],
                onChanged: (v) {
                  if (v != device.carChoice) n.setCar(v);
                },
              ),
            ),
            if (device.isCar)
              SwitchListTile(
                secondary: const Icon(Icons.wrong_location_outlined),
                title: const Text('位置已经是火星坐标'),
                subtitle: const Text('轨迹整体偏出道路几百米时打开，只影响之后记录的路'),
                value: device.gpsIsGcj02,
                onChanged: n.setGpsIsGcj02,
              ),
            for (final s in _sections(context)) ...[
              SectionHeader(s.title),
              for (final (k, v) in s.rows)
                Padding(
                  padding:
                      const EdgeInsets.symmetric(horizontal: 16, vertical: 4),
                  child: Row(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      SizedBox(
                        width: 88 * MediaQuery.textScalerOf(context).scale(1),
                        child: Text(k, style: muted),
                      ),
                      Expanded(
                          child: Text(v, style: theme.textTheme.bodyMedium)),
                    ],
                  ),
                ),
            ],
            const SectionHeader('大事记'),
            Padding(
              padding: const EdgeInsets.symmetric(horizontal: 16),
              child: Text(
                _log.isEmpty ? '还没有记录过' : _log.join('\n'),
                style: muted?.copyWith(height: 1.6),
              ),
            ),
          ],
        ),
      ),
    );
  }
}
