import 'dart:typed_data';

import 'package:archive/archive.dart';
import 'package:drift/native.dart';
import 'package:flutter_test/flutter_test.dart';

import 'package:explore_journal/data/db/database.dart';
import 'package:explore_journal/services/fog/fog_cells.dart';
import 'package:explore_journal/services/fog/fog_engine.dart';
import 'package:explore_journal/services/fog/fow_compat.dart';

import 'support/fog_compare.dart';

FogCells _unzip(Uint8List zip) =>
    parseFowInputs([(name: 'Sync.zip', bytes: zip)]).cells;

/// 世界迷雾数据的解析与导出。用真实 Sync.zip 的往返核对见 fow_codec_test。
void main() {
  late AppDb db;
  late FogEngine fog;

  setUp(() {
    db = AppDb.forTesting(NativeDatabase.memory());
    fog = FogEngine(db);
  });
  tearDown(() => db.close());

  Future<int> newLayer(String name) => db.insertLayer(
        TrackLayersCompanion.insert(
          name: name,
          colorValue: 0xFF00BCD4,
          createdAt: DateTime.now(),
        ),
      );

  test('export → parse → batched import round-trips fog exactly', () async {
    final a = await newLayer('A');
    // Reveal a handful of pixels in different FoW tiles (Beijing, Shanghai,
    // Chengdu) so the export spans multiple tiles/blocks.
    await fog.revealPath([(39.9042, 116.4074)], layerId: a);
    await fog.revealPath([(31.2304, 121.4737)], layerId: a);
    await fog.revealPath([(30.5728, 104.0668)], layerId: a);

    final zip = await exportFowArchive(engine: fog, layerIds: [a]);
    expect(zip, isNotEmpty, reason: 'export should produce a non-empty zip');

    final b = await newLayer('B');
    expect(await fog.mergeCells(_unzip(zip), b), isNotEmpty);

    // Layer B's fog must be byte-identical to layer A's (same tile keys + bitmaps).
    Future<Map<(int, int), String>> snapshot(int layer) async {
      final tiles = await db.fogTilesForLayers([layer], FogEngine.tileZoom);
      return {for (final t in tiles) (t.tileX, t.tileY): t.bitmap.join(',')};
    }

    final sa = await snapshot(a);
    final sb = await snapshot(b);
    expect(sb.keys.toSet(), equals(sa.keys.toSet()),
        reason: 'imported tiles must cover the same DB cells');
    for (final k in sa.keys) {
      expect(sb[k], equals(sa[k]), reason: 'bitmap mismatch at $k');
    }
  });

  test('export lays out tiles under Sync/ exactly like a real Sync.zip',
      () async {
    final a = await newLayer('A');
    await fog.revealPath([(39.9042, 116.4074)], layerId: a);
    await fog.revealPath([(31.2304, 121.4737)], layerId: a);

    final zip = await exportFowArchive(engine: fog, layerIds: [a]);
    final archive = ZipDecoder().decodeBytes(zip);
    final entries = archive.files.where((f) => f.isFile).toList();
    expect(entries, isNotEmpty);
    for (final f in entries) {
      expect(f.name, startsWith('Sync/'),
          reason: 'FoW expects every tile inside a top-level Sync/ folder');
      final base = f.name.split('/').last;
      expect(fowTileNameOf(base), base,
          reason: '$base must be a valid obfuscated FoW tile name');
    }
  });

  test('importing the same FoW data twice is idempotent (OR-merge)', () async {
    final a = await newLayer('A');
    await fog.revealPath([(39.9042, 116.4074)], layerId: a);
    final zip = await exportFowArchive(engine: fog, layerIds: [a]);
    final b = await newLayer('B');
    final first = await fog.mergeCells(_unzip(zip), b);
    final after1 = await db.fogTilesForLayers([b], FogEngine.tileZoom);
    final second = await fog.mergeCells(_unzip(zip), b);
    final after2 = await db.fogTilesForLayers([b], FogEngine.tileZoom);

    expect(first, isNotEmpty);
    expect(second, isEmpty, reason: '没有新增格子的块不算写入');
    expect(after2.length, equals(after1.length),
        reason: 're-import must not create extra tiles');
  });

  test('fogTilesInRange returns only tiles inside the window', () async {
    final a = await newLayer('A');
    await fog.revealPath([(39.9042, 116.4074)], layerId: a);
    final all = await db.fogTilesForLayers([a], FogEngine.tileZoom);
    expect(all, isNotEmpty);
    final t = all.first;

    final inWindow = await db.fogTilesInRange(
        [a], FogEngine.tileZoom, t.tileX - 1, t.tileX + 1, t.tileY - 1, t.tileY + 1);
    expect(inWindow.map((e) => (e.tileX, e.tileY)), contains((t.tileX, t.tileY)));

    final outOfWindow = await db.fogTilesInRange([a], FogEngine.tileZoom,
        t.tileX + 1000, t.tileX + 1001, t.tileY, t.tileY);
    expect(outOfWindow, isEmpty);
  });

  test('Sync.zip、散选的瓦片文件、快照目录解析结果相同，坏文件跳过并计数', () async {
    final a = await newLayer('A');
    await fog.revealPath([(39.9042, 116.4074)], layerId: a);
    await fog.revealPath([(31.2304, 121.4737)], layerId: a);
    final files = buildFowFiles(await fogCellsOfLayers(fog, [a]));
    expect(files.length, 2);
    final fromZip = _unzip(await exportFowArchive(engine: fog, layerIds: [a]));
    expect(fromZip.count, 2);

    final loose = parseFowInputs([
      for (final e in files.entries) (name: e.key, bytes: e.value),
      (name: 'readme.txt', bytes: Uint8List.fromList([1, 2, 3])),
    ]);
    expect(loose.tiles, 2);
    expect(loose.damaged, 0);
    expect(sameCells(loose.cells, fromZip), isTrue);

    final snapshot = Archive();
    for (final e in files.entries) {
      snapshot.addFile(ArchiveFile('Model/*/${e.key}', e.value.length, e.value));
    }
    // 截断的文件：绝不能当成「这里没走过」，也不能连累其他瓦片。
    final cut = files.values.first.sublist(0, files.values.first.length ~/ 2);
    snapshot.addFile(ArchiveFile(
        'Model/*/${tileIdToFilename(200 * 512 + 100)}', cut.length, cut));
    final fwss = parseFowInputs([
      (
        name: 'x.fwss',
        bytes: Uint8List.fromList(ZipEncoder().encode(snapshot)!)
      ),
    ]);
    expect(fwss.tiles, 3);
    expect(fwss.damaged, 1);
    expect(sameCells(fwss.cells, fromZip), isTrue);
  });
}
