import 'dart:async';
import 'dart:convert';
import 'dart:io' show FileSystemException;
import 'dart:typed_data';

import 'package:dio/dio.dart' show CancelToken;
import 'package:drift/drift.dart' show Value;
import 'package:flutter/foundation.dart' show compute, debugPrint;
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../app/providers.dart';
import '../../data/db/database.dart';
import '../../ui/common/format.dart' show fmtCount;
import '../sync/local_folder_storage.dart';
import '../sync/onedrive_service.dart';
import '../sync/onedrive_storage.dart';
import '../sync/onedrive_sync_engine.dart';
import '../sync/sync_storage.dart';
import '../sync/webdav_sync_storage.dart';
import 'fog_engine.dart';
import 'fog_merge.dart';
import 'fog_migration.dart';
import 'fow_compat.dart';
import 'fow_sync.dart';

/// 世界迷雾的 Sync 文件夹放在哪儿。
enum FowPlace {
  oneDrive('OneDrive'),
  webdav('WebDAV'),
  folder('这台设备的文件夹');

  const FowPlace(this.label);
  final String label;
}

/// 与世界迷雾互通的设置和上次的结果。
///
/// 记在本机，不随云同步走：每台设备登录的账号、够得着的文件夹都不一样。
class FowLink {
  const FowLink({
    required this.place,
    required this.path,
    required this.layers,
    required this.landing,
    this.auto = true,
    this.at,
    this.note = '',
    this.failed = false,
  });

  factory FowLink._parse(String json) {
    final j = jsonDecode(json) as Map<String, dynamic>;
    final at = j['at'] as int?;
    return FowLink(
      place: FowPlace.values.byName(j['place'] as String),
      path: j['path'] as String,
      layers: {for (final l in j['layers'] as List) '$l'},
      landing: j['landing'] as String,
      auto: j['auto'] as bool,
      at: at == null ? null : DateTime.fromMillisecondsSinceEpoch(at),
      note: j['note'] as String,
      failed: j['failed'] as bool,
    );
  }

  final FowPlace place;

  /// [place] 里的哪个文件夹：OneDrive 是文件夹编号，WebDAV 是服务器上的路径，本机是
  /// 绝对路径。
  final String path;

  /// 参与的图层，和从世界迷雾来的新足迹放进哪个图层，都用 uuid。
  final Set<String> layers;
  final String landing;

  /// 打开应用时自动同步。
  final bool auto;

  /// 上次同步的时间和结果。
  final DateTime? at;
  final String note;
  final bool failed;

  FowLink copyWith({bool? auto, DateTime? at, String? note, bool? failed}) =>
      FowLink(
        place: place,
        path: path,
        layers: layers,
        landing: landing,
        auto: auto ?? this.auto,
        at: at ?? this.at,
        note: note ?? this.note,
        failed: failed ?? this.failed,
      );

  String _encode() => jsonEncode({
        'place': place.name,
        'path': path,
        'layers': layers.toList(),
        'landing': landing,
        'auto': auto,
        'at': at?.millisecondsSinceEpoch,
        'note': note,
        'failed': failed,
      });
}

const _metaKey = 'fow_link';

/// 当前的互通设置；没开是 null。打开应用时那次自动同步的结果也从这里跟着变。
final fowLinkProvider = StreamProvider.autoDispose<FowLink?>((ref) {
  final db = ref.watch(dbProvider);
  return (db.select(db.localMeta)..where((m) => m.key.equals(_metaKey)))
      .watchSingleOrNull()
      .map((m) => m == null ? null : FowLink._parse(m.value));
});

/// 正在同步时对到了第几个文件；没在同步是 null。
final fowProgressProvider =
    StateProvider<({int done, int total})?>((ref) => null);

final fowLinkServiceProvider =
    Provider<FowLinkService>((ref) => FowLinkService(ref));

class FowLinkService {
  FowLinkService(this.ref);
  final Ref ref;

  /// 「世界迷雾」图层固定用这个编号，几台设备各自建的会合并成同一个。
  static const layerUuid = 'fog-of-world';

  AppDb get _db => ref.read(dbProvider);

  Future<FowLink?> load() async {
    final json = await _db.readMeta(_metaKey);
    return json == null ? null : FowLink._parse(json);
  }

  /// 换了位置就从头对一遍。
  Future<void> save(FowLink link) async {
    final old = await load();
    if (old != null && (old.place != link.place || old.path != link.path)) {
      await startOver();
    }
    await _db.writeMeta(_metaKey, link._encode());
  }

  /// 忘掉对过什么，下次从头对一遍。
  Future<void> startOver() => FowSync.forget(_db);

