import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:intl/intl.dart';

import '../../app/providers.dart';
import '../../services/debug/log_buffer.dart';
import '../../services/fog/fog_cells.dart';
import '../../services/fog/fog_engine.dart';
import '../common/failure.dart';
import '../common/share_file.dart';

/// 调试面板：日志，和各图层在库里的样子。「关于」页的版本号点 10 下打开，之后从设置页进。
class DebugScreen extends ConsumerStatefulWidget {
  const DebugScreen({super.key});
  @override
  ConsumerState<DebugScreen> createState() => _DebugScreenState();
}

class _DebugScreenState extends ConsumerState<DebugScreen> {
  final _scroll = ScrollController();
  bool _follow = true;
  String _filter = '', _layers = '';
  Timer? _later;

  @override
  void initState() {
    super.initState();
    LogBuffer.addListener(_onLog);
  }

  @override
  void dispose() {
    LogBuffer.removeListener(_onLog);
    _later?.cancel();
    _scroll.dispose();
    super.dispose();
  }

  /// 攒一会儿再刷：日志来得密，也可能正好在别的部件搭到一半时来，那时不能重建。
  void _onLog() => _later ??= Timer(const Duration(milliseconds: 300), () {
        _later = null;
        setState(() {});
        if (!_follow) return;
        WidgetsBinding.instance.addPostFrameCallback((_) {
          if (_scroll.hasClients) {
            _scroll.jumpTo(_scroll.position.maxScrollExtent);
          }
        });
      });

  /// 数一遍每个图层点亮了多少，看录下的有没有真的进库。
  Future<void> _count() async {
    final db = ref.read(dbProvider);
    final active = ref.read(effectiveActiveLayerIdProvider);
    final out = <String>[];
    for (final l in await db.allLayers()) {
      final tiles = await db.fogTilesForLayers([l.id], FogEngine.tileZoom);
      final lit = tiles.fold(0, (n, t) => n + FogCells.popcount(t.bitmap));
      out.add('#${l.id} ${l.name}'
          '${l.id == active ? '（正在记录）' : ''}${l.visible ? '' : '（隐藏）'}'
          '：${tiles.length} 块，亮 $lit 格');
    }
    if (mounted) setState(() => _layers = out.join('\n'));
  }

  Future<void> _export() async {
    try {
      final stamp = DateFormat('yyyyMMdd_HHmmss').format(DateTime.now());
      final file = await exportFile('explore_journal_log_$stamp.txt');
      await file.writeAsString(LogBuffer.exportText());
      if (mounted) await shareFile(context, file);
    } catch (e, st) {
      if (!mounted) return;
      showFailure(context,
          action: '导出日志', error: e, stack: st, onRetry: _export);
    }
  }

  @override
  Widget build(BuildContext context) {
    final all = LogBuffer.snapshot();
    final wanted = _filter.toLowerCase();
    final shown = [
      for (final e in all)
        if (e.message.toLowerCase().contains(wanted)) e,
    ];
    const mono = TextStyle(fontSize: 12, fontFamily: 'monospace', height: 1.3);
    return Scaffold(
      appBar: AppBar(
        title: const Text('调试面板'),
        actions: [
          IconButton(
            icon: const Icon(Icons.share_outlined),
            tooltip: '导出日志',
            onPressed: all.isEmpty ? null : _export,
          ),
          IconButton(
            icon: const Icon(Icons.delete_outline),
            tooltip: '清空日志',
            onPressed: all.isEmpty ? null : LogBuffer.clear,
          ),
        ],
      ),
      body: ListView.builder(
        controller: _scroll,
        itemCount: shown.length + 1,
        itemBuilder: (_, i) {
          if (i == 0) return _head(all.length, shown.length, mono);
          final e = shown[i - 1];
          return Padding(
            padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 2),
            child: SelectableText(
                '${DateFormat('HH:mm:ss.SSS').format(e.time)}  ${e.message}',
                style: mono),
          );
        },
      ),
    );
  }

  Widget _head(int all, int shown, TextStyle mono) => Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          SwitchListTile(
            title: const Text('调试模式'),
            subtitle: const Text('地图上多一个模拟行走的面板，开始收日志'),
            value: ref.watch(settingsProvider.select((s) => s.debugMode)),
            onChanged: (on) => ref
                .read(settingsProvider.notifier)
                .update((p) => p.copyWith(debugMode: on)),
          ),
          ListTile(
            title: const Text('数一数各图层的迷雾'),
            subtitle: _layers.isEmpty ? null : Text(_layers, style: mono),
            trailing: const Icon(Icons.refresh_rounded),
            onTap: _count,
          ),
          SwitchListTile(
            title: const Text('来了新日志就滚到底'),
            value: _follow,
            onChanged: (on) => setState(() => _follow = on),
          ),
          Padding(
            padding: const EdgeInsets.fromLTRB(16, 4, 16, 8),
            child: TextField(
              decoration: InputDecoration(
                prefixIcon: const Icon(Icons.filter_alt_outlined),
                labelText: '只看包含这几个字的',
                helperText: '共 $all 条，显示 $shown 条',
                border: const OutlineInputBorder(),
              ),
              onChanged: (v) => setState(() => _filter = v),
            ),
          ),
        ],
      );
}
