import 'dart:typed_data';

import 'package:drift/drift.dart' show Value;
import 'package:drift/native.dart';
import 'package:flutter_test/flutter_test.dart';

import 'package:explore_journal/data/db/database.dart';
import 'package:explore_journal/services/fog/fog_cells.dart';
import 'package:explore_journal/services/fog/fog_engine.dart';
import 'package:explore_journal/services/fog/fog_merge.dart';
import 'package:explore_journal/services/fog/fow_compat.dart';
import 'package:explore_journal/services/fog/fow_sync.dart';

import '../support/fog_compare.dart';
import '../support/legacy_fog.dart';
import '../support/sync_world.dart' show FlakyStorage;

/// 与世界迷雾的文件夹互通：只加不减，坏文件不碰，断了能接着来。
void main() {
  const tile = 210 * 512 + 400;
  final name = tileIdToFilename(tile);
  const x0 = 400 * 8192, y0 = 210 * 8192;

  /// 从瓦片左上角数起，第 [row] 行的一段横线。
  FogCells line(int row, {int from = 0, int to = 20}) =>
      FogCells()..addLine(x0 + from, y0 + row, x0 + to, y0 + row);

  late AppDb db;
  late FogEngine fog;
  late FlakyStorage folder;
  late int landing;

  setUp(() async {
    db = AppDb.forTesting(NativeDatabase.memory());
    fog = FogEngine(db);
    folder = FlakyStorage('fow');
    landing = await db.insertLayer(TrackLayersCompanion.insert(
        uuid: const Value('fow'),
        name: '世界迷雾',
        colorValue: 0,
        createdAt: DateTime(2026)));
  });
  tearDown(() => db.close());

  Future<FowSyncResult> sync() => FowSync(
      db: db, storage: folder, layers: [1, landing], landing: landing).run();

  Future<FogCells> layer(int id) async {
    final out = FogCells();
    for (final r in await db.fogTilesForLayers([id], FogEngine.tileZoom)) {
      out.addBlock(r.tileX, r.tileY, r.bitmap);
    }
    return out;
  }

  void put(FogCells cells, [String? file]) =>
      folder.store[file ?? name] = encodeFogTile(tile, cells);
  FogCells got([String? file]) =>
      parseFowTile(name, folder.store[file ?? name]!).cells;

  Future<void> erase(int layerId, FogCells cells) async {
    for (final (x, y) in litCells(cells)) {
      await fog.erase(
          lat: FogEngine.globalYToLat(y),
          lng: FogEngine.globalXToLng(x),
          radiusMeters: 0,
          layerId: layerId);
    }
  }

  test('头一次取并集，各自的都送到；再来一次只列一遍目录', () async {
    put(unionOf([line(1), line(2)]));
    await fog.mergeCells(unionOf([line(2), line(3)]), 1);

    final r = await sync();
    expect((r.pulled, r.pushed, r.broken), (21, 21, 0));
    expect(r.summary, '从世界迷雾带来 21 格新足迹，送过去 21 格');
    // 两边都有的不重复写进来。
    expect(sameCells(await layer(landing), line(1)), isTrue);
    expect(sameCells(got(), unionOf([line(1), line(2), line(3)])), isTrue);

    folder.getLog.clear();
    folder.putLog.clear();
    final again = await sync();
    expect(again.summary, '两边已经一样，没有新足迹');
    expect([...folder.getLog, ...folder.putLog], isEmpty);
  });

  test('地区码原样带回去', () async {
    folder.store[name] = buildFowTile(400, 210, {
      (0, 0): line(1).blocks.values.single,
    }, regions: {
      (0, 0): 77,
    });
    await fog.mergeCells(unionOf([line(2), line(1, from: 200, to: 210)]), 1);
    await sync();
    final blocks = parseFowTile(name, folder.store[name]!).blocks;
    expect({for (final b in blocks) b.bx: b.region},
        {0: 77, 3: kFowUnknownRegion});
  });

  test('本机擦掉的：不会被带回来，也不会从世界迷雾那边去掉', () async {
    put(unionOf([line(1), line(2), line(3)]));
    await fog.mergeCells(line(1), 1);
    // 头一次对之前就擦了，只有擦除记录为证。
    await fog.mergeCells(line(2), 1);
    await erase(1, line(2));
    await sync();
    expect(sameCells(await layer(1), line(1)), isTrue);
    expect(sameCells(await layer(landing), line(3)), isTrue);

    // 对过之后再擦。
    await erase(landing, line(3));
    // 两边同时录下、还没对过就擦了。
    await fog.mergeCells(line(4), 1);
    await erase(1, line(4));
    put(unionOf([got(), line(4), line(5)]));
    await sync();
    expect(sameCells(await layer(landing), line(5)), isTrue);
    expect(sameCells(got(), unionOf([for (var i = 1; i < 6; i++) line(i)])),
        isTrue);

    // 又走了一遍，当然要亮；那边本来就有，不用再送。
    await fog.mergeCells(line(3), 1);
    expect((await sync()).pushed, 0);
    expect((await layer(1)).contains(x0, y0 + 3), isTrue);
  });

  test('擦掉的那段世界迷雾过几天才传上来：也不会又亮起来', () async {
    put(line(1));
    await sync();
    // 两个应用同时录着；在本机擦了、同步了，世界迷雾那边还没传。
    await fog.mergeCells(line(4), 1);
    await erase(1, line(4));
    await sync();
    await sync();
    put(unionOf([line(1), line(4), line(5)]));
    expect((await sync()).pulled, 21);
    expect(sameCells(await layer(landing), unionOf([line(1), line(5)])), isTrue);

    // 本机又走了一遍擦过的地方：照样亮，那边没有的照样送过去。
    await fog.mergeCells(line(6), 1);
    await erase(1, line(6));
    await sync();
    await fog.mergeCells(line(6), 1);
    expect((await sync()).pushed, 21);
    expect(got().contains(x0, y0 + 6), isTrue);
    expect((await layer(1)).contains(x0, y0 + 6), isTrue);
  });

  test('擦的时候扫过、本机没走过的地方，世界迷雾新走了照样带来', () async {
    put(line(1));
    await sync();
    await erase(1, line(2));
    put(unionOf([line(1), line(2)]));
    expect((await sync()).pulled, 21);
  });

  test('那边少了格子、没了文件：本机不动，也不送回去', () async {
    put(unionOf([line(1), line(2)]));
    await fog.mergeCells(line(3), 1);
    await sync();

    put(line(1));
    expect((await sync()).summary, '两边已经一样，没有新足迹');
    expect(sameCells(got(), line(1)), isTrue);

    folder.store.remove(name);
    folder.store[tileIdToFilename(1)] = encodeFogTile(1, FogCells());
    await sync();
    expect(folder.store.containsKey(name), isFalse);
    expect(sameCells(await layer(landing), unionOf([line(1), line(2)])), isTrue);

    // 新走的照送，只有新走的。
    await fog.mergeCells(line(4), 1);
    expect((await sync()).pushed, 21);
    expect(sameCells(got(), line(4)), isTrue);
  });

  test('文件夹整个清空过：当作头一次，全部送过去', () async {
    put(line(1));
    await fog.mergeCells(line(2), 1);
    await sync();
    folder.store.clear();
    folder.store['说明.txt'] = Uint8List(3);
    await sync();
    expect(sameCells(got(), unionOf([line(1), line(2)])), isTrue);
  });

  test('坏文件跳过，绝不拿本机的盖掉；修好以后接着对', () async {
    final whole = encodeFogTile(tile, unionOf([line(1), line(100)]));
    folder.store[name] = whole.sublist(0, whole.length ~/ 2);
    await fog.mergeCells(line(2), 1);
    final r = await sync();
    expect((r.pulled, r.pushed, r.broken), (0, 0, 1));
    expect(r.summary, contains('有 1 个文件读不出来，先跳过了'));
    expect(folder.putLog, isEmpty);

    folder.store[name] = whole;
    final fixed = await sync();
    expect((fixed.pulled, fixed.pushed, fixed.broken), (42, 21, 0));
  });

  test('旧版 App 导出的粗迷雾不当成世界迷雾的', () async {
    folder.store[name] = LegacyFog.file(tile, line(1));
    final r = await sync();
    expect((r.pulled, r.broken), (0, 1));
  });

  test('网盘留下的冲突副本并进来，写回正名的文件，副本不删', () async {
    put(line(1));
    put(line(2), '$name 2');
    put(line(3), '$name (1)');
    final r = await sync();
    expect((r.pulled, r.pushed), (63, 0));
    expect(sameCells(got(), unionOf([line(1), line(2), line(3)])), isTrue);
    expect(folder.store, hasLength(3));

    folder.getLog.clear();
    folder.putLog.clear();
    await sync();
    expect([...folder.getLog, ...folder.putLog], isEmpty);
  });

  test('写之前文件又变了：重读重并，两边的都在', () async {
    put(line(1));
    await fog.mergeCells(line(2), 1);
    folder.onRequest = (op, _) {
      if (op != 'put') return;
      folder.onRequest = null;
      put(unionOf([line(1), line(3)]));
    };
    final r = await sync();
    expect((r.pulled, r.pushed), (42, 21));
    expect(sameCells(got(), unionOf([line(1), line(2), line(3)])), isTrue);
  });

  test('服务器比不了标签（总说冲突）也写得进去', () async {
    put(line(1));
    await fog.mergeCells(line(2), 1);
    folder.neverMatches = true;
    await sync();
    expect(folder.bounced, 1);
    expect(sameCells(got(), unionOf([line(1), line(2)])), isTrue);
  });

  test('断在半路，再来一次只做剩下的', () async {
    for (var i = 0; i < 30; i++) {
      final cells = FogCells()..add(i * 8192 + 5, y0 + 5);
      final id = 210 * 512 + i;
      folder.store[tileIdToFilename(id)] = encodeFogTile(id, cells);
    }
    folder.failAfter = 12;
    final first = FowSync(
        db: db, storage: folder, layers: [1, landing], landing: landing);
    await expectLater(first.run(), throwsStateError);
    expect(first.done, greaterThan(5));
    expect(first.done + first.left, 30);
    folder.failAfter = null;
    folder.getLog.clear();
    expect((await sync()).pulled, 30 - first.done);
    expect(folder.getLog, hasLength(30 - first.done));
    expect((await layer(landing)).count, 30);
  });

  test('没有这个文件夹', () async {
    await expectLater(
        sync(),
        throwsA(isA<StateError>().having((e) => e.message, 'message',
            contains('没有找到世界迷雾的 Sync 文件夹'))));
  });
}
