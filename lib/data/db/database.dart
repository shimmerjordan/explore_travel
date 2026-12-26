import 'dart:convert' show jsonEncode;
import 'dart:math' as math;
import 'package:drift/drift.dart';
import 'package:uuid/uuid.dart';
import '../../core/geo_math.dart' show haversineMeters;
import '../../core/journal_content.dart' show journalMatches;
import 'connection/connection.dart';

part 'database.g.dart';

/// Single source of truth for fresh UUIDs across the insert helpers.
String _newUuid() => const Uuid().v4();

/// Device-independent uuid for the auto-created "默认图层". Fixed (not random)
/// so every device's default layer reconciles into ONE on sync instead of
/// proliferating a copy per device.
const kDefaultLayerUuid = 'default-layer';

class TrackPoints extends Table {
  IntColumn get id => integer().autoIncrement()();
  /// Stable cross-device identity. Used by backup import to skip rows we
  /// already have. Auto-populated on insert when callers don't provide one.
  TextColumn get uuid => text().withDefault(const Constant(''))();
  RealColumn get lat => real()();
  RealColumn get lng => real()();
  DateTimeColumn get time => dateTime()();
  RealColumn get accuracy => real().nullable()();
  RealColumn get altitude => real().nullable()();
  RealColumn get speed => real().nullable()();
  /// Visible trail/point size (full corridor width, in metres) captured at
  /// record time. Stored per-point so changing the size setting only
  /// affects *new* points — historical trails keep the width they were
  /// recorded with. Null on rows predating this column → rendered at the
  /// renderer's default width.
  RealColumn get width => real().nullable()();
  IntColumn get layerId => integer()();
  /// Bit flags (see `PointFlags`; mask before comparing). bit0 = GPS anomaly:
  /// the fix is kept for the record but heat map / visits / stats skip it.
  /// Marked, never deleted — a wrong "anomaly" call is recoverable, a delete
  /// isn't.
  IntColumn get flags => integer().withDefault(const Constant(0))();
}

class TrackLayers extends Table {
  IntColumn get id => integer().autoIncrement()();
  TextColumn get uuid => text().withDefault(const Constant(''))();
  TextColumn get name => text()();
  IntColumn get colorValue => integer()();
  BoolColumn get visible => boolean().withDefault(const Constant(true))();
  TextColumn get tag => text().nullable()();
  DateTimeColumn get createdAt => dateTime()();
  /// Per-layer path/fog style. All nullable — null means "inherit the
  /// global default" (settings.fogColor / fogOpacity / trailWidth), so
  /// existing layers render exactly as before until the user customises
  /// them. [pathColor] is the layer's fog-veil ARGB; [pathOpacity] its
  /// veil opacity (0..1); [pathWidth] the corridor width (metres) applied
  /// to NEWLY recorded points on this layer.
  IntColumn get pathColor => integer().nullable()();
  RealColumn get pathOpacity => real().nullable()();
  RealColumn get pathWidth => real().nullable()();
  /// Last local edit (rename, style, visibility). Sync merges rows by
  /// last-write-wins on this — null (pre-v8 rows, or never edited) loses to
  /// any non-null timestamp.
  DateTimeColumn get updatedAt => dateTime().nullable()();
}

/// Tile-based fog storage. Each row is one tile at a given zoom; the bitmap is
/// a 64x64 grid (512 bytes) of explored sub-cells.
class FogTiles extends Table {
  IntColumn get tileX => integer()();
  IntColumn get tileY => integer()();
  IntColumn get zoom => integer()();
  IntColumn get layerId => integer()();
  BlobColumn get bitmap => blob()();
  DateTimeColumn get updatedAt => dateTime()();
  @override
  Set<Column> get primaryKey => {tileX, tileY, zoom, layerId};
}

/// 地图气泡要的那几样。不带正文：一篇可能几十 KB，地图每停一次就整行读两百篇太重；
/// 点开时再用 [AppDb.journalById] 取整行。
typedef JournalSpot = ({
  int id,
  String title,
  double lat,
  double lng,
  DateTime time,
  String mediaPaths,
});

class JournalEntries extends Table {
  IntColumn get id => integer().autoIncrement()();
  TextColumn get uuid => text().withDefault(const Constant(''))();
  DateTimeColumn get time => dateTime()();
  RealColumn get lat => real()();
  RealColumn get lng => real()();
  TextColumn get title => text()();
  TextColumn get richContent => text().withDefault(const Constant(''))();
  TextColumn get mediaPaths => text().withDefault(const Constant(''))(); // \n separated
  IntColumn get layerId => integer()();
  /// 'public' (默认) | 'private' — drives whether the upload queue routes
  /// images to the public or private GitHub repo.
  TextColumn get level => text().withDefault(const Constant('public'))();
  /// Peer id of the traveler this entry belongs to, or null for "self".
  /// Free-form because peers in this app are P2P UUIDs, not joined records.
  TextColumn get ownerPeerId => text().nullable()();
  /// Last local edit. Sync merges entries by last-write-wins on this — null
  /// (pre-v8 rows, or never edited) loses to any non-null timestamp.
  DateTimeColumn get updatedAt => dateTime().nullable()();
}

class ChatMessages extends Table {
  IntColumn get id => integer().autoIncrement()();
  TextColumn get uuid => text().withDefault(const Constant(''))();
  TextColumn get peerId => text()();
  TextColumn get author => text()();
  TextColumn get content => text()();
  DateTimeColumn get time => dateTime()();
  BoolColumn get outbound => boolean()();
}

class SongFavorites extends Table {
  IntColumn get id => integer().autoIncrement()();
  TextColumn get uuid => text().withDefault(const Constant(''))();
  TextColumn get songId => text()();
  TextColumn get title => text()();
  TextColumn get artist => text()();
  TextColumn get coverUrl => text().nullable()();
  TextColumn get source => text()();
  DateTimeColumn get addedAt => dateTime()();
  RealColumn get lat => real().nullable()();
  RealColumn get lng => real().nullable()();
}

/// Deletion markers for user-content rows. A local delete alone gets
/// resurrected by the next sync merge — the cloud copy still carries the row
/// and UUID-dedup treats it as "new" — so every delete records (table, uuid)
/// here. The backup/sync pipeline always exports these; import first deletes
/// matching local rows, then skips those uuids while merging ("增量减").
/// Garbage-collected at export time after ~180 days.
class Tombstones extends Table {
  /// Logical (SQL) table name, e.g. 'track_points', 'journal_entries'.
  TextColumn get tbl => text()();
  TextColumn get uuid => text()();
  DateTimeColumn get deletedAt => dateTime()();
  @override
  Set<Column> get primaryKey => {tbl, uuid};
}

/// Fog erase markers — the fog counterpart of [Tombstones]. Each row records
/// WHICH pixels of one block the eraser swept ([mask], same 64×64-bit layout
/// as [FogTiles.bitmap], repeated erases OR together) and WHEN ([erasedAt]).
/// Sync merges fog by bitwise union, which alone would resurrect erased
/// pixels from the other side's copy; these masks let the merge clear a
/// pixel from a copy that predates the erase, while bits re-explored AFTER
/// the erase (block updatedAt > erasedAt) survive. GC'd after ~180 days.
class FogErases extends Table {
  IntColumn get tileX => integer()();
  IntColumn get tileY => integer()();
  IntColumn get zoom => integer()();
  IntColumn get layerId => integer()();
  BlobColumn get mask => blob()();
  DateTimeColumn get erasedAt => dateTime()();
  @override
  Set<Column> get primaryKey => {tileX, tileY, zoom, layerId};
}

/// Persisted location pings received from group peers. Lets the playback
/// screen show peers' trails during the same time window, even after the
/// group session ended.
class PeerLocations extends Table {
  IntColumn get id => integer().autoIncrement()();
  TextColumn get peerId => text()();
  TextColumn get peerName => text().withDefault(const Constant(''))();
  RealColumn get lat => real()();
  RealColumn get lng => real()();
  DateTimeColumn get time => dateTime()();
}

/// A named spot the user keeps coming back to — the target of [Visits].
/// Machine-minted (source 0) when a stay is detected somewhere no place
/// exists yet; the user can rename it (→ source 1, name locked against
/// re-geocoding) or fold other places into it.
class Places extends Table {
  IntColumn get id => integer().autoIncrement()();
  TextColumn get uuid => text().withDefault(const Constant(''))();
  TextColumn get name => text()();
  RealColumn get lat => real()();
  RealColumn get lng => real()();
  /// Match radius in metres for attributing new stays (default 100).
  RealColumn get radius => real().withDefault(const Constant(100))();
  /// 0 = auto (detected), 1 = manual (user named / created).
  IntColumn get source => integer().withDefault(const Constant(0))();
  TextColumn get country => text().nullable()();
  TextColumn get province => text().nullable()();
  TextColumn get city => text().nullable()();
  DateTimeColumn get createdAt => dateTime()();
  DateTimeColumn get updatedAt => dateTime().nullable()();
}

