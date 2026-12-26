import 'dart:convert';
import 'dart:io';
import 'dart:isolate';

import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';

import '../../core/journal_content.dart';
import '../../data/db/database.dart';
import '../imghost/upload_queue.dart';
import '../map/cached_tile_provider.dart';
import '../media/journal_draft.dart';

/// One measured bucket of on-disk data: total bytes + file count.
class StorageSlice {
  final int bytes;
  final int count;
  const StorageSlice(this.bytes, this.count);
  static const zero = StorageSlice(0, 0);
}

/// Row counts of the user-facing tables, for the database tile's subtitle.
class DbCounts {
  final int trackPoints;
  final int fogTiles;
  final int journals;
  final int chats;
  const DbCounts(this.trackPoints, this.fogTiles, this.journals, this.chats);
}

class StorageReport {
  /// explore_journal.sqlite + its -wal / -shm side files.
  final StorageSlice db;
  final DbCounts dbCounts;

  /// 手账照片（`<docs>/journal_media` 全部）和旅伴聊天里的图（多在缓存目录，但不是缓存）。
  final StorageSlice photos;

  /// 手账或聊天里提到、但这台设备上没有的照片。
  final int photosElsewhere;

  /// [photos] 里没有任何手账在用、而且放了 [StorageInspector.unusedPhotoAge] 以上的。
  final StorageSlice unusedPhotos;

  /// Map tile cache (`<cache>/explore_map_tiles`).
  final StorageSlice tiles;

  /// AI companion chat history file.
  final StorageSlice ai;
  final int aiSessions;
  final int aiMessages;

  /// Downloaded admin-region boundary GeoJSON (`<docs>/admin_regions`).
  final StorageSlice regions;

  /// Cleanable temp files: everything else under the cache dir that is not
  /// a referenced photo, not the tile cache, and older than [tempGraceMs].
  /// 旧版导出的视频和图片（[_exportsDir]）也算在这里。
  final StorageSlice temp;

  /// Temp files skipped because they were modified within the grace window
  /// (possibly still in use: a TTS clip being played, a photo just picked).
  final int tempSkippedRecent;

  /// Everything else in the app's private dirs (pending track buffer,
  /// leaderboard records, cache-manager index, ...). Shown, never cleaned.
  final StorageSlice other;

  const StorageReport({
    required this.db,
    required this.dbCounts,
    required this.photos,
    required this.photosElsewhere,
    required this.unusedPhotos,
    required this.tiles,
    required this.ai,
    required this.aiSessions,
    required this.aiMessages,
    required this.regions,
    required this.temp,
    required this.tempSkippedRecent,
    required this.other,
  });

  int get totalBytes =>
      db.bytes +
      photos.bytes +
      tiles.bytes +
      ai.bytes +
      regions.bytes +
      temp.bytes +
      other.bytes;
}

/// Scans the app's private storage into named buckets and performs the
/// cleanup actions the storage settings screen offers.
///
/// Safety invariant: no action here may touch user data — photos still in use
/// (even those that sit in the cache dir), the database, the pending track
/// buffer and leaderboard records are only ever measured, never deleted.
class StorageInspector {
  final AppDb _db;
  final UploadQueue _uploads;
  StorageInspector(this._db, this._uploads);

  /// Files modified more recently than this are never swept as temp: a photo
  /// picked but not yet saved, or a TTS clip mid-playback, looks exactly like
  /// an orphan until its message/journal is committed.
  static const tempGraceMs = 60 * 60 * 1000;

  /// 手账删掉、照片从手账里拿掉之后还留这么久：删错了重新导入备份，照片还在。
  static const unusedPhotoAge = Duration(days: 7);

  Future<StorageReport> scan() async {
    final paths = await _paths();
    final refs = await _referencedMedia(paths.docs);
    final counts = await _dbCounts();
    final ai = await _readAiHistory(paths.docs);

    // Pure dart:io from here on — off the UI isolate, the tile cache alone
    // can hold tens of thousands of files.
    final r = await Isolate.run(() => _scanDirs(paths, refs));

    return StorageReport(
      db: r.db,
      dbCounts: counts,
      photos: r.photos,
      photosElsewhere: r.photosElsewhere,
      unusedPhotos: r.unusedPhotos,
      tiles: r.tiles,
      ai: r.ai,
      aiSessions: ai?.sessions ?? 0,
      aiMessages: ai?.messages ?? 0,
      regions: r.regions,
      temp: r.temp,
      tempSkippedRecent: r.tempSkippedRecent,
      other: r.other,
    );
  }

