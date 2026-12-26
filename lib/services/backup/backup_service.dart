import 'dart:convert';
import 'dart:io' show File, FileSystemException;
import 'dart:math' show max, min;
import 'package:crypto/crypto.dart' show md5, sha256;
import 'package:drift/drift.dart';
import 'package:flutter/foundation.dart';
import 'package:path/path.dart' as p;
import 'package:shared_preferences/shared_preferences.dart';

import 'backup_credentials.dart';
import 'backup_zip.dart';
import '../../core/app_version.dart';
import '../../core/journal_content.dart';
import '../../core/prefs.dart' show PrefsStore;
import '../../core/settings_file.dart';
import '../../data/db/database.dart';
import '../fog/fog_cells.dart';
import '../fog/fog_engine.dart';
import '../fog/fog_merge.dart';
import '../fog/fog_migration.dart';
import '../fog/fow_compat.dart';
import '../leaderboard/leaderboard_model.dart';
import '../../core/geo_math.dart' show haversineMeters;
import '../leaderboard/leaderboard_service.dart';
import '../media/journal_media_store.dart';

/// (done, total, label) progress callback for export/import module steps.
typedef BackupProgress = void Function(int done, int total, String label);

/// Modular chunked zip backup. Schema v2.
///
/// Why chunked instead of one big JSON: per-tile fog (à la Fog of World),
/// per-week track points, per-peer chat let us:
///   * support incremental sync later (compare file hashes per chunk)
///   * keep individual files small enough to diff / fix by hand
///   * avoid pinning a multi-MB JSON in RAM on import
///
/// Layout (all paths are zip-internal):
/// ```
/// manifest.json                        v=3 + exportedAt + modules
/// journal/entries.jsonl                one entry per line (+updatedAt)
/// layers/layers.json                   (+id for layerId remapping, +updatedAt)
/// song_favorites/favorites.jsonl
/// track_points/<yyyy-mm-k>.jsonl       chunked by week (k-th of the month)
/// chat_messages/<peerId>.jsonl         chunked by peer
/// planner_history/<sessionId>.json
/// settings/app_settings.json           (+settings/meta.json updatedAt)
/// fow/<layerUuid>/<obfuscatedName>     NATIVE Fog of World tile files —
///                                      drop them straight into a FoW Sync
///                                      folder (and vice versa: FoW tiles
///                                      copied here import as well)
/// fog/erases.jsonl                     erase masks（迷雾增量减）
/// imghost_uploads/registry.json
/// geocode/cell_cache.json
/// geocode/learned_regions.json
/// ```
/// v2 archives carried fog as `fog/<layerId>/<x>_<y>_<zoom>.bin`, and both v2
/// and v3 used to add per-block timestamps in `fog/index.json`; import still
/// reads all of that, export no longer writes it.
///
/// 内容相同的两台设备导出的字节也必须相同：云同步靠比对内容判断要不要传。所以行按
/// 固定顺序排，时间一律写 UTC，图层编号由 uuid 算出来（见 [archiveLayerId]）。
class BackupService {
  final AppDb db;
  /// Optional — when set, the leaderboard module is auto-included on export
  /// and auto-merged on import. The user cannot opt out (it's a contract
  /// with the rest of the group sync system).
  final LeaderboardService? leaderboard;
  BackupService(this.db, {this.leaderboard});

  static const archiveVersion = 3;

  /// 备份与同步认得的模块。
  static const allModules = <String>[
    'journal',
    'layers',
    'fog_tiles',
    'song_favorites',
    'track_points',
    'visits',
    'trips',
    'chat_messages',
    'planner_history',
    'settings',
    'imghost_uploads',
    'geocode_cache',
    'learned_regions',
    'leaderboard',
    'tombstones',
  ];

  /// Modules that MUST be in every export — the UI checkbox is rendered
  /// disabled so the user can see them but can't deselect. Leaderboard is a
  /// contract with the gossip system; tombstones are what make deletes
  /// propagate (skipping them would resurrect erased data on every merge).
  static const requiredModules = <String>{'leaderboard', 'tombstones'};

  /// 存在数据库外面的（SharedPreferences、排行榜自己的文件）。它们可能单独丢掉，所以「现在
  /// 没有了」不说明是用户删的。
  static const outsideDb = <String>{
    'planner_history',
    'settings',
    'imghost_uploads',
    'geocode_cache',
    'learned_regions',
    'leaderboard',
  };

  static const moduleLabels = <String, String>{
    'journal': '旅行手账',
    'layers': '图层',
    'fog_tiles': '点亮的迷雾',
    'song_favorites': '歌曲收藏',
    'track_points': '轨迹点',
    'visits': '到访地点',
    'trips': '合并记录',
    'chat_messages': '聊天记录',
    'planner_history': 'AI 规划记录',
    'settings': '设置',
    'imghost_uploads': '图床上传记录',
    'geocode_cache': '查过的地名',
    'learned_regions': '去过的省市',
    'leaderboard': '排行榜',
    'tombstones': '删除记录',
  };

  /// Logical tables whose deletes are tombstoned + applied on import.
  static const _tombstoneTables = <String>[
    'track_points',
    'track_layers',
    'journal_entries',
    'chat_messages',
    'song_favorites',
    'places',
    'merged_trips',
  ];

  /// 清掉这台设备上的一类内容。不留删除记录：这不是要所有设备都删，下次同步还会从云端
  /// 拿回来。真要删某一篇、某一层，走各自的删除，那才会传到别的设备。
  Future<void> clearModule(String key) async {
    await _forgetSync();
    switch (key) {
      case 'journal':
        await db.delete(db.journalEntries).go();
      case 'layers':
        // 内容都归到一个新的默认图层：只删图层的话，启动时又会照着内容里的编号补回来。
        await db.resetContentToDefaultLayer();
      case 'fog_tiles':
        await db.delete(db.fogTiles).go();
        await db.delete(db.fogErases).go();
      case 'track_points':
        await db.delete(db.trackPoints).go();
      case 'visits':
        await db.delete(db.visits).go();
        await db.delete(db.places).go();
      case 'trips':
        await db.delete(db.mergedTrips).go();
      case 'chat_messages':
        await db.delete(db.chatMessages).go();
      case 'song_favorites':
        await db.delete(db.songFavorites).go();
      case 'settings':
        await (await SettingsFile.open()).reset();
      default:
        final stored = const {
          'planner_history': 'planner_history_v1',
          'imghost_uploads': 'img_host_uploads_v1',
          'geocode_cache': 'geocode_cell_cache_v1',
          'learned_regions': 'learned_regions_v1',
        }[key];
        if (stored == null) throw ArgumentError.value(key, 'key');
        await (await SharedPreferences.getInstance()).remove(stored);
    }
  }

  /// 清掉这台设备上的密码和登录。云端加了密的那份原样留着，别的设备还要用：下次同步会
  /// 重新取来、照原样传回去，而不是当成这台把密码都删了。
  Future<void> clearSecrets() async {
    await _forgetSync();
    await PrefsStore.forgetSecrets();
  }

  /// 这台丢过设置或密码（见 [SettingsFile.kLost]）的话，同步前先当作从没同步过。
  Future<void> recoverLost() async {
    final p = await SharedPreferences.getInstance();
    if (!p.containsKey(SettingsFile.kLost)) return;
    await _forgetSync();
    await p.remove(SettingsFile.kLost);
  }

  /// 忘掉所有云端的同步进度：本机的数据整个换掉、清掉之后，「上次同步过」就不成立了，
  /// 下次同步要当作头一次，从云端把内容重新并进来，而不是把本机没有的当成删掉的。
  Future<void> _forgetSync() async {
    await db.delete(db.fogSyncBases).go();
    await (db.delete(db.localMeta)
          ..where((m) =>
              m.key.like('sync_seen:%') |
              m.key.isIn([_sealedKey, _cloudSealedKey])))
        .go();
  }

  // ─── Export ─────────────────────────────────────────────────────────────

  /// 预估产物小于这个体积就不开 isolate：isolate 启动 + 拷贝入参有固定开销，
  /// 几十 KB 的小备份在主 isolate 直接编码更快（与 SyncEngine 打包分片的
  /// `_kIsolatePackThreshold` 同一思路）。
  static const int _kIsolateEncodeThreshold = 256 << 10;

  /// 导出成一个 zip 文件。轨迹一周一周地写：几年的点全攒在内存里再压缩，手机也受不了。
  Future<void> exportToFile(File file, Set<String> modules,
      {BackupProgress? onProgress, String? credentialsPassword}) async {
    final zip = ZipWriter(file.path);
    try {
      await zip.add(await exportToFiles(modules,
          trackWeeks: const {},
          credentialsPassword: credentialsPassword,
          onProgress: onProgress));
      if (modules.contains('journal')) {
        final photos = await _localPhotos();
        for (final (i, MapEntry(key: name, value: path))
            in photos.entries.indexed) {
          onProgress?.call(i, photos.length, '导出手账照片…');
          final Uint8List bytes;
          try {
            bytes = await File(path).readAsBytes();
          } on FileSystemException catch (e) {
            debugPrint('[BackupService] 照片读不出来，没带上: $e');
            continue;
          }
          await zip.add({'$_photosDir/$name': bytes}, pack: false);
        }
      }
      if (!modules.contains('track_points')) return;
      final weeks = (await trackWeekSignatures()).keys.toList()..sort();
      for (final (i, week) in weeks.indexed) {
        onProgress?.call(i, weeks.length, '导出${moduleLabels['track_points']}…');
        await zip.add(await exportToFiles({'track_points'},
            forSync: true, trackWeeks: {week}));
      }
    } finally {
      zip.close();
    }
  }

  /// 备份里放照片的文件夹。
  static const _photosDir = 'journal_media';

  /// 手账里只存在这台设备上的照片：文件名 → 在哪儿。传到图床的，手账里有地址就够了；云同步
  /// 也不带，照片太大。
  Future<Map<String, String>> _localPhotos() async {
    final out = <String, String>{};
    for (final e in await db.journalWithLocalImages()) {
      for (final src in journalImages(e.mediaPaths, e.richContent)) {
        if (isRemoteImage(src)) continue;
        if (await JournalMediaStore.find(src) case final path?) {
          out[p.basename(src)] = path;
        }
      }
    }
    return out;
  }

  /// 导出成「路径 → 内容」。[onProgress] 每个模块报一次。
  ///
  /// 各模块只在这里查库、把行转成普通 Map；真正的 jsonEncode / utf8 / FOW 瓦片
  /// 打包在 [_encodeEntries] 里做，产物够大就丢进 isolate。
  Future<Map<String, List<int>>> exportToFiles(
    Set<String> selected, {
    BackupProgress? onProgress,
    // Non-null (and non-empty) means "seal the credentials into this archive
    // under this password". Two sources: a human typing one into the backup
    // dialog, or — on the sync path — `syncCredentialsPassphrase` from the
    // settings themselves, which is how credentials roam between the user's own
    // devices without anyone typing anything per sync. Null means the archive
    // carries no credentials at all (the settings blob still has every secret
    // scrubbed). See BackupCredentials for the threat model.
    String? credentialsPassword,
    // 云同步用：不写带时间的清单，不硬塞必选模块，凭据里去掉同步口令本身。
    bool forSync = false,
    // 只导出这几周的轨迹，见 [trackWeekSignatures]；null = 全部。
    Set<String>? trackWeeks,
  }) async {
    final (specs, total) = await _collectExport(
      selected,
      onProgress: onProgress,
      credentialsPassword: credentialsPassword,
      forSync: forSync,
      trackWeeks: trackWeeks,
    );
    onProgress?.call(total, total, '序列化 JSON…');
    final out = (!kIsWeb && _estimateSpecBytes(specs) > _kIsolateEncodeThreshold)
        ? await compute(_encodeEntries, specs)
        : _encodeEntries(specs);
    onProgress?.call(total, total, '导出完成');
    return out;
  }