/// One stay at a [Places] row: "you were HERE from A to B". Detected from
/// track points (Dawarich's stay-detection pipeline ported to Dart) or
/// created by hand. `status` 0 suggested / 1 confirmed / 2 declined;
/// `deletedAt` is a soft-delete tombstone so the detector never re-suggests
/// a stay the user threw away. Machine rows (status 0, no tombstone) are
/// rebuilt wholesale on every detection run; user rows are anchors.
class Visits extends Table {
  IntColumn get id => integer().autoIncrement()();
  TextColumn get uuid => text().withDefault(const Constant(''))();
  IntColumn get placeId => integer().nullable()();
  IntColumn get layerId => integer()();
  DateTimeColumn get startedAt => dateTime()();
  DateTimeColumn get endedAt => dateTime()();
  RealColumn get lat => real()();
  RealColumn get lng => real()();
  RealColumn get radius => real()();
  IntColumn get pointCount => integer()();
  /// Seconds of silence bridged into this stay (same place, gap > 1 h).
  IntColumn get bridgedSec => integer().withDefault(const Constant(0))();
  IntColumn get status => integer().withDefault(const Constant(0))();
  IntColumn get confidence => integer().withDefault(const Constant(0))();
  TextColumn get confidenceJson => text().withDefault(const Constant(''))();
  IntColumn get detectionVersion => integer().withDefault(const Constant(0))();
  DateTimeColumn get deletedAt => dateTime().nullable()();
  DateTimeColumn get createdAt => dateTime()();
  DateTimeColumn get updatedAt => dateTime().nullable()();
}

/// A user-made bundle of replay sessions ("把这几段合成一次旅行"). Purely
/// referential: [segmentsJson] is a list of `{layer: layerUuid, startMs,
/// endMs}` windows — the underlying track points are never moved or retimed,
/// so layers, fog and sync stay untouched and the bundle survives layer-id
/// remapping on other devices (layers are referenced by uuid).
class MergedTrips extends Table {
  IntColumn get id => integer().autoIncrement()();
  TextColumn get uuid => text().withDefault(const Constant(''))();
  TextColumn get name => text()();
  TextColumn get segmentsJson => text()();
  DateTimeColumn get createdAt => dateTime()();
  DateTimeColumn get updatedAt => dateTime().nullable()();
}

/// 只属于这台设备的进度标记（不同步、不进备份）。需要「和数据一起提交」的才放这里，
/// 比如「迷雾已经细化过」必须与改写后的迷雾落在同一个事务里；普通设置仍在 prefs。
///
/// 旧迷雾改细（FogMigration）的进度也记在这里：[fogThinKey] 是全部做完，后面接
/// `:图层号` 是那一个图层做完。
///
/// [goneLayerKey] 后面接 `:图层号`，记着已经没了的图层原来的 uuid。
/// [deletedLayerKey] 后面接 `:图层 uuid`，是用户在这台设备上删的（不是跟着别处删的）。
/// [visitsKey] 是到访识别算到了哪儿，见 `VisitBuilder`。
@DataClassName('LocalMetaRow')
class LocalMeta extends Table {
  static const fogThinKey = 'fog_thin';
  static const goneLayerKey = 'gone_layer';
  static const deletedLayerKey = 'deleted_layer';
  static const visitsKey = 'visits';
  static const deviceKey = 'device';

  TextColumn get key => text()();
  TextColumn get value => text()();
  @override
  Set<Column> get primaryKey => {key};
}

/// 每个云端目标上的每个迷雾瓦片「上次同步成功时」的内容 —— 三方合并的共同祖先。
///
/// 有了它，两边各自新增了哪些格子、擦掉了哪些格子都能逐格算出来，不用猜时间；只有
/// 远端标签变了的瓦片才需要下载，只有本地变了的瓦片才需要上传。与合并进来的迷雾在
/// 同一个事务里更新，中途断电不会出现「以为同步过、其实没写进去」。
@DataClassName('FogSyncBase')
class FogSyncBases extends Table {
  /// 云端目标（哪个网盘的哪个目录、对应哪个图层）。
  TextColumn get target => text()();

  /// 瓦片文件名（世界迷雾的命名）。
  TextColumn get name => text()();

  /// 远端的版本标签（ETag，或「大小-修改时间」）。
  TextColumn get tag => text().withDefault(const Constant(''))();

  /// 世界迷雾格式的瓦片内容。
  BlobColumn get content => blob()();
  @override
  Set<Column> get primaryKey => {target, name};
}

@DriftDatabase(tables: [
  TrackPoints,
  TrackLayers,
  FogTiles,
  JournalEntries,
  ChatMessages,
  SongFavorites,
  PeerLocations,
  Tombstones,
  FogErases,
  Places,
  Visits,
  MergedTrips,
  LocalMeta,
  FogSyncBases,
])
class AppDb extends _$AppDb {
  AppDb() : super(openConnection());

  /// Test-only: build against an injected executor (e.g. `NativeDatabase.memory()`).
  AppDb.forTesting(super.e);

  /// 后台 isolate 里的第二个入口，连的是界面那边已经打开的同一个库。
  AppDb.attached(DatabaseConnection super.e);

  /// 库是不是开在另一个 isolate 里。测试直接开在当前这个里面。
  Future<bool> get inBackground async =>
      await connection.connectionData != null;

  @override
  int get schemaVersion => 12;

  /// Secondary indexes, created idempotently on every open (so a DB that
  /// predates them gets them without a schema bump, and a fresh one gets
  /// them right after createAll). Every reader of track_points filters by
  /// layer and/or time; without these each map open / replay / stats pass
  /// was a full scan of the whole history.
  static const _indexStatements = <String>[
    'CREATE INDEX IF NOT EXISTS idx_track_points_layer_time '
        'ON track_points(layer_id, time)',
    'CREATE INDEX IF NOT EXISTS idx_track_points_time ON track_points(time)',
    'CREATE INDEX IF NOT EXISTS idx_visits_started ON visits(started_at)',
    'CREATE INDEX IF NOT EXISTS idx_visits_place ON visits(place_id)',
    // fog_tiles 的主键顺序是 (tile_x, tile_y, zoom, layer_id)，而每个读者都按
    // layer_id + zoom 过滤 —— 主键索引对这种查询毫无用处，9 万行全表扫描。
    // 这条索引同时服务全量读（layer+zoom）与录制时的块 bbox 范围读。
    'CREATE INDEX IF NOT EXISTS idx_fog_tiles_layer_zoom '
        'ON fog_tiles(layer_id, zoom, tile_x, tile_y)',
    // recentJournal：每次开地图都 ORDER BY time DESC LIMIT 100。
    'CREATE INDEX IF NOT EXISTS idx_journal_time ON journal_entries(time)',
    // ensureLayersForContent / mergeLayers 按图层聚合。
    'CREATE INDEX IF NOT EXISTS idx_journal_layer ON journal_entries(layer_id)',
    // 同步按 uuid 做行级 LWW。
    'CREATE INDEX IF NOT EXISTS idx_journal_uuid ON journal_entries(uuid)',
    // 橡皮擦 erasePointsAround 的 bbox 扫描（原先全表扫两遍）。
    'CREATE INDEX IF NOT EXISTS idx_track_points_lat_lng '
        'ON track_points(lat, lng)',
    // 回放按时间窗读队友轨迹；GC 按时间删。
    'CREATE INDEX IF NOT EXISTS idx_peer_locations_time '
        'ON peer_locations(time)',
    'CREATE INDEX IF NOT EXISTS idx_fog_erases_layer ON fog_erases(layer_id)',
  ];

  /// 图层行一没，它在本机的编号就认不出是哪个图层了，而轨迹和迷雾还挂在这个编号下面。
  /// 同步是直接按 uuid 删图层行的，所以记在库里，从哪条路删的都漏不掉。用处见
  /// [ensureLayersForContent]。
  static const _rememberGoneLayers =
      'CREATE TRIGGER IF NOT EXISTS track_layers_gone '
      'AFTER DELETE ON track_layers BEGIN '
      'INSERT OR REPLACE INTO local_meta (key, value) '
      "VALUES ('${LocalMeta.goneLayerKey}:' || OLD.id, OLD.uuid); END";

  /// 到访一条不剩，说明被清空了，下次从头识别。清空的地方不止一处，所以也记在库里。
  static const _forgetVisitMark =
      'CREATE TRIGGER IF NOT EXISTS visits_emptied AFTER DELETE ON visits '
      'WHEN NOT EXISTS (SELECT 1 FROM visits) BEGIN '
      "DELETE FROM local_meta WHERE key = '${LocalMeta.visitsKey}'; END";

