import 'dart:async';
import 'dart:io';
import 'package:file_picker/file_picker.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:image_picker/image_picker.dart';
import '../../app/providers.dart';
import '../../data/db/database.dart';
import '../../services/export/track_import.dart';
import '../../services/media/exif_service.dart';
import '../common/failure.dart';
import '../common/progress.dart';
import '../journal/pick_photos.dart';

/// 把轨迹文件或照片写进图层：读出来，问放进哪个图层，写进去。
class TrackImportFlow {
  const TrackImportFlow._();

  /// 选一个轨迹文件导入。
  static Future<void> fromFile(BuildContext context, WidgetRef ref) async {
    final picked = await FilePicker.platform.pickFiles();
    final path = picked?.files.single.path;
    if (path == null || !context.mounted) return;
    if (!await fromFiles(context, ref, [File(path)]) && context.mounted) {
      _snack(context, '认不出这个文件。能导入的有 GPX、KML、KMZ 和 GeoJSON');
    }
  }

  /// 一个都认不出来就返回 false，由选文件的那头说清能导入什么。
  static Future<bool> fromFiles(
      BuildContext context, WidgetRef ref, List<File> files) async {
    final tracks = <ImportedTrack>[];
    await withProgress(context, '正在读取', (report) async {
      for (final (i, file) in files.indexed) {
        if (files.length > 1) report(i, files.length);
        try {
          tracks.add(await TrackImport.parseFile(file));
        } on FormatException catch (e) {
          debugPrint('[导入] 不是轨迹文件: $e');
        }
      }
    });
    if (tracks.isEmpty) return false;
    if (!context.mounted) return true;
    if (tracks.every((t) => t.pointCount == 0)) {
      _snack(context, '文件里没有可导入的轨迹');
      return true;
    }
    final unknown = files.length - tracks.length;
    await _chooseTargetAndIngest(context, ref, tracks,
        extraNote: unknown > 0 ? '（$unknown 个文件认不出，已跳过）' : null);
    return true;
  }

  /// 照片里带着位置的，在那里点亮一下。照片之间不连线：那不是走过的路。
  static Future<void> fromPhotos(BuildContext context, WidgetRef ref) async {
    final files = await pickPhotos(context, ImageSource.gallery, many: true);
    if (files.isEmpty || !context.mounted) return;

    final pts = await withProgress(context, '正在读取照片', (report) async {
      final found = <({double lat, double lng, DateTime? time})>[];
      for (final (i, path) in files.indexed) {
        report(i, files.length);
        final meta = await ExifService.read(path);
        if (meta.place case final at?) {
          found.add((lat: at.lat, lng: at.lng, time: meta.time));
        }
      }
      return found;
    });
    final noGps = files.length - pts.length;
    if (pts.isEmpty) {
      if (context.mounted) {
        _snack(context, '选中的 ${files.length} 张照片里都没有位置');
      }
      return;
    }
    pts.sort((a, b) => (a.time ?? DateTime(0)).compareTo(b.time ?? DateTime(0)));
    final track = TrackBuilder();
    for (final p in pts) {
      track
        ..cut()
        ..add(p.lat, p.lng, time: p.time);
    }
    if (!context.mounted) return;
    await _chooseTargetAndIngest(context, ref, [track.build('照片定位')],
        extraNote: noGps > 0 ? '（$noGps 张没有位置，已跳过）' : null);
  }

