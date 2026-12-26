import 'dart:io';
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:flutter/foundation.dart' show kIsWeb;
import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:intl/intl.dart';
import 'package:share_plus/share_plus.dart' show XFile;

import '../../app/providers.dart';
import '../../services/stats/summary_card_data.dart';
import '../common/adaptive.dart';
import '../common/failure.dart';
import '../common/share_file.dart';
import 'summary_card.dart';

/// 打开总结卡预览。[data] 由调用方按自己的范围装配好。
Future<void> openSummaryCard(BuildContext context, SummaryCardData data) {
  return Navigator.of(context).push(MaterialPageRoute(
    builder: (_) => SummaryCardScreen(data: data),
  ));
}

/// 先让用户看到要发出去的那张图，再决定发不发。抓的就是屏上这张。
class SummaryCardScreen extends ConsumerStatefulWidget {
  final SummaryCardData data;
  const SummaryCardScreen({super.key, required this.data});

  @override
  ConsumerState<SummaryCardScreen> createState() => _SummaryCardScreenState();
}

class _SummaryCardScreenState extends ConsumerState<SummaryCardScreen> {
  final _cardKey = GlobalKey();
  bool _busy = false;

  /// 1080 宽的 PNG。卡片的逻辑尺寸固定（[kSummaryCardSize]），屏上缩放多少都不影响。
  Future<Uint8List> _render() async {
    final boundary =
        _cardKey.currentContext!.findRenderObject()! as RenderRepaintBoundary;
    final image =
        await boundary.toImage(pixelRatio: 1080 / kSummaryCardSize.width);
    try {
      final png = await image.toByteData(format: ui.ImageByteFormat.png);
      return png!.buffer.asUint8List();
    } finally {
      image.dispose();
    }
  }

  Future<void> _export(Future<void> Function(BuildContext, File) deliver) async {
    setState(() => _busy = true);
    try {
      final png = await _render();
      final name =
          '总结卡_${DateFormat('yyyyMMdd_HHmmss').format(DateTime.now())}.png';
      if (kIsWeb) {
        await XFile.fromData(png, name: name, mimeType: 'image/png')
            .saveTo(name);
        return;
      }
      final file = await exportFile(name);
      await file.writeAsBytes(png, flush: true);
      if (mounted) await deliver(context, file);
    } catch (e, st) {
      if (mounted) {
        showFailure(context,
            action: '导出图片',
            error: e,
            stack: st,
            onRetry: () => _export(deliver));
      }
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final card = Padding(
      padding: const EdgeInsets.all(16),
      child: FittedBox(
        // 抓图的边界只包卡片本身。
        child: RepaintBoundary(
            key: _cardKey, child: SummaryCard(data: widget.data)),
      ),
    );
    // 车机上没有能接图片的应用，分享面板点开是空的。
    final direct = kIsWeb || ref.watch(deviceProvider).isCar;
    final actions = [
      FilledButton.icon(
        onPressed: _busy ? null : () => _export(direct ? keepFile : saveFile),
        icon: const Icon(Icons.save_alt),
        label: Text(direct ? '保存图片' : '保存到手机'),
      ),
      if (!direct)
        OutlinedButton.icon(
          onPressed: _busy ? null : () => _export(shareFile),
          icon: const Icon(Icons.share),
          label: const Text('分享'),
        ),
    ];
    return Scaffold(
      appBar: AppBar(title: const Text('总结卡')),
      body: SafeArea(
        child: context.isWide
            ? Row(children: [
                Expanded(child: Center(child: card)),
                Padding(
                  padding: const EdgeInsets.only(right: 48),
                  child: Column(
                    mainAxisAlignment: MainAxisAlignment.center,
                    spacing: 16,
                    children: actions,
                  ),
                ),
              ])
            : Column(children: [
                Expanded(child: Center(child: card)),
                Padding(
                  padding: const EdgeInsets.fromLTRB(16, 0, 16, 16),
                  child: Wrap(
                      alignment: WrapAlignment.center,
                      spacing: 12,
                      runSpacing: 8,
                      children: actions),
                ),
              ]),
      ),
    );
  }
}