  /// Walk the selected modules and describe every archive entry as a
  /// not-yet-encoded spec (see [_encodeEntries] for the shape). Returns the
  /// specs in archive order plus the module count for progress reporting.
  /// Parameters are documented on [exportToFiles].
  Future<(List<List<Object?>>, int)> _collectExport(
    Set<String> selected, {
    BackupProgress? onProgress,
    String? credentialsPassword,
    bool forSync = false,
    Set<String>? trackWeeks,
  }) async {
    // Force the required modules — caller can't opt out.
    final modules = forSync ? selected : {...selected, ...requiredModules};
    if (modules.contains('fog_tiles')) await FogMigration.ensureThin(db);
    // 图层没了、里面的东西还没安置好的（上次搬到一半存储满了），先安置：图层号只在这台设备
    // 上有意义，带着它导出去，别处会放进不相干的图层。安置不了就不导。
    if (trackWeeks == null) await db.ensureLayersForContent();
    final layerIds = {
      for (final l in await db.allLayers())
        if (l.uuid.isNotEmpty) l.id: archiveLayerId(l.uuid),
    };
    final specs = <List<Object?>>[];
    final total = modules.where(allModules.contains).length;
    var done = 0;
    Future<void> step(String key) async {
      onProgress?.call(done++, total, '导出 ${moduleLabels[key] ?? key}…');
      // Let the frame pump between heavy modules so the dialog repaints.
      await Future<void>.delayed(Duration.zero);
    }

    // 这几个 add* 只登记「路径 + 种类 + 原料」，不编码 —— 编码在 _encodeEntries。
    // 登记顺序就是 zip 条目顺序，和以前逐条写 Map 的顺序一致，产物逐字节相同。
    void addJson(String path, Object obj) {
      specs.add([path, _kEntryJson, obj]);
    }

    void addText(String path, String body) {
      specs.add([path, _kEntryText, body]);
    }

    // rows 里只能有 JSON 原语（String/num/bool/null/List/Map）——它们要跨
    // isolate 发送，DateTime 之类得先在这里转成 ISO 字符串。
    void addJsonl(String path, List<Map<String, dynamic>> rows) {
      specs.add([path, _kEntryJsonl, rows]);
    }

    // Manifest first so reads can short-circuit on version mismatch.
    if (!forSync) {
      addJson('manifest.json', {
        'version': archiveVersion,
        'exportedAt': _utc(DateTime.now()),
        'appVersion': kAppVersion,
        'modules': modules.toList()..sort(),
      });
    }

    if (modules.contains('journal')) {
      await step('journal');
      final rows = await (db.select(db.journalEntries)
            ..orderBy([(r) => OrderingTerm(expression: r.time), _byUuid]))
          .get();
      debugPrint('[BackupService] export journal — ${rows.length} entries');
      addJsonl('journal/entries.jsonl', [
        for (final r in rows)
          {
            'uuid': r.uuid,
            'time': _utc(r.time),
            'lat': r.lat,
            'lng': r.lng,
            'title': r.title,
            'richContent': r.richContent,
            'mediaPaths': r.mediaPaths,
            'layerId': layerIds[r.layerId] ?? r.layerId,
            'level': r.level,
            'ownerPeerId': r.ownerPeerId,
            'updatedAt': _utcOrNull(r.updatedAt),
          }
      ]);
    }

    if (modules.contains('layers')) {
      await step('layers');
      final rows = await (db.select(db.trackLayers)
            ..orderBy([(r) => OrderingTerm(expression: r.createdAt), _byUuid]))
          .get();
      debugPrint('[BackupService] export layers — ${rows.length} layers '
          '[${rows.map((r) => '${r.id}:${r.uuid.isEmpty ? "∅" : r.uuid}:${r.name}').join(' | ')}]');
      addJson(
          'layers/layers.json',
          rows
              .map((r) => {
                    'uuid': r.uuid,
                    // journal/track rows reference layers by this number;
                    // import maps it back to the local row via the uuid.
                    'id': layerIds[r.id] ?? r.id,
                    'name': r.name,
                    'colorValue': r.colorValue,
                    'visible': r.visible,
                    'tag': r.tag,
                    'createdAt': _utc(r.createdAt),
                    // Per-layer path style (null = inherit global default).
                    'pathColor': r.pathColor,
                    'pathOpacity': r.pathOpacity,
                    'pathWidth': r.pathWidth,
                    'updatedAt': _utcOrNull(r.updatedAt),
                  })
              .toList());
      // 云同步里图层表和删除记录是两个文件，会断在中间；没见过这个图层的设备这时只看到
      // 它不在表里，里面的东西就不知道该跟去哪儿。所以去向和图层表放在一起。
      if (forSync) {
        final gone = await _tombstones(layers: true);
        if (gone.isNotEmpty) addJsonl(_goneLayers, gone);
      }
    }

    if (modules.contains('song_favorites')) {
      await step('song_favorites');
      final rows = await (db.select(db.songFavorites)
            ..orderBy([(r) => OrderingTerm(expression: r.addedAt), _byUuid]))
          .get();
      addJsonl('song_favorites/favorites.jsonl', [
        for (final r in rows)
          {
            'uuid': r.uuid,
            'songId': r.songId,
            'title': r.title,
            'artist': r.artist,
            'coverUrl': r.coverUrl,
            'source': r.source,
            'addedAt': _utc(r.addedAt),
            'lat': r.lat,
            'lng': r.lng,
          }
      ]);
    }

    if (modules.contains('track_points')) {
      await step('track_points');
      // 一周一个文件：点数会到几十万，录一段路只该牵动最近的那一小份。
      for (final week in (trackWeeks ??
              (await trackWeekSignatures()).keys.toSet())
          .toList()
        ..sort()) {
        final (from, to) = _weekRange(week);
        final rows = await (db.select(db.trackPoints)
              ..where((p) =>
                  p.time.isBiggerOrEqualValue(from) &
                  p.time.isSmallerThanValue(to))
              ..orderBy([(p) => OrderingTerm(expression: p.time), _byUuid]))
            .get();
        addJsonl('track_points/$week.jsonl', [
          for (final r in rows)
            {
              'uuid': r.uuid,
              'lat': r.lat,
              'lng': r.lng,
              'time': _utc(r.time),
              'accuracy': r.accuracy,
              'altitude': r.altitude,
              'speed': r.speed,
              // Per-point render width (null on pre-v5 rows) — without it a
              // restore would flatten manual dabs / trails to the layer
              // default.
              'width': r.width,
              'layerId': layerIds[r.layerId] ?? r.layerId,
              if (r.flags != 0) 'flags': r.flags,
            }
        ]);
      }
    }

    if (modules.contains('visits')) {
      await step('visits');
      final placeRows = await (db.select(db.places)..orderBy([_byUuid])).get();
      final visitRows = await (db.select(db.visits)
            ..orderBy([(v) => OrderingTerm(expression: v.startedAt), _byUuid]))
          .get();
      final layerUuidById = {
        for (final l in await db.allLayers()) l.id: l.uuid,
      };
      final placeUuidById = {for (final p in placeRows) p.id: p.uuid};
      // Only USER-TOUCHED visits travel (confirmed / declined / soft-deleted
      // / manually assigned). Machine-suggested rows are re-derivable from
      // the track points on every device — and their uuids never match
      // across devices, so exporting them would duplicate every stay after
      // one round trip. Same reason auto places nobody confirmed stay local
      // unless a travelling visit references them.
      final userVisits = visitRows
          .where((v) => v.status != 0 || v.deletedAt != null)
          .toList();
      final refPlaces =
          userVisits.map((v) => v.placeId).whereType<int>().toSet();
      final travelPlaces = placeRows
          .where((p) => p.source == 1 || refPlaces.contains(p.id))
          .toList();
      addJsonl('visits/places.jsonl', [
        for (final p in travelPlaces)
          {
            'uuid': p.uuid,
            'name': p.name,
            'lat': p.lat,
            'lng': p.lng,
            'radius': p.radius,
            'source': p.source,
            'country': p.country,
            'province': p.province,
            'city': p.city,
            'createdAt': _utc(p.createdAt),
            'updatedAt': _utcOrNull(p.updatedAt),
          }
      ]);
      addJsonl('visits/visits.jsonl', [
        for (final v in userVisits)
          {
            'uuid': v.uuid,
            // Cross-device references travel as UUIDs — local ids differ.
            'placeUuid': v.placeId == null ? null : placeUuidById[v.placeId],
            'layerUuid': layerUuidById[v.layerId],
            'startedAt': _utc(v.startedAt),
            'endedAt': _utc(v.endedAt),
            'lat': v.lat,
            'lng': v.lng,
            'radius': v.radius,
            'pointCount': v.pointCount,
            'bridgedSec': v.bridgedSec,
            'status': v.status,
            'confidence': v.confidence,
            'confidenceJson': v.confidenceJson,
            'detectionVersion': v.detectionVersion,
            'deletedAt': _utcOrNull(v.deletedAt),
            'createdAt': _utc(v.createdAt),
            'updatedAt': _utcOrNull(v.updatedAt),
          }
      ]);
    }

    if (modules.contains('trips')) {
      await step('trips');
      final rows = await db.allMergedTrips()
        ..sort((a, b) => a.uuid.compareTo(b.uuid));
      addJsonl('trips/trips.jsonl', [
        for (final t in rows)
          {
            'uuid': t.uuid,
            'name': t.name,
            // Already layer-UUID based (see MergedTrips docs) — safe to
            // ship verbatim.
            'segmentsJson': t.segmentsJson,
            'createdAt': _utc(t.createdAt),
            'updatedAt': _utcOrNull(t.updatedAt),
          }
      ]);
    }

    if (modules.contains('chat_messages')) {
      await step('chat_messages');
      final rows = await (db.select(db.chatMessages)
            ..orderBy([(r) => OrderingTerm(expression: r.time), _byUuid]))
          .get();
      final byFile = <String, List<Map<String, dynamic>>>{};
      for (final r in rows) {
        // 文件名只留安全的字符。洗完重名的（两个中文名都成了下划线）放进同一个文件，
        // 每行自己带着 peerId；各写各的话后一个会把前一个盖掉。
        final file = r.peerId.isEmpty
            ? '_unknown'
            : r.peerId.replaceAll(RegExp(r'[^A-Za-z0-9_-]'), '_');
        (byFile[file] ??= []).add({
          'uuid': r.uuid,
          'peerId': r.peerId,
          'author': r.author,
          'content': r.content,
          'time': _utc(r.time),
          'outbound': r.outbound,
        });
      }
      for (final entry in byFile.entries) {
        addJsonl('chat_messages/${entry.key}.jsonl', entry.value);
      }
    }

    if (modules.contains('planner_history')) {
      await step('planner_history');
      final prefs = await SharedPreferences.getInstance();
      final raw = prefs.getString('planner_history_v1');
      if (raw != null) {
        final list = (jsonDecode(raw) as List).cast<Map<String, dynamic>>();
        // 与 PlannerHistory 自己清理的期限一致：每台设备清理的时机不同，带上过期的
        // 只会让它们在设备之间传来传去。
        final cutoff = DateTime.now().subtract(const Duration(days: 30));
        for (final session in list) {
          final at = DateTime.tryParse('${session['updatedAt']}');
          if (at != null && at.isBefore(cutoff)) continue;
          final id = (session['id']?.toString() ?? '_').replaceAll(
              RegExp(r'[^A-Za-z0-9_-]'), '_');
          addJson('planner_history/$id.json', session);
        }
      }
    }

    if (modules.contains('settings')) {
      await step('settings');
      final file = await SettingsFile.open();
      final settings = file.archive(sync: forSync);
      if (settings != null) {
        addText('settings/app_settings.json',
            _sortedJson(jsonEncode(settings.values)));
        addJson('settings/meta.json', settings.meta);
        // 备份会放到网盘上、发给别人，密码另外用口令加密带上；没有口令就干脆没有这个
        // 文件，免得导入时白问一遍。
        final sealed = await _sealed(file, credentialsPassword ?? '',
            forSync: forSync);
        if (sealed != null) addText(BackupCredentials.fileName, sealed);
      }
    }

    if (modules.contains('fog_tiles')) {
      await step('fog_tiles');
      // NATIVE Fog of World layout: fow/<layerUuid>/<obfuscatedTileName>,
      // one FoW tile file per 128×128-block tile per layer. The files are
      // byte-compatible with FoW's own Sync folder — copy them there to
      // hand this data to Fog of World, or drop FoW's files in here to
      // bring them in.
      for (final l in await db.allLayers()) {
        if (l.uuid.isEmpty) continue;
        final tiles = <int, Map<int, Uint8List>>{};
        for (final r
            in await db.fogTilesForLayers([l.id], FogEngine.tileZoom)) {
          (tiles[fogTileOf(r.tileX, r.tileY)] ??=
              {})[(r.tileY % 128) * 128 + (r.tileX % 128)] = r.bitmap;
        }
        for (final id in tiles.keys.toList()..sort()) {
          specs.add([
            'fow/${l.uuid}/${tileIdToFilename(id)}',
            _kEntryFowTile,
            <Object>[id % 512, id ~/ 512, tiles[id]!],
          ]);
        }
      }
      // Erase masks（迷雾增量减）: which pixels the eraser swept, and when.
      // Import unions bitmaps and then applies these to copies that predate
      // the erase — without them a union merge would resurrect every erase.
      final erases = encodeFogErases(await localFogErases(db));
      if (erases.isNotEmpty) addText(kFogErasesPath, erases);
    }

    if (modules.contains('imghost_uploads')) {
      await step('imghost_uploads');
      final raw = (await SharedPreferences.getInstance())
          .getString('img_host_uploads_v1');
      if (raw != null) {
        addText('imghost_uploads/registry.json',
            _sortedJson(jsonEncode(await _portableUploads(jsonDecode(raw)))));
      }
    }

    for (final (module, path, key) in _geoCaches) {
      if (!modules.contains(module)) continue;
      await step(module);
      final raw = (await SharedPreferences.getInstance()).getString(key);
      if (raw != null) addText(path, _sortedJson(raw));
    }

    if (modules.contains('tombstones')) {
      await step('tombstones');
      final rows = await _tombstones();
      if (rows.isNotEmpty) addJsonl('tombstones/tombstones.jsonl', rows);
    }

    if (modules.contains('leaderboard') && leaderboard != null) {
      await step('leaderboard');
      // 应用刚打开时榜单可能还没从文件里读出来，不等的话会备份成空的。
      await leaderboard!.load();
      // One line per entry — same on-wire shape as the P2P gossip path,
      // so importing a backup is just "merge a batch from your past self".
      addJsonl(
          'leaderboard/entries.jsonl',
          leaderboard!.toExportList()
            ..sort((a, b) => '${a['peerId']}'.compareTo('${b['peerId']}')));
    }

    return (specs, total);
  }