  static Future<void> _chooseTargetAndIngest(
      BuildContext context, WidgetRef ref, List<ImportedTrack> tracks,
      {String? extraNote}) async {
    final db = ref.read(dbProvider);
    final layers = await db.allLayers();
    if (!context.mounted) return;

    final name = tracks.first.name;
    final total = tracks.fold(0, (n, t) => n + t.pointCount);
    final target = await showDialog<_ImportTarget>(
      context: context,
      builder: (_) => _ImportTargetDialog(
        suggestedName: name,
        pointCount: total,
        layers: layers,
        activeLayerId: ref.read(effectiveActiveLayerIdProvider),
      ),
    );
    if (target == null || !context.mounted) return;

    // Resolve the destination layer.
    int layerId;
    if (target.existingLayerId != null) {
      layerId = target.existingLayerId!;
    } else {
      // 颜色只给列表里的色点和回放的线用。地图上不涂色，和自己录的、从世界迷雾来的一个样。
      final color = Colors
          .primaries[DateTime.now().millisecond % Colors.primaries.length];
      layerId = await db.insertLayer(TrackLayersCompanion.insert(
        name: target.newName.isEmpty ? name : target.newName,
        colorValue: color.toARGB32(),
        createdAt: DateTime.now(),
      ));
    }

    if (!context.mounted) return;
    var inserted = 0, duplicates = 0, dropped = 0, before = 0;
    Object? error;
    await withProgress(context, '正在导入', (report) async {
      try {
        for (final t in tracks) {
          final done = await TrackImport.ingest(db, t, layerId,
              onProgress: (n) => report(before + n, total));
          before += t.pointCount;
          inserted += done.inserted;
          duplicates += done.duplicates;
          dropped += done.dropped;
          if (done.focus case final f?) {
            ref.read(mapFocusProvider.notifier).state = f;
          }
        }
        await db.setLayerVisible(layerId, true);
      } catch (e) {
        error = e;
      }
    });
    ref.read(fogRefreshProvider.notifier).state++;
    // 半路出错的，前面的也已经写进去了。
    unawaited(ref.read(visitEngineProvider).catchUp());

    if (!context.mounted) return;
    if (error != null) {
      // 不给「重试」：这条路可能已经新建过图层，再走一遍会多建一个。
      showFailure(context, action: '导入', error: error);
      return;
    }
    final notes = <String>[
      if (duplicates > 0) '$duplicates 个本来就有',
      if (dropped > 0) '$dropped 个坐标不对，没有要',
    ];
    final suffix = notes.isEmpty ? '' : '（${notes.join('，')}）';
    _snack(context, '导入了 $inserted 个轨迹点$suffix${extraNote ?? ''}');
  }

  static void _snack(BuildContext context, String msg) =>
      ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(msg)));
}

/// Where an imported track should land. Exactly one of [existingLayerId] /
/// [newName] is meaningful: null id → create a layer named [newName].
class _ImportTarget {
  final int? existingLayerId;
  final String newName;
  const _ImportTarget.existing(int id)
      : existingLayerId = id,
        newName = '';
  const _ImportTarget.create(this.newName) : existingLayerId = null;
}

/// Asks the user whether to import into a brand-new layer (default, named
/// after the file) or merge into an existing one.
class _ImportTargetDialog extends StatefulWidget {
  final String suggestedName;
  final int pointCount;
  final List<TrackLayer> layers;
  final int activeLayerId;
  const _ImportTargetDialog({
    required this.suggestedName,
    required this.pointCount,
    required this.layers,
    required this.activeLayerId,
  });

  @override
  State<_ImportTargetDialog> createState() => _ImportTargetDialogState();
}

class _ImportTargetDialogState extends State<_ImportTargetDialog> {
  bool _createNew = true;
  late final TextEditingController _nameCtrl =
      TextEditingController(text: widget.suggestedName);
  late int _selectedLayerId =
      widget.layers.any((l) => l.id == widget.activeLayerId)
          ? widget.activeLayerId
          : (widget.layers.isNotEmpty ? widget.layers.first.id : 0);

  @override
  void dispose() {
    _nameCtrl.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return AlertDialog(
      title: const Text('导入轨迹'),
      content: SingleChildScrollView(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text('里面有 ${widget.pointCount} 个轨迹点',
                style: Theme.of(context).textTheme.bodySmall),
            const SizedBox(height: 12),
            RadioListTile<bool>(
              value: true,
              groupValue: _createNew,
              onChanged: (v) => setState(() => _createNew = v!),
              contentPadding: EdgeInsets.zero,
              title: const Text('新建图层'),
            ),
            if (_createNew)
              Padding(
                padding: const EdgeInsets.only(left: 16, bottom: 8),
                child: TextField(
                  controller: _nameCtrl,
                  decoration: const InputDecoration(labelText: '图层名称'),
                ),
              ),
            RadioListTile<bool>(
              value: false,
              groupValue: _createNew,
              onChanged: widget.layers.isEmpty
                  ? null
                  : (v) => setState(() => _createNew = v!),
              contentPadding: EdgeInsets.zero,
              title: const Text('导入到已有图层'),
            ),
            if (!_createNew)
              Padding(
                padding: const EdgeInsets.only(left: 16),
                child: DropdownButton<int>(
                  isExpanded: true,
                  value: _selectedLayerId,
                  items: [
                    for (final l in widget.layers)
                      DropdownMenuItem(value: l.id, child: Text(l.name)),
                  ],
                  onChanged: (v) =>
                      setState(() => _selectedLayerId = v ?? _selectedLayerId),
                ),
              ),
          ],
        ),
      ),
      actions: [
        TextButton(
            onPressed: () => Navigator.pop(context),
            child: const Text('取消')),
        FilledButton(
          onPressed: () {
            Navigator.pop(
              context,
              _createNew
                  ? _ImportTarget.create(_nameCtrl.text.trim())
                  : _ImportTarget.existing(_selectedLayerId),
            );
          },
          child: const Text('导入'),
        ),
      ],
    );
  }
}