  /// Empty the map tile cache. Returns bytes freed.
  Future<int> cleanTiles() async {
    final paths = await _paths();
    final dir = Directory(p.join(paths.cache, 'explore_map_tiles'));
    final before = await _dirSize(dir);
    await mapTileCacheManager.emptyCache();
    // emptyCache clears the index; sweep any stragglers on disk too.
    if (await dir.exists()) {
      await for (final e in dir.list(recursive: true, followLinks: false)) {
        if (e is File) {
          try {
            await e.delete();
          } catch (_) {}
        }
      }
    }
    return before - await _dirSize(dir);
  }

  /// Delete unreferenced temp files older than the grace window. Same
  /// classification as [scan], so the number shown is the number freed.
  Future<int> cleanTemp() async {
    final paths = await _paths();
    final refs = await _referencedMedia(paths.docs, deleting: true);
    return Isolate.run(() => _sweepTemp(paths, refs, delete: true).bytes);
  }

  /// 删掉没有手账在用的照片，与 [scan] 用同一个判断，看到多少就释放多少。
  Future<int> cleanUnusedPhotos() async {
    final paths = await _paths();
    final refs = await _referencedMedia(paths.docs, deleting: true);
    return Isolate.run(() {
      var freed = 0;
      for (final f in _unusedPhotos(paths.docs, refs)) {
        final size = f.lengthSync();
        f.deleteSync();
        freed += size;
      }
      return freed;
    });
  }

  /// Delete downloaded admin-region boundaries; they re-download on demand.
  Future<int> cleanRegions() async {
    final docs = (await getApplicationDocumentsDirectory()).path;
    final dir = Directory(p.join(docs, 'admin_regions'));
    final before = await _dirSize(dir);
    if (await dir.exists()) {
      try {
        await dir.delete(recursive: true);
      } catch (_) {}
    }
    return before - await _dirSize(dir);
  }

  /// VACUUM the database (after a WAL checkpoint) and return bytes freed.
  /// Reclaims pages left behind by deleted rows; touches no live data.
  Future<int> vacuumDb() async {
    final support = (await getApplicationSupportDirectory()).path;
    final before = await _dbFilesSize(support);
    await _db.customStatement('PRAGMA wal_checkpoint(TRUNCATE)');
    await _db.customStatement('VACUUM');
    return before - await _dbFilesSize(support);
  }

  // ── internals ──

  Future<_Paths> _paths() async => (
        support: (await getApplicationSupportDirectory()).path,
        docs: (await getApplicationDocumentsDirectory()).path,
        cache: (await getTemporaryDirectory()).path,
      );

  Future<DbCounts> _dbCounts() async {
    Future<int> count(String table) async {
      final row = await _db
          .customSelect('SELECT COUNT(*) AS c FROM $table')
          .getSingle();
      return row.read<int>('c');
    }

    return DbCounts(
      await count('track_points'),
      await count('fog_tiles'),
      await count('journal_entries'),
      await count('chat_messages'),
    );
  }

  /// 还有人用的本机照片，任何清理都不能碰：手账的照片栏和正文、没写完的草稿、旅伴聊天，
  /// 以及已经传到图床、手账里换成了网址的那些图的原图（图床上只有缩小版）。
  ///
  /// [deleting]：聊天记录读不出来时不许往下删，否则聊天里的图会被当成没人用的。
  Future<Set<String>> _referencedMedia(String docs,
      {bool deleting = false}) async {
    final used = <String>{};
    final rows = await _db
        .customSelect('SELECT media_paths AS m, rich_content AS r '
            'FROM journal_entries')
        .get();
    for (final row in rows) {
      used.addAll(journalImages(row.read('m'), row.read('r')));
    }
    used.addAll(await JournalDraft.images());
    for (final r in await _uploads.records()) {
      if (used.contains(r.remoteUrl)) used.add(r.localPath);
    }
    final history = await _readAiHistory(docs);
    if (history == null && deleting) {
      throw StateError('旅伴的聊天记录读不出来，里面的照片认不全，先不清理');
    }
    used.addAll(history?.images ?? const []);
    return used.where((path) => path.startsWith('/')).toSet();
  }