  /// 停用。两边已有的足迹都不动。
  Future<void> disable() async {
    await startOver();
    await _db.writeMeta(_metaKey, null);
  }

  SyncStorage _open(FowPlace place, String path) => switch (place) {
        FowPlace.oneDrive =>
          OneDriveStorage(ref.read(oneDriveServiceProvider), folderId: path),
        FowPlace.webdav =>
          WebdavSyncStorage(ref.read(webdavServiceProvider).client, root: path),
        FowPlace.folder => LocalFolderStorage(path),
      };

  /// 找到世界迷雾的 Sync 文件夹，返回它的位置；找不到就说清楚该怎么办。[near] 是用户
  /// 选的文件夹或填的路径，选到了上一层也认。
  ///
  /// 一个文件都没有的不收：多半是选错了；新版安卓还会把别的应用存的文件藏起来，看着是
  /// 空的，往里写可能盖掉它们。
  Future<String> locate(FowPlace place, {String near = ''}) async {
    final tries = switch (place) {
      FowPlace.oneDrive => [await _findInOneDrive()],
      FowPlace.webdav => _withSync(
          '/${near.split('/').map((s) => s.trim()).where((s) => s.isNotEmpty).join('/')}'),
      FowPlace.folder => _withSync(near),
    };
    var exists = false;
    for (final path in tries) {
      final SyncListing? listing;
      try {
        listing = await _open(place, path).listSyncDir('');
      } on FileSystemException {
        throw StateError('系统不让读这个文件夹，换成 OneDrive 或 WebDAV 吧');
      }
      if (listing == null) continue;
      exists = true;
      if (listing.entries
          .any((e) => !e.isDir && fowTileNameOf(e.name) != null)) {
        return path;
      }
    }
    throw StateError(!exists
        ? '没有「${tries.first}」这个文件夹，核对一下'
        : '这个文件夹里没有世界迷雾的数据。先在世界迷雾里同步一次，再确认选的是它的 '
            'Sync 文件夹'
            '${place == FowPlace.folder ? '。新版安卓会把别的应用的文件藏起来，那就换成 OneDrive 或 WebDAV' : ''}');
  }

  static List<String> _withSync(String path) => [path, '$path/Sync'];

  /// 世界迷雾的文件夹在我们自己的应用文件夹外面，要用户另外同意读写整个网盘才够得着，
  /// 所以只在用到时才去要。
  Future<String> _findInOneDrive() async {
    final od = ref.read(oneDriveServiceProvider);
    if (!await od.hasWholeDrive) await od.connect(wholeDrive: true);
    return await OneDriveStorage.findFogOfWorld(od) ??
        (throw StateError('这个 OneDrive 账号里没有世界迷雾的文件夹。'
            '先在世界迷雾里用同一个账号打开 OneDrive 同步，同步一次再回来'));
  }

  /// 「世界迷雾」图层的 uuid，没有就建一个。
  Future<String> ensureLayer() async {
    final layers = await _db.allLayers();
    if (layers.any((l) => l.uuid == layerUuid)) return layerUuid;
    // 删掉过的编号不能再用，不然下次云同步又会把它删掉。
    final deleted = await _db.tombstonedUuids('track_layers');
    final now = DateTime.now();
    final id = await _db.insertLayer(TrackLayersCompanion.insert(
      uuid: deleted.contains(layerUuid)
          ? const Value.absent()
          : const Value(layerUuid),
      name: '世界迷雾',
      colorValue: 0xFF90A4AE,
      createdAt: now,
      updatedAt: Value(now),
    ));
    return (await _db.allLayers()).firstWhere((l) => l.id == id).uuid;
  }

  CancelToken? _cancel;

  /// 停下正在跑的同步。已经对完的不用重来。
  void cancel() => _cancel?.cancel();

