import 'package:drift/drift.dart' show Value;
import 'package:flutter/foundation.dart' show debugPrint, kDebugMode, kIsWeb;
import 'package:shared_preferences/shared_preferences.dart';

import '../core/journal_content.dart';
import '../data/db/database.dart';
import '../services/fog/fog_migration.dart';
import '../services/media/journal_media_store.dart';

/// 启动期 DB 维护（从 app 的 post-frame 回调调用一次，不放在 [dbProvider] 里，
/// 让 provider 保持无副作用）。
///
///  * **uuid 回填**——几张表都要全表扫，又排在迷雾首次加载前面，所以每个 schema 版本
///    只跑一次（标记存 prefs）。新写入的行都带 uuid，这里只是兜底。
///  * **没有图层的内容各归其位**——每次都跑。所有渲染层都按图层驱动，图层没了，它的
///    内容就显示不出来，见 [AppDb.ensureLayersForContent]。
///  * **队友轨迹 GC**——每次都跑，先探针再删，没过期行时零写入。
///  * **没人用的到访地点**——每次都清，见 [AppDb.dropUnusedPlaces]。
///  * **抢救缓存里的手账照片**——每次都跑，见 [rescueCachedPhotos]。
///
/// 行数探针只在 debug 构建或 [probe] 显式打开时输出：8 次 COUNT(*)（含 track_points
/// 与 fog_tiles 两张大表）只为一行日志，release 用户不该为它付这笔启动开销。
abstract final class StartupMaintenance {
  static const prefsKey = 'startup_maint_schema_v';

  static bool needsHeal(SharedPreferences prefs, int schemaVersion) =>
      prefs.getInt(prefsKey) != schemaVersion;
}

Future<void> runStartupDbMaintenance(
  AppDb db, {
  SharedPreferences? prefs,
  bool probe = kDebugMode,
}) async {
  try {
    final p = prefs ?? await SharedPreferences.getInstance();
    if (StartupMaintenance.needsHeal(p, db.schemaVersion)) {
      final fixedIds = await db.backfillMissingUuids();
      if (fixedIds > 0) {
        debugPrint('[DB] backfilled $fixedIds missing uuid(s)');
      }
      await p.setInt(StartupMaintenance.prefsKey, db.schemaVersion);
    }
    final healed = await db.ensureLayersForContent();
    if (healed > 0) {
      debugPrint('[DB] recreated $healed orphaned layer(s) on startup');
    }
    final gced = await db.gcPeerLocations();
    if (gced > 0) debugPrint('[DB] gc peer_locations: $gced');
    await db.dropUnusedPlaces();
    if (!kIsWeb) await rescueCachedPhotos(db);

    if (!probe) return;
    // The probe splits "synced but nothing shows" in one look: zeros → the
    // data never landed (sync); non-zero → data is here and RENDERING is off.
    Future<int> count(String t, [String where = '']) async =>
        (await db.customSelect('SELECT COUNT(*) c FROM $t $where').getSingle())
            .read<int>('c');
    debugPrint('[DB] rows — journal=${await count('journal_entries')} '
        'layers=${await count('track_layers')} '
        'points=${await count('track_points')} '
        'fog=${await count('fog_tiles')} '
        'chat=${await count('chat_messages')} '
        'favorites=${await count('song_favorites')}');
    // uuid coverage on the two identity-critical, low-volume tables — a
    // non-zero "no-uuid" count means sync identity is broken for those rows.
    debugPrint('[DB] no-uuid — '
        "journal=${await count('journal_entries', "WHERE uuid IS NULL OR uuid=''")} "
        "layers=${await count('track_layers', "WHERE uuid IS NULL OR uuid=''")}");
  } catch (e) {
    debugPrint('[DB] startup self-heal/probe failed: $e');
  }
}

/// 手账里有的照片还只存在应用缓存里（早先正文插图直接记了缓存路径，或者当时空间不够没存
/// 下来），系统随时会清掉。趁还在，搬进长期存放处并改写手账。返回搬了几张。
Future<int> rescueCachedPhotos(AppDb db) async {
  final moved = <String, String>{};
  for (final e in await db.journalWithLocalImages()) {
    final images = journalImages(e.mediaPaths, e.richContent);
    for (final src in images) {
      if (isRemoteImage(src) || moved.containsKey(src)) continue;
      final kept = await JournalMediaStore.persist(src);
      if (kept != src) moved[src] = kept;
    }
    if (!images.any(moved.containsKey)) continue;
    await db.transaction(() async {
      final now = await db.journalById(e.id);
      if (now == null) return;
      final next =
          swapImages(now.mediaPaths, now.richContent, (src) => moved[src]);
      if (next == null) return;
      // 只是本机的路径变了，不动修改时间：盖上新时间会压过别的设备上真正的修改。
      await (db.update(db.journalEntries)..where((t) => t.id.equals(e.id)))
          .write(JournalEntriesCompanion(
              mediaPaths: Value(next.mediaPaths),
              richContent: Value(next.richContent)));
    });
  }
  if (moved.isNotEmpty) debugPrint('[DB] 从缓存搬出 ${moved.length} 张手账照片');
  return moved.length;
}

/// 把旧版本的粗迷雾改细（一次性，见 [FogMigration]），排在 [runStartupDbMaintenance]
/// 之后。返回要告诉用户的一句话；没什么可说的（绝大多数启动）返回 null。
///
/// 只要有话说，迷雾就可能变了：几个图层做到一半失败，前面的也已经改写完。
Future<String?> thinLegacyFog(AppDb db) async {
  try {
    return await FogMigration.ensureThin(db)
        ? '旧迷雾已改成和世界迷雾一样的细线，走过的地方都还在'
        : null;
  } on FogMigrationException catch (e) {
    return e.message;
  } catch (e) {
    debugPrint('[DB] 旧迷雾没能改细，下次启动再试：$e');
    return null;
  }
}