  @override
  MigrationStrategy get migration => MigrationStrategy(
        beforeOpen: (details) async {
          await customStatement(_rememberGoneLayers);
          await customStatement(_forgetVisitMark);
          for (final s in _indexStatements) {
            await customStatement(s);
          }
        },
        onCreate: (m) async {
          await m.createAll();
          // 上次建到一半断电的话，表和这一行可能已经有了。
          if ((await allLayers()).isNotEmpty) return;
          await into(trackLayers).insert(TrackLayersCompanion.insert(
            name: '默认图层',
            colorValue: 0xFF00BCD4,
            createdAt: DateTime.now(),
            // Stable, device-INDEPENDENT uuid. Without this every device's
            // default layer got a random uuid → they never matched on sync →
            // the default layer proliferated (one per device) and content
            // scattered across the duplicates. A fixed uuid makes all
            // devices' default layers reconcile into one.
            uuid: const Value(kDefaultLayerUuid),
          ));
        },
        onUpgrade: (m, from, to) async {
          if (from < 2) {
            // v2: per-journal privacy level + owner peer id.
            await _addColumn(m, journalEntries, journalEntries.level);
            await _addColumn(m, journalEntries, journalEntries.ownerPeerId);
          }
          if (from < 4) {
            // v4: per-peer location history for playback rewinds.
            await m.createTable(peerLocations);
          }
          if (from < 5) {
            // v5: per-point trail width so the size control only affects
            // newly recorded points. Existing rows stay null and render at
            // the renderer's default width.
            await _addColumn(m, trackPoints, trackPoints.width);
          }
          if (from < 6) {
            // v6: per-layer path/fog style. Null = inherit global default,
            // so existing layers look unchanged until customised.
            await _addColumn(m, trackLayers, trackLayers.pathColor);
            await _addColumn(m, trackLayers, trackLayers.pathOpacity);
            await _addColumn(m, trackLayers, trackLayers.pathWidth);
          }
          if (from < 7) {
            // v7: deletion tombstones so deletes propagate through sync.
            await m.createTable(tombstones);
          }
          if (from < 8) {
            // v8: last-write-wins merge metadata. updatedAt lets sync apply
            // EDITS to existing rows (imports used to skip any known uuid, so
            // edits never propagated); fog_erases records erased pixels so
            // the fog union-merge doesn't resurrect them.
            await _addColumn(m, journalEntries, journalEntries.updatedAt);
            await _addColumn(m, trackLayers, trackLayers.updatedAt);
            await m.createTable(fogErases);
          }
          if (from < 3) {
            // v3: stable UUID on every user-content table so backup
            // import can dedup across devices instead of inserting clones
            // every time. Existing rows get a fresh UUID right away —
            // this happens once per existing row at migration time.
            await _addColumn(m, trackPoints, trackPoints.uuid);
            await _addColumn(m, trackLayers, trackLayers.uuid);
            await _addColumn(m, journalEntries, journalEntries.uuid);
            await _addColumn(m, chatMessages, chatMessages.uuid);
            await _addColumn(m, songFavorites, songFavorites.uuid);
            // SQLite has lower(hex(randomblob(16))) — formats as a 32-char
            // hex string. Good enough as an identity (collision odds 1/2^128).
            const expr = "lower(hex(randomblob(16)))";
            await customStatement(
                "UPDATE track_points  SET uuid = $expr WHERE uuid = ''");
            await customStatement(
                "UPDATE track_layers  SET uuid = $expr WHERE uuid = ''");
            await customStatement(
                "UPDATE journal_entries SET uuid = $expr WHERE uuid = ''");
            await customStatement(
                "UPDATE chat_messages SET uuid = $expr WHERE uuid = ''");
            await customStatement(
                "UPDATE song_favorites SET uuid = $expr WHERE uuid = ''");
          }
          if (from < 9) {
            // v9: converge the per-device default layer onto a stable uuid so
            // it stops proliferating across devices. Re-stamp the ORIGINAL
            // default (lowest id) — but only if no layer already holds the
            // stable uuid, to avoid a duplicate-uuid collision.
            final has = await customSelect(
                "SELECT 1 FROM track_layers WHERE uuid = ? LIMIT 1",
                variables: [Variable.withString(kDefaultLayerUuid)]).get();
            if (has.isEmpty) {
              await customStatement(
                "UPDATE track_layers SET uuid = ? "
                "WHERE id = (SELECT MIN(id) FROM track_layers)",
                [kDefaultLayerUuid],
              );
            }
          }
          if (from < 10) {
            // v10: GPS anomaly flag on points + visits/places (stay detection).
            await _addColumn(m, trackPoints, trackPoints.flags);
            await m.createTable(places);
            await m.createTable(visits);
          }
          if (from < 11) {
            // v11: user-named bundles of replay sessions.
            await m.createTable(mergedTrips);
          }
          if (from < 12) {
            // v12：本机进度标记 + 迷雾瓦片的同步基线；手账的全文索引不要了。
            await m.createTable(localMeta);
            await m.createTable(fogSyncBases);
            await customStatement('DROP TABLE IF EXISTS journal_fts');
          }
        },
      );

  /// 升级的每一步都各自落盘，版本号要等全部做完（包括给几十万个点建索引，好几秒）才写。
  /// 中间断电的话下次会从头再来，所以每一步都要能重复做；SQLite 加列没有「没有才加」的写法。
  Future<void> _addColumn(
      Migrator m, TableInfo<Table, dynamic> table, GeneratedColumn column) async {
    final has = await customSelect(
      'SELECT 1 FROM pragma_table_info(?) WHERE name = ?',
      variables: [
        Variable.withString(table.actualTableName),
        Variable.withString(column.name),
      ],
    ).get();
    if (has.isEmpty) await m.addColumn(table, column);
  }

  // ─── 本机进度标记 ───

  Future<String?> readMeta(String key) async => (await (select(localMeta)
            ..where((t) => t.key.equals(key)))
          .getSingleOrNull())
      ?.value;

  /// [value] 为 null 时删除。
  Future<void> writeMeta(String key, String? value) async {
    if (value == null) {
      await (delete(localMeta)..where((t) => t.key.equals(key))).go();
      return;
    }
    await into(localMeta).insertOnConflictUpdate(
        LocalMetaCompanion.insert(key: key, value: value));
  }

  int? _deviceTag;

  /// 这台设备的编号（1 到 65535），头一次用的时候随机取，只留在本机。同一个人的手机和车机
  /// 恢复了同一份备份，靠它才分得开：谁录的点（`PointFlags.sourceOf`）、组队里谁是谁。
  Future<int> deviceTag() async =>
      _deviceTag ??
      await transaction(() async {
        final saved = int.tryParse(await readMeta(LocalMeta.deviceKey) ?? '');
        final tag = saved ?? 1 + math.Random().nextInt(0xFFFF);
        if (saved == null) await writeMeta(LocalMeta.deviceKey, '$tag');
        return _deviceTag = tag;
      });

  Stream<List<TrackLayer>> watchLayers() => select(trackLayers).watch();
  Future<List<TrackLayer>> allLayers() => select(trackLayers).get();

  /// 没处可去的内容归这里：默认图层，没有就编号最小的；一个图层都没有时为空。
  Future<int?> _homeLayer() async => (await customSelect(
        'SELECT id FROM track_layers ORDER BY uuid <> ?, id LIMIT 1',
        variables: [Variable.withString(kDefaultLayerUuid)],
      ).getSingleOrNull())
          ?.read<int>('id');

  /// 哪些图层号下面有内容。挨个往后找下一个不同的图层号，几百万个点也只查几次索引。
  Future<Set<int>> _layersInUse() async => {
        for (final t in [
          'track_points',
          'fog_tiles',
          'journal_entries',
          'visits',
        ])
          for (final r in await customSelect(
            'WITH RECURSIVE l(id) AS (SELECT MIN(layer_id) FROM $t UNION ALL '
            'SELECT (SELECT MIN(layer_id) FROM $t WHERE layer_id > l.id) '
            'FROM l WHERE l.id IS NOT NULL) '
            'SELECT id FROM l WHERE id IS NOT NULL',
          ).get())
            r.read<int>('id'),
      };

  /// 地图、轨迹、手账都按图层画，内容挂在一个不存在的图层上就什么都看不见。这里给它们
  /// 找到归宿，返回新建了几个图层。启动时和每次导入之后都要跑。
  ///
  ///  * 别的设备删掉、并走了这个图层：照它说的办，见 [_settleGoneLayer]。
  ///  * 图层表坏了、只恢复了一半：按原来的编号把图层补回来，内容不用动。补的 uuid 由编号
  ///    算出来，几台设备各自修复也还是同一个图层；它的删除记录要一并划掉，不然下次同步又
  ///    删，删了又补，没完没了。
  Future<int> ensureLayersForContent() async {
    // 从备份里找回来的图层，当初怎么没的就不作数了。
    await customUpdate(
      "DELETE FROM tombstones WHERE tbl = 'track_layers' AND uuid LIKE '%>%' "
      "AND SUBSTR(uuid, 1, INSTR(uuid, '>') - 1) IN "
      '(SELECT uuid FROM track_layers)',
      updateKind: UpdateKind.delete,
    );
    await _settleTrips();
    final live = {for (final l in await allLayers()) l.id};
    final orphans = (await _layersInUse()).difference(live).toList()..sort();
    if (orphans.isEmpty && live.isNotEmpty) return 0;
    return transaction(() async {
      var made = 0;
      Future<void> make(int? id, String uuid, String name) async {
        await _clearLayerTombstone(uuid);
        await into(trackLayers).insert(TrackLayersCompanion.insert(
          id: Value.absentIfNull(id),
          name: name,
          colorValue: 0xFF00BCD4,
          createdAt: DateTime.now(),
          uuid: Value(uuid),
          updatedAt: Value(DateTime.now()),
        ));
        made++;
      }

      for (final id in orphans) {
        final uuid = await readMeta('${LocalMeta.goneLayerKey}:$id') ??
            (id == 1 ? kDefaultLayerUuid : '');
        if (await _settleGoneLayer(id, uuid)) continue;
        await (uuid == kDefaultLayerUuid
            ? make(id, kDefaultLayerUuid, '默认图层')
            : make(id, 'recovered-layer-$id', '图层 $id'));
      }
      if (await _homeLayer() == null) {
        await make(null, kDefaultLayerUuid, '默认图层');
      }
      return made;
    });
  }

