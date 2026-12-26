import 'dart:async';
import 'dart:math' as math;

import 'package:drift/drift.dart' show Value;
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../app/providers.dart';
import '../../data/db/database.dart';
import '../../services/export/track_export.dart';
import '../common/confirm.dart';
import '../common/empty_state.dart';
import '../common/failure.dart';
import '../common/pixel.dart';
import '../common/progress.dart';
import '../common/share_file.dart';
import '../import/import_files.dart';
import '../import/track_import_flow.dart';
import '../widgets/responsive_content.dart';

class LayersScreen extends ConsumerStatefulWidget {
  const LayersScreen({super.key});

  @override
  ConsumerState<LayersScreen> createState() => _LayersScreenState();
}

class _LayersScreenState extends ConsumerState<LayersScreen> {
  /// 勾上的图层号，批量删除、合并用。
  final _checked = <int>{};

  @override
  Widget build(BuildContext context) {
    final readOnly = ref.watch(viewOnlyProvider);
    return Scaffold(
      appBar: AppBar(
        title: const Text('图层与标签',
            style: TextStyle(fontWeight: FontWeight.w700)),
        actions: [
          if (!readOnly) ...[
            FilledButton.tonalIcon(
              onPressed: _edit,
              icon: const Icon(Icons.add_rounded, size: 18),
              label: const Text('新建'),
            ),
            const SizedBox(width: 8),
          ],
        ],
      ),
      body: ref.watch(layersProvider).when(
            loading: () => const Center(child: CircularProgressIndicator()),
            error: (e, _) => EmptyState(
              title: failureMessage('读取图层', e),
              hint: '图层列表没能读出来。可以重试一次，或者退出这页再进来。',
              sprite: PixelSprites.map,
              actionLabel: '重试',
              onAction: () => ref.invalidate(layersProvider),
            ),
            data: (layers) {
              final picked =
                  layers.where((l) => _checked.contains(l.id)).toList();
              return ResponsiveContent(
                child: Column(children: [
                  Expanded(
                    child: ListView(children: [
                      if (!readOnly) ..._header(),
                      for (final l in layers) _tile(l, readOnly: readOnly),
                    ]),
                  ),
                  if (picked.isNotEmpty) _batchBar(picked),
                ]),
              );
            },
          ),
    );
  }

  List<Widget> _header() => [
        const _Tip('点一下设为当前图层，新的轨迹记到那里。长按可以改名称和颜色'),
        Padding(
          padding: const EdgeInsets.fromLTRB(12, 6, 12, 2),
          child: Row(children: [
            Expanded(
              child: OutlinedButton.icon(
                onPressed: () => importFiles(context, ref),
                icon: const Icon(Icons.route_rounded, size: 18),
                label: const Text('导入轨迹文件'),
              ),
            ),
            const SizedBox(width: 10),
            Expanded(
              child: OutlinedButton.icon(
                onPressed: () => TrackImportFlow.fromPhotos(context, ref),
                icon: const Icon(Icons.photo_library_rounded, size: 18),
                label: const Text('从照片点亮'),
              ),
            ),
          ]),
        ),
      ];

  Widget _tile(TrackLayer l, {required bool readOnly}) {
    final active =
        !readOnly && l.id == ref.watch(effectiveActiveLayerIdProvider);
    final notes = [
      if (l.tag?.isNotEmpty ?? false) l.tag!,
      if (active) '当前图层',
    ];
    return ListTile(
      selected: active,
      selectedTileColor:
          Theme.of(context).colorScheme.primary.withValues(alpha: 0.08),
      leading: Container(
        width: 20,
        height: 20,
        decoration: BoxDecoration(
            color: Color(l.colorValue), shape: BoxShape.circle),
      ),
      title: Text(l.name),
      subtitle: notes.isEmpty ? null : Text(notes.join(' · ')),
      trailing: Row(mainAxisSize: MainAxisSize.min, children: [
        if (!readOnly)
          Checkbox(
            value: _checked.contains(l.id),
            semanticLabel: '勾选${l.name}',
            onChanged: (on) => setState(
                () => on! ? _checked.add(l.id) : _checked.remove(l.id)),
          ),
        PopupMenuButton<VoidCallback>(
          tooltip: '更多',
          onSelected: (run) => run(),
          itemBuilder: (_) => [
            if (!readOnly) ...[
              PopupMenuItem(
                  value: () => _edit(l), child: const Text('编辑（名称 / 颜色）')),
              const PopupMenuDivider(),
            ],
            PopupMenuItem(
                value: () => _export(l, kml: false),
                child: const Text('导出 GPX')),
            PopupMenuItem(
                value: () => _export(l, kml: true),
                child: const Text('导出 KML')),
          ],
        ),
        IconButton(
          tooltip: l.visible ? '隐藏图层' : '显示图层',
          icon: Icon(l.visible ? Icons.visibility : Icons.visibility_off),
          onPressed: () => _show(l, !l.visible),
        ),
      ]),
      onTap: readOnly ? null : () => _use(l),
      onLongPress: readOnly ? null : () => _edit(l),
    );
  }

