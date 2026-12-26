import 'dart:convert';
import 'dart:io';

import 'package:drift/drift.dart' show driftRuntimeOptions;
import 'package:drift/native.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:explore_journal/data/db/database.dart';
import 'package:explore_journal/services/backup/backup_service.dart';
import 'package:explore_journal/services/backup/backup_zip.dart';
import 'package:explore_journal/services/fog/fog_cells.dart';
import 'package:explore_journal/services/fog/fog_engine.dart';

/// 已经发布的版本真的导出来的备份（由当时的代码生成，坐标是编的），要原样收得下。
void main() {
  driftRuntimeOptions.dontWarnAboutMultipleDatabases = true;

  for (final (version, tables) in [('1.0.0', 9), ('0.2.0', 11)]) {
    for (final clear in [false, true]) {
      test('$version（库 $tables）导出的备份${clear ? '，先清空再导入' : ''}：一样不少',
          () async {
        SharedPreferences.setMockInitialValues({});
        final db = AppDb.forTesting(NativeDatabase.memory());
        addTearDown(db.close);
        final zip = ZipEntries.bytes(base64Decode(
            File('test/fixtures/backup-$version.zip.b64')
                .readAsStringSync()
                .replaceAll('\n', '')));
        final home = (await db.allLayers()).single.id;
        // 编号和备份里的错开：图层要按 uuid 认，不能照抄编号。
        for (final name in ['别的', '另一个']) {
          await db.insertLayer(TrackLayersCompanion.insert(
              name: name, colorValue: 0, createdAt: DateTime(2020)));
        }
        for (var i = 0; i < 2; i++) {
          final got = await BackupService(db).importFromFiles(zip,
              modules: BackupService.allModules.toSet(),
              clearBeforeImport: clear,
              restore: true,
              credentialsPassword: '口令123');
          expect(got.errors, isEmpty);
          expect(got.warnings, everyElement(contains('换上了备份里的')));
        }

        final layers = {for (final l in await db.allLayers()) l.id: l.uuid};
        expect(layers.values,
            containsAll([kDefaultLayerUuid, 'layer-hike', 'layer-work']));
        expect(layers, hasLength(clear ? 3 : 5));
        if (!clear) expect(layers[home], kDefaultLayerUuid);

        final journals = await db.select(db.journalEntries).get();
        expect({
          for (final j in journals) j.uuid: (j.title, layers[j.layerId]),
        }, {
          'j-1': ('成都', kDefaultLayerUuid),
          'j-2': ('重庆', 'layer-hike'),
          'j-3': ('上班路上', 'layer-work'),
          'j-old': ('没改过', 'layer-hike'),
        });
        final old = journals.firstWhere((j) => j.uuid == 'j-old');
        expect((old.time, old.lat, old.lng, old.richContent, old.updatedAt),
            (DateTime(2024, 5, 1, 8, 30), -33.5, -70.1, '正文', null));
        expect(old.mediaPaths, contains('https://img/b.jpg'));

        // 每个图层走了 20 个点，默认图层还有手动补亮的一个。
        final points = await db.select(db.trackPoints).get();
        expect({
          for (final uuid in layers.values)
            uuid: points.where((p) => layers[p.layerId] == uuid).length,
        }, {
          kDefaultLayerUuid: 21,
          'layer-hike': 23,
          'layer-work': 22,
          if (!clear)
            for (final uuid in layers.values)
              if (!const {kDefaultLayerUuid, 'layer-hike', 'layer-work'}
                  .contains(uuid))
                uuid: 0,
        });
        final south = points.firstWhere((p) => p.uuid == 'w20');
        expect(
            (south.time, south.lat, south.lng, south.accuracy, south.altitude),
            (DateTime(2024, 2, 28, 23, 55), -33.9, -70.6, 6.5, 512.25));

        // 手动补亮的一大片整块还在，走过的变成细线。
        final fog = FogCells();
        for (final r
            in await db.fogTilesForLayers(layers.keys.toList(), FogEngine.tileZoom)) {
          fog.addBlock(r.tileX, r.tileY, r.bitmap);
        }
        final dab = FogCells()
          ..addDisc(FogEngine.lngToGlobalX(100.2), FogEngine.latToGlobalY(25),
              (80 / FogEngine.metersPerPixelAt(25)).floor());
        expect(dab.minus(fog).count, 0);
        expect(fog.contains(FogEngine.lngToGlobalX(-70.6 + 10 * 0.0002),
            FogEngine.latToGlobalY(-33.9 + 10 * 0.0001)), isTrue);

        if (tables == 11) {
          final v = await db.select(db.visits).getSingle();
          expect((v.uuid, layers[v.layerId], v.status), ('v-1', 'layer-hike', 1));
          expect((await db.allPlaces()).single.name, '家');
          expect((await db.allMergedTrips()).single.segmentsJson,
              contains('"layer-hike"'));
        }
        expect(await db.select(db.chatMessages).get(), hasLength(2));
        expect(await db.select(db.songFavorites).get(), hasLength(2));
        final settings = jsonDecode((await SharedPreferences.getInstance())
            .getString('app_settings_v1')!) as Map;
        expect(settings['mapStyle'], 'dark');
        expect(settings['oneDriveRefreshToken'], 'SECRET-TOKEN');
      });
    }
  }
}