  /// 旅伴的聊天记录文件（v2 `{v,sessions:[...]}`，或早先的消息列表）。读不出来返回 null。
  Future<({int sessions, int messages, List<String> images})?> _readAiHistory(
      String docs) async {
    final f = File(p.join(docs, 'ai_companion_history.json'));
    if (!await f.exists()) return (sessions: 0, messages: 0, images: const <String>[]);
    try {
      final j = jsonDecode(await f.readAsString());
      final sessions = j is Map ? j['sessions'] as List : [if (j is List) j];
      final messages = [
        for (final s in sessions)
          ...(s is Map ? s['messages'] as List? ?? const [] : s as List)
      ];
      return (
        sessions: sessions.length,
        messages: messages.length,
        images: [
          for (final m in messages)
            if ((m as Map)['image'] case final String src when src.isNotEmpty)
              src,
        ],
      );
    } catch (_) {
      return null;
    }
  }

  Future<int> _dirSize(Directory dir) async {
    if (!await dir.exists()) return 0;
    var total = 0;
    await for (final e in dir.list(recursive: true, followLinks: false)) {
      if (e is File) {
        try {
          total += await e.length();
        } catch (_) {}
      }
    }
    return total;
  }

  Future<int> _dbFilesSize(String support) async {
    var total = 0;
    for (final suffix in ['', '-wal', '-shm']) {
      final f = File(p.join(support, 'explore_journal.sqlite$suffix'));
      try {
        if (await f.exists()) total += await f.length();
      } catch (_) {}
    }
    return total;
  }
}

typedef _Paths = ({String support, String docs, String cache});

class _ScanResult {
  StorageSlice db = StorageSlice.zero;
  StorageSlice photos = StorageSlice.zero;
  int photosElsewhere = 0;
  StorageSlice unusedPhotos = StorageSlice.zero;
  StorageSlice tiles = StorageSlice.zero;
  StorageSlice ai = StorageSlice.zero;
  StorageSlice regions = StorageSlice.zero;
  StorageSlice temp = StorageSlice.zero;
  int tempSkippedRecent = 0;
  StorageSlice other = StorageSlice.zero;
}

/// Synchronous directory classification — runs inside [Isolate.run].
_ScanResult _scanDirs(_Paths paths, Set<String> refs) {
  final r = _ScanResult();

  StorageSlice add(StorageSlice s, int bytes) =>
      StorageSlice(s.bytes + bytes, s.count + 1);

  int sizeOf(FileSystemEntity e) {
    try {
      return (e as File).lengthSync();
    } catch (_) {
      return 0;
    }
  }

  // 不在 journal_media 里的照片在原处量；那个目录下面单独扫。
  final photosPrefix = p.join(paths.docs, _photosDir);
  for (final path in refs) {
    final f = File(path);
    if (File(p.join(photosPrefix, p.basename(path))).existsSync()) continue;
    if (f.existsSync()) {
      r.photos = add(r.photos, f.lengthSync());
    } else {
      r.photosElsewhere++;
    }
  }
  for (final f in _unusedPhotos(paths.docs, refs)) {
    r.unusedPhotos = add(r.unusedPhotos, f.lengthSync());
  }

  // Support dir: database files vs everything else (pending track buffer...).
  final support = Directory(paths.support);
  if (support.existsSync()) {
    for (final e in support.listSync(recursive: true, followLinks: false)) {
      if (e is! File) continue;
      final name = p.basename(e.path);
      if (name.startsWith('explore_journal.sqlite')) {
        r.db = add(r.db, sizeOf(e));
      } else {
        r.other = add(r.other, sizeOf(e));
      }
    }
  }

  // Documents dir: AI history and region cache are their own buckets.
  // `flutter_assets/` also lives here on Android (the engine puts debug
  // kernel blobs etc. under app_flutter) — that's program payload, not user
  // data, so it must not show up in the report at all.
  final docs = Directory(paths.docs);
  final regionsPrefix = p.join(paths.docs, 'admin_regions');
  final assetsPrefix = p.join(paths.docs, 'flutter_assets');
  if (docs.existsSync()) {
    for (final e in docs.listSync(recursive: true, followLinks: false)) {
      if (e is! File) continue;
      if (p.isWithin(assetsPrefix, e.path)) continue;
      if (p.isWithin(p.join(paths.docs, _exportsDir), e.path)) continue;
      if (refs.contains(e.path) && !p.isWithin(photosPrefix, e.path)) {
        continue; // counted as photos already
      }
      if (p.basename(e.path) == 'ai_companion_history.json') {
        r.ai = add(r.ai, sizeOf(e));
      } else if (p.isWithin(photosPrefix, e.path)) {
        r.photos = add(r.photos, sizeOf(e));
      } else if (p.isWithin(regionsPrefix, e.path)) {
        r.regions = add(r.regions, sizeOf(e));
      } else {
        r.other = add(r.other, sizeOf(e));
      }
    }
  }

  // Cache dir: tile cache is its own bucket; referenced photos are excluded;
  // the rest is the cleanable temp bucket (same judgement as the sweep).
  final tilesDir = Directory(p.join(paths.cache, 'explore_map_tiles'));
  if (tilesDir.existsSync()) {
    for (final e in tilesDir.listSync(recursive: true, followLinks: false)) {
      if (e is File) r.tiles = add(r.tiles, sizeOf(e));
    }
  }
  final sweep = _sweepTemp(paths, refs, delete: false);
  r.temp = StorageSlice(sweep.bytes, sweep.count);
  r.tempSkippedRecent = sweep.skippedRecent;

  return r;
}