  Widget _batchBar(List<TrackLayer> picked) => Padding(
        padding: const EdgeInsets.all(12),
        child: Row(children: [
          Expanded(child: Text('已选 ${picked.length} 个图层')),
          TextButton.icon(
            onPressed: () => _delete(picked),
            style: TextButton.styleFrom(
                foregroundColor: Theme.of(context).colorScheme.error),
            icon: const Icon(Icons.delete_outline),
            label: const Text('删除'),
          ),
          if (picked.length > 1) ...[
            const SizedBox(width: 8),
            FilledButton.icon(
              onPressed: () => _merge(picked),
              icon: const Icon(Icons.merge),
              label: const Text('合并'),
            ),
          ],
        ]),
      );

  Future<void> _show(TrackLayer l, bool visible) async {
    await ref.read(dbProvider).setLayerVisible(l.id, visible);
    ref.read(fogRefreshProvider.notifier).state++;
  }

  /// 往藏起来的图层里记，记了也看不见，所以选中就让它显示。
  Future<void> _use(TrackLayer l) async {
    await ref.read(activeLayerProvider.notifier).select(l);
    if (!l.visible) await _show(l, true);
  }

  Future<void> _export(TrackLayer l, {required bool kml}) async {
    final db = ref.read(dbProvider);
    final name = l.name.replaceAll(RegExp(r'[^\w一-龥-]'), '_');
    try {
      final (file, count) = await withProgress(context, '正在导出', (_) async {
        final file = await exportFile(
            '${name.isEmpty ? '轨迹' : name}.${kml ? 'kml' : 'gpx'}');
        return (file, await exportTrack(db, l, file, kml: kml));
      });
      if (!mounted) return;
      if (count == 0) {
        ScaffoldMessenger.of(context)
            .showSnackBar(const SnackBar(content: Text('这个图层还没有轨迹')));
        return;
      }
      await handOver(context, file,
          what: '轨迹', car: ref.read(deviceProvider).isCar);
    } catch (e, st) {
      if (mounted) showFailure(context, action: '导出', error: e, stack: st);
    }
  }

  /// [layer] 为空是新建。
  Future<void> _edit([TrackLayer? layer]) async {
    final wantsDelete = await showDialog<bool>(
        context: context, builder: (_) => _LayerDialog(layer));
    if (wantsDelete == true && mounted) await _delete([layer!]);
  }

  Future<void> _delete(List<TrackLayer> picked) async {
    // 默认图层是所有设备共用的，没处归的内容都放在那里。
    final doomed =
        picked.where((l) => l.uuid != kDefaultLayerUuid).toList();
    if (doomed.isEmpty) {
      ScaffoldMessenger.of(context)
          .showSnackBar(const SnackBar(content: Text('默认图层不能删')));
      return;
    }
    final ok = await confirmAction(
      context,
      title: doomed.length == 1
          ? '删除「${doomed.single.name}」？'
          : '删除 ${doomed.length} 个图层？',
      message: '轨迹和点亮的地方会一起删掉，手账会留下。同步以后，别的设备上也会删。不能撤销。'
          '${doomed.length < picked.length ? '\n\n默认图层不能删，会留着。' : ''}',
      action: '删除',
    );
    if (!ok || !mounted) return;
    await _change('删除', () async {
      for (final l in doomed) {
        await ref.read(dbProvider).deleteLayer(l.id);
      }
    });
  }