  /// 占位的图层的修改时间：真的那份一收到就换掉它，不管那份记没记时间。
  static final notSynced = DateTime.fromMillisecondsSinceEpoch(0);

  /// 图层的墓碑只说「这个图层没了」，里面的东西怎么办要另记一条（同一张表，跟着同步走）：
  /// `图层>` = 连轨迹、迷雾一起删；`图层>目标` = 并进了目标图层。旧版本和同步代码把它当成
  /// 一个不存在的图层，没有影响。
  static String _fate(String uuid, [String into = '']) => '$uuid>$into';

  /// 合并的行程按 uuid 认图层，图层并走了要跟着改，不然再也找不到那几段。
  Future<void> _retargetTrips(String from, String dest, {bool edited = false}) =>
      customUpdate(
        'UPDATE merged_trips SET segments_json = REPLACE(segments_json, ?1, ?2)'
        '${edited ? ', $_movedAt' : ''} WHERE INSTR(segments_json, ?1)',
        variables: [Variable.withString('"$from"'), Variable.withString('"$dest"')],
        updates: {mergedTrips},
        updateKind: UpdateKind.update,
      );

  /// 同一个图层在两台设备上各有各的 uuid，本机的 [from] 已经统一成 [to]。并进它的图层、合并的
  /// 行程，记的还是原来的，都要能跟着找过去。
  Future<void> layerRenumbered(String from, String to) async {
    await _retargetTrips(from, to);
    // 默认图层每台设备上都有，不用找。
    if (from == kDefaultLayerUuid) return;
    await recordTombstones('track_layers', [from, _fate(from, to)]);
  }

  /// 别的设备送来的行程，可能还指着这边已经并走的图层。
  Future<void> _settleTrips() async {
    final uuids = {for (final l in await allLayers()) l.id: l.uuid};
    for (final uuid in await tombstonedUuids('track_layers')) {
      final fate = await layerFate(uuid);
      if (fate == null || fate.until != null) continue;
      await _retargetTrips(uuid, uuids[fate.dest]!);
    }
  }

  /// 图层号 [id] 原来的 uuid 是 [uuid]。知道它是怎么没的就照着安置下面的内容，返回 true。
  Future<bool> _settleGoneLayer(int id, String uuid) async {
    if (uuid.isEmpty) return false;
    // 同一个图层换了个编号回来了。
    final again = await (select(trackLayers)
          ..where((l) => l.uuid.equals(uuid))
          ..limit(1))
        .getSingleOrNull();
    if (again != null) {
      await _absorbLayer(id, again.id);
      return true;
    }
    final fate = await layerFate(uuid);
    if (fate == null) return false;
    if (fate.until != null) await _dropLayerContent(id, until: fate.until);
    var dest = fate.dest;
    if (fate.missing case final uuid?) {
      // 先按它的编号占个位：放进默认图层的话，等收到了也分不回来。
      dest = await into(trackLayers).insert(TrackLayersCompanion.insert(
        name: '还没同步完的图层',
        colorValue: 0xFF00BCD4,
        createdAt: DateTime.now(),
        uuid: Value(uuid),
        updatedAt: Value(notSynced),
      ));
    }
    await _absorbLayer(id, dest, at: fate.at);
    return true;
  }

  /// 图层 [uuid] 已经没了，里面的东西该归哪个图层；[until] 不为空时，这之前的都跟着删掉
  /// 了。[at] 是它没了的时刻。[missing] 是它并进去的那个图层，还没同步到这台设备。没有删除
  /// 记录、或者该把它原样补回来的，返回 null。
  Future<({int dest, DateTime? until, DateTime at, String? missing})?>
      layerFate(String uuid) async {
    final gone = await (select(tombstones)
          ..where((t) => t.tbl.equals('track_layers'))
          // 几台设备处理得不一样时后来的算数，但并走总是压过删掉：宁可多留。
          ..orderBy([
            (t) => OrderingTerm.desc(t.uuid.like('%>')),
            (t) => OrderingTerm.asc(t.deletedAt),
          ]))
        .get();
    var at = gone.where((t) => t.uuid == uuid).firstOrNull?.deletedAt;
    if (at == null || uuid.contains('>')) return null;
    final fates = <String, ({String into, DateTime at})>{};
    for (final t in gone) {
      final i = t.uuid.indexOf('>');
      if (i < 0) continue;
      fates[t.uuid.substring(0, i)] =
          (into: t.uuid.substring(i + 1), at: t.deletedAt);
    }
    final layers = {for (final l in await allLayers()) l.uuid: l.id};
    int? dest;
    DateTime? until;
    String? missing;
    // 并进去的那个后来也许又被并走、删掉了，一路找下去。走过的划掉，免得两台设备互相并成
    // 一个圈。
    for (var fate = fates.remove(uuid); fate != null;) {
      at = fate.at;
      dest = layers[fate.into];
      if (fate.into.isEmpty) until = at;
      missing = dest == null && fate.into.isNotEmpty ? fate.into : null;
      fate = dest == null ? fates.remove(fate.into) : null;
    }
    if (missing == kDefaultLayerUuid || gone.any((t) => t.uuid == missing)) {
      missing = null;
    }
    if (dest == null && uuid == kDefaultLayerUuid) {
      // 默认图层在每台设备上生来就是同一个 uuid，别处删掉的不是这台的内容。
      return null;
    }
    // 只有一条光秃秃的墓碑，是旧版本删的或并走的，分不清，全留下。
    dest ??= await _homeLayer();
    return dest == null
        ? null
        : (dest: dest, until: until, at: at!, missing: missing);
  }

  /// Drop a stale track_layers tombstone (a layer being restored/recovered).
  Future<void> _clearLayerTombstone(String uuid) => (delete(tombstones)
        ..where((t) => t.tbl.equals('track_layers') & t.uuid.equals(uuid)))
      .go();

  /// Wipe every layer and re-home ALL content onto ONE fresh default layer.
  /// This is what "清除本机图层" means to the user — a clean slate, exactly one
  /// layer left — as opposed to [ensureLayersForContent], which deliberately
  /// recreates one layer per distinct orphaned id (grouping-preserving
  /// corruption recovery). Without this, clearing layers immediately springs
  /// them all back because points/fog still reference their ids.
  /// Returns the new default layer's local id.
  Future<int> resetContentToDefaultLayer() async {
    return transaction(() async {
      await delete(trackLayers).go();
      await _clearLayerTombstone(kDefaultLayerUuid);
      final id = await into(trackLayers).insert(TrackLayersCompanion.insert(
        name: '默认图层',
        colorValue: 0xFF00BCD4,
        createdAt: DateTime.now(),
        uuid: const Value(kDefaultLayerUuid),
        updatedAt: Value(DateTime.now()),
      ));
      for (final t in ['track_points', 'journal_entries', 'visits']) {
        await customUpdate('UPDATE $t SET layer_id = ?',
            variables: [Variable.withInt(id)], updateKind: UpdateKind.update);
      }
      await writeMeta(LocalMeta.visitsKey, null);
      for (final r in await customSelect(
              'SELECT DISTINCT layer_id AS id FROM fog_tiles')
          .get()) {
        await _moveFog(r.read<int>('id'), id);
      }
      // 从旧到新逐条并过去，同一块留下最近一次的时间。
      final erases = await (select(fogErases)
            ..orderBy([(e) => OrderingTerm.asc(e.erasedAt)]))
          .get();
      await delete(fogErases).go();
      for (final e in erases) {
        await recordFogErase(e.tileX, e.tileY, e.zoom, id, e.mask,
            at: e.erasedAt);
      }
      return id;
    });
  }

  /// 把图层 [from] 的迷雾并进 [dest]，更新时间早于 [at] 的记成 [at]。主键里带着图层号，
  /// 两边都有的块不能直接改号，要把格子合到一起。
  Future<void> _moveFog(int from, int dest, {DateTime? at}) async {
    final any = await (select(fogTiles)
          ..where((f) => f.layerId.equals(from))
          ..limit(1))
        .getSingleOrNull();
    if (any == null) return;
    // 并进来的可能是还没改细的旧迷雾，目标图层要再过一遍。
    await writeMeta('${LocalMeta.fogThinKey}:$dest', null);
    await customUpdate(
      'UPDATE OR IGNORE fog_tiles '
      'SET layer_id = ?, updated_at = MAX(updated_at, IFNULL(?, 0)) '
      'WHERE layer_id = ?',
      variables: [
        Variable.withInt(dest),
        Variable<DateTime>(at),
        Variable.withInt(from),
      ],
      updates: {fogTiles},
      updateKind: UpdateKind.update,
    );
    for (;;) {
      final shared = await customSelect(
        'SELECT a.*, b.bitmap AS under, b.updated_at AS under_at '
        'FROM fog_tiles a JOIN fog_tiles b USING (tile_x, tile_y, zoom) '
        'WHERE a.layer_id = ? AND b.layer_id = ? LIMIT 2000',
        variables: [Variable.withInt(from), Variable.withInt(dest)],
      ).get();
      if (shared.isEmpty) return;
      await batch((b) {
        for (final r in shared) {
          final tile = fogTiles.map(r.data);
          final bits = Uint8List.fromList(r.read<Uint8List>('under'));
          for (var i = 0; i < bits.length && i < tile.bitmap.length; i++) {
            bits[i] |= tile.bitmap[i];
          }
          final times = [
            tile.updatedAt,
            r.read<DateTime>('under_at'),
            if (at != null) at,
          ];
          b.insert(
            fogTiles,
            tile.copyWith(
              layerId: dest,
              bitmap: bits,
              updatedAt: times.reduce((a, b) => a.isAfter(b) ? a : b),
            ),
            mode: InsertMode.insertOrReplace,
          );
          b.delete(fogTiles, tile);
        }
      });
    }
  }