  /// 云同步时跟着图层表走的那份图层删除记录。
  static const _goneLayers = 'layers/gone.jsonl';

  /// 删除记录，[layers] = 只要图层的。放了很久的先清掉：每台设备早都同步过了，不清的话
  /// 文件会一直变大。
  Future<List<Map<String, dynamic>>> _tombstones({bool layers = false}) async {
    await db.gcTombstones();
    final rows = await (db.select(db.tombstones)
          ..orderBy([(t) => OrderingTerm(expression: t.tbl), _byUuid]))
        .get();
    return [
      for (final t in rows)
        if (!layers || t.tbl == 'track_layers')
          {
            'tbl': t.tbl,
            'uuid': t.uuid,
            'deletedAt': _utc(t.deletedAt),
          }
    ];
  }

  /// 轨迹按 UTC 的「某月第几周」归档，如 `2026-12-4`。返回每一周的记号：与上次相同就说明
  /// 这一周的点没有增删、没有换图层，不用重新导出就知道没变。
  Future<Map<String, String>> trackWeekSignatures() async {
    final layerIds = {
      for (final l in await db.allLayers()) '${l.id}': archiveLayerId(l.uuid),
    };
    final rows = await db
        .customSelect("SELECT strftime('%Y-%m-', time, 'unixepoch') || "
            "((strftime('%d', time, 'unixepoch') - 1) / 7 + 1) AS week, "
            'COUNT(*) AS n, SUM(id) AS i, SUM(id * layer_id % 1000003) AS l, '
            'GROUP_CONCAT(DISTINCT layer_id) AS layers '
            'FROM track_points GROUP BY 1')
        .get();
    return {
      for (final r in rows)
        if (r.readNullable<String>('week') case final week?)
          week: [
            r.read<int>('n'),
            r.read<int>('i'),
            r.read<int>('l'),
            for (final id in r.read<String>('layers').split(',')..sort())
              layerIds[id] ?? id,
          ].join('.'),
    };
  }

  static (DateTime, DateTime) _weekRange(String week) {
    final [y, m, k] = week.split('-').map(int.parse).toList();
    return (
      DateTime.utc(y, m, k * 7 - 6),
      k == 5 ? DateTime.utc(y, m + 1) : DateTime.utc(y, m, k * 7 + 1),
    );
  }

  static OrderingTerm _byUuid(dynamic table) =>
      OrderingTerm(expression: table.uuid as Expression<String>);

  static String _utc(DateTime t) => t.toUtc().toIso8601String();
  static String? _utcOrNull(DateTime? t) => t == null ? null : _utc(t);

  /// 存在偏好里的两份地理缓存：模块、归档路径、偏好键。
  static const _geoCaches = [
    ('geocode_cache', 'geocode/cell_cache.json', 'geocode_cell_cache_v1'),
    ('learned_regions', 'geocode/learned_regions.json', 'learned_regions_v1'),
  ];

  /// 图床记录换成别的设备也看得懂的样子：只带已经传好的（没传好的原图只在这台设备上），
  /// 手账用 uuid 指认 —— 本机的自增 id 在别的设备上是另一篇手账，删它时会误删这边的图。
  Future<Object?> _portableUploads(Object? registry) async {
    if (registry is! Map<String, dynamic>) return registry;
    final uuids = {
      for (final j in await (db.selectOnly(db.journalEntries)
            ..addColumns([db.journalEntries.id, db.journalEntries.uuid]))
          .get())
        j.read(db.journalEntries.id): j.read(db.journalEntries.uuid),
    };
    return {
      for (final MapEntry(:key, :value) in registry.entries)
        if (value is! Map)
          key: value
        else if (value['status'] == 'done')
          key: {
            ...value,
            'journalId': 0,
            'journalUuid': uuids[value['journalId']] ?? value['journalUuid'],
          },
    };
  }

  /// [_portableUploads] 的反向。旧归档没有 uuid，编号只能照抄。
  Future<Object?> _localUploads(Object? registry) async {
    if (registry is! Map<String, dynamic>) return registry;
    final ids = {
      for (final j in await (db.selectOnly(db.journalEntries)
            ..addColumns([db.journalEntries.id, db.journalEntries.uuid]))
          .get())
        j.read(db.journalEntries.uuid): j.read(db.journalEntries.id),
    };
    return {
      for (final MapEntry(:key, :value) in registry.entries)
        key: value is Map && value['journalUuid'] != null
            ? {...value, 'journalId': ids[value['journalUuid']] ?? 0}
            : value,
    };
  }

  /// 自己上次封好的，和云端现在那份：`内容的记号|密文`，记号空着是还打不开。
  static const _sealedKey = 'sync_credentials';
  static const _cloudSealedKey = 'sync_credentials_cloud';

  /// 口令忘了、用户说不要了的那份密文。
  static const _abandonedKey = 'sync_credentials_abandoned';

  /// 云端那份密文打不开也不要了：下次同步用这台设备的口令和密码重新封一份换上去。
  Future<void> abandonCloudSecrets() async {
    final there = await db.readMeta(_cloudSealedKey);
    if (there == null) return;
    await db.writeMeta(
        _abandonedKey, there.substring(there.indexOf('|') + 1));
    await db.writeMeta(_cloudSealedKey, null);
  }

  /// 加密好的密码，没有可带的返回 null。
  Future<String?> _sealed(SettingsFile file, String password,
      {required bool forSync}) async {
    if (forSync) {
      // 云端那份这台设备还打不开（没填口令，或者填得不对）：原样传回去，不能拿自己手里
      // 这几个把它盖掉。
      final there = await db.readMeta(_cloudSealedKey);
      if (there != null && there.startsWith('|')) return there.substring(1);
    }
    if (password.isEmpty) return null;
    final creds = await PrefsStore.secrets();
    if (forSync) {
      // 用口令加密口令自己没有意义：有口令的设备不缺它，没有的打不开。
      creds.remove('syncCredentialsPassphrase');
      // 云端写着的可能是别的设备连云端用的地址，这台的密码和它配不上就别带。
      final mine = file.read(), there = file.archive(sync: true)!.values;
      for (final link in kCloudLinks) {
        if (link.difference(kVaultSecretKeys).any(
            (k) => !sameSetting(mine[k] ?? '', there[k] ?? ''))) {
          creds.removeWhere((k, _) => link.contains(k));
        }
      }
    }
    if (creds.isEmpty) return null;
    creds[SettingsFile.kTimes] = file.timesOf(creds.keys, sync: forSync);
    return forSync
        ? await _sealOnce(creds, password)
        : await BackupCredentials.seal(creds, password);
  }

