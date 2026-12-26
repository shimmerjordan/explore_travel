import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:dio/dio.dart' show CancelToken;
import 'package:drift/drift.dart' show driftRuntimeOptions;
import 'package:drift/native.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:explore_journal/app/providers.dart';
import 'package:explore_journal/core/prefs.dart' show AppSettings;
import 'package:explore_journal/data/db/database.dart';
import 'package:explore_journal/services/sync/local_folder_storage.dart';
import 'package:explore_journal/services/sync/onedrive_service.dart';
import 'package:explore_journal/services/sync/onedrive_storage.dart';
import 'package:explore_journal/services/sync/sync_net.dart';
import 'package:explore_journal/services/sync/sync_storage.dart';
import 'package:explore_journal/services/sync/webdav_sync_storage.dart';
import 'package:explore_journal/services/webdav/dav_client.dart';
import 'package:explore_journal/services/webdav/webdav_service.dart';

import '../support/fake_servers.dart';
import '../support/roundtrip_harness.dart';

/// 每种云存储都要守的约定。同步引擎只认这些，谁做不到都会在这里露馅。
void contract(String name, Future<SyncStorage> Function() open) {
  group('存储约定 · $name', () {
    late SyncStorage s;
    setUp(() async => s = await open());

    test('没有的文件读到 null、删了也不报错；目录不存在返回 null', () async {
      expect(await s.getSyncFile('nope.zip'), isNull);
      await s.deleteSyncFile('nope.zip');
      expect(await s.listSyncDir('fow/none'), isNull);
    });

    test('写了能原样读回来，深层目录自动建，没变时不重新下载', () async {
      final bytes = [1, 2, 3, 250];
      final tag = await s.putSyncFile('fow/图层 a/27ea lorj', bytes);
      final got = await s.getSyncFile('fow/图层 a/27ea lorj');
      expect(got!.bytes, bytes);
      if (tag.isNotEmpty) expect(got.tag, tag);
      expect(
          (await s.getSyncFile('fow/图层 a/27ea lorj', knownTag: got.tag))!.bytes,
          isNull);
      await s.putSyncFile('fow/图层 a/27ea lorj', [9]);
      expect(
          (await s.getSyncFile('fow/图层 a/27ea lorj', knownTag: got.tag))!.bytes,
          [9]);
    });

    test('条件写：远端变过就拒绝，没变就通过', () async {
      final a = await s.putSyncFile('meta.zip', [1], ifAbsent: true);
      await expectLater(s.putSyncFile('meta.zip', [2], ifAbsent: true),
          throwsA(isA<SyncConflict>()));
      final b = await s.putSyncFile('meta.zip', [2, 2], ifMatch: a);
      await expectLater(s.putSyncFile('meta.zip', [3], ifMatch: a),
          throwsA(isA<SyncConflict>()));
      expect((await s.getSyncFile('meta.zip'))!.bytes, [2, 2]);
      await s.putSyncFile('meta.zip', [4, 4, 4], ifMatch: b);
      expect((await s.getSyncFile('meta.zip'))!.bytes, [4, 4, 4]);
    });

    test('列目录只看一层；删目录连里面的一起删', () async {
      await s.putSyncFile('fow/l1/a', [1]);
      await s.putSyncFile('fow/l1/b', [1, 2]);
      await s.putSyncFile('fow/l2/c', [3]);
      final l1 = (await s.listSyncDir('fow/l1'))!;
      expect(l1.complete, isTrue);
      expect({for (final e in l1.entries) e.name: e.size}, {'a': 1, 'b': 2});
      final a = l1.entries.firstWhere((e) => e.name == 'a');
      expect((await s.getSyncFile('fow/l1/a', knownTag: a.tag))!.bytes, isNull,
          reason: '列目录给的标签要和下载时的是同一套');
      final top = (await s.listSyncDir('fow'))!;
      expect({for (final e in top.entries) e.name: e.isDir},
          {'l1': true, 'l2': true});
      await s.deleteSyncFile('fow/l1');
      expect(await s.getSyncFile('fow/l1/a'), isNull);
      expect((await s.getSyncFile('fow/l2/c'))!.bytes, [3]);
    });
  });
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  // 测试框架默认让所有网络请求失败，这里要真的连本机假服务。
  HttpOverrides.global = null;
  driftRuntimeOptions.dontWarnAboutMultipleDatabases = true;
  SyncNet.backoff = const Duration(milliseconds: 1);

  contract('内存替身', () async => FakeSyncStorage());

  contract('本地文件夹', () async {
    final dir = await Directory.systemTemp.createTemp('ej_sync_dir');
    addTearDown(() => dir.delete(recursive: true));
    return LocalFolderStorage(dir.path);
  });

  late FakeDavServer dav;
  Future<WebdavSyncStorage> openDav(
      {String password = FakeDavServer.password}) async {
    return WebdavSyncStorage(DavClient('${dav.base}/dav/我的 文件/',
        user: FakeDavServer.user, password: password));
  }

  Future<FakeDavServer> startDav() async {
    dav = FakeDavServer();
    await dav.start();
    addTearDown(dav.stop);
    dav.dirs.addAll({'/dav', '/dav/我的 文件'});
    return dav;
  }

  contract('WebDAV', () async {
    await startDav();
    return openDav();
  });

  contract('WebDAV · 摘要认证', () async {
    (await startDav()).auth = 'digest';
    return openDav();
  });

  contract('WebDAV · 又慢又爱断线的服务器', () async {
    (await startDav())
      ..busy = 0.15
      ..dropBefore = 0.15;
    return openDav();
  });

  group('WebDAV', () {
    const file = '/dav/我的 文件/explore_journal/Sync';

    test('每个文件一个请求，目录只建一次', () async {
      await startDav();
      final s = await openDav();
      await s.putSyncFile('fow/l/0', [0]);
      dav.resetCounters();
      for (var i = 1; i < 10; i++) {
        await s.putSyncFile('fow/l/$i', [i]);
      }
      await s.getSyncFile('fow/l/3');
      expect(dav.requests, {'PUT': 9, 'GET': 1});
    });

    test('同步完重读设置，下次不重新问怎么认证；换了口令才重来', () async {
      SharedPreferences.setMockInitialValues({});
      FlutterSecureStorage.setMockInitialValues({});
      await startDav();
      final container = ProviderContainer();
      addTearDown(container.dispose);
      final settings = container.read(settingsProvider.notifier);
      await settings.update((s) => s.copyWith(
          syncBackend: 'webdav',
          webdavUrl: '${dav.base}/dav/我的 文件/',
          webdavUser: FakeDavServer.user,
          webdavPass: FakeDavServer.password));
      Future<Map<String, int>> look() async {
        dav.resetCounters();
        await container.read(syncStorageProvider).getSyncFile('a');
        return dav.requests;
      }

      expect(await look(), {'GET': 2}, reason: '头一次要先问怎么认证');
      await settings.reload();
      await settings.update((s) => s.copyWith(darkMap: true));
      expect(await look(), {'GET': 1});

      await settings.update((s) => s.copyWith(webdavPass: '改过'));
      await expectLater(look(), throwsStateError);
    });

    test('目录后来被人删了：重新建好接着写', () async {
      await startDav();
      final s = await openDav();
      await s.putSyncFile('fow/l/0', [0]);
      dav.dirs.removeWhere((d) => d.contains('explore_journal'));
      dav.files.clear();
      await s.putSyncFile('fow/l/1', [1]);
      expect((await s.getSyncFile('fow/l/1'))!.bytes, [1]);
    });

    test('地址写得不对：当作没配置，说清楚，不崩', () async {
      for (final url in [null, ' ', 'http://192.168.1.10:端口/dav', 'http:///']) {
        final service = WebDavService()
          ..configure(
              AppSettings(webdavUrl: url, webdavUser: 'u', webdavPass: 'p'));
        expect(service.client, isNull, reason: '$url');
        expect(
            () => WebdavSyncStorage(service.client).getSyncFile('a'),
            throwsA(isA<StateError>()
                .having((e) => e.message, 'message', contains('地址写得不对'))));
      }
    });

    test('网页版由发网页的服务器代读：账号口令一次都不带', () async {
      (await startDav()).auth = '';
      dav.poke('/proxy/dav/explore_journal/Sync/a', [7]);
      final service = WebDavService()
        ..configure(
            const AppSettings(
                webdavUrl: 'https://dav.example.com/dav',
                webdavUser: 'u',
                webdavPass: 'p'),
            through: Uri.parse('${dav.base}/proxy/dav'));
      final s = WebdavSyncStorage(service.client);
      expect((await s.getSyncFile('a'))!.bytes, [7]);
      expect(dav.requests, {'GET': 1});

      // 那台服务器自己不答应时，它说的原因要到得了用户眼前。
      for (final (status, why, shown) in [
        (403, '先改掉默认口令', '先改掉默认口令'),
        (409, '还没有推过配置', '还没有推过配置'),
        (401, 'unauthorized', '登录过期了，刷新页面重新登录'),
      ]) {
        dav.refusal = (status, why);
        await expectLater(s.getSyncFile('a'),
            throwsA(isA<StateError>().having((e) => e.message, '$status', shown)));
      }
      // 网盘自己说密码不对，是另一回事。
      dav
        ..refusal = null
        ..auth = 'basic';
      await expectLater(
          s.getSyncFile('a'),
          throwsA(isA<StateError>()
              .having((e) => e.message, 'message', 'WebDAV 账号或密码不对')));
    });

    test('几路同时开工时只有第一批会被问口令', () async {
      (await startDav()).auth = 'digest';
      final s = await openDav();
      await forEachParallel(
          List.generate(12, (i) => i), (i) => s.putSyncFile('f$i', [i]));
      expect(dav.files.keys.where((f) => f.startsWith(file)), hasLength(12));
      dav.expireNonce();
      dav.resetCounters();
      await s.getSyncFile('f3');
      expect(dav.requests, {'GET': 2}, reason: '随机数过期只多一个来回');
    });

    test('密码不对说人话，不反复试', () async {
      await startDav();
      final s = await openDav(password: 'x');
      await expectLater(
          s.getSyncFile('a'),
          throwsA(isA<StateError>()
              .having((e) => e.message, 'message', contains('账号或密码不对'))));
      expect(dav.total, 2);
    });

    test('没有 ETag 的服务器用修改时间判断变没变', () async {
      (await startDav()).noEtags = true;
      final s = await openDav();
      expect(await s.putSyncFile('a', [1, 2]), '');
      final got = await s.getSyncFile('a');
      final listed = (await s.listSyncDir(''))!.entries.single;
      expect(listed.tag, got!.tag);
      expect(got.tag, isNotEmpty);
    });

    test('反向代理后面路径前缀不一样，也认得出哪个是目录自己', () async {
      (await startDav()).hrefPrefix = '/internal';
      final s = await openDav();
      await s.putSyncFile('fow/l/a', [1]);
      expect((await s.listSyncDir('fow'))!.entries.map((e) => e.name), ['l']);
      expect((await s.listSyncDir('fow/l'))!.entries.map((e) => e.name), ['a']);
    });

    test('一次列不完的服务器：接着要，一个都不漏', () async {
      (await startDav()).pageSize = 2;
      final s = await openDav();
      for (var i = 0; i < 5; i++) {
        await s.putSyncFile('fow/l/$i', [i]);
      }
      dav.resetCounters();
      expect((await s.listSyncDir('fow/l'))!.entries.map((e) => e.name).toSet(),
          {'0', '1', '2', '3', '4'});
      expect(dav.requests, {'PROPFIND': 3});
      expect((await s.listSyncDir('fow'))!.entries.map((e) => e.name), ['l']);
    });

    test('回执丢了：重试会看到「已经有了」，内容仍是对的', () async {
      await startDav();
      final s = await openDav();
      await s.putSyncFile('a', [1]);
      dav.dropReplies = 1;
      await expectLater(s.putSyncFile('b', [2], ifAbsent: true),
          throwsA(isA<SyncConflict>()));
      expect((await s.getSyncFile('b'))!.bytes, [2]);
    });

    test('服务器要求等很久就直接说，不闷头等', () async {
      (await startDav())
        ..busy = 1
        ..retryAfter = 900;
      final s = await openDav();
      await expectLater(
          s.getSyncFile('a'),
          throwsA(isA<StateError>()
              .having((e) => e.message, 'message', contains('15 分钟'))));
    });
  });

  // ── OneDrive ──

  late FakeGraphServer graph;
  late ProviderContainer container;
  late OneDriveService od;

  Future<void> startGraph() async {
    graph = FakeGraphServer();
    await graph.start();
    graph.appRoot; // 建出「应用/Explore Journal」
    SharedPreferences.setMockInitialValues({
      'app_settings_v1': jsonEncode({
        'oneDriveRefreshToken': graph.refreshToken,
        'oneDriveAccount': 'me@example.com',
      }),
    });
    final db = AppDb.forTesting(NativeDatabase.memory());
    container = ProviderContainer(overrides: [
      dbProvider.overrideWithValue(db),
      oneDriveServiceProvider.overrideWith((ref) => OneDriveService(ref,
          graph: '${graph.base}/v1.0', tokenUrl: '${graph.base}/token')),
    ]);
    addTearDown(() async {
      container.dispose();
      await db.close();
      await graph.stop();
    });
    while (!container.read(settingsProvider).loaded) {
      await Future<void>.delayed(const Duration(milliseconds: 5));
    }
    od = container.read(oneDriveServiceProvider);
  }

  contract('OneDrive', () async {
    await startGraph();
    return OneDriveStorage(od);
  });

  group('OneDrive', () {
    setUp(startGraph);

    test('令牌中途失效：换新的接着传，几路同时发现也只换一次', () async {
      final s = OneDriveStorage(od);
      await s.putSyncFile('a', [1]);
      graph.revokeAccess();
      final before = graph.tokenRequests;
      await forEachParallel(
          List.generate(8, (i) => i), (i) => s.putSyncFile('f$i', [i]));
      expect(graph.tokenRequests - before, 1);
      expect((await s.getSyncFile('f7'))!.bytes, [7]);
    });

    test('登录过期说人话', () async {
      graph.refreshToken = 'changed';
      await expectLater(
          OneDriveStorage(od).getSyncFile('a'),
          throwsA(isA<StateError>()
              .having((e) => e.message, 'message', contains('请重新连接'))));
    });

    test('大文件分块传，回执丢了接着传剩下的', () async {
      final s = OneDriveStorage(od);
      final big = Uint8List(5 << 20);
      final r = Random(3);
      for (var i = 0; i < big.length; i++) {
        big[i] = r.nextInt(256);
      }
      graph
        ..dropAfter = 0.3
        ..dropBefore = 0.1;
      final tag = await s.putSyncFile('big.zip', big);
      graph
        ..dropAfter = 0
        ..dropBefore = 0;
      final got = await s.getSyncFile('big.zip');
      expect(got!.bytes, big);
      expect(got.tag, tag);
      await expectLater(s.putSyncFile('big.zip', big, ifAbsent: true),
          throwsA(isA<SyncConflict>()));
    });

    test('接连下载同一个目录：后面的每个只要一个请求；列完又被改过也不会弄错', () async {
      final writer = OneDriveStorage(od), s = OneDriveStorage(od);
      final tags = [
        for (var i = 0; i < 30; i++) await writer.putSyncFile('fow/l/f$i', [i]),
      ];
      graph.resetCounters();
      for (var i = 0; i < 20; i++) {
        expect((await s.getSyncFile('fow/l/f$i'))!.bytes, [i]);
      }
      // 前 8 个各两个请求，再列一遍目录。
      expect(graph.total, 8 * 2 + 1 + 12);

      expect((await s.getSyncFile('fow/l/f20', knownTag: tags[20]))!.bytes, isNull);
      await writer.putSyncFile('fow/l/f21', [21, 21]);
      expect((await s.getSyncFile('fow/l/f21', knownTag: tags[21]))!.bytes,
          [21, 21]);
      // 列完之后别人改过：读到的是新内容，拿着列目录时的标签去写会被拒，重读一遍就对了。
      await writer.putSyncFile('fow/l/f22', [22, 22]);
      final got = (await s.getSyncFile('fow/l/f22'))!;
      expect(got.bytes, [22, 22]);
      await expectLater(s.putSyncFile('fow/l/f22', [0], ifMatch: got.tag),
          throwsA(isA<SyncConflict>()));
      final again = (await s.getSyncFile('fow/l/f22'))!;
      await s.putSyncFile('fow/l/f22', [0], ifMatch: again.tag);
    });

    test('世界迷雾的文件夹：没权限、没找到、找到了分别是什么样', () async {
      await expectLater(
          OneDriveStorage.findFogOfWorld(od),
          throwsA(isA<StateError>()
              .having((e) => e.message, 'message', contains('重新授权'))));

      graph.granted = {'Files.ReadWrite.AppFolder', 'Files.ReadWrite'};
      await container.read(dbProvider).writeMeta('onedrive_scope', 'drive');
      graph.revokeAccess();
      expect(await OneDriveStorage.findFogOfWorld(od), isNull);

      graph.poke('Fog of World/Sync/27ealorjwsxw', [1, 2, 3]);
      final id = await OneDriveStorage.findFogOfWorld(od);
      final s = OneDriveStorage(od, folderId: id);
      expect((await s.getSyncFile('27ealorjwsxw'))!.bytes, [1, 2, 3]);
    });

    test('授权被收回：自家云退回小权限接着用', () async {
      await container.read(dbProvider).writeMeta('onedrive_scope', 'drive');
      expect(await od.hasWholeDrive, isTrue);
      final s = OneDriveStorage(od);
      await s.putSyncFile('a', [1]);
      expect(await od.hasWholeDrive, isFalse);
      expect((await s.getSyncFile('a'))!.bytes, [1]);
    });

    test('只问「变了什么」：没变时一个请求，有删除就整份重列', () async {
      graph.granted = {'Files.ReadWrite.AppFolder', 'Files.ReadWrite'};
      graph.pageSize = 3;
      await container.read(dbProvider).writeMeta('onedrive_scope', 'drive');
      for (var i = 0; i < 8; i++) {
        graph.poke('Fog of World/Sync/f$i', [i]);
      }
      final s = OneDriveStorage(od,
          folderId: await OneDriveStorage.findFogOfWorld(od));
      var l = (await s.listSyncDir('', cursor: ''))!;
      expect(l.complete, isTrue);
      expect(l.entries, hasLength(8), reason: '分页要读完');

      graph.resetCounters();
      expect((await s.getSyncFile('f3'))!.bytes, [3]);
      expect(graph.total, 1, reason: '列目录时已经拿到下载地址');

      graph.resetCounters();
      l = (await s.listSyncDir('', cursor: l.cursor))!;
      expect(l.complete, isFalse);
      expect(l.entries, isEmpty);
      expect(graph.total, 1);

      graph.poke('Fog of World/Sync/f5', [55]);
      graph.poke('Fog of World/Sync/sub/x', [1]);
      graph.poke('Fog of World/别的', [1]);
      l = (await s.listSyncDir('', cursor: l.cursor))!;
      expect(l.entries.map((e) => (e.name, e.isDir)),
          [('f5', false), ('sub', true)]);

      graph.remove('Fog of World/Sync/f1');
      l = (await s.listSyncDir('', cursor: l.cursor))!;
      expect(l.complete, isTrue);
      expect(l.entries.where((e) => !e.isDir), hasLength(7));

      graph.deltaValidFrom = 1 << 30;
      l = (await s.listSyncDir('', cursor: l.cursor))!;
      expect(l.complete, isTrue);
    });
  });

  test('取消：等着重试的时候也立刻停下', () async {
    await startDav();
    final s = await openDav();
    await s.putSyncFile('a', [1]);
    dav.busy = 1;
    SyncNet.backoff = const Duration(seconds: 20);
    addTearDown(() => SyncNet.backoff = const Duration(milliseconds: 1));
    final cancel = CancelToken();
    final get = s.getSyncFile('a', cancelToken: cancel);
    Timer(const Duration(milliseconds: 50), cancel.cancel);
    await expectLater(
        get.timeout(const Duration(seconds: 5)),
        throwsA(isA<StateError>()
            .having((e) => e.message, 'message', '已取消')));
  });
}