  /// Stamp a stable uuid on any content row that still has an empty one.
  /// Sync identity (dedup + LWW) is keyed on uuid — a row with `uuid=''`
  /// can't be matched across devices, so it silently fails to update AND can
  /// duplicate on re-import ("备份时就出问题"). Migration v3 backfilled once,
  /// but this is a cheap idempotent guard against any row that slipped
  /// through a code path that didn't stamp one. Returns the rows fixed.
  Future<int> backfillMissingUuids() async {
    const expr = "lower(hex(randomblob(16)))";
    var fixed = 0;
    for (final t in [
      'journal_entries',
      'track_layers',
      'track_points',
      'chat_messages',
      'song_favorites',
    ]) {
      fixed += await customUpdate(
        "UPDATE $t SET uuid = $expr WHERE uuid IS NULL OR uuid = ''",
        updateKind: UpdateKind.update,
      );
    }
    return fixed;
  }
  Future<int> insertLayer(TrackLayersCompanion data) =>
      into(trackLayers).insert(_withUuid(data));

  /// Stamp a fresh UUID on a layer companion when the caller didn't
  /// supply one. Keeps backup-import paths (which DO supply uuid) honest
  /// while leaving normal callers terse.
  TrackLayersCompanion _withUuid(TrackLayersCompanion d) =>
      (d.uuid.present && d.uuid.value.isNotEmpty)
          ? d
          : d.copyWith(uuid: Value(_newUuid()));
  /// Every layer edit stamps [TrackLayers.updatedAt] so the edit wins
  /// last-write-wins sync merges against older copies on other devices.
  Future<bool> updateLayer(TrackLayer l) async => update(trackLayers).replace(
      l.copyWith(updatedAt: Value(await _editedAt('track_layers', l.id))));

  /// 显示或藏起一个图层。导入时也用它：地图只画看得见的图层，导进藏着的图层就像没导入。
  ///
  /// 本来就是这样的不动它：改了修改时间，会盖掉别的设备上刚改的名字和颜色。
  Future<void> setLayerVisible(int id, bool visible) async =>
      (update(trackLayers)
            ..where((l) => l.id.equals(id) & l.visible.equals(!visible)))
          .write(TrackLayersCompanion(
              visible: Value(visible),
              updatedAt: Value(await _editedAt('track_layers', id))));

  /// 删图层，连同里面的轨迹、迷雾和到访；手账是用户写的，改归默认图层留下。
  ///
  /// 默认图层在每台设备上生来就是同一个 uuid，删了会连累从没同步过的设备，不给删。
  Future<void> deleteLayer(int id) => transaction(() async {
        final row = await (select(trackLayers)..where((l) => l.id.equals(id)))
            .getSingleOrNull();
        if (row == null || row.uuid == kDefaultLayerUuid) return;
        await recordTombstones(
            'track_layers', [row.uuid, if (row.uuid.isNotEmpty) _fate(row.uuid)]);
        await writeMeta('${LocalMeta.deletedLayerKey}:${row.uuid}', '1');
        await (delete(trackLayers)..where((l) => l.id.equals(id))).go();
        await _dropLayerContent(id);
        final home = await _homeLayer();
        if (home != null) {
          await _absorbLayer(id, home, at: DateTime.now(), edited: true);
        }
      });

  /// 图层 [uuid] 是用户在这台设备上删的。
  Future<bool> deletedHere(String uuid) async =>
      await readMeta('${LocalMeta.deletedLayerKey}:$uuid') != null;

  /// 删掉图层号 [id] 下面的轨迹、迷雾和到访。[until] 之后的留着：那是别的设备删图层时还
  /// 不知道的。
  Future<void> _dropLayerContent(int id, {DateTime? until}) async {
    Expression<bool> old(Column<int> layer, Column<DateTime> at) =>
        layer.equals(id) &
        (until == null
            ? const Constant(true)
            : at.isSmallerOrEqualValue(until));
    await (delete(trackPoints)..where((p) => old(p.layerId, p.time))).go();
    await (delete(fogTiles)..where((f) => old(f.layerId, f.updatedAt))).go();
    await (delete(visits)..where((v) => old(v.layerId, v.startedAt))).go();
  }

  Future<int> insertPoint(TrackPointsCompanion p) =>
      into(trackPoints).insert((p.uuid.present && p.uuid.value.isNotEmpty)
          ? p
          : p.copyWith(uuid: Value(_newUuid())));

  /// Bulk-insert points in one batch (single transaction). Used by track-file
  /// import where a GPX/KML can carry thousands of points — per-row inserts
  /// would be far slower. Stamps a fresh UUID on any row lacking one.
  Future<void> insertPoints(List<TrackPointsCompanion> pts) =>
      batch((b) => b.insertAll(
            trackPoints,
            pts
                .map((p) => (p.uuid.present && p.uuid.value.isNotEmpty)
                    ? p
                    : p.copyWith(uuid: Value(_newUuid())))
                .toList(),
          ));
  /// 所有图层里这段时间的点，按时间，同一秒的按写进来的先后。
  Future<List<TrackPoint>> pointsBetween(DateTime from, DateTime to) =>
      (select(trackPoints)
            ..where((t) => t.time.isBetweenValues(from, to))
            ..orderBy([
              (t) => OrderingTerm.asc(t.time),
              (t) => OrderingTerm.asc(t.id),
            ]))
          .get();
  Future<List<TrackPoint>> pointsForLayer(int layerId) =>
      (select(trackPoints)..where((t) => t.layerId.equals(layerId))).get();

  /// Clean (non-anomaly) points of [layerIds], optionally windowed by time,
  /// ordered by (layer, time) — the shape every analytic reader wants (heat
  /// map, stay detection, stats). Hits idx_track_points_layer_time.
  Future<List<TrackPoint>> cleanPoints(
    List<int> layerIds, {
    DateTime? from,
    DateTime? to,
  }) {
    final q = select(trackPoints)
      ..where((t) {
        var e = t.layerId.isIn(layerIds) &
            t.flags.bitwiseAnd(const Constant(1)).equals(0);
        if (from != null) e = e & t.time.isBiggerOrEqualValue(from);
        if (to != null) e = e & t.time.isSmallerOrEqualValue(to);
        return e;
      })
      ..orderBy([
        (t) => OrderingTerm.asc(t.layerId),
        (t) => OrderingTerm.asc(t.time),
        // 同一秒里的几个点按入库顺序，连线才不会来回跳。
        (t) => OrderingTerm.asc(t.id),
      ]);
    return q.get();
  }

  /// 图层 [layerId] 里落在 [secs] 这些秒上的点，写成 [pointDedupKey] 的样子。导入轨迹文件时
  /// 拿来比，同一个文件导两次、和录过的重叠都不会多出一份。
  ///
  /// 只查这些秒，不查整段时间：几张跨了好几年的照片，会把整个图层都读进来。
  Future<Set<String>> pointDedupKeys(int layerId, Set<int> secs) async {
    final rows = await customSelect(
        'SELECT time, lat, lng FROM track_points WHERE layer_id = ? '
        'AND time IN (SELECT value FROM json_each(?))',
        variables: [Variable(layerId), Variable(jsonEncode([...secs]))]).get();
    return {
      for (final r in rows)
        pointDedupKey(r.data['time'] as int, r.data['lat'] as double,
            r.data['lng'] as double)
    };
  }

  /// 库里的时间只存到秒，文件里的常带毫秒：按毫秒比的话，重导同一个文件会全部重复。
  static String pointDedupKey(int sec, double lat, double lng) =>
      '$sec|${(lat * 1e6).round()}|${(lng * 1e6).round()}';

  /// Earliest / latest point time across all layers (null when empty).
  Future<(DateTime, DateTime)?> pointTimeSpan() async {
    final q = selectOnly(trackPoints)
      ..addColumns([trackPoints.time.min(), trackPoints.time.max()]);
    final row = await q.getSingleOrNull();
    final lo = row?.read(trackPoints.time.min());
    final hi = row?.read(trackPoints.time.max());
    if (lo == null || hi == null) return null;
    return (lo, hi);
  }

  /// Newest sample time stored for a layer, or null if it has no points.
  /// Used to dedup the background sample-buffer drain — only file samples
  /// newer than this were captured while the main isolate wasn't writing.
  Future<DateTime?> lastPointTime(int layerId) async {
    final q = selectOnly(trackPoints)
      ..addColumns([trackPoints.time.max()])
      ..where(trackPoints.layerId.equals(layerId));
    final row = await q.getSingleOrNull();
    return row?.read(trackPoints.time.max());
  }