  /// OneDrive 的登录令牌每次刷新都会换一个，不算凭据变了。
  static String _credentialPrint(Map<String, dynamic> creds, String password) {
    final stable = {...creds}..remove('oneDriveRefreshToken');
    return '${sha256.convert(utf8.encode(_sortedJson(jsonEncode([
          password,
          stable
        ]))))}';
  }

  /// 加密带随机盐，同样的内容每次封出来都不一样。云端那份内容相同就用它的，没变过就沿用
  /// 自己上次封好的；否则每次同步都要白算一秒多，两台设备还会来回重传。
  Future<String> _sealOnce(Map<String, dynamic> creds, String password) async {
    final print = '${_credentialPrint(creds, password)}|';
    for (final key in [_cloudSealedKey, _sealedKey]) {
      final saved = await db.readMeta(key);
      if (saved != null && saved.startsWith(print)) {
        return saved.substring(print.length);
      }
    }
    final sealed = await BackupCredentials.seal(creds, password);
    await db.writeMeta(_sealedKey, '$print$sealed');
    return sealed;
  }

  /// Does an export of [modules] have any credential worth sealing?
  ///
  /// The UI asks this before prompting for a password: prompting when the answer
  /// is no would promise something that cannot happen (no `settings` module → no
  /// credentials member at all) or protect nothing (no credentials configured).
  Future<bool> hasCredentialsToSeal(Set<String> modules) async =>
      modules.contains('settings') && await PrefsStore.hasSecrets();

  /// 这些内容是不是本应用的备份。
  static bool isBackup(Iterable<String> paths) =>
      paths.any((path) => path == 'manifest.json') ||
      modulesIn(paths).isNotEmpty;

  /// 备份里有哪几类内容，按 [allModules] 的顺序。
  static List<String> modulesIn(Iterable<String> paths) {
    final found = {
      for (final path in paths)
        switch (path.split('/')) {
          ['geocode', 'cell_cache.json'] => 'geocode_cache',
          ['geocode', 'learned_regions.json'] => 'learned_regions',
          ['fow' || 'fog', _, ...] => 'fog_tiles',
          [final folder, _, ...] => folder,
          _ => '',
        },
    };
    return [for (final m in allModules) if (found.contains(m)) m];
  }

  // ─── Import ─────────────────────────────────────────────────────────────

  /// 把一份备份并进来：路径 → 内容。挑来的 zip 用 [ZipEntries] 打开，内容用到时才解压；
  /// 云同步拆开的分包直接给。
  Future<ImportSummary> importFromFiles(
    Map<String, List<int>> files, {
    required Set<String> modules,
    bool clearBeforeImport = false,
    bool restore = false,
    // 云同步分批送来的几份：没有清单、缺这缺那都正常。
    bool forSync = false,
    BackupProgress? onProgress,
    // Password for `settings/credentials.enc`, when the archive has one. Null
    // (or wrong) leaves the local credentials untouched.
    String? credentialsPassword,
  }) async {
    modules = {...modules, ...requiredModules};
    final summary = ImportSummary();
    if (modules.contains('fog_tiles')) await FogMigration.ensureThin(db);
    if (clearBeforeImport) await _forgetSync();

    // 压缩包里坏了一份，只丢那一份，别的照样导入。
    List<int>? readPart(String path) {
      try {
        return files[path];
      } catch (e) {
        debugPrint('[BackupService] $path 读不出来: $e');
        return null;
      }
    }

    // Manifest is informational — we don't hard-fail on version mismatch
    // since the layout is forward-compatible (extra files are ignored).
    final manifestBytes = readPart('manifest.json');
    DateTime? exportedAt;
    if (manifestBytes == null && !forSync) {
      if (!isBackup(files.keys)) throw StateError('这不是本应用导出的备份');
      debugPrint('[BackupService] no manifest — continuing');
    } else if (manifestBytes != null) {
      final manifest =
          jsonDecode(utf8.decode(manifestBytes)) as Map<String, dynamic>;
      exportedAt = DateTime.tryParse('${manifest['exportedAt']}');
      final v = manifest['version'] as int? ?? 1;
      if (v > archiveVersion) {
        debugPrint('[BackupService] importing newer archive version $v '
            '(supported: $archiveVersion) — extra fields will be skipped');
      }
    }

    String? readText(String path) {
      final b = files[path];
      return b == null ? null : utf8.decode(b);
    }

    List<String> pathsUnder(String prefix) =>
        [for (final path in files.keys) if (path.startsWith(prefix)) path];

    final totalModules = modules.where(allModules.contains).length;
    var doneModules = 0;
    // 删除记录和图层表写不进这台设备：别的放进来会认错图层、把删掉的又带回来，都不导了。
    Object? blocked;
    Future<void> wrap(String key, Future<void> Function() body) async {
      if (!modules.contains(key)) return;
      if (blocked != null) {
        summary.errors[key] = '$blocked';
        summary.failed.add(key);
        return;
      }
      onProgress?.call(
          doneModules++, totalModules, '导入 ${moduleLabels[key] ?? key}…');
      // Let the frame pump between heavy modules so the dialog repaints.
      await Future<void>.delayed(Duration.zero);
      try {
        // 「先清空」的，清掉和写入要一起成一起败：写到一半断电、空间不够，本机的还在。
        await (clearBeforeImport ? db.transaction(body) : body());
      } catch (e, st) {
        debugPrint('[BackupService] import "$key" failed: $e\n$st');
        summary.errors[key] = e.toString();
        summary.failed.add(key);
        if (const {'tombstones', 'layers'}.contains(key) && !_isBadRow(e)) {
          blocked = e;
        }
      }
    }

    // ── Helper: load existing UUIDs for a table so we can skip dupes ──
    // Without this, importing the same archive twice (or merging two
    // device backups that share history) would double everything because
    // autoincrement IDs differ across devices.
    // 读不出来就让这一类失败：当成一个都没有，整份会再写一遍。
    Future<Set<String>> existingUuids(String tableName) async {
      final rows = await db.customSelect('SELECT uuid FROM $tableName').get();
      return {for (final r in rows) r.read<String>('uuid')};
    }

    /// [points] 那段时间里，这台设备上已经有的点。整张表的编号都读进来的话，一百万个点
    /// 要占七八百兆，系统会直接把应用关掉。
    Future<Set<String>> pointsAround(List<TrackPointsCompanion> points,
        {required bool timeless}) async {
      final times = [for (final p in points) p.time.value];
      // 旧版写的时间没带时区，在别的时区导入过的会差上几个小时，所以前后多看两天。时间
      // 坏了的，上次导入时记成了当时，得从头找。
      const slack = Duration(days: 2);
      final from = timeless
          ? DateTime.utc(0)
          : times.reduce((a, b) => a.isBefore(b) ? a : b).subtract(slack);
      final to = times.reduce((a, b) => a.isAfter(b) ? a : b).add(slack);
      final rows = await db.customSelect(
          'SELECT uuid FROM track_points WHERE time BETWEEN ? AND ?',
          variables: [Variable(from), Variable(to)]).get();
      return {for (final r in rows) r.read<String>('uuid')};
    }

    Future<int> journalCount() async {
      final r = await db
          .customSelect('SELECT COUNT(*) AS c FROM journal_entries')
          .getSingle();
      return r.read<int>('c');
    }

    // ── Tombstones FIRST（增量减）──────────────────────────────────────────
    // Merge deletion markers arriving with the archive, apply them locally,
    // and build per-table skip sets — otherwise every merge would resurrect
    // rows the user deleted (the cloud copy still carries them and the
    // UUID-dedup below would treat them as "new").
    final tombstoned = <String, Set<String>>{};
    // uuids the ARCHIVE itself carries a tombstone for — deletions captured in
    // this snapshot. In restore mode ONLY these apply; a LOCAL-only tombstone
    // (a delete made AFTER this snapshot) must not block the snapshot from
    // bringing its row back. See the skip-set selection below.
    final archiveTombs = <String, Set<String>>{};
    await wrap('tombstones', () async {
      final incoming = <TombstonesCompanion>[];
      for (final line in [
        for (final path in const ['tombstones/tombstones.jsonl', _goneLayers])
          ...?readText(path)?.split('\n'),
      ]) {
        if (line.trim().isEmpty) continue;
        try {
          final r = jsonDecode(line) as Map<String, dynamic>;
          final tbl = r['tbl']?.toString() ?? '';
          final uuid = r['uuid']?.toString() ?? '';
          if (uuid.isEmpty ||
              !_tombstoneTables.contains(tbl) && tbl != 'planner_history') {
            continue;
          }
          (archiveTombs[tbl] ??= <String>{}).add(uuid);
          incoming.add(TombstonesCompanion.insert(
            tbl: tbl,
            uuid: uuid,
            deletedAt:
                DateTime.tryParse(r['deletedAt']?.toString() ?? '') ??
                    DateTime.now(),
          ));
        } catch (_) {}
      }
      await db.mergeTombstones(incoming);
    });
    try {
      var applied = 0;
      for (final tbl in _tombstoneTables) {
        // SYNC (default): every local tombstone suppresses + deletes — a delete
        // must survive pulling the still-present cloud copy (test:
        // "local tombstone must block resurrection from old cloud").
        // RESTORE: only the tombstones the ARCHIVE carries apply; a local-only
        // delete made after this snapshot must NOT block the snapshot from
        // restoring its row — that was the "删除后再导入没恢复" report, and it
        // hit EVERY tombstoned module (journal / tracks / layers / chat /
        // songs) identically, so fixing it here fixes them all at once.
        final set = restore
            ? (archiveTombs[tbl] ?? const <String>{})
            : await db.tombstonedUuids(tbl);
        tombstoned[tbl] = set;
        if (set.isEmpty) continue;
        const chunk = 400;
        final list = set.toList();
        for (var i = 0; i < list.length; i += chunk) {
          final part = list.sublist(
              i, (i + chunk > list.length) ? list.length : i + chunk);
          final qs = List.filled(part.length, '?').join(',');
          applied += await db.customUpdate(
            'DELETE FROM $tbl WHERE uuid IN ($qs)',
            variables: [for (final u in part) Variable.withString(u)],
            updateKind: UpdateKind.delete,
          );
        }
      }
      if (applied > 0) {
        debugPrint('[BackupService] tombstones removed $applied local rows');
      }
    } catch (e) {
      summary.errors['tombstones'] = e.toString();
      summary.failed.add('tombstones');
    }

    // ── Layer-id remapping ────────────────────────────────────────────────
    // journal/track/fog rows reference layers by LOCAL autoincrement id,
    // which differs across devices. The archive's layers.json carries each
    // layer's (id, uuid); rows remap archive-id → uuid → local-id. 云同步分批
    // 送来的几份里不一定有 layers.json，那时编号本身就能认出图层（见
    // [archiveLayerId]）。Archives predating the 'id' field fall back to the
    // raw number (old behaviour).
    final archiveLayerUuidById = <int, String>{};
    final rawLayers = readText('layers/layers.json');
    if (rawLayers != null) {
      try {
        for (final r in (jsonDecode(rawLayers) as List).cast<Map>()) {
          final id = (r['id'] as num?)?.toInt();
          final uuid = r['uuid']?.toString() ?? '';
          if (id != null && uuid.isNotEmpty) archiveLayerUuidById[id] = uuid;
        }
      } catch (_) {}
    }
    // archive layer id → the LOCAL id it resolved to. Filled in by the layer
    // merge below for EVERY archive layer, INCLUDING the ones the same-name
    // collapse folds away. Content (tracks/journal/fog) referencing a
    // folded-away archive id follows it here to the surviving layer, instead of
    // being orphaned onto a non-existent id — which the self-heal then
    // re-materialised as a phantom "图层 N" (the duplicate-layer + lost-track bug).
    final archiveIdToLocalId = <int, int>{};
    // Live layer snapshot for remap's fallback, refreshed right after the layer
    // merge (the only step that inserts layers before content import).
    var liveLayerIds = <int>{};
    var layerIdByNumber = <int, int>{};
    int? defaultLayerFallback;
    Future<void> refreshLayerState() async {
      final ls = await db.allLayers();
      liveLayerIds = ls.map((l) => l.id).toSet();
      layerIdByNumber = {
        for (final l in ls)
          if (l.uuid.isNotEmpty) archiveLayerId(l.uuid): l.id,
      };
      defaultLayerFallback = ls.isEmpty
          ? null
          : ls
              .firstWhere((l) => l.uuid == kDefaultLayerUuid,
                  orElse: () => ls.reduce((a, b) => a.id < b.id ? a : b))
              .id;
    }

    Future<Map<String, int>> localLayerIdsByUuid() async => {
          for (final l in await db.allLayers())
            if (l.uuid.isNotEmpty) l.uuid: l.id,
        };
    // Resolves an ARCHIVE layer id to a REAL local layer id. Order: exact uuid
    // match → the merge's recorded mapping (collapse / name-match / insert) →
    // the uuid-derived number → the raw id IFF it is itself a live local layer
    // → the default layer. It
    // NEVER returns an id with no backing row, so ensureLayersForContent stops
    // fabricating phantom layers for imported content.
    int remapLayerId(int archiveId, Map<String, int> localByUuid) {
      final uuid = archiveLayerUuidById[archiveId];
      if (uuid != null) {
        final local = localByUuid[uuid];
        if (local != null) return local;
      }
      final mapped = archiveIdToLocalId[archiveId];
      if (mapped != null) return mapped;
      final known = layerIdByNumber[archiveId];
      if (known != null) return known;
      if (liveLayerIds.contains(archiveId)) return archiveId;
      return defaultLayerFallback ?? archiveId;
    }

    // Layers first so journal rows can reference layerIds.
    await wrap('layers', () async {
      final raw = rawLayers;
      if (raw == null) return;
      final list = (jsonDecode(raw) as List).cast<Map>();
      // Only wipe when there's actually replacement data. Clearing to import
      // an EMPTY layer list leaves the app with zero layers → a blank map
      // (everything renders per-layer). The self-heal at import-end would
      // recover it, but never destroying in the first place is cleaner.
      if (clearBeforeImport && list.isNotEmpty) {
        await db.delete(db.trackLayers).go();
      }
      final tombs = tombstoned['track_layers'] ?? const <String>{};
      // uuid → existing row, so known uuids can take LWW UPDATES (imports
      // used to skip any known uuid, so edits never propagated).
      final localLayers = await db.allLayers();
      final existing = {
        for (final l in localLayers)
          if (l.uuid.isNotEmpty) l.uuid: l,
      };
      // name → local rows, for the NAME-FALLBACK match below. Devices whose
      // "默认图层" was minted with different (or empty) uuids historically
      // would otherwise never match by uuid → a fresh copy inserted on every
      // single pull (unbounded duplication — the exact "同步前一个图层，拉完
      // 一堆重复" report). Matching by name reunites them and re-stamps the
      // local uuid to the incoming one so future pulls match by uuid.
      final byName = <String, List<TrackLayer>>{};
      for (final l in localLayers) {
        (byName[l.name.trim()] ??= []).add(l);
      }
      // 归档里有自己那一行的，按 uuid 认，不能被另一个同名的抢走。
      final carried = {for (final r in list) r['uuid']?.toString()};
      final claimed = <int>{}; // local ids already matched this import
      // Name → the surviving LOCAL id for it this import. Lets a cloud that
      // itself carries duplicate same-named layers (e.g. 11 copies of 默认图层
      // from an old churn) collapse the 2nd..Nth onto the first instead of
      // inserting fresh duplicates — AND records which local row a folded-away
      // layer maps to, so content pointing at its archive id follows it there.
      final nameToLocalId = <String, int>{};
      debugPrint('[BackupService] layers import — incoming=${list.length} '
          'localBefore=${localLayers.length} '
          'localUuids=[${localLayers.map((l) => '${l.id}:${l.uuid.isEmpty ? "∅" : l.uuid}').join(',')}]');
      var skipped = 0, updated = 0, nameMatched = 0, inserted = 0, bad = 0;
      var collapsed = 0; // cloud-side duplicate same-named layers folded away

      Future<void> lwwUpdate(TrackLayer local, Map r, DateTime? incomingTs,
          {String? convergeUuid}) async {
        final localTs = local.updatedAt;
        // 占位的那份什么都不知道：真的随时能换掉它，它不能换掉真的。
        final newer = incomingTs?.millisecondsSinceEpoch != 0 &&
            (localTs == AppDb.notSynced ||
                incomingTs != null &&
                    (localTs == null || incomingTs.isAfter(localTs)));
        // 默认图层每台设备各建各的，时间不一样；统一成最早的，内容才对得上。
        final born = DateTime.tryParse(r['createdAt']?.toString() ?? '');
        final older = born != null && born.isBefore(local.createdAt);
        // Even when the incoming copy is older we still converge the uuid, so
        // the divergent identities stop spawning duplicates on later pulls.
        if (!newer && !older && convergeUuid == null) {
          skipped++;
          return;
        }
        await (db.update(db.trackLayers)..where((l) => l.id.equals(local.id)))
            .write(TrackLayersCompanion(
          uuid: convergeUuid == null ? const Value.absent() : Value(convergeUuid),
          name: newer ? Value(r['name']?.toString() ?? local.name) : const Value.absent(),
          colorValue: newer
              ? Value((r['colorValue'] as num?)?.toInt() ?? local.colorValue)
              : const Value.absent(),
          visible: newer ? Value(r['visible'] == true) : const Value.absent(),
          tag: newer ? Value(r['tag']?.toString()) : const Value.absent(),
          pathColor: newer ? Value((r['pathColor'] as num?)?.toInt()) : const Value.absent(),
          pathOpacity: newer ? Value((r['pathOpacity'] as num?)?.toDouble()) : const Value.absent(),
          pathWidth: newer ? Value((r['pathWidth'] as num?)?.toDouble()) : const Value.absent(),
          createdAt: older ? Value(born) : const Value.absent(),
          updatedAt: newer ? Value(incomingTs) : const Value.absent(),
        ));
        if (convergeUuid != null && local.uuid.isNotEmpty) {
          await db.layerRenumbered(local.uuid, convergeUuid);
        }
        if (newer) {
          updated++;
        } else if (convergeUuid == null) {
          skipped++;
        }
      }

      for (final r in list) {
        // Row-level fault tolerance: one corrupt row must not abort the
        // whole module (it used to kill every row after it).
        try {
          final uuid = r['uuid']?.toString() ?? '';
          final name = (r['name']?.toString() ?? '').trim();
          final archiveId = (r['id'] as num?)?.toInt();
          final incomingTs =
              DateTime.tryParse(r['updatedAt']?.toString() ?? '');
          // Record which local layer this archive layer resolved to, so
          // remapLayerId can follow content off a folded-away id to the survivor.
          void mapArchive(int localId) {
            if (archiveId != null) archiveIdToLocalId[archiveId] = localId;
            if (name.isNotEmpty) nameToLocalId[name] = localId;
          }
          if (uuid.isNotEmpty && tombs.contains(uuid)) {
            skipped++;
            continue;
          }
          // 1) uuid match — the fast, exact path.
          final local = uuid.isEmpty ? null : existing[uuid];
          if (local != null) {
            claimed.add(local.id);
            mapArchive(local.id);
            await lwwUpdate(local, r, incomingTs);
            continue;
          }
          // 「默认图层」每台设备各建各的，旧版本还攒下过一堆，同名的就是同一个。别的图层同名
          // 却各有各的编号，是用户建的两个（比如导入了两份同名的轨迹），不能合成一个。
          final alias = uuid.isEmpty || name == '默认图层';
          // 2) name-fallback — reunite divergent-uuid copies of the same
          //    logical layer instead of inserting a duplicate. Only when
          //    exactly ONE unclaimed local layer carries that name, so we
          //    never merge two genuinely distinct same-named layers.
          final sameName = (byName[name] ?? const <TrackLayer>[])
              .where((l) =>
                  !claimed.contains(l.id) &&
                  (alias || !carried.contains(l.uuid)))
              .toList();
          if (name.isNotEmpty && sameName.length == 1) {
            final match = sameName.first;
            claimed.add(match.id);
            mapArchive(match.id);
            await lwwUpdate(match, r, incomingTs,
                convergeUuid: uuid.isEmpty ? null : uuid);
            nameMatched++;
            continue;
          }
          // 2b) incoming-incoming collapse — the cloud itself carries several
          //     layers with this name (old churn). We already settled a local
          //     row for it this import; fold the 2nd..Nth away rather than
          //     re-inserting the duplication we're trying to cure — and map
          //     this archive id onto the survivor so its content isn't orphaned.
          if (alias && name.isNotEmpty && nameToLocalId.containsKey(name)) {
            if (archiveId != null) {
              archiveIdToLocalId[archiveId] = nameToLocalId[name]!;
            }
            collapsed++;
            continue;
          }
          // 3) genuinely new layer.
          final newLocalId = await db.into(db.trackLayers).insert(
                TrackLayersCompanion.insert(
                  uuid: Value(uuid),
                  name: r['name']?.toString() ?? '',
                  colorValue:
                      (r['colorValue'] as num?)?.toInt() ?? 0xFF00BCD4,
                  visible: Value(r['visible'] == true),
                  tag: Value(r['tag']?.toString()),
                  createdAt:
                      DateTime.tryParse(r['createdAt']?.toString() ?? '') ??
                          DateTime.now(),
                  // Per-layer style (older backups omit these → stay null).
                  pathColor: Value((r['pathColor'] as num?)?.toInt()),
                  pathOpacity:
                      Value((r['pathOpacity'] as num?)?.toDouble()),
                  pathWidth: Value((r['pathWidth'] as num?)?.toDouble()),
                  updatedAt: Value(incomingTs),
                ),
              );
          mapArchive(newLocalId);
          inserted++;
        } catch (e) {
          if (!_isBadRow(e)) rethrow;
          bad++;
          debugPrint('[BackupService] layers row skipped: $e');
        }
      }
      if (updated + inserted > 0) {
        summary.imported['layers'] = updated + inserted;
      }
      if (skipped > 0) summary.skipped['layers'] = skipped;
      if (bad > 0) summary.errors['layers'] = '$bad 行损坏已跳过';
      debugPrint('[BackupService] layers import done — inserted=$inserted '
          'updated=$updated nameMatched=$nameMatched collapsed=$collapsed '
          'skipped=$skipped bad=$bad → localAfter=${(await db.allLayers()).length}');
    });
    // Snapshot the post-merge layer table (runs even when 'layers' wasn't
    // selected) so remapLayerId's fallback resolves to a real, live layer.
    await refreshLayerState();
    // 图层已经删掉、并走了，带来的内容却可能是别的设备更早传的：删掉的别再捡回来，并走的
    // 跟着去新图层。
    final gone = {
      for (final uuid in tombstoned['track_layers'] ?? const <String>{})
        if (await db.layerFate(uuid) case final fate?)
          archiveLayerId(uuid): fate,
    };

    await wrap('journal', () async {
      final raw = readText('journal/entries.jsonl');
      if (raw == null) return;
      if (clearBeforeImport) {
        await db.delete(db.journalEntries).go();
      }
      final tombs = tombstoned['journal_entries'] ?? const <String>{};
      final localByUuid = await localLayerIdsByUuid();
      // uuid → local updatedAt, for LWW on known rows.
      final localTs = <String, DateTime?>{};
      {
        final q = db.selectOnly(db.journalEntries)
          ..addColumns([db.journalEntries.uuid, db.journalEntries.updatedAt]);
        for (final r in await q.get()) {
          final u = r.read(db.journalEntries.uuid);
          if (u != null && u.isNotEmpty) {
            localTs[u] = r.read(db.journalEntries.updatedAt);
          }
        }
      }
      var skipped = 0, bad = 0, updated = 0, insertedNew = 0, incoming = 0;
      for (final line in raw.split('\n')) {
        if (line.trim().isEmpty) continue;
        incoming++;
        try {
          final r = jsonDecode(line) as Map<String, dynamic>;
          final uuid = r['uuid']?.toString() ?? '';
          if (uuid.isNotEmpty && tombs.contains(uuid)) {
            skipped++;
            continue;
          }
          final incomingTs =
              DateTime.tryParse(r['updatedAt']?.toString() ?? '');
          final archived = (r['layerId'] as num).toInt();
          final layerId =
              gone[archived]?.dest ?? remapLayerId(archived, localByUuid);
          if (uuid.isNotEmpty && localTs.containsKey(uuid)) {
            // Known entry — take the incoming copy only if strictly newer
            // (null updatedAt = never edited = oldest). This is what makes
            // EDITS finally propagate instead of being dedup-skipped.
            final lt = localTs[uuid];
            final newer = incomingTs != null &&
                (lt == null || incomingTs.isAfter(lt));
            if (!newer) {
              skipped++;
              continue;
            }
            await db.applyJournalUpdateByUuid(
                uuid,
                JournalEntriesCompanion(
                  time: Value(
                      DateTime.tryParse(r['time']?.toString() ?? '') ??
                          DateTime.now()),
                  lat: Value((r['lat'] as num).toDouble()),
                  lng: Value((r['lng'] as num).toDouble()),
                  title: Value(r['title']?.toString() ?? ''),
                  richContent: Value(r['richContent']?.toString() ?? ''),
                  mediaPaths: Value(r['mediaPaths']?.toString() ?? ''),
                  layerId: Value(layerId),
                  level: Value(r['level']?.toString() ?? 'public'),
                  ownerPeerId: Value(r['ownerPeerId']?.toString()),
                  updatedAt: Value(incomingTs),
                ));
            updated++;
            summary.imported['journal'] =
                (summary.imported['journal'] ?? 0) + 1;
            continue;
          }
          await db.insertJournal(JournalEntriesCompanion.insert(
            uuid: Value(uuid),
            time: DateTime.tryParse(r['time']?.toString() ?? '') ??
                DateTime.now(),
            lat: (r['lat'] as num).toDouble(),
            lng: (r['lng'] as num).toDouble(),
            title: r['title']?.toString() ?? '',
            richContent: Value(r['richContent']?.toString() ?? ''),
            mediaPaths: Value(r['mediaPaths']?.toString() ?? ''),
            layerId: layerId,
            level: Value(r['level']?.toString() ?? 'public'),
            ownerPeerId: Value(r['ownerPeerId']?.toString()),
            updatedAt: Value(incomingTs),
          ));
          if (uuid.isNotEmpty) localTs[uuid] = incomingTs;
          insertedNew++;
          summary.imported['journal'] =
              (summary.imported['journal'] ?? 0) + 1;
        } catch (e) {
          if (!_isBadRow(e)) rethrow;
          bad++;
          debugPrint('[BackupService] journal row skipped: $e');
        }
      }
      if (skipped > 0) summary.skipped['journal'] = skipped;
      if (bad > 0) summary.errors['journal'] = '$bad 行损坏已跳过';
      debugPrint('[BackupService] journal import done — incoming=$incoming '
          'insertedNew=$insertedNew updated=$updated skipped=$skipped '
          'bad=$bad → localAfter=${await journalCount()}');
    });

    await wrap('song_favorites', () async {
      final raw = readText('song_favorites/favorites.jsonl');
      if (raw == null) return;
      if (clearBeforeImport) await db.delete(db.songFavorites).go();
      final seen = await existingUuids('song_favorites')
        ..addAll(tombstoned['song_favorites'] ?? const {});
      var skipped = 0, bad = 0;
      for (final line in raw.split('\n')) {
        if (line.trim().isEmpty) continue;
        try {
          final r = jsonDecode(line) as Map<String, dynamic>;
          final uuid = r['uuid']?.toString() ?? '';
          if (uuid.isNotEmpty && seen.contains(uuid)) {
            skipped++;
            continue;
          }
          await db.into(db.songFavorites).insert(
                SongFavoritesCompanion.insert(
                  uuid: Value(uuid),
                  songId: r['songId']?.toString() ?? '',
                  title: r['title']?.toString() ?? '',
                  artist: r['artist']?.toString() ?? '',
                  coverUrl: Value(r['coverUrl']?.toString()),
                  source: r['source']?.toString() ?? 'gd',
                  addedAt:
                      DateTime.tryParse(r['addedAt']?.toString() ?? '') ??
                          DateTime.now(),
                  lat: Value((r['lat'] as num?)?.toDouble()),
                  lng: Value((r['lng'] as num?)?.toDouble()),
                ),
              );
          if (uuid.isNotEmpty) seen.add(uuid);
          summary.imported['song_favorites'] =
              (summary.imported['song_favorites'] ?? 0) + 1;
        } catch (e) {
          if (!_isBadRow(e)) rethrow;
          bad++;
          debugPrint('[BackupService] song_favorites row skipped: $e');
        }
      }
      if (skipped > 0) summary.skipped['song_favorites'] = skipped;
      if (bad > 0) summary.errors['song_favorites'] = '$bad 行损坏已跳过';
    });

    await wrap('track_points', () async {
      final paths = pathsUnder('track_points/');
      if (paths.isEmpty) return;
      if (clearBeforeImport) await db.delete(db.trackPoints).go();
      final deleted = tombstoned['track_points'] ?? const <String>{};
      final localByUuid = await localLayerIdsByUuid();
      var skipped = 0, bad = 0, lost = 0;
      // Batched — a big history is hundreds of thousands of rows and per-row
      // awaits took minutes; one insertAll per file is one transaction.
      for (final (i, path) in paths.indexed) {
        onProgress?.call(doneModules - 1, totalModules,
            '导入${moduleLabels['track_points']} ${i + 1}/${paths.length}…');
        final bytes = readPart(path);
        if (bytes == null) {
          lost++;
          continue;
        }
        final batch = <TrackPointsCompanion>[];
        var timeless = false;
        for (final line in LineSplitter.split(utf8.decode(bytes))) {
          if (line.trim().isEmpty) continue;
          try {
            final r = jsonDecode(line) as Map<String, dynamic>;
            final uuid = r['uuid']?.toString() ?? '';
            if (deleted.contains(uuid)) {
              skipped++;
              continue;
            }
            final written = DateTime.tryParse(r['time']?.toString() ?? '');
            final time = written ?? DateTime.now();
            final layer = (r['layerId'] as num).toInt();
            final fate = gone[layer];
            if (fate?.until case final until? when !time.isAfter(until)) {
              skipped++;
              continue;
            }
            batch.add(TrackPointsCompanion.insert(
              uuid: Value(uuid),
              lat: (r['lat'] as num).toDouble(),
              lng: (r['lng'] as num).toDouble(),
              time: time,
              accuracy: Value((r['accuracy'] as num?)?.toDouble()),
              altitude: Value((r['altitude'] as num?)?.toDouble()),
              speed: Value((r['speed'] as num?)?.toDouble()),
              width: Value((r['width'] as num?)?.toDouble()),
              layerId: fate?.dest ?? remapLayerId(layer, localByUuid),
              flags: Value((r['flags'] as num?)?.toInt() ?? 0),
            ));
            timeless |= written == null;
          } catch (e) {
            if (!_isBadRow(e)) rethrow;
            bad++;
            debugPrint('[BackupService] track_points row skipped: $e');
          }
        }
        if (batch.isEmpty) continue;
        final seen = await pointsAround(batch, timeless: timeless);
        final fresh = [
          for (final p in batch)
            if (p.uuid.value.isEmpty || seen.add(p.uuid.value)) p,
        ];
        skipped += batch.length - fresh.length;
        if (fresh.isNotEmpty) {
          await db.insertPoints(fresh);
          summary.imported['track_points'] =
              (summary.imported['track_points'] ?? 0) + fresh.length;
        }
      }
      if (skipped > 0) summary.skipped['track_points'] = skipped;
      if (bad > 0) summary.errors['track_points'] = '$bad 行损坏已跳过';
      if (lost > 0) summary.errors['track_points'] = '有 $lost 周的读不出来，已跳过';
    });

    await wrap('visits', () async {
      final placesRaw = readText('visits/places.jsonl');
      final visitsRaw = readText('visits/visits.jsonl');
      if (placesRaw == null && visitsRaw == null) return;
      if (clearBeforeImport) {
        await db.delete(db.visits).go();
        await db.delete(db.places).go();
      }
      final placeTombs = tombstoned['places'] ?? const <String>{};

      // ── Places: uuid match → LWW update; no uuid match → FOLD onto a
      // local place within 30 m (re-stamping the local uuid so future pulls
      // match by uuid); else insert. The fold is what keeps two devices'
      // auto-minted places for the same spot from piling up.
      final localPlaces = await db.allPlaces();
      final placeIdByUuid = <String, int>{
        for (final p in localPlaces)
          if (p.uuid.isNotEmpty) p.uuid: p.id,
      };
      final placeById = {for (final p in localPlaces) p.id: p};
      var skipped = 0, bad = 0;
      for (final line in (placesRaw ?? '').split('\n')) {
        if (line.trim().isEmpty) continue;
        try {
          final r = jsonDecode(line) as Map<String, dynamic>;
          final uuid = r['uuid']?.toString() ?? '';
          if (uuid.isEmpty || placeTombs.contains(uuid)) {
            skipped++;
            continue;
          }
          final incomingTs =
              DateTime.tryParse(r['updatedAt']?.toString() ?? '');
          final lat = (r['lat'] as num).toDouble();
          final lng = (r['lng'] as num).toDouble();
          PlacesCompanion fields() => PlacesCompanion(
                name: Value(r['name']?.toString() ?? '未命名地点'),
                lat: Value(lat),
                lng: Value(lng),
                radius: Value((r['radius'] as num?)?.toDouble() ?? 100),
                source: Value((r['source'] as num?)?.toInt() ?? 0),
                country: Value(r['country']?.toString()),
                province: Value(r['province']?.toString()),
                city: Value(r['city']?.toString()),
                updatedAt: Value(incomingTs),
              );
          final knownId = placeIdByUuid[uuid];
          if (knownId != null) {
            final local = placeById[knownId];
            final newer = incomingTs != null &&
                (local?.updatedAt == null ||
                    incomingTs.isAfter(local!.updatedAt!));
            if (!newer) {
              skipped++;
              continue;
            }
            await (db.update(db.places)..where((p) => p.id.equals(knownId)))
                .write(fields());
          } else {
            Place? near;
            for (final p in placeById.values) {
              if (haversineMeters(p.lat, p.lng, lat, lng) <= 30) {
                near = p;
                break;
              }
            }
            if (near != null) {
              final newer = incomingTs != null &&
                  (near.updatedAt == null ||
                      incomingTs.isAfter(near.updatedAt!));
              await (db.update(db.places)
                    ..where((p) => p.id.equals(near!.id)))
                  .write(newer
                      ? fields().copyWith(uuid: Value(uuid))
                      : PlacesCompanion(uuid: Value(uuid)));
              placeIdByUuid[uuid] = near.id;
            } else {
              final id = await db.insertPlace(PlacesCompanion.insert(
                uuid: Value(uuid),
                name: r['name']?.toString() ?? '未命名地点',
                lat: lat,
                lng: lng,
                radius: Value((r['radius'] as num?)?.toDouble() ?? 100),
                source: Value((r['source'] as num?)?.toInt() ?? 0),
                country: Value(r['country']?.toString()),
                province: Value(r['province']?.toString()),
                city: Value(r['city']?.toString()),
                createdAt:
                    DateTime.tryParse(r['createdAt']?.toString() ?? '') ??
                        DateTime.now(),
                updatedAt: Value(incomingTs),
              ));
              placeIdByUuid[uuid] = id;
            }
          }
          summary.imported['visits'] = (summary.imported['visits'] ?? 0) + 1;
        } catch (e) {
          if (!_isBadRow(e)) rethrow;
          bad++;
          debugPrint('[BackupService] places row skipped: $e');
        }
      }

      // ── Visits (only user-touched rows ever travel; see the exporter).
      // References arrive as UUIDs → remap to local ids. LWW by updatedAt,
      // soft-deletes travel as data so a delete beats an older confirm.
      final layerByUuid = <String, int>{
        for (final l in await db.allLayers())
          if (l.uuid.isNotEmpty) l.uuid: l.id,
      };
      final localVisit = <String, ({int id, DateTime? ts})>{};
      for (final v in await db.select(db.visits).get()) {
        if (v.uuid.isNotEmpty) localVisit[v.uuid] = (id: v.id, ts: v.updatedAt);
      }
      for (final line in (visitsRaw ?? '').split('\n')) {
        if (line.trim().isEmpty) continue;
        try {
          final r = jsonDecode(line) as Map<String, dynamic>;
          final uuid = r['uuid']?.toString() ?? '';
          if (uuid.isEmpty) {
            skipped++;
            continue;
          }
          final started =
              DateTime.tryParse(r['startedAt']?.toString() ?? '') ??
                  DateTime.now();
          final layerUuid = r['layerUuid']?.toString() ?? '';
          var layerId = layerByUuid[layerUuid];
          if (layerId == null) {
            // 图层并走了的跟着去，没同步过来的放进默认图层；跳过的话，接着传上去的那份里
            // 就没有它了。
            final fate = await db.layerFate(layerUuid);
            if (fate?.until case final until? when !started.isAfter(until)) {
              skipped++;
              continue;
            }
            layerId = fate?.dest ?? defaultLayerFallback;
          }
          if (layerId == null) {
            skipped++;
            continue;
          }
          final layer = layerId;
          final placeId = placeIdByUuid[r['placeUuid']?.toString() ?? ''];
          final incomingTs =
              DateTime.tryParse(r['updatedAt']?.toString() ?? '');
          VisitsCompanion fields() => VisitsCompanion(
                placeId: Value(placeId),
                layerId: Value(layer),
                startedAt: Value(started),
                endedAt: Value(
                    DateTime.tryParse(r['endedAt']?.toString() ?? '') ??
                        DateTime.now()),
                lat: Value((r['lat'] as num).toDouble()),
                lng: Value((r['lng'] as num).toDouble()),
                radius: Value((r['radius'] as num?)?.toDouble() ?? 50),
                pointCount: Value((r['pointCount'] as num?)?.toInt() ?? 0),
                bridgedSec: Value((r['bridgedSec'] as num?)?.toInt() ?? 0),
                status: Value((r['status'] as num?)?.toInt() ?? 1),
                confidence: Value((r['confidence'] as num?)?.toInt() ?? 0),
                confidenceJson:
                    Value(r['confidenceJson']?.toString() ?? ''),
                detectionVersion:
                    Value((r['detectionVersion'] as num?)?.toInt() ?? 0),
                deletedAt: Value(
                    DateTime.tryParse(r['deletedAt']?.toString() ?? '')),
                updatedAt: Value(incomingTs),
              );
          final known = localVisit[uuid];
          if (known != null) {
            final newer = incomingTs != null &&
                (known.ts == null || incomingTs.isAfter(known.ts!));
            if (!newer) {
              skipped++;
              continue;
            }
            await (db.update(db.visits)..where((v) => v.id.equals(known.id)))
                .write(fields());
          } else {
            await db.insertVisits([
              fields().copyWith(
                uuid: Value(uuid),
                createdAt: Value(
                    DateTime.tryParse(r['createdAt']?.toString() ?? '') ??
                        DateTime.now()),
              ),
            ]);
            localVisit[uuid] = (id: -1, ts: incomingTs);
          }
          summary.imported['visits'] = (summary.imported['visits'] ?? 0) + 1;
        } catch (e) {
          if (!_isBadRow(e)) rethrow;
          bad++;
          debugPrint('[BackupService] visits row skipped: $e');
        }
      }
      if (skipped > 0) summary.skipped['visits'] = skipped;
      if (bad > 0) summary.errors['visits'] = '$bad 行损坏已跳过';
    });

    await wrap('trips', () async {
      final raw = readText('trips/trips.jsonl');
      if (raw == null) return;
      if (clearBeforeImport) await db.delete(db.mergedTrips).go();
      final tombs = tombstoned['merged_trips'] ?? const <String>{};
      final localTs = <String, ({int id, DateTime? ts})>{};
      for (final t in await db.allMergedTrips()) {
        if (t.uuid.isNotEmpty) localTs[t.uuid] = (id: t.id, ts: t.updatedAt);
      }
      var skipped = 0, bad = 0;
      for (final line in raw.split('\n')) {
        if (line.trim().isEmpty) continue;
        try {
          final r = jsonDecode(line) as Map<String, dynamic>;
          final uuid = r['uuid']?.toString() ?? '';
          if (uuid.isEmpty || tombs.contains(uuid)) {
            skipped++;
            continue;
          }
          final incomingTs =
              DateTime.tryParse(r['updatedAt']?.toString() ?? '');
          final known = localTs[uuid];
          if (known != null) {
            final newer = incomingTs != null &&
                (known.ts == null || incomingTs.isAfter(known.ts!));
            if (!newer) {
              skipped++;
              continue;
            }
            await (db.update(db.mergedTrips)
                  ..where((t) => t.id.equals(known.id)))
                .write(MergedTripsCompanion(
              name: Value(r['name']?.toString() ?? ''),
              segmentsJson: Value(r['segmentsJson']?.toString() ?? '[]'),
              updatedAt: Value(incomingTs),
            ));
          } else {
            await db.insertMergedTrip(MergedTripsCompanion.insert(
              uuid: Value(uuid),
              name: r['name']?.toString() ?? '合并记录',
              segmentsJson: r['segmentsJson']?.toString() ?? '[]',
              createdAt:
                  DateTime.tryParse(r['createdAt']?.toString() ?? '') ??
                      DateTime.now(),
              updatedAt: Value(incomingTs),
            ));
            localTs[uuid] = (id: -1, ts: incomingTs);
          }
          summary.imported['trips'] = (summary.imported['trips'] ?? 0) + 1;
        } catch (e) {
          if (!_isBadRow(e)) rethrow;
          bad++;
          debugPrint('[BackupService] trips row skipped: $e');
        }
      }
      if (skipped > 0) summary.skipped['trips'] = skipped;
      if (bad > 0) summary.errors['trips'] = '$bad 行损坏已跳过';
    });

    await wrap('chat_messages', () async {
      final paths = pathsUnder('chat_messages/');
      if (paths.isEmpty) return;
      if (clearBeforeImport) await db.delete(db.chatMessages).go();
      final seen = await existingUuids('chat_messages')
        ..addAll(tombstoned['chat_messages'] ?? const {});
      var skipped = 0, bad = 0;
      for (final path in paths) {
        final batch = <ChatMessagesCompanion>[];
        for (final line in LineSplitter.split(utf8.decode(readPart(path) ?? const []))) {
          if (line.trim().isEmpty) continue;
          try {
            final r = jsonDecode(line) as Map<String, dynamic>;
            final uuid = r['uuid']?.toString() ?? '';
            if (uuid.isNotEmpty && seen.contains(uuid)) {
              skipped++;
              continue;
            }
            batch.add(ChatMessagesCompanion.insert(
              uuid: Value(uuid),
              peerId: r['peerId']?.toString() ?? '',
              author: r['author']?.toString() ?? '',
              content: r['content']?.toString() ?? '',
              time: DateTime.tryParse(r['time']?.toString() ?? '') ??
                  DateTime.now(),
              outbound: r['outbound'] == true,
            ));
            if (uuid.isNotEmpty) seen.add(uuid);
          } catch (e) {
            if (!_isBadRow(e)) rethrow;
            bad++;
            debugPrint('[BackupService] chat_messages row skipped: $e');
          }
        }
        if (batch.isNotEmpty) {
          await db.batch((b) => b.insertAll(db.chatMessages, batch));
          summary.imported['chat_messages'] =
              (summary.imported['chat_messages'] ?? 0) + batch.length;
        }
      }
      if (skipped > 0) summary.skipped['chat_messages'] = skipped;
      if (bad > 0) summary.errors['chat_messages'] = '$bad 行损坏已跳过';
    });

    await wrap('fog_tiles', () async {
      final entries = {
        for (final path in files.keys)
          if (path.startsWith('fow/') || path.startsWith('fog/'))
            path: readPart(path) ?? const [],
      };
      if (entries.isEmpty) return;
      final (fog, damaged) = await compute(_readFog, entries);
      // 备份里有坏文件，缺的那几块就只剩本机这份了，不能清。
      final clear = clearBeforeImport && damaged == 0;
      if (clear) {
        await db.delete(db.fogTiles).go();
        await db.delete(db.fogErases).go();
      }
      final localByUuid = await localLayerIdsByUuid();
      final firstLayer = liveLayerIds.isEmpty ? 1 : liveLayerIds.reduce(min);
      // Layer keys are UUIDs (v3), 'layer-<n>' placeholders (v3, uuid-less
      // rows) or bare ints (v2). Unknown keys — e.g. tiles hand-copied straight
      // out of a Fog of World Sync folder — land on the first layer rather than
      // being dropped.
      int resolveLayerKey(String key) {
        final n =
            int.tryParse(key.startsWith('layer-') ? key.substring(6) : key);
        return n != null
            ? remapLayerId(n, localByUuid)
            : localByUuid[key] ?? firstLayer;
      }

      var incoming = 0, changed = 0;
      for (final MapEntry(:key, value: part) in fog.entries) {
        final layer = resolveLayerKey(key);
        if (part.fat.isNotEmpty) {
          final known = FogCells()..addAll(part.cells);
          for (final r
              in await db.fogTilesForLayers([layer], FogEngine.tileZoom)) {
            known.addBlock(r.tileX, r.tileY, r.bitmap);
          }
          part.cells.addAll(
              await FogMigration.thinFor(db, layer, part.fat, known));
        }
        incoming += part.cells.blocks.length;
        changed += await mergeFogLayer(
          db,
          layerId: layer,
          remote: part.cells,
          remoteErases: part.erases,
          remoteTime: (block) => part.times[block] ?? exportedAt,
        );
        // 收下对方的擦除记录，这台设备再同步出去时也带着。
        await mergeFogErases(db, layer, part.erases);
      }
      if (changed > 0) summary.imported['fog_tiles'] = changed;
      if (incoming > changed) summary.skipped['fog_tiles'] = incoming - changed;
      if (damaged > 0) {
        summary.errors['fog_tiles'] = '$damaged 个迷雾文件损坏，已跳过'
            '${clearBeforeImport ? '；本机原有的迷雾没有清掉' : ''}';
      }
    });

    await wrap('planner_history', () async {
      final paths = pathsUnder('planner_history/');
      final tombs = restore
          ? archiveTombs['planner_history'] ?? const <String>{}
          : await db.tombstonedUuids('planner_history');
      if (paths.isEmpty && tombs.isEmpty) return;
      final prefs = await SharedPreferences.getInstance();
      final byId = <String, Map<String, dynamic>>{};
      final existingRaw = prefs.getString('planner_history_v1');
      if (!clearBeforeImport && existingRaw != null) {
        for (final e
            in (jsonDecode(existingRaw) as List).cast<Map<String, dynamic>>()) {
          byId['${e['id'] ?? ''}'] = e;
        }
      }
      var taken = 0;
      for (final path in paths) {
        try {
          final r = jsonDecode(utf8.decode(files[path]!)) as Map<String, dynamic>;
          final id = '${r['id'] ?? ''}';
          // Merge by id, newer wins; imported sessions win ties.
          final mine = DateTime.tryParse('${byId[id]?['updatedAt']}');
          final theirs = DateTime.tryParse('${r['updatedAt']}');
          if (mine != null && theirs != null && mine.isAfter(theirs)) continue;
          byId[id] = r;
          taken++;
        } catch (_) {}
      }
      byId.removeWhere((id, _) => tombs.contains(id));
      await prefs.setString(
          'planner_history_v1', jsonEncode(byId.values.toList()));
      if (paths.isNotEmpty) summary.imported['planner_history'] = taken;
      if (restore) {
        await (db.delete(db.tombstones)
              ..where((t) =>
                  t.tbl.equals('planner_history') & t.uuid.isIn(byId.keys)))
            .go();
      }
    });

    await wrap('settings', () async {
      final raw = readText('settings/app_settings.json');
      if (raw == null) return;
      final values = jsonDecode(raw) as Map<String, dynamic>;
      // 旧版 App 去不掉密码时会写这么一个空壳。
      if (values['scrubFailed'] == true) {
        summary.skipped['settings'] = 1;
        return;
      }
      Map<dynamic, dynamic> meta = const {};
      try {
        meta = jsonDecode(readText('settings/meta.json') ?? '{}') as Map;
      } on Object catch (e) {
        debugPrint('[BackupService] settings/meta.json: $e');
      }

      final updatedAt = DateTime.tryParse('${meta['updatedAt']}');
      final times = settingTimes(values, meta['fields'], updatedAt);

      final part = readPart(BackupCredentials.fileName);
      var sealed = part == null ? null : utf8.decode(part);
      if (part == null && files.containsKey(BackupCredentials.fileName)) {
        summary.warnings.add('备份里加密的密码坏了，没有带过来，本机的没动');
      }
      if (forSync && sealed != null &&
          sealed == await db.readMeta(_abandonedKey)) {
        sealed = null;
      }
      final password = credentialsPassword ?? '';
      Map<String, dynamic>? opened;
      if (sealed != null) {
        if (password.isNotEmpty) {
          opened = await BackupCredentials.open(sealed, password);
        }
        if (opened == null) {
          summary.locked = true;
          summary.warnings.add(password.isNotEmpty
              ? '口令不对，带来的密码没能解开，本机的密码没动'
              : forSync
                  ? '云端还有加密的密码：填好「密码口令」再同步一次，这台设备就能直接用'
                  : '这份备份里有加密的密码，没有填口令就没有带过来');
        } else {
          final secrets = {
            for (final k in kVaultSecretKeys)
              if (opened[k] case final v?) k: v,
          };
          values.addAll(secrets);
          times.addAll(
              settingTimes(secrets, opened[SettingsFile.kTimes], updatedAt));
        }
      }
      if (forSync) {
        await db.writeMeta(
            _cloudSealedKey,
            sealed == null
                ? null
                : '${opened == null ? '' : _credentialPrint(opened, password)}'
                    '|$sealed');
      }

      final (changed, secrets) = await (await SettingsFile.open()).merge(
          (values: values, times: times),
          updatedAt: updatedAt,
          replace: clearBeforeImport,
          sync: forSync);
      if (secrets > 0) summary.warnings.add('换上了备份里的 $secrets 个密码');
      changed == 0
          ? summary.skipped['settings'] = 1
          : summary.imported['settings'] = changed;
    });

    await wrap('imghost_uploads', () async {
      final raw = readText('imghost_uploads/registry.json');
      if (raw == null) return;
      final prefs = await SharedPreferences.getInstance();
      final theirs = await _localUploads(jsonDecode(raw));
      // Merge with the local registry (archive wins per key) — a blind
      // overwrite dropped records of uploads made on this device.
      await prefs.setString(
          'img_host_uploads_v1',
          _mergeJson(
              clearBeforeImport
                  ? null
                  : prefs.getString('img_host_uploads_v1'),
              theirs,
              // 那台设备上没有这篇手账，不等于这边也没有。
              same: (a, b) => b['journalId'] == 0
                  ? {...b, 'journalId': a['journalId']}
                  : b));
      summary.imported['imghost_uploads'] = 1;
    });

    for (final (module, path, key) in _geoCaches) {
      await wrap(module, () async {
        final raw = readText(path);
        if (raw == null) return;
        final prefs = await SharedPreferences.getInstance();
        await prefs.setString(
            key,
            _mergeJson(clearBeforeImport ? null : prefs.getString(key),
                jsonDecode(raw),
                same: module == 'learned_regions' ? _mergeRegion : null));
        summary.imported[module] = 1;
      });
    }

    await wrap('leaderboard', () async {
      final raw = readText('leaderboard/entries.jsonl');
      if (raw == null || leaderboard == null) return;
      final incoming = <LeaderboardEntry>[];
      for (final line in raw.split('\n')) {
        if (line.trim().isEmpty) continue;
        try {
          incoming.add(LeaderboardEntry.fromJson(
              jsonDecode(line) as Map<String, dynamic>));
        } catch (_) {}
      }
      final changed = await leaderboard!.mergeBatch(incoming);
      summary.imported['leaderboard'] = changed;
      final skipped = incoming.length - changed;
      if (skipped > 0) summary.skipped['leaderboard'] = skipped;
    });

    // Self-heal the layer-driven render pipeline: imported content that
    // references a layerId with no matching layer row (cross-device id
    // skew, a cloud whose layers were wiped, a partial shard set) would
    // render as a blank map. Recreate any orphaned layers so the data shows.
    try {
      final healed = blocked == null ? await db.ensureLayersForContent() : 0;
      if (healed > 0) {
        debugPrint('[BackupService] recreated $healed orphaned layer(s)');
        summary.imported['layers'] =
            (summary.imported['layers'] ?? 0) + healed;
      }
    } catch (e) {
      debugPrint('[BackupService] ensureLayersForContent failed: $e');
    }

    // In restore mode the archive is authoritative. Any row it just brought
    // back that STILL carries a local delete marker would be re-deleted on the
    // next syncUp (and re-suppressed on the next import). Drop the markers for
    // uuids that exist again now — leaving intact the tombstones for uuids the
    // restore did NOT resurrect (genuine deletions unrelated to this archive,
    // and the archive's OWN tombstones, whose rows were deleted above).
    if (restore) {
      try {
        var cleared = 0;
        for (final tbl in _tombstoneTables) {
          cleared += await db.customUpdate(
            'DELETE FROM tombstones WHERE tbl = ? '
            'AND uuid IN (SELECT uuid FROM $tbl)',
            variables: [Variable.withString(tbl)],
            updateKind: UpdateKind.delete,
          );
        }
        if (cleared > 0) {
          debugPrint(
              '[BackupService] restore cleared $cleared stale tombstone(s)');
        }
      } catch (e) {
        debugPrint('[BackupService] restore tombstone cleanup failed: $e');
      }
    }

    // 照片最后放：几百张写下来要一会儿，不能在上面占着数据库的时候写。
    if (!kIsWeb &&
        modules.contains('journal') &&
        !summary.failed.contains('journal')) {
      final photos = pathsUnder('$_photosDir/');
      var lost = 0;
      for (final (i, path) in photos.indexed) {
        onProgress?.call(i, photos.length, '导入手账照片…');
        final bytes = readPart(path);
        try {
          await JournalMediaStore.restore(
              path.substring(_photosDir.length + 1), bytes!);
        } catch (e) {
          lost++;
          debugPrint('[BackupService] $path 放不回来: $e');
        }
      }
      if (lost > 0) summary.warnings.add('手账里有 $lost 张照片没能放回来');
    }

    onProgress?.call(totalModules, totalModules, '导入完成');
    // One greppable line per import — this is what to look for in logcat
    // when "nothing seems to apply": it names every module's insert/skip
    // counts and any per-module error.
    debugPrint('[BackupService] import done — restore=$restore '
        'imported: ${summary.imported}, skipped: ${summary.skipped}, '
        'errors: ${summary.errors}');
    return summary;
  }
}