  /// 同步一次。进度看 [fowProgressProvider]，结果和失败的原因都记进 [FowLink.note]。
  Future<FowSyncResult> sync() async {
    final link = await load();
    if (link == null) throw StateError('还没有设置与世界迷雾互通');
    final cancel = CancelToken();
    FowSync? sync;
    try {
      final result = await ref.read(syncGateProvider).run(() async {
        final progress = ref.read(fowProgressProvider.notifier);
        progress.state = (done: 0, total: 0);
        _cancel = cancel;
        try {
          await FogMigration.ensureThin(_db);
          final ids = {
            for (final l in await _db.allLayers())
              if (l.uuid == link.landing || link.layers.contains(l.uuid))
                l.uuid: l.id,
          };
          final landing = ids[link.landing];
          if (landing == null) {
            throw StateError('放新足迹的图层已经删掉了，请到「互通设置」里重新选一个');
          }
          if (link.place == FowPlace.oneDrive &&
              !await ref.read(oneDriveServiceProvider).hasWholeDrive) {
            throw StateError('还没有读写世界迷雾文件夹的权限，请到「互通设置」里再存一次');
          }
          return await (sync = FowSync(
            db: _db,
            storage: _open(link.place, link.path),
            layers: ids.values.toList()..sort(),
            landing: landing,
            onProgress: (done, total) =>
                progress.state = (done: done, total: total),
            cancelToken: cancel,
          ))
              .run();
        } finally {
          _cancel = null;
          progress.state = null;
        }
      });
      await _note(result.summary, failed: false);
      return result;
    } catch (e, st) {
      debugPrint('[FoW] failed: $e\n$st');
      final why = syncFailure(e,
          done: sync?.done ?? 0, left: sync?.left ?? 0, cancelToken: cancel);
      await _note(why.message, failed: true);
      throw why;
    } finally {
      // 断在半路的，前面带来的也已经写进去了。
      if ((sync?.pulled ?? 0) > 0) {
        ref.read(fogRefreshProvider.notifier).state++;
      }
    }
  }

  // ─── 手工导入、导出 ─────────────────────────────────────────────────────

  /// 把 Sync.zip、快照或者散着的文件并进图层，返回说给用户听的结果。[replace] = 以它为
  /// 准，图层里多出来的迷雾去掉。
  Future<String> importFiles(List<({String name, Uint8List bytes})> files,
      {required int layerId, required bool replace}) async {
    await FogMigration.ensureThin(_db);
    final parsed = await compute(parseFowInputs, files);
    if (parsed.tiles == parsed.damaged) {
      throw StateError(parsed.tiles == 0
          ? '这里面没有世界迷雾的数据。请选它导出的 Sync.zip，或者 Sync 文件夹里的文件'
          : '里面的文件都是坏的，请重新导出一份');
    }
    if (replace && parsed.damaged > 0) {
      throw StateError('有 ${parsed.damaged} 个文件是坏的，以它为准会把那几片迷雾误删掉，'
          '请重新导出一份');
    }
    final cells = parsed.cells, fog = FogEngine(_db);
    if (parsed.fat.isNotEmpty) {
      final known = await fogCellsOfLayers(fog, [if (!replace) layerId]);
      known.addAll(cells);
      cells.addAll(
          await FogMigration.thinFor(_db, layerId, parsed.fat, known));
    }
    if (cells.isEmpty) throw StateError('这份数据里一格足迹都没有');

    final int added, removed;
    if (replace) {
      (:added, :removed) = await replaceFogLayer(_db, layerId, cells);
    } else {
      final before = (await fogCellsOfLayers(fog, [layerId])).count;
      await fog.mergeCells(cells, layerId);
      added = (await fogCellsOfLayers(fog, [layerId])).count - before;
      removed = 0;
    }
    // 地图只画看得见的图层；带来的迷雾又常常离得很远，把地图也带过去。
    await _db.setLayerVisible(layerId, true);
    ref.read(fogRefreshProvider.notifier).state++;
    ref.read(mapFocusProvider.notifier).state = FogEngine.focusOn(cells);

    return '${added == 0 ? '里面的路之前都已经点亮过' : '新点亮 ${fmtCount(added)} 格'}'
        '${removed > 0 ? '，去掉 ${fmtCount(removed)} 格' : ''}'
        '${parsed.damaged > 0 ? '。有 ${parsed.damaged} 个文件是坏的，跳过了' : ''}';
  }

  /// 看得见的图层合起来导出成世界迷雾认得的 Sync.zip。
  Future<Uint8List> exportZip() async {
    await FogMigration.ensureThin(_db);
    final layers = [
      for (final l in await _db.allLayers())
        if (l.visible) l.id,
    ];
    final bytes =
        await exportFowArchive(engine: FogEngine(_db), layerIds: layers);
    if (bytes.isEmpty) throw StateError('看得见的图层里还没有迷雾可以导出');
    return bytes;
  }

  // ───────────────────────────────────────────────────────────────────────

  /// 同步期间开关可能被拨过，所以现读现写。
  Future<void> _note(String note, {required bool failed}) async {
    final link = await load();
    if (link == null) return;
    await save(link.copyWith(note: note, failed: failed, at: DateTime.now()));
  }

  /// 打开应用时自动对一次。成不成都不打扰，结果写在「世界迷雾互通」里。
  Future<void> autoSync() async {
    final link = await load();
    if (link == null || !link.auto) return;
    final at = link.at;
    if (!link.failed &&
        at != null &&
        DateTime.now().difference(at) < const Duration(minutes: 30)) {
      return;
    }
    try {
      await sync();
    } catch (_) {
      // [sync] 已经把原因记下来了。
    }
  }
}