  Future<FogTile?> getFogTile(int x, int y, int z, int layer) async {
    return (select(fogTiles)
          ..where((t) =>
              t.tileX.equals(x) &
              t.tileY.equals(y) &
              t.zoom.equals(z) &
              t.layerId.equals(layer)))
        .getSingleOrNull();
  }

  Future<void> upsertFogTile(FogTilesCompanion data) =>
      into(fogTiles).insertOnConflictUpdate(data);

  /// Bulk-upsert fog tiles in a single transaction. The composite primary key
  /// (tileX, tileY, zoom, layerId) makes `insertOrReplace` an upsert, so each
  /// row must already carry the FINAL merged bitmap. Used by FOW import, where
  /// a Fog of World "Sync" folder can be ~45k blocks — per-row upserts would be
  /// tens of thousands of separate transactions (minutes on a phone).
  Future<void> batchUpsertFogTiles(List<FogTilesCompanion> rows) =>
      batch((b) =>
          b.insertAll(fogTiles, rows, mode: InsertMode.insertOrReplace));

  Future<List<FogTile>> fogTilesForLayers(List<int> layerIds, int zoom) =>
      (select(fogTiles)
            ..where(
                (t) => t.layerId.isIn(layerIds) & t.zoom.equals(zoom)))
          .get();

  /// Fog tiles for [layerIds] at [zoom] whose block-grid coords fall within an
  /// inclusive (minX..maxX, minY..maxY) window. The map uses this to render
  /// only the on-screen fog bitmap — imported Fog of World data can be ~45k
  /// tiles, so drawing them all every frame is hopeless.
  Future<List<FogTile>> fogTilesInRange(
    List<int> layerIds,
    int zoom,
    int minX,
    int maxX,
    int minY,
    int maxY,
  ) =>
      (select(fogTiles)
            ..where((t) =>
                t.layerId.isIn(layerIds) &
                t.zoom.equals(zoom) &
                t.tileX.isBetweenValues(minX, maxX) &
                t.tileY.isBetweenValues(minY, maxY)))
          .get();

  Future<int> insertJournal(JournalEntriesCompanion j) async {
    final stamped = (j.uuid.present && j.uuid.value.isNotEmpty)
        ? j
        : j.copyWith(uuid: Value(_newUuid()));
    return into(journalEntries).insert(stamped);
  }

  /// 改一篇手账，盖上改动的时间；已经没有这一篇了返回 false。
  Future<bool> updateJournal(int id, JournalEntriesCompanion patch) async =>
      await (update(journalEntries)..where((j) => j.id.equals(id))).write(patch
          .copyWith(updatedAt: Value(await _editedAt('journal_entries', id)))) >
      0;

  /// 表 [table] 里第 [id] 行这次改动该记成什么时候。车机的钟可能慢几小时、停在好几年前，
  /// 照着它记，刚改的反而比改之前的还旧，下次同步就被盖回去了。所以至少比原来记的晚一秒
  /// （库里的时间只到秒）。
  Future<DateTime> _editedAt(String table, int id) async {
    final was = (await customSelect(
                'SELECT updated_at AS at FROM $table WHERE id = ?',
                variables: [Variable.withInt(id)])
            .getSingleOrNull())
        ?.readNullable<DateTime>('at');
    final now = DateTime.now();
    if (was == null) return now;
    final next = was.add(const Duration(seconds: 1));
    return now.isBefore(next) ? next : now;
  }

  Future<List<JournalEntry>> searchJournal(String query) =>
      journalPage(query: query, limit: 100);

  Future<JournalEntry?> journalById(int id) =>
      (select(journalEntries)..where((j) => j.id.equals(id)))
          .getSingleOrNull();

  Future<List<JournalEntry>> recentJournal({int limit = 50}) =>
      journalPage(limit: limit);

  /// 手账从新到旧的一页。[after] 是上一页的最后一篇；[query] 非空时只要标题或正文里含有
  /// 全部关键词的。
  ///
  /// 中文没有词的边界，数据库的全文索引搜「上海」找不到「上海外滩」，所以自己逐篇比对。
  /// 一批一百篇，批与批之间让界面先画，几千篇也不会卡住。
  Future<List<JournalEntry>> journalPage(
      {JournalEntry? after, String query = '', int limit = 50}) async {
    final words = query.trim();
    final batch = words.isEmpty ? limit : 100;
    final found = <JournalEntry>[];
    while (true) {
      final from = after;
      final rows = await (select(journalEntries)
            ..where((j) => from == null
                ? const Constant(true)
                : j.time.isSmallerThanValue(from.time) |
                    (j.time.equals(from.time) & j.id.isSmallerThanValue(from.id)))
            ..orderBy([
              (j) => OrderingTerm.desc(j.time),
              (j) => OrderingTerm.desc(j.id),
            ])
            ..limit(batch))
          .get();
      found.addAll(words.isEmpty
          ? rows
          : rows.where((j) => journalMatches(j.title, j.richContent, words)));
      if (found.length >= limit || rows.length < batch) {
        return found.take(limit).toList();
      }
      after = rows.last;
    }
  }

  /// 照片栏或正文里用到 [src] 这张图的手账。
  Future<List<JournalEntry>> journalUsing(String src) {
    Expression<bool> has(GeneratedColumn<String> column) =>
        FunctionCallExpression<int>('instr', [column, Variable(src)])
            .isBiggerThanValue(0);
    return (select(journalEntries)
          ..where((j) => has(j.mediaPaths) | has(j.richContent)))
        .get();
  }

  /// 照片栏或正文里还有本机照片的手账（传到图床之后换成网址，就不在其中了）。
  Future<List<JournalEntry>> journalWithLocalImages() =>
      (select(journalEntries)
            ..where((j) =>
                j.mediaPaths.like('/%') |
                j.mediaPaths.like('%\n/%') |
                j.richContent.like('%"image":"/%')))
          .get();

  /// 一块经纬度范围里最近写的手账，只取画图钉要的几样（见 [JournalSpot]）。
  Future<List<JournalSpot>> journalSpotsIn({
    required double south,
    required double north,
    required double west,
    required double east,
    int limit = 200,
  }) async {
    final j = journalEntries;
    final rows = await (selectOnly(j)
          ..addColumns([j.id, j.title, j.lat, j.lng, j.time, j.mediaPaths])
          ..where(j.lat.isBetweenValues(south, north) &
              j.lng.isBetweenValues(west, east))
          ..orderBy([OrderingTerm.desc(j.time)])
          ..limit(limit))
        .get();
    return [
      for (final r in rows)
        (
          id: r.read(j.id)!,
          title: r.read(j.title)!,
          lat: r.read(j.lat)!,
          lng: r.read(j.lng)!,
          time: r.read(j.time)!,
          mediaPaths: r.read(j.mediaPaths)!,
        ),
    ];
  }

  /// 离这一点 [meters] 米以内的手账，近的在前。
  Future<List<JournalEntry>> journalNear(double lat, double lng,
      {double meters = 5000, int limit = 200}) {
    final r = meters / 111320;
    // 经度一度的长度随纬度变短，不折算的话在北方会漏掉东西两侧的。
    final kx = math.cos(lat * math.pi / 180).clamp(0.01, 1.0);
    return (select(journalEntries)
          ..where((j) =>
              j.lat.isBetweenValues(lat - r, lat + r) &
              j.lng.isBetweenValues(lng - r / kx, lng + r / kx) &
              _distance2(j, lat, lng, kx).isSmallerThanValue(r * r))
          ..orderBy([
            (j) => OrderingTerm.asc(_distance2(j, lat, lng, kx)),
          ])
          ..limit(limit))
        .get();
  }

  static Expression<double> _distance2(
      $JournalEntriesTable j, double lat, double lng, double kx) {
    final y = j.lat - Constant(lat);
    final x = (j.lng - Constant(lng)) * Constant(kx);
    return y * y + x * x;
  }

  /// 把 [sourceLayerIds] 并进 [destLayerId]，内容一样不少，只有这几个图层没了。
  Future<void> mergeLayers(List<int> sourceLayerIds, int destLayerId) =>
      transaction(() async {
        assert(!sourceLayerIds.contains(destLayerId));
        final now = DateTime.now();
        final uuids = {for (final l in await allLayers()) l.id: l.uuid};
        final dest = uuids[destLayerId] ?? '';
        for (final id in sourceLayerIds) {
          await _absorbLayer(id, destLayerId, at: now, edited: true);
          final uuid = uuids[id] ?? '';
          await recordTombstones('track_layers',
              [uuid, if (uuid.isNotEmpty && dest.isNotEmpty) _fate(uuid, dest)]);
          if (uuid.isNotEmpty) await _retargetTrips(uuid, dest, edited: true);
        }
        await (delete(trackLayers)..where((l) => l.id.isIn(sourceLayerIds)))
            .go();
      });

  /// 跟着图层搬了家的手账、到访、行程只比原来晚一秒：压得过没动过的副本，又不会盖掉别的
  /// 设备上真正改过、还没同步过来的那份。
  static const _movedAt = 'updated_at = IFNULL(updated_at + 1, 0)';