/// 是这一行的内容看不懂，不是库写不进去（磁盘满、读写出错）。后一种不能当成坏行跳过：
/// 云同步接着就会把缺了它的一份传上去，换掉云端完整的那份。
bool _isBadRow(Object e) =>
    e is FormatException || e is TypeError || e is ArgumentError;

/// 图层在归档里的编号，由 uuid 算出来：同一个图层在哪台设备上导出都是同一个数。高位
/// 固定为 1，不会和旧归档里的自增 id 混淆。
int archiveLayerId(String uuid) =>
    ByteData.sublistView(Uint8List.fromList(md5.convert(utf8.encode(uuid)).bytes))
        .getUint32(0) &
        0x3FFFFFFF |
    0x40000000;

/// 归档里一个图层的迷雾。
class _ArchivedFog {
  final cells = FogCells();

  /// 旧版 App 写的粗迷雾，合并前要还原成细线。
  final fat = FogCells();

  /// 每块的擦除记录，以及最后一次改动的时间（旧归档才有）。
  final erases = <int, FogEraseMark>{};
  final times = <int, DateTime>{};
}

/// 读出归档里的迷雾，按归档里的图层键分组，并数出坏掉的文件。解压四万多块要几秒，
/// 放在后台 isolate 里跑。
(Map<String, _ArchivedFog>, int) _readFog(Map<String, List<int>> files) {
  final out = <String, _ArchivedFog>{};
  _ArchivedFog layer(String key) => out[key] ??= _ArchivedFog();
  var damaged = 0;
  for (final MapEntry(key: path, value: bytes) in files.entries) {
    final parts = path.split('/');
    if (parts.first == 'fow') {
      // fow/<图层>/<瓦片>；手工从世界迷雾的 Sync 文件夹拷来的没有图层这一段。
      final name = fowTileNameOf(parts.last);
      if (name == null) continue;
      try {
        final tile = parseFowTile(name, Uint8List.fromList(bytes));
        final into = layer(parts.length > 2 ? parts[1] : '');
        (tile.fat ? into.fat : into.cells).addAll(tile.cells);
      } on FormatException catch (e) {
        damaged++;
        debugPrint('[BackupService] bad fog tile $path: $e');
      }
    } else if (path.endsWith('.bin') && parts.length == 3) {
      // v2: fog/<layerId>/<tileX>_<tileY>_<zoom>.bin，一块一个文件。
      final at = [
        for (final n in parts[2].replaceAll('.bin', '').split('_'))
          int.tryParse(n),
      ];
      if (at case [final x?, final y?, FogEngine.tileZoom]) {
        layer(parts[1]).fat.addBlock(x, y, Uint8List.fromList(bytes));
      }
    } else if (path == kFogErasesPath) {
      parseFogErases(utf8.decode(bytes))
          .forEach((key, marks) => layer(key).erases.addAll(marks));
    } else if (path == kFogTimesPath) {
      parseFogTimes(utf8.decode(bytes))
          .forEach((key, times) => layer(key).times.addAll(times));
    }
  }
  return (out, damaged);
}

