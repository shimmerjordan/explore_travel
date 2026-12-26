import 'dart:io';

import 'package:drift/drift.dart' hide isNull;
import 'package:drift/native.dart';
import 'package:explore_journal/data/db/database.dart';
import 'package:explore_journal/services/fog/fog_cells.dart';
import 'package:explore_journal/services/fog/fog_engine.dart';
import 'package:explore_journal/services/fog/fog_migration.dart';
import 'package:explore_journal/services/fog/fow_compat.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../support/fog_compare.dart';
import '../support/legacy_fog.dart';
import '../support/roundtrip_harness.dart';

/// 真的拿一个 v11 的库文件来升级：上一个发布版（0.1.x）的用户第一次打开新版时走的路。
/// v12 只多了 local_meta 与 fog_sync_bases 两张表，删掉它们、把版本号拨回去就是 v11。
void main() {
  late Directory tmp;
  late File file;

  AppDb open() => AppDb.forTesting(NativeDatabase(file));

  Future<Map<String, int>> counts(AppDb db) async => {
        for (final t in db.allTables)
          if (t != db.localMeta && t != db.fogSyncBases)
            t.actualTableName: await t.count().getSingle(),
      };

  Future<void> backToV11(AppDb db, {bool halfway = false}) async {
    await db.customStatement('DROP TABLE fog_sync_bases');
    if (!halfway) await db.customStatement('DROP TABLE local_meta');
    await db.customStatement('CREATE VIRTUAL TABLE journal_fts '
        "USING fts5(title, content, content_rowid='id')");
    await db.customStatement('PRAGMA user_version = 11');
  }

  setUp(() {
    SharedPreferences.setMockInitialValues({});
    tmp = Directory.systemTemp.createTempSync('ej_v11_');
    file = File('${tmp.path}/explore_journal.sqlite');
    FogMigration.backupRoot = () async => tmp;
  });
  tearDown(() => tmp.deleteSync(recursive: true));

  test('升级后新表可用，原有数据一行不少，接着把旧迷雾改细', () async {
    final roads = FogCells()
      ..addLine(3534000, 1561000, 3534700, 1561240)
      ..addLine(3534700, 1561240, 3535000, 1561000);
    var db = open();
    await seedRealisticData(db);
    await db.delete(db.fogTiles).go();
    await FogEngine(db).mergeCells(LegacyFog.expand(roads), 1);
    await db.recordTombstones('journal_entries', ['gone']);
    await db.recordFogErase(1, 1, FogEngine.tileZoom, 1, Uint8List(512));
    await backToV11(db);
    final before = await counts(db);
    expect(before.values.where((n) => n > 0), hasLength(8),
        reason: '种子数据要覆盖用户内容的各张表');
    await db.close();

    db = open();
    expect(await counts(db), before);
    expect(
        (await db.customSelect('PRAGMA user_version').getSingle())
            .read<int>('user_version'),
        db.schemaVersion);
    expect(
        await db
            .customSelect("SELECT name FROM sqlite_master WHERE name LIKE '%fts%'")
            .get(),
        isEmpty);
    expect(await db.journalPage(query: '成都'), hasLength(1));
    await db.into(db.fogSyncBases).insert(FogSyncBasesCompanion.insert(
        target: 't', name: 'n', content: Uint8List(1)));
    expect(await db.readMeta('fog_thin'), isNull);

    expect(await FogMigration.ensureThin(db), isTrue);
    await db.close();

    // 再开一次：没有别的升级要做，迷雾也不会再动。
    db = open();
    expect(await FogMigration.ensureThin(db), isFalse);
    final fog = await fogCellsOfLayers(FogEngine(db), [1]);
    expect(matchWithinOne(roads, fog).recall, 1);
    expect(fog.count / roads.count, closeTo(1, .03));
    expect((await counts(db))..remove('fog_tiles'),
        before..remove('fog_tiles'));
    await db.close();
  });

  // v9 是装机最多的旧版本（1.0.0）。升级时先加列、再给几十万个点建索引，最后才写版本号，
  // 中间有好几秒；这时被杀掉，列已经在了，版本号还是旧的。
  test('从更早的版本升到一半断电：加过的列不再加，数据还在', () async {
    var db = open();
    await seedRealisticData(db);
    await backToV11(db);
    for (final t in ['merged_trips', 'visits', 'places']) {
      await db.customStatement('DROP TABLE $t');
    }
    await db.customStatement('PRAGMA user_version = 9');
    final points = await db.trackPoints.count().getSingle();
    await db.close();

    db = open();
    expect(await db.trackPoints.count().getSingle(), points);
    expect((await db.journalPage(query: '成都')), hasLength(1));
    expect(await db.places.count().getSingle(), 0);
    await db.close();
  });

  test('第一次打开时建到一半断电：默认图层只有一个', () async {
    var db = open();
    expect(await db.allLayers(), hasLength(1));
    await db.customStatement('PRAGMA user_version = 0');
    await db.close();

    db = open();
    expect(await db.allLayers(), hasLength(1));
    await db.close();
  });

  test('上次升级到一半被杀掉（只建了一张新表），再打开能接着升', () async {
    var db = open();
    await seedRealisticData(db);
    await backToV11(db, halfway: true);
    final before = await counts(db);
    await db.close();

    db = open();
    expect(await counts(db), before);
    await db.writeMeta('k', 'v');
    expect(await db.select(db.fogSyncBases).get(), isEmpty);
    await db.close();
  });
}
