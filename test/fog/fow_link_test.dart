import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:drift/drift.dart' show Value, driftRuntimeOptions;
import 'package:drift/native.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:explore_journal/app/providers.dart';
import 'package:explore_journal/data/db/database.dart';
import 'package:explore_journal/services/fog/fog_cells.dart';
import 'package:explore_journal/services/fog/fog_engine.dart';
import 'package:explore_journal/services/fog/fog_merge.dart';
import 'package:explore_journal/services/fog/fow_compat.dart';
import 'package:explore_journal/services/fog/fow_link.dart';
import 'package:explore_journal/services/fog/fow_sync.dart';
import 'package:explore_journal/services/sync/onedrive_service.dart';
import 'package:explore_journal/services/sync/onedrive_sync_engine.dart';
import 'package:explore_journal/services/sync/sync_net.dart';

import '../support/fake_servers.dart';
import '../support/legacy_fog.dart';

/// 互通的设置，以及走真请求时到底发了几个。
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  HttpOverrides.global = null;
  driftRuntimeOptions.dontWarnAboutMultipleDatabases = true;
  FlutterSecureStorage.setMockInitialValues({});
  const tiles = 12;
  int idOf(int i) => 210 * 512 + 400 + i;
  String nameOf(int i) => tileIdToFilename(idOf(i));
  FogCells cell(int i, int row) =>
      FogCells()..add((400 + i) * 8192 + 5, 210 * 8192 + row);

  late AppDb db;
  late ProviderContainer container;
  late FowLinkService links;

  Future<void> open(Map<String, Object?> settings,
      {FakeGraphServer? graph}) async {
    SharedPreferences.setMockInitialValues(
        {'app_settings_v1': jsonEncode(settings)});
    SyncNet.backoff = const Duration(milliseconds: 1);
    db = AppDb.forTesting(NativeDatabase.memory());
    container = ProviderContainer(overrides: [
      dbProvider.overrideWithValue(db),
      if (graph != null)
        oneDriveServiceProvider.overrideWith((ref) => OneDriveService(ref,
            graph: '${graph.base}/v1.0', tokenUrl: '${graph.base}/token')),
    ]);
    addTearDown(() async {
      container.dispose();
      await db.close();
    });
    while (!container.read(settingsProvider).loaded) {
      await Future<void>.delayed(const Duration(milliseconds: 5));
    }
    links = container.read(fowLinkServiceProvider);
  }

  Future<void> link(FowPlace place, String path) async => links.save(FowLink(
      place: place,
      path: path,
      layers: {kDefaultLayerUuid},
      landing: await links.ensureLayer()));

  /// 首次 → 没变 → 那边走了一段 → 这边走了一段，各发了几个请求。
  Future<List<int>> play(
      FakeServer server, void Function(int i, FogCells cells) poke) async {
    for (var i = 0; i < tiles; i++) {
      poke(i, cell(i, 1));
    }
    final counts = <int>[];
    Future<FowSyncResult> sync() async {
      server.resetCounters();
      final r = await links.sync();
      counts.add(server.total);
      return r;
    }

    expect((await sync()).pulled, tiles);
    expect((await sync()).summary, '两边已经一样，没有新足迹');
    poke(3, FogCells()
      ..addAll(cell(3, 1))
      ..addAll(cell(3, 2)));
    expect((await sync()).pulled, 1);
    await FogEngine(db).mergeCells(cell(5, 9), 1);
    expect((await sync()).pushed, 1);
    expect((await sync()).summary, '两边已经一样，没有新足迹');
    return counts;
  }

  test('OneDrive：没变过只发一个请求', () async {
    final graph = FakeGraphServer();
    await graph.start();
    addTearDown(graph.stop);
    graph.appRoot;
    graph.granted = {'Files.ReadWrite.AppFolder', 'Files.ReadWrite'};
    String at(int i) => 'Fog of World/Sync/${nameOf(i)}';
    graph.poke(at(0), encodeFogTile(idOf(0), cell(0, 1)));
    await open({
      'oneDriveRefreshToken': graph.refreshToken,
      'oneDriveAccount': 'a',
    }, graph: graph);
    await db.writeMeta('onedrive_scope', 'drive');
    await link(FowPlace.oneDrive, await links.locate(FowPlace.oneDrive));

    final counts = await play(graph,
        (i, cells) => graph.poke(at(i), encodeFogTile(idOf(i), cells)));
    // 首次：列两回目录（起点、全部）+ 每个文件一次。之后：问一声「变了什么」，变了的
    // 才读，要送的先读后写。
    expect(counts.first, lessThanOrEqualTo(2 + tiles));
    expect(counts.sublist(1), [1, 2, 4, 1]);
    expect(parseFowTile(nameOf(5), graph.peek(at(5))!).cells.count, 2);
  });

  test('WebDAV：没变过只列一遍目录；服务器不给标签也对', () async {
    for (final plain in [false, true]) {
      final dav = FakeDavServer()..noEtags = plain;
      await dav.start();
      addTearDown(dav.stop);
      String at(int i) => '/dav/Fog of World/Sync/${nameOf(i)}';
      dav.poke(at(0), encodeFogTile(idOf(0), cell(0, 1)));
      await open({
        'webdavUrl': '${dav.base}/dav',
        'webdavUser': FakeDavServer.user,
        'webdavPass': FakeDavServer.password,
      });
      // 多打、少打斜杠，或者填到了上一层，都找得到。
      final path =
          await links.locate(FowPlace.webdav, near: ' Fog of World/ ');
      expect(path, '/Fog of World/Sync');
      await link(FowPlace.webdav, path);

      var clock = DateTime.utc(2026);
      final counts = await play(dav, (i, cells) {
        dav.poke(at(i), encodeFogTile(idOf(i), cells));
        // 修改时间只到秒，别让前后两次写落在同一秒。
        dav.files[at(i)]!.modified = clock = clock.add(const Duration(minutes: 1));
      });
      // 传完没告诉新标签的，下次要读回来看一眼。
      expect(counts.sublist(1), [1, 2, 3, plain ? 2 : 1]);
      expect(parseFowTile(nameOf(5), dav.files[at(5)]!.bytes).cells.count, 2);
    }
  });

  test('结果和原因都记下来；放新足迹的图层没了要说清楚', () async {
    await open({});
    await expectLater(links.sync(), throwsStateError);
    expect(await links.load(), isNull);

    await link(FowPlace.folder, '/不存在/Sync');
    await expectLater(links.sync(), throwsStateError);
    var now = (await links.load())!;
    expect(now.failed, isTrue);
    expect(now.note, contains('没有找到世界迷雾的 Sync 文件夹'));
    expect(now.at, isNotNull);

    final layer =
        (await db.allLayers()).firstWhere((l) => l.uuid == now.landing);
    await db.deleteLayer(layer.id);
    await expectLater(links.sync(), throwsStateError);
    now = (await links.load())!;
    expect(now.note, contains('放新足迹的图层已经删掉了'));

    // 删掉过的编号不能再用：下次云同步会把它又删掉。
    final again = await links.ensureLayer();
    expect(again, isNot(FowLinkService.layerUuid));
  });

  test('打开应用时：没开就不动，刚同步过就不再来，失败过的再试', () async {
    await open({});
    await links.autoSync();
    await link(FowPlace.folder, '/不存在/Sync');
    final fresh = (await links.load())!;
    await links.save(fresh.copyWith(auto: false));
    await links.autoSync();
    expect((await links.load())!.at, isNull);

    await links.save(fresh.copyWith(at: DateTime.now(), note: '好'));
    await links.autoSync();
    expect((await links.load())!.note, '好');

    await links.save(
        fresh.copyWith(at: DateTime.now(), note: '断了', failed: true));
    await links.autoSync();
    expect((await links.load())!.note, isNot('断了'));
  });

  test('与云同步不会叠在一起跑', () async {
    await open({});
    await link(FowPlace.folder, '/不存在/Sync');
    await container.read(syncGateProvider).run(() async {
      await expectLater(
          links.sync(),
          throwsA(isA<StateError>()
              .having((e) => e.message, 'message', contains('还没做完'))));
    });
  });

  /// 一个装着世界迷雾数据的文件夹，每个瓦片一格。
  Future<Directory> folderOf(int tiles) async {
    final dir = await Directory.systemTemp.createTemp('fow');
    addTearDown(() => dir.delete(recursive: true));
    final sync = await Directory('${dir.path}/Sync').create();
    for (var i = 0; i < tiles; i++) {
      await File('${sync.path}/${nameOf(i)}')
          .writeAsBytes(encodeFogTile(idOf(i), cell(i, 1)));
    }
    return dir;
  }

  test('选错了文件夹要说清楚；选到上一层也认', () async {
    await open({});
    Matcher says(String part) => throwsA(
        isA<StateError>().having((e) => e.message, 'message', contains(part)));
    final dir = await folderOf(0);
    await expectLater(links.locate(FowPlace.folder, near: '${dir.path}/没有'),
        says('没有「${dir.path}/没有」这个文件夹'));
    // 空的不收：可能是选错了，也可能是系统把别的应用的文件藏了起来。
    await expectLater(links.locate(FowPlace.folder, near: dir.path),
        says('没有世界迷雾的数据'));

    final right = await folderOf(1);
    for (final near in [right.path, '${right.path}/Sync']) {
      expect(await links.locate(FowPlace.folder, near: near),
          '${right.path}/Sync');
    }
  });

  test('进度看得见；中途取消，再来一次接着做', () async {
    await open({});
    final dir = await folderOf(30);
    await link(FowPlace.folder, '${dir.path}/Sync');
    final seen = <int>[];
    var stop = true;
    container.listen(fowProgressProvider, (_, now) {
      if (now == null) return;
      seen.add(now.done);
      if (stop && now.done == 8) links.cancel();
    });
    await expectLater(links.sync(), throwsStateError);
    expect((await links.load())!.note, '已取消');
    expect(container.read(fowProgressProvider), isNull);
    expect(seen.first, 0);
    expect(seen.last, lessThan(30));

    stop = false;
    final rest = await links.sync();
    expect(rest.pulled, inInclusiveRange(1, 22), reason: '对完的不用重来');
    expect((await links.sync()).summary, '两边已经一样，没有新足迹');
  });

  test('OneDrive 的大权限没了：说清楚去哪儿补', () async {
    await open({'oneDriveRefreshToken': 'x', 'oneDriveAccount': 'a'});
    await link(FowPlace.oneDrive, 'folder');
    await expectLater(links.sync(), throwsStateError);
    expect((await links.load())!.note, contains('「互通设置」'));
  });

  group('手工导入、导出', () {
    Future<FogCells> fogOf(int layer) =>
        fogCellsOfLayers(FogEngine(db), [layer]);
    ({String name, Uint8List bytes}) tile(int i, FogCells cells) =>
        (name: nameOf(i), bytes: encodeFogTile(idOf(i), cells));
    Matcher says(String part) => throwsA(
        isA<StateError>().having((e) => e.message, 'message', contains(part)));

    test('只添加：重复导入不会变多，坏文件跳过并说一声', () async {
      await open({});
      await db.setLayerVisible(1, false);
      await FogEngine(db).mergeCells(cell(0, 7), 1);
      final files = [
        tile(0, cell(0, 1)),
        tile(1, cell(1, 1)),
        (name: nameOf(2), bytes: Uint8List.fromList([1, 2, 3])),
        (name: '说明.txt', bytes: Uint8List(9)),
      ];
      expect(await links.importFiles(files, layerId: 1, replace: false),
          '新点亮 2 格。有 1 个文件是坏的，跳过了');
      expect((await fogOf(1)).count, 3);
      expect((await db.allLayers()).single.visible, isTrue,
          reason: '藏着的图层要显示出来，不然像没导入');
      expect(container.read(mapFocusProvider), isNotNull,
          reason: '带来的迷雾常常离得很远，地图要跟过去');
      expect(
          await links.importFiles(files.sublist(0, 2),
              layerId: 1, replace: false),
          '里面的路之前都已经点亮过');
    });

    test('以世界迷雾为准：多出来的去掉，并留下擦除记录', () async {
      await open({});
      await FogEngine(db).mergeCells(
          FogCells()
            ..addAll(cell(0, 1))
            ..addAll(cell(0, 7))
            ..addAll(cell(5, 7)),
          1);
      final other = await db.insertLayer(TrackLayersCompanion.insert(
          name: '别的', colorValue: 0, createdAt: DateTime.now()));
      await FogEngine(db).mergeCells(cell(0, 9), other);

      expect(
          await links.importFiles([tile(0, cell(0, 1)), tile(1, cell(1, 1))],
              layerId: 1, replace: true),
          '新点亮 1 格，去掉 2 格');
      final now = await fogOf(1);
      expect(now.count, 2);
      expect(now.contains((400 + 1) * 8192 + 5, 210 * 8192 + 1), isTrue);
      expect((await fogOf(other)).count, 1, reason: '别的图层不动');
      final erased = FogCells();
      for (final e in await db.fogErasesForLayer(1)) {
        erased.addBlock(e.tileX, e.tileY, e.mask);
      }
      expect(erased.count, 2);
    });

    test('以世界迷雾为准时，数据不完整就不动手', () async {
      await open({});
      await FogEngine(db).mergeCells(cell(0, 7), 1);
      final broken = (name: nameOf(1), bytes: Uint8List.fromList([1, 2, 3]));
      Future<String> replace(List<({String name, Uint8List bytes})> files) =>
          links.importFiles(files, layerId: 1, replace: true);
      await expectLater(
          replace([tile(0, cell(0, 1)), broken]), says('1 个文件是坏的'));
      await expectLater(replace([broken]), says('都是坏的'));
      await expectLater(replace([tile(0, FogCells())]), says('一格足迹都没有'));
      await expectLater(replace([(name: 'a.txt', bytes: Uint8List(3))]),
          says('没有世界迷雾的数据'));
      expect((await fogOf(1)).count, 1);
    });

    test('旧版 App 导出的粗迷雾先还原成细线', () async {
      await open({});
      final line = FogCells();
      for (var i = 0; i < 400; i++) {
        line.add(400 * 8192 + 500 + i, 210 * 8192 + 500);
      }
      final fat = LegacyFog.expand(line);
      expect(fat.count, greaterThan(line.count * 5));
      await links.importFiles(
          [(name: nameOf(0), bytes: LegacyFog.file(idOf(0), fat))],
          layerId: 1, replace: false);
      final now = await fogOf(1);
      expect(now.count, lessThan(line.count * 3 ~/ 2));
      expect(line.minus(now).count, lessThan(line.count ~/ 10));
    });

    test('导出只带看得见的图层，再导回来一格不差', () async {
      await open({});
      await expectLater(links.exportZip(), says('还没有迷雾'));
      final hidden = await db.insertLayer(TrackLayersCompanion.insert(
          name: '藏着',
          colorValue: 0,
          createdAt: DateTime.now(),
          visible: const Value(false)));
      await FogEngine(db).mergeCells(cell(0, 1), 1);
      await FogEngine(db).mergeCells(cell(1, 1), hidden);
      final zip = await links.exportZip();
      final back = parseFowInputs([(name: 'Sync.zip', bytes: zip)]);
      expect((back.tiles, back.damaged, back.cells.count), (1, 0, 1));
      expect(back.fat.isEmpty, isTrue);
      expect(
          await links.importFiles([(name: 'Sync.zip', bytes: zip)],
              layerId: hidden, replace: false),
          '新点亮 1 格');
    });
  });

  test('换了位置或停用：旧进度清干净，别的不动', () async {
    await open({});
    await link(FowPlace.folder, '/a');
    Future<void> row(String target) => db.into(db.fogSyncBases).insert(
        FogSyncBasesCompanion.insert(
            target: target, name: 'x', content: utf8.encode('x')));
    await row('fow:dir:/a');
    await row('fow-erased');
    await row('webdav:1/layer');
    Future<Set<String>> targets() async => {
          for (final r in await db.select(db.fogSyncBases).get()) r.target,
        };

    await links.save((await links.load())!.copyWith(auto: false));
    expect(await targets(), hasLength(3));
    await link(FowPlace.folder, '/b');
    expect(await targets(), {'webdav:1/layer'});
    await row('fow:dir:/b');
    await links.disable();
    expect(await targets(), {'webdav:1/layer'});
    expect(await links.load(), isNull);
  });
}