/// 两份「键 → 值」的 JSON 并到一起，冲突时 [theirs] 优先，给了 [same] 就由它来合。
/// 本机那份 [mine] 读不出来就不要了。
String _mergeJson(String? mine, Object? theirs,
    {Object? Function(Map a, Map b)? same}) {
  if (mine != null && theirs is Map) {
    try {
      final own = jsonDecode(mine) as Map;
      return jsonEncode({
        ...own,
        for (final MapEntry(:key, :value) in theirs.entries)
          key: same != null && own[key] is Map && value is Map
              ? same(own[key] as Map, value)
              : value,
      });
    } on Object catch (e) {
      debugPrint('[BackupService] local copy unreadable, replaced: $e');
    }
  }
  return jsonEncode(theirs);
}

/// 两台设备学到的同一个地方：范围取并集，次数和时间取大的。两台设备算出来的必须一样，
/// 否则会来回重传。
Map _mergeRegion(Map a, Map b) {
  final seenA = DateTime.tryParse('${a['lastSeen']}');
  final seenB = DateTime.tryParse('${b['lastSeen']}');
  return {
    ...b,
    for (final k in ['minLat', 'minLng']) k: min(a[k] as num, b[k] as num),
    for (final k in ['maxLat', 'maxLng', 'pointCount'])
      k: max(a[k] as num, b[k] as num),
    if (seenA != null && (seenB == null || seenA.isAfter(seenB)))
      'lastSeen': a['lastSeen'],
  };
}