  Future<void> _merge(List<TrackLayer> picked) async {
    final activeId = ref.read(effectiveActiveLayerIdProvider);
    final into = await showDialog<TrackLayer>(
        context: context, builder: (_) => _MergeDialog(picked, activeId));
    if (into == null || !mounted) return;
    final gone = picked.where((l) => l.id != into.id).toList();
    await _change('合并', () async {
      final db = ref.read(dbProvider);
      await db.mergeLayers([for (final l in gone) l.id], into.id);
      if (gone.any((l) => l.id == activeId)) {
        await ref.read(activeLayerProvider.notifier).select(into);
      }
      // 并进一个藏着的图层，本来看得见的路会一下子全没了。
      if (!into.visible && gone.any((l) => l.visible)) {
        await db.setLayerVisible(into.id, true);
      }
    });
  }

  /// 图层里的内容要大动：挡住页面做完，再让地图、手账、到访都跟着刷新。
  Future<void> _change(String action, Future<void> Function() work) async {
    try {
      await withProgress(context, '正在$action…', (_) => work());
    } catch (e, st) {
      if (mounted) showFailure(context, action: action, error: e, stack: st);
    }
    if (!mounted) return;
    setState(_checked.clear);
    ref.read(fogRefreshProvider.notifier).state++;
    ref.read(journalRefreshProvider.notifier).state++;
    ref.read(visitsRefreshProvider.notifier).state++;
    unawaited(ref.read(visitEngineProvider).catchUp());
  }
}

/// 选并进哪一层，返回选中的那个。
class _MergeDialog extends StatefulWidget {
  const _MergeDialog(this.picked, this.activeId);
  final List<TrackLayer> picked;
  final int activeId;

  @override
  State<_MergeDialog> createState() => _MergeDialogState();
}

class _MergeDialogState extends State<_MergeDialog> {
  /// 默认图层并不走：别的设备上也都有它，勾了它就只能并进它。
  late final _fixed =
      widget.picked.where((l) => l.uuid == kDefaultLayerUuid).firstOrNull;
  late TrackLayer _into = _fixed ??
      widget.picked.where((l) => l.id == widget.activeId).firstOrNull ??
      widget.picked.first;

  @override
  Widget build(BuildContext context) => AlertDialog(
        scrollable: true,
        title: const Text('并进哪个图层？'),
        content: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            for (final l in widget.picked)
              RadioListTile<TrackLayer>(
                value: l,
                groupValue: _into,
                contentPadding: EdgeInsets.zero,
                onChanged:
                    _fixed == null ? (l) => setState(() => _into = l!) : null,
                title: Text(l.name),
              ),
            const SizedBox(height: 8),
            Text('其余的轨迹、点亮的地方和手账都归到「${_into.name}」，'
                '那几个图层就没有了。不能撤销。'
                '${_fixed == null ? '' : '\n\n默认图层不能并到别处去。'}'),
          ],
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(context).pop(),
            child: const Text('取消'),
          ),
          FilledButton(
            onPressed: () => Navigator.of(context).pop(_into),
            child: const Text('合并'),
          ),
        ],
      );
}

/// 新建或编辑一个图层，自己存好才关。返回 true 表示用户要删掉它。
class _LayerDialog extends ConsumerStatefulWidget {
  const _LayerDialog(this.layer);

  /// 为空是新建。
  final TrackLayer? layer;

  @override
  ConsumerState<_LayerDialog> createState() => _LayerDialogState();
}

class _LayerDialogState extends ConsumerState<_LayerDialog> {
  late final _name = TextEditingController(text: widget.layer?.name);
  late final _tag = TextEditingController(text: widget.layer?.tag);
  late double _opacity = widget.layer?.pathOpacity ?? 0.6;

  /// 走过的路涂什么颜色，空着就直接透出地图。
  late int? _color = widget.layer == null
      ? Colors.primaries[math.Random().nextInt(Colors.primaries.length)]
          .toARGB32()
      : widget.layer!.pathColor;
  String? _nameError;

  @override
  void dispose() {
    _name.dispose();
    _tag.dispose();
    super.dispose();
  }

