import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:intl/intl.dart';

import '../../app/providers.dart';
import '../../services/playback/keep_awake.dart';
import '../../services/playback/quick_video_encoder_sink.dart';
import '../../services/playback/replay_video_exporter.dart';
import '../common/adaptive.dart';
import '../common/failure.dart';
import '../common/share_file.dart';

/// 导出视频要用户定的两件事。
typedef ExportChoice = ({int longSide, Duration length});

Future<ExportChoice?> askExportChoice(BuildContext context) =>
    showAppSheet<ExportChoice>(
      context: context,
      title: '导出视频',
      builder: (_) => const _ExportForm(),
    );

class _ExportForm extends StatefulWidget {
  const _ExportForm();
  @override
  State<_ExportForm> createState() => _ExportFormState();
}

class _ExportFormState extends State<_ExportForm> {
  int _longSide = 1920;
  int _seconds = 30;

  @override
  Widget build(BuildContext context) => Padding(
        padding: const EdgeInsets.fromLTRB(16, 0, 16, 16),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            const Text('清晰度'),
            const SizedBox(height: 8),
            SegmentedButton(
              showSelectedIcon: false,
              segments: const [
                ButtonSegment(value: 1280, label: Text('普通')),
                ButtonSegment(value: 1920, label: Text('高清')),
              ],
              selected: {_longSide},
              onSelectionChanged: (v) => setState(() => _longSide = v.single),
            ),
            const SizedBox(height: 16),
            const Text('时长'),
            const SizedBox(height: 8),
            SegmentedButton(
              showSelectedIcon: false,
              segments: const [
                ButtonSegment(value: 15, label: Text('15 秒')),
                ButtonSegment(value: 30, label: Text('30 秒')),
                ButtonSegment(value: 60, label: Text('1 分钟')),
              ],
              selected: {_seconds},
              onSelectionChanged: (v) => setState(() => _seconds = v.single),
            ),
            const SizedBox(height: 24),
            FilledButton(
              onPressed: () => Navigator.of(context).pop((
                longSide: _longSide,
                length: Duration(seconds: _seconds),
              )),
              child: const Text('开始导出'),
            ),
          ],
        ),
      );
}

/// 一帧一帧画出来、压成视频，再交到用户手里。[capture] 画出时间轴上某一刻的画面。
///
/// 取消、出错、中途离开页面都不会留下半截文件。
Future<void> exportReplay(
  BuildContext context, {
  required ExportChoice choice,
  required Duration total,
  required FrameCapture capture,
  required VoidCallback onRetry,
}) async {
  final progress = ValueNotifier(0.0);
  var cancelled = false;
  final navigator = Navigator.of(context, rootNavigator: true);
  final car =
      ProviderScope.containerOf(context, listen: false).read(deviceProvider).isCar;
  showDialog<void>(
    context: context,
    barrierDismissible: false,
    builder: (_) => PopScope(
      canPop: false,
      onPopInvokedWithResult: (_, __) => cancelled = true,
      child: AlertDialog(
        title: const Text('正在导出视频'),
        content: Column(mainAxisSize: MainAxisSize.min, children: [
          ValueListenableBuilder(
            valueListenable: progress,
            builder: (_, v, __) => LinearProgressIndicator(value: v),
          ),
          const SizedBox(height: 12),
          const Text('先别切到别的应用，不然会停下来等。'),
        ]),
        actions: [
          TextButton(
              onPressed: () => cancelled = true, child: const Text('取消')),
        ],
      ),
    ),
  );
  File? video;
  Object? error;
  await KeepAwake.hold(true);
  try {
    // 镜头刚拉到全程，等底图把新露出来的地方补上。
    await Future<void>.delayed(const Duration(milliseconds: 1500));
    final file = await exportFile(
        '回放_${DateFormat('yyyyMMdd_HHmmss').format(DateTime.now())}.mp4');
    final done = await ReplayVideoExporter().run(
      timelineTotal: total,
      plan: ExportPlan(videoDuration: choice.length),
      capture: capture,
      sink: QuickVideoEncoderSink(),
      outputPath: file.path,
      onProgress: (v) => progress.value = v,
      isCancelled: () => cancelled,
    );
    if (done) video = file;
  } catch (e, st) {
    debugPrint('[回放] 导出失败: $e\n$st');
    error = e;
  } finally {
    await KeepAwake.hold(false);
    navigator.pop();
  }
  if (!context.mounted) return;
  if (error != null) {
    showFailure(context, action: '导出视频', error: error, onRetry: onRetry);
  } else if (video != null) {
    await handOver(context, video, what: '视频', car: car);
  }
}