/// 对象的键按字母排好，去掉没有值的键。同一份设置在两台设备上键的顺序不一定相同。
String _sortedJson(String raw) {
  Object? sort(Object? v) => switch (v) {
        Map() => {
            for (final k in v.keys.map((k) => '$k').toList()..sort())
              if (v[k] != null) k: sort(v[k]),
          },
        List() => [for (final e in v) sort(e)],
        _ => v,
      };
  try {
    return jsonEncode(sort(jsonDecode(raw)));
  } on FormatException {
    return raw;
  }
}

// ─── Isolate-side encoding ────────────────────────────────────────────────
//
// 导出阶段（_collectExport）只查库、把行转成普通 Map，然后把每个归档条目登记成
// 一条 spec：`[path, kind, payload]`（用 List 而不是类实例，是让 compute() 的
// 入参只含原语 / List / Map / TypedData 这几种保证可跨 isolate 发送的形态）。
// 下面这些顶层函数才真正 jsonEncode / utf8 / zlib / deflate —— 它们是导出里
// 唯一的 CPU 大头，跑在 isolate 里，主 isolate 就不会卡住动画。

/// payload = String → utf8。
const int _kEntryText = 1;

/// payload = 任意 JSON 对象 → 两空格缩进的 JSON → utf8（manifest / layers 等）。
const int _kEntryJson = 2;