  Future<void> _save() async {
    final name = _name.text.trim();
    if (name.isEmpty) {
      setState(() => _nameError = '给图层起个名字');
      return;
    }
    final tag = Value(_tag.text.trim().isEmpty ? null : _tag.text.trim());
    final db = ref.read(dbProvider);
    final layer = widget.layer;
    // 列表里认图层的色点不能空着，不上色时留原来的或者给个灰。
    if (layer == null) {
      await db.insertLayer(TrackLayersCompanion.insert(
        name: name,
        tag: tag,
        colorValue: _color ?? 0xFF90A4AE,
        createdAt: DateTime.now(),
        pathColor: Value(_color),
        pathOpacity: Value(_opacity),
      ));
    } else {
      await db.updateLayer(layer.copyWith(
        name: name,
        tag: tag,
        colorValue: _color ?? layer.colorValue,
        pathColor: Value(_color),
        pathOpacity: Value(_opacity),
      ));
    }
    if (mounted) Navigator.of(context).pop();
  }

  @override
  Widget build(BuildContext context) {
    final layer = widget.layer;
    final label = Theme.of(context).textTheme.labelLarge;
    return AlertDialog(
      // 连标题一起滚：车机的键盘占掉大半个屏，标题不让开就看不见正在填的那一格。
      scrollable: true,
      title: Text(layer == null ? '新建图层' : '编辑图层'),
      content: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          TextField(
            controller: _name,
            decoration:
                InputDecoration(labelText: '名称', errorText: _nameError),
            onChanged: (_) {
              if (_nameError != null) setState(() => _nameError = null);
            },
          ),
          TextField(
            controller: _tag,
            decoration: const InputDecoration(labelText: '标签（可选）'),
          ),
          const SizedBox(height: 16),
          Text('走过的路涂什么颜色', style: label),
          Wrap(children: [
            _swatch(null, '不涂色，直接透出地图'),
            for (final (i, c) in Colors.primaries.indexed)
              _swatch(c.toARGB32(), '颜色 ${i + 1}'),
          ]),
          const SizedBox(height: 8),
          Text('浓淡 ${(_opacity * 100).round()}%', style: label),
          Slider(
            value: _opacity,
            min: 0.1,
            divisions: 18,
            onChanged: (v) => setState(() => _opacity = v),
          ),
        ],
      ),
      actions: [
        if (layer != null && layer.uuid != kDefaultLayerUuid)
          TextButton(
            onPressed: () => Navigator.of(context).pop(true),
            style: TextButton.styleFrom(
                foregroundColor: Theme.of(context).colorScheme.error),
            child: const Text('删除'),
          ),
        TextButton(
          onPressed: () => Navigator.of(context).pop(),
          child: const Text('取消'),
        ),
        FilledButton(
          onPressed: _save,
          child: Text(layer == null ? '新建' : '保存'),
        ),
      ],
    );
  }

  Widget _swatch(int? color, String label) {
    final cs = Theme.of(context).colorScheme;
    final picked = color == _color;
    return Semantics(
      label: label,
      button: true,
      selected: picked,
      child: InkResponse(
        radius: 24,
        onTap: () => setState(() => _color = color),
        child: SizedBox.square(
          dimension: 48,
          child: Center(
            child: Container(
              width: 36,
              height: 36,
              padding: const EdgeInsets.all(5),
              decoration: BoxDecoration(
                shape: BoxShape.circle,
                border: picked
                    ? Border.all(width: 2.5, color: cs.onSurface)
                    : null,
              ),
              child: DecoratedBox(
                decoration: BoxDecoration(
                  shape: BoxShape.circle,
                  color: color == null ? cs.surface : Color(color),
                  border: color == null ? Border.all(color: cs.outline) : null,
                ),
                child: color == null
                    ? Icon(Icons.block, size: 16, color: cs.onSurfaceVariant)
                    : null,
              ),
            ),
          ),
        ),
      ),
    );
  }
}

/// 一行提示，说明列表上看不出来的操作。
class _Tip extends StatelessWidget {
  final String text;
  const _Tip(this.text);
  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final style = Theme.of(context).textTheme.bodySmall;
    return Container(
      margin: const EdgeInsets.fromLTRB(12, 10, 12, 4),
      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
      decoration: BoxDecoration(
        color: cs.surfaceContainerHighest,
        borderRadius: BorderRadius.circular(10),
      ),
      child: Row(children: [
        Icon(Icons.lightbulb_outline_rounded, size: 16, color: cs.primary),
        const SizedBox(width: 8),
        Expanded(
          child:
              Text(text, style: style?.copyWith(color: cs.onSurfaceVariant)),
        ),
      ]),
    );
  }
}