const _photosDir = 'journal_media';

/// 旧版把导出的文件留在这里，从没清过，用户也打不开这个目录。
const _exportsDir = 'exports';

/// 没有手账在用、也放够了日子的照片。按文件名比对：手账里存的是绝对路径，换设备恢复之后
/// 目录会变，文件名不会。
List<File> _unusedPhotos(String docs, Set<String> refs) {
  final dir = Directory(p.join(docs, _photosDir));
  if (!dir.existsSync()) return const [];
  final used = refs.map(p.basename).toSet();
  final cutoff = DateTime.now().subtract(StorageInspector.unusedPhotoAge);
  return [
    for (final e in dir.listSync(followLinks: false))
      if (e is File &&
          !used.contains(p.basename(e.path)) &&
          e.lastModifiedSync().isBefore(cutoff))
        e,
  ];
}

/// Shared temp-file judgement for both the panel numbers (`delete: false`)
/// and the actual cleanup (`delete: true`) — one code path, so what the user
/// sees is what gets freed. Skips the tile cache subtree, every referenced
/// photo, and files newer than [StorageInspector.tempGraceMs].
/// 旧版的导出目录一并算上，见 [_exportsDir]。
({int bytes, int count, int skippedRecent}) _sweepTemp(
  _Paths paths,
  Set<String> refs, {
  required bool delete,
}) {
  final tilesPrefix = p.join(paths.cache, 'explore_map_tiles');
  final cutoff = DateTime.now()
      .subtract(const Duration(milliseconds: StorageInspector.tempGraceMs));
  var bytes = 0;
  var count = 0;
  var skippedRecent = 0;

  for (final e in [
    for (final dir in [paths.cache, p.join(paths.docs, _exportsDir)])
      if (Directory(dir).existsSync())
        ...Directory(dir).listSync(recursive: true, followLinks: false),
  ]) {
    if (e is! File) continue;
    if (e.path == tilesPrefix || p.isWithin(tilesPrefix, e.path)) continue;
    if (refs.contains(e.path)) continue;
    int size;
    DateTime mtime;
    try {
      final st = e.statSync();
      size = st.size;
      mtime = st.modified;
    } catch (_) {
      continue;
    }
    if (mtime.isAfter(cutoff)) {
      skippedRecent++;
      continue;
    }
    if (delete) {
      try {
        e.deleteSync();
      } catch (_) {
        continue;
      }
    }
    bytes += size;
    count++;
  }
  return (bytes: bytes, count: count, skippedRecent: skippedRecent);
}