/// payload = List<Map>，每行一个 jsonEncode，'\n' 连接 → utf8（*.jsonl）。
const int _kEntryJsonl = 3;

/// payload = [tileX, tileY, Map<int blockKey, Uint8List bitmap>]，
/// blockKey = by * 128 + bx → buildFowTile（内含 zlib 压缩）。
const int _kEntryFowTile = 4;

/// Encode every spec into bytes, in spec order. `List<int>` value type on
/// purpose (not `Uint8List`): callers historically add plain lists to the
/// returned map.
Map<String, List<int>> _encodeEntries(List<List<Object?>> specs) {
  final out = <String, List<int>>{};
  for (final s in specs) {
    final path = s[0] as String;
    final payload = s[2];
    switch (s[1] as int) {
      case _kEntryText:
        out[path] = utf8.encode(payload as String);
      case _kEntryJson:
        out[path] = utf8
            .encode(const JsonEncoder.withIndent('  ').convert(payload));
      case _kEntryJsonl:
        out[path] = utf8.encode((payload as List).map(jsonEncode).join('\n'));
      case _kEntryFowTile:
        final p = payload as List;
        final blocks = p[2] as Map<int, Uint8List>;
        out[path] = buildFowTile(p[0] as int, p[1] as int, {
          for (final e in blocks.entries) (e.key % 128, e.key ~/ 128): e.value,
        });
      default:
        throw StateError('unknown backup entry kind ${s[1]} for $path');
    }
  }
  return out;
}

/// Rough encoded size of [specs], only to decide whether an isolate is worth
/// spinning up. Precision is irrelevant: a jsonl row is taken as ~160 bytes.
int _estimateSpecBytes(List<List<Object?>> specs) {
  var n = 0;
  for (final s in specs) {
    final payload = s[2];
    switch (s[1] as int) {
      case _kEntryText:
        n += (payload as String).length;
      case _kEntryJsonl:
        n += (payload as List).length * 160;
      case _kEntryJson:
        n += _approxJsonBytes(payload);
      case _kEntryFowTile:
        n += ((payload as List)[2] as Map).length * 512;
    }
  }
  return n;
}

int _approxJsonBytes(Object? v) {
  if (v is List) return 2 + v.length * 160;
  if (v is Map) {
    var n = 2;
    for (final e in v.values) {
      n += _approxJsonBytes(e) + 16;
    }
    return n;
  }
  if (v is String) return v.length + 2;
  return 8;
}

/// 设置里哪些是密码：存进系统的安全存储，导出时一律去掉，只在有口令时加密带上。新加的
/// 密码要记得写进来；网页版配置要带哪些也从这里推出来。
const kVaultSecretKeys = <String>{
  'webdavPass',
  'p2pPassphrase',
  'aiApiKey',
  'githubPat',
  'githubPrivatePat',
  'customAuthHeader',
  'leaderboardRepoPat',
  'leaderboardServerToken',
  // OneDrive refresh token — a long-lived bearer-equivalent for the user's
  // whole drive (app folder); must never ride along in an exported backup.
  'oneDriveRefreshToken',
  // Music cookies / OAuth tokens — also bearer-equivalents.
  'musicCredentials',
  // AI 旅伴语音链路的独立凭据（留空时复用 aiApiKey，本身已在上面）。
  'sttApiKey',
  'ttsApiKey',
  'volcTtsToken',
  // Group / P2P networking credentials. These reach a server the user controls
  // and can be replayed by anyone holding them, so they belong here for the
  // same reason `webdavPass` does.
  'frpToken',
  'frpDashboardPass',
  'relayToken',
  // Map provider API keys. Metered against the owner's account: a leaked key is
  // someone else's quota (and bill) being spent. Not "secret" in the sense of
  // granting access to data, which is why they were missed at first.
  'amapApiKey',
  'googleMapKey',
  // The key the sync-side credential blob is encrypted with. It is a credential
  // in its own right, so it is scrubbed from plaintext settings and sealed into
  // password-protected backups — which is also how a new device acquires it
  // without the user typing it twice. It is excluded from the SYNC blob itself
  // (sealing a key with itself is circular); see BackupService.exportToFiles.
  'syncCredentialsPassphrase',
};

/// Deliberately NOT in [kVaultSecretKeys]: `leaderboardPrivateKey`.
///
/// It is the device's Ed25519 leaderboard identity, and a backup is the ONLY
/// supported way to carry that identity to a new phone — scrubbing it would
/// mean the new install signs as a stranger and the server refuses it under its
/// TOFU rule (see docs/self-host.md). It is excluded from the
/// roaming config payload for a different reason again; see
/// `ConfigPayload.locatorKeys`.

class ImportSummary {
  /// 整个没导进来的模块。[errors] 里还有「几行损坏、其余照常」的，不算在内。
  final Set<String> failed = {};
  final Map<String, int> imported = {};
  /// Rows skipped because the same UUID is already present locally.
  final Map<String, int> skipped = {};
  final Map<String, String> errors = {};

  /// 带着加密的密码，没能打开。
  bool locked = false;

  /// Things that did not fail the import but that the user needs told —
  /// currently only the sealed-credentials outcomes. Kept apart from [errors]
  /// because an import that could not unlock the credentials still imported
  /// everything else successfully, and reporting it as an error would send
  /// people looking for data loss that did not happen.
  final List<String> warnings = [];

  /// 并入另一批的结果。
  void add(ImportSummary other) {
    other.imported
        .forEach((k, n) => imported[k] = (imported[k] ?? 0) + n);
    other.skipped.forEach((k, n) => skipped[k] = (skipped[k] ?? 0) + n);
    errors.addAll(other.errors);
    failed.addAll(other.failed);
    locked |= other.locked;
    warnings.addAll(other.warnings.where((w) => !warnings.contains(w)));
  }

  /// 说给用户听的结果，一个模块一行。
  String describe() {
    String label(String key) => BackupService.moduleLabels[key] ?? key;
    String? counts(int updated, int same) => updated + same == 0
        ? null
        : [
            if (updated > 0) '更新 $updated 条',
            if (same > 0) '$same 条已是最新',
          ].join('，');
    final parts = [
      for (final key in {...imported.keys, ...skipped.keys})
        if (counts(imported[key] ?? 0, skipped[key] ?? 0) case final n?)
          '${label(key)}：$n',
      for (final w in warnings) '⚠️ $w',
      // 整个没导进来的，原因是给开发者看的，日志里有。
      for (final MapEntry(:key, :value) in errors.entries)
        '⚠️ ${label(key)}：${failed.contains(key) ? '没有导入成功' : value}',
    ];
    return parts.isEmpty ? '没有新内容' : parts.join('\n');
  }
}