  /// 图层号 [from] 下面的东西全搬进图层 [dest]。
  ///
  /// [at] 是决定这么搬的时刻，迷雾至少记成那时候，才压得过目标图层里更早的擦除。
  /// [edited] = 在这台设备上亲手搬的，见 [_movedAt]；照着别的设备的结果补搬时不动时间。
  Future<void> _absorbLayer(int from, int dest,
      {DateTime? at, bool edited = false}) async {
    final moved = await (update(trackPoints)
          ..where((p) => p.layerId.equals(from)))
        .write(TrackPointsCompanion(layerId: Value(dest)));
    // 两边的轨迹混到了一起，停留得从头认一遍。
    if (moved > 0) await writeMeta(LocalMeta.visitsKey, null);
    for (final table in <TableInfo<Table, dynamic>>[journalEntries, visits]) {
      await customUpdate(
        'UPDATE ${table.actualTableName} SET layer_id = ?1'
        '${edited ? ', $_movedAt' : ''} WHERE layer_id = ?2',
        variables: [Variable.withInt(dest), Variable.withInt(from)],
        updates: {table},
        updateKind: UpdateKind.update,
      );
    }
    await _moveFog(from, dest, at: at);
    // 擦除记录只对它自己那个图层说话，搬过去会把目标图层里走过的路也擦掉。
    await (delete(fogErases)..where((e) => e.layerId.equals(from))).go();
  }

  /// 插入一个「此刻在这里」的点。只给测试播种用：地图上的「添加」只补迷雾，不再
  /// 凭空造一个轨迹点（那会混进回放、热图、到访和里程）。
  Future<int> insertManualPoint({
    required double lat,
    required double lng,
    required int layerId,
    double? width,
  }) =>
      insertPoint(TrackPointsCompanion.insert(
        lat: lat,
        lng: lng,
        time: DateTime.now(),
        layerId: layerId,
        width: Value(width),
      ));

  /// 删掉以 (lat, lng) 为圆心、[radiusMeters] 内的轨迹点。[layerId] 限定只动正在
  /// 编辑的那个图层 —— 迷雾擦除也只擦那一层，别的图层在同一处走过的点不能跟着没。
  Future<int> erasePointsAround(double lat, double lng, double radiusMeters,
      {int? layerId}) async {
    // 先用经纬度框走索引，再按真实距离取圆。
    final dLat = radiusMeters / 111320.0 * 1.01;
    final dLng = dLat / math.max(0.01, math.cos(lat * math.pi / 180.0).abs());
    final near = await (select(trackPoints)
          ..where((p) {
            final box = p.lat.isBetweenValues(lat - dLat, lat + dLat) &
                p.lng.isBetweenValues(lng - dLng, lng + dLng);
            return layerId == null ? box : box & p.layerId.equals(layerId);
          }))
        .get();
    final doomed = [
      for (final p in near)
        if (haversineMeters(lat, lng, p.lat, p.lng) <= radiusMeters) p
    ];
    if (doomed.isEmpty) return 0;
    // Tombstone BEFORE deleting so an erase survives the next sync merge
    // instead of being resurrected from the cloud copy.
    await transaction(() async {
      await recordTombstones('track_points',
          doomed.map((p) => p.uuid).where((u) => u.isNotEmpty));
      for (var i = 0; i < doomed.length; i += 500) {
        final ids = [for (final p in doomed.skip(i).take(500)) p.id];
        await (delete(trackPoints)..where((p) => p.id.isIn(ids))).go();
      }
    });
    return doomed.length;
  }

  /// Delete one journal entry and tombstone its uuid.
  Future<void> deleteJournalById(int id) async {
    final row = await (select(journalEntries)..where((j) => j.id.equals(id)))
        .getSingleOrNull();
    if (row == null) return;
    if (row.uuid.isNotEmpty) {
      await recordTombstones('journal_entries', [row.uuid]);
    }
    await (delete(journalEntries)..where((j) => j.id.equals(id))).go();
  }

  /// Delete one song favorite and tombstone its uuid.
  Future<void> deleteSongFavoriteById(int id) async {
    final row = await (select(songFavorites)..where((f) => f.id.equals(id)))
        .getSingleOrNull();
    if (row == null) return;
    if (row.uuid.isNotEmpty) {
      await recordTombstones('song_favorites', [row.uuid]);
    }
    await (delete(songFavorites)..where((f) => f.id.equals(id))).go();
  }

  // ─── Places & visits（到访地点）──────────────────────────────────────────

  Future<List<Place>> allPlaces() => select(places).get();

  Future<int> insertPlace(PlacesCompanion p) =>
      into(places).insert((p.uuid.present && p.uuid.value.isNotEmpty)
          ? p
          : p.copyWith(uuid: Value(_newUuid())));

  Future<void> updatePlace(int id, PlacesCompanion patch) async =>
      (update(places)..where((p) => p.id.equals(id))).write(
          patch.copyWith(updatedAt: Value(await _editedAt('places', id))));

  /// Delete a place; its visits are re-pointed to [reassignTo] (or left
  /// place-less) so history is never lost with a rename-and-merge.
  Future<void> deletePlace(int id, {int? reassignTo}) async {
    await (update(visits)..where((v) => v.placeId.equals(id)))
        .write(VisitsCompanion(
      placeId: Value(reassignTo),
      updatedAt: Value(DateTime.now()),
    ));
    final row =
        await (select(places)..where((p) => p.id.equals(id))).getSingleOrNull();
    if (row != null && row.uuid.isNotEmpty) {
      await recordTombstones('places', [row.uuid]);
    }
    await (delete(places)..where((p) => p.id.equals(id))).go();
  }
  /// 叫得出名字的地点：用户起过名的，或者查到了名字、有到访在用的。
  Future<List<Place>> namedPlaces() => (select(places)
        ..where((p) =>
            p.source.equals(1) |
            p.name.like('%未命名地点').not() &
                existsQuery(select(visits)
                  ..where((v) =>
                      v.placeId.equalsExp(p.id) &
                      v.deletedAt.isNull() &
                      v.status.equals(2).not()))))
      .get();

  /// 还没问过名字的地点，新的在前。带「 · 未命名地点」的是只查到了城市的旧名字。
  Future<List<Place>> placesToName({int limit = 200}) => (select(places)
        ..where((p) =>
            p.city.isNull() |
            p.source.equals(0) & p.name.like('% · 未命名地点'))
        ..orderBy([(p) => OrderingTerm.desc(p.id)])
        ..limit(limit))
      .get();

  /// 记下查来的地名。名字只在用户没起过时才换；不记修改时间，同步时压不过别的设备上用户
  /// 起的名字。
  Future<void> namePlace(int id,
          {required String name,
          required String country,
          required String province,
          required String city}) =>
      customUpdate(
        'UPDATE places SET country = ?, province = ?, city = ?, name = CASE '
        "WHEN source = 0 AND name LIKE '%未命名地点' THEN ? ELSE name END "
        'WHERE id = ?',
        variables: [
          for (final v in [country, province, city, name])
            Variable.withString(v),
          Variable.withInt(id),
        ],
        updates: {places},
        updateKind: UpdateKind.update,
      );

  /// 清掉机器建的、已经没有到访指着的地点。不留删除记录：别的设备上也许正用着。
  Future<int> dropUnusedPlaces() => customUpdate(
        'DELETE FROM places WHERE source = 0 AND NOT EXISTS '
        '(SELECT 1 FROM visits v WHERE v.place_id = places.id)',
        updates: {places},
        updateKind: UpdateKind.delete,
      );

  /// Visits whose interval intersects [from, to]. Soft-deleted rows are
  /// excluded unless [includeDeleted]; declined rows are included (they're
  /// anchors for the detector) — UI filters on status.
  Future<List<Visit>> visitsBetween(DateTime from, DateTime to,
      {bool includeDeleted = false, List<int>? layerIds}) {
    final q = select(visits)
      ..where((v) {
        var e = v.startedAt.isSmallerOrEqualValue(to) &
            v.endedAt.isBiggerOrEqualValue(from);
        if (!includeDeleted) e = e & v.deletedAt.isNull();
        if (layerIds != null) e = e & v.layerId.isIn(layerIds);
        return e;
      })
      ..orderBy([(v) => OrderingTerm.asc(v.startedAt)]);
    return q.get();
  }

  Future<void> insertVisits(List<VisitsCompanion> rows) => batch((b) =>
      b.insertAll(
          visits,
          rows
              .map((v) => (v.uuid.present && v.uuid.value.isNotEmpty)
                  ? v
                  : v.copyWith(uuid: Value(_newUuid())))
              .toList()));

  /// Hard-delete machine rows (status 0, never touched by the user) — the
  /// detector rebuilds them wholesale; there is nothing to tombstone.
  Future<int> deleteMachineVisits(List<int> ids) => ids.isEmpty
      ? Future.value(0)
      : (delete(visits)
            ..where((v) =>
                v.id.isIn(ids) & v.status.equals(0) & v.deletedAt.isNull()))
          .go();

  Future<void> updateVisit(int id, VisitsCompanion patch) async =>
      (update(visits)..where((v) => v.id.equals(id))).write(
          patch.copyWith(updatedAt: Value(await _editedAt('visits', id))));

  /// Soft delete: the row stays as a tombstone so detection never suggests
  /// this stay again. (A confirmed visit the user deletes is still an anchor.)
  Future<void> softDeleteVisit(int id) => updateVisit(
      id, VisitsCompanion(deletedAt: Value(DateTime.now())));

  /// (placeId → visit count) over live, non-declined visits.
  Future<Map<int, int>> visitCountsByPlace() async {
    final rows = await customSelect(
      'SELECT place_id AS pid, COUNT(*) AS c FROM visits '
      'WHERE deleted_at IS NULL AND status != 2 AND place_id IS NOT NULL '
      'GROUP BY place_id',
      readsFrom: {visits},
    ).get();
    return {for (final r in rows) r.read<int>('pid'): r.read<int>('c')};
  }

  /// Local calendar days (yyyy-mm-dd) that have any clean point, within
  /// [from, to]. Drives the timeline's date strip weight.
  Future<Set<String>> daysWithPoints(DateTime from, DateTime to) async {
    final rows = await customSelect(
      "SELECT DISTINCT date(time, 'unixepoch', 'localtime') AS d "
      'FROM track_points WHERE time BETWEEN ? AND ? AND flags & 1 = 0',
      variables: [
        Variable.withInt(from.millisecondsSinceEpoch ~/ 1000),
        Variable.withInt(to.millisecondsSinceEpoch ~/ 1000),
      ],
      readsFrom: {trackPoints},
    ).get();
    return {for (final r in rows) r.read<String>('d')};
  }

  /// 有轨迹或手账的日子，本地日期 yyyy-MM-dd。轨迹从一天直接跳到下一个有点的日子，不逐点
  /// 扫：录了几年是上千万个点，日子只有一千来个。
  Future<Set<String>> daysWithContent() async {
    const day = "'unixepoch', 'localtime'";
    final rows = await customSelect(
      'WITH RECURSIVE hop(t) AS (SELECT MIN(time) FROM track_points UNION ALL '
      'SELECT (SELECT MIN(time) FROM track_points WHERE time >= '
      "CAST(strftime('%s', date(hop.t, $day, '+1 day'), 'utc') AS INTEGER)) "
      'FROM hop WHERE hop.t IS NOT NULL) '
      'SELECT date(t, $day) AS d FROM hop WHERE t IS NOT NULL '
      'UNION SELECT date(time, $day) FROM journal_entries',
    ).get();
    return {for (final r in rows) r.read<String>('d')};
  }

  Future<List<JournalEntry>> journalBetween(DateTime from, DateTime to) =>
      (select(journalEntries)
            ..where((j) => j.time.isBetweenValues(from, to))
            ..orderBy([(j) => OrderingTerm.asc(j.time)]))
          .get();

  // ─── Merged trips（合并记录）─────────────────────────────────────────────

  Future<List<MergedTrip>> allMergedTrips() => (select(mergedTrips)
        ..orderBy([(t) => OrderingTerm.desc(t.createdAt)]))
      .get();

  Future<int> insertMergedTrip(MergedTripsCompanion t) =>
      into(mergedTrips).insert((t.uuid.present && t.uuid.value.isNotEmpty)
          ? t
          : t.copyWith(uuid: Value(_newUuid())));

  Future<void> renameMergedTrip(int id, String name) async =>
      (update(mergedTrips)..where((t) => t.id.equals(id))).write(
          MergedTripsCompanion(
              name: Value(name),
              updatedAt: Value(await _editedAt('merged_trips', id))));

  /// 解散合并记录：只删这条“捆绑”，原始轨迹段一个点都不动。
  Future<void> deleteMergedTrip(int id) async {
    final row = await (select(mergedTrips)..where((t) => t.id.equals(id)))
        .getSingleOrNull();
    if (row == null) return;
    if (row.uuid.isNotEmpty) {
      await recordTombstones('merged_trips', [row.uuid]);
    }
    await (delete(mergedTrips)..where((t) => t.id.equals(id))).go();
  }

  // ─── Tombstones（增量减）────────────────────────────────────────────────

  /// Record deletion markers. insertOrReplace refreshes deletedAt so a
  /// repeated delete extends the tombstone's GC lifetime.
  Future<void> recordTombstones(String tbl, Iterable<String> uuids) async {
    final now = DateTime.now();
    final rows = [
      for (final u in uuids)
        if (u.isNotEmpty)
          TombstonesCompanion.insert(tbl: tbl, uuid: u, deletedAt: now),
    ];
    if (rows.isEmpty) return;
    await batch(
        (b) => b.insertAll(tombstones, rows, mode: InsertMode.insertOrReplace));
  }

  Future<List<Tombstone>> allTombstones() => select(tombstones).get();

  /// Tombstoned uuids of one logical table — the import skip-set.
  Future<Set<String>> tombstonedUuids(String tbl) async {
    final rows =
        await (select(tombstones)..where((t) => t.tbl.equals(tbl))).get();
    return rows.map((r) => r.uuid).toSet();
  }

  /// Merge tombstones arriving from a backup/sync (keeps the freshest
  /// deletedAt) — used to re-propagate deletes to further devices.
  Future<void> mergeTombstones(List<TombstonesCompanion> rows) async {
    if (rows.isEmpty) return;
    await batch(
        (b) => b.insertAll(tombstones, rows, mode: InsertMode.insertOrReplace));
  }

  /// Drop markers older than [keep] — a delete only needs to outlive every
  /// device's next sync, so ~180 days is generous for personal use.
  Future<int> gcTombstones({Duration keep = const Duration(days: 180)}) =>
      (delete(tombstones)
            ..where((t) =>
                t.deletedAt.isSmallerThanValue(DateTime.now().subtract(keep))))
          .go();

  // ─── Peer location history（队友轨迹持久化）──────────────────────────────

  /// Peer pings inside [from, to], oldest first. Playback used to read the
  /// whole table (one row per ping per peer, forever) and filter in Dart.
  Future<List<PeerLocation>> peerLocationsBetween(DateTime from, DateTime to) =>
      (select(peerLocations)
            ..where((p) => p.time.isBetweenValues(from, to))
            ..orderBy([(p) => OrderingTerm.asc(p.time)]))
          .get();

  /// Drop peer pings older than [keep]. Probe first (same reason as
  /// [gcFogErases]) so a no-op launch doesn't fire a table-update event.
  Future<int> gcPeerLocations({Duration keep = const Duration(days: 30)}) async {
    final cutoff = DateTime.now().subtract(keep);
    final probe = await (select(peerLocations)
          ..where((p) => p.time.isSmallerThanValue(cutoff))
          ..limit(1))
        .get();
    if (probe.isEmpty) return 0;
    return (delete(peerLocations)
          ..where((p) => p.time.isSmallerThanValue(cutoff)))
        .go();
  }

  // ─── Fog erase markers（迷雾增量减）──────────────────────────────────────

  /// Record that the eraser swept the pixels set in [maskBits] of one block.
  /// Repeated erases OR into the existing mask; erasedAt is refreshed so the
  /// newest sweep decides LWW against re-explorations from other devices.
  Future<void> recordFogErase(
    int tileX,
    int tileY,
    int zoom,
    int layerId,
    Uint8List maskBits, {
    DateTime? at,
  }) async {
    final existing = await (select(fogErases)
          ..where((e) =>
              e.tileX.equals(tileX) &
              e.tileY.equals(tileY) &
              e.zoom.equals(zoom) &
              e.layerId.equals(layerId)))
        .getSingleOrNull();
    final merged = Uint8List.fromList(maskBits);
    if (existing != null) {
      final old = existing.mask;
      for (var i = 0; i < merged.length && i < old.length; i++) {
        merged[i] |= old[i];
      }
    }
    await into(fogErases).insert(
      FogErasesCompanion.insert(
        tileX: tileX,
        tileY: tileY,
        zoom: zoom,
        layerId: layerId,
        mask: merged,
        erasedAt: at ?? DateTime.now(),
      ),
      mode: InsertMode.insertOrReplace,
    );
  }

  Future<List<FogErase>> allFogErases() => select(fogErases).get();

  Future<List<FogErase>> fogErasesForLayer(int layerId) =>
      (select(fogErases)..where((e) => e.layerId.equals(layerId))).get();

  /// Drop erase markers older than [keep] — same lifetime as [gcTombstones].
  Future<int> gcFogErases({Duration keep = const Duration(days: 180)}) async {
    final cutoff = DateTime.now().subtract(keep);
    // Probe first: drift fires a table-update notification for every executed
    // DELETE even when 0 rows match, which would invalidate the sync engine's
    // fog export cache on every single export. Only touch the table when
    // there's actually something to collect.
    final probe = await (select(fogErases)
          ..where((e) => e.erasedAt.isSmallerThanValue(cutoff))
          ..limit(1))
        .get();
    if (probe.isEmpty) return 0;
    return (delete(fogErases)
          ..where((e) => e.erasedAt.isSmallerThanValue(cutoff)))
        .go();
  }

  // ─── Sync merge helpers（行级 LWW 更新）─────────────────────────────────

  /// Overwrite an existing journal entry (matched by uuid) with imported
  /// fields. Used by the sync merge when the incoming copy is strictly newer
  /// than ours.
  Future<void> applyJournalUpdateByUuid(
          String uuid, JournalEntriesCompanion data) =>
      (update(journalEntries)..where((j) => j.uuid.equals(uuid))).write(data);
}

