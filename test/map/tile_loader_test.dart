import 'dart:async';
import 'dart:io';

import 'package:flutter/painting.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

import 'package:explore_journal/services/map/tile_loader.dart';
import 'package:explore_journal/services/map/tile_store.dart';

import '../support/fake_tiles.dart';

class _Want implements TileWant {
  _Want(this.rank);
  @override
  double rank;
}

/// 照样读写磁盘，只是数得出手上还有几件没做完。
class _Disk extends TileStore {
  _Disk(super.open);
  int busy = 0;

  /// 不为 null 时，眼前的那些要等它才查得完。
  Completer<void>? gate;

  Future<T> _count<T>(Future<T> work) {
    busy++;
    return work.whenComplete(() => busy--);
  }

  @override
  Future<({Uint8List bytes, bool fresh})?> read(String url) async {
    if (url.contains('/here/')) await gate?.future;
    return _count(super.read(url));
  }

  @override
  Future<void> write(String url, Uint8List bytes) =>
      _count(super.write(url, bytes));

  @override
  Future<void> remove(String url) => _count(super.remove(url));
}

void main() {
  final binding = TestWidgetsFlutterBinding.ensureInitialized();
  late Uint8List png;
  late Directory tmp;
  late _Disk store;
  late FakeTiles net;

  setUpAll(() async => png = await solidTile(const Color(0xFFEAE6DE)));
  setUp(() {
    tmp = Directory.systemTemp.createTempSync('ej_tiles');
    store = _Disk(() async => Directory('${tmp.path}/tiles'));
    net = FakeTiles(png);
    PaintingBinding.instance.imageCache
      ..clear()
      ..clearLiveImages();
  });

  Future<void> beat([int ms = 5]) =>
      Future<void>.delayed(Duration(milliseconds: ms));

  /// 等到磁盘上的活都干完，该开始下的也都开始下了。要多久看机器忙不忙，定死几十毫秒
  /// 不够用。
  Future<void> settled() async {
    do {
      await beat();
    } while (store.busy > 0);
  }

  tearDown(() async {
    await settled(); // 图先给界面再存盘；没写完就删，它会把目录又建回来
    tmp.deleteSync(recursive: true);
  });
  TileLoader loader() => TileLoader(store: store, fetch: net.get);
  List<File> files() => [
        for (final e in tmp.listSync(recursive: true))
          if (e is File) e
      ];

  /// 像地图那样要一张图：true 出图，false 失败。
  Completer<bool> show(TileLoader from, String url, _Want by) {
    final result = Completer<bool>();
    from.want(url, by);
    from
        .image(url)
        .resolve(ImageConfiguration.empty)
        .addListener(ImageStreamListener((info, _) {
          info.dispose();
          result.complete(true);
        }, onError: (_, __) => result.complete(false)));
    return result;
  }

  group('存在磁盘上', () {
    test('看过的不再下；放了两个月的先拿来用，同时换新；断网也照样用', () async {
      expect(await loader().bytes('https://t/1.png'), png);
      await settled();
      expect(await loader().bytes('https://t/1.png'), png);
      expect(net.asked, hasLength(1));

      final old = DateTime.now().subtract(const Duration(days: 61));
      files().single.setLastModifiedSync(old);
      expect(await loader().bytes('https://t/1.png'), png);
      await settled();
      expect(net.asked, hasLength(2), reason: '旧图先用，同时在后台重新下载');
      expect(files().single.lastModifiedSync().isAfter(old), isTrue);

      files().single.setLastModifiedSync(old);
      net.online = false;
      expect(await loader().bytes('https://t/1.png'), png);
      await expectLater(loader().bytes('https://t/2.png'), throwsException);
    });

    test('断电留下的空文件、全是零的文件：当没存过，马上重下', () async {
      await loader().bytes('https://t/1.png');
      await settled();
      for (final (i, broken) in [Uint8List(0), Uint8List(4096)].indexed) {
        files().single.writeAsBytesSync(broken);
        expect(await loader().bytes('https://t/1.png'), png);
        await settled();
        expect(net.asked, hasLength(2 + i));
        expect(files().single.readAsBytesSync(), png);
      }
    });

    test('开头像图、其实解不开：报失败；丢掉之后重新下就好了', () async {
      final torn = Uint8List.fromList(png.sublist(0, 40));
      await store.write('https://t/1.png', torn);
      final tiles = loader();
      expect(await show(tiles, 'https://t/1.png', _Want(0)).future, isFalse);
      tiles.discard('https://t/1.png');
      await settled();
      expect(await show(tiles, 'https://t/1.png', _Want(0)).future, isTrue);
    });

    test('磁盘写不进去：图照样给，只是下次要重下', () async {
      File('${tmp.path}/tiles').writeAsStringSync('这里不是目录');
      expect(await loader().bytes('https://t/1.png'), png);
      await settled();
      expect(await loader().bytes('https://t/1.png'), png);
      expect(net.asked, hasLength(2));
    });

    test('一边下图一边清空：不报错，清完就是空的', () async {
      Future<void> save(int from, int to) => Future.wait([
            for (var i = from; i < to; i++) store.write('https://t/$i.png', png)
          ]);
      for (var round = 0; round < 5; round++) {
        await save(0, 1000); // 攒多些，好让清空花点时间
        final writing = save(1000, 1600);
        await beat(1);
        await store.clear();
        await writing;
      }
      await store.clear();
      expect(tmp.listSync(), isEmpty, reason: '挪到一边的也要删干净');
    });

    test('每天整理一次：太久的、写了一半的、旧版留下的、超出张数的都清掉', () async {
      const paths = MethodChannel('plugins.flutter.io/path_provider');
      final support = Directory('${tmp.path}/support')..createSync();
      binding.defaultBinaryMessenger
          .setMockMethodCallHandler(paths, (_) async => support.path);
      addTearDown(() =>
          binding.defaultBinaryMessenger.setMockMethodCallHandler(paths, null));
      File in_(String name, int daysOld) => File('${tmp.path}/tiles/$name')
        ..createSync(recursive: true)
        ..writeAsBytesSync(png)
        ..setLastModifiedSync(DateTime.now().subtract(Duration(days: daysOld)));

      final fresh = [for (var i = 0; i < 4; i++) in_('ab/f$i', i)];
      final gone = [
        in_('ab/ancient', 366),
        in_('cd/half.part', 2),
        in_('0b2c-old-cache.png', 1),
        File('${support.path}/explore_map_tiles.db')..writeAsStringSync('x'),
      ];
      final writing = in_('cd/now.part', 0);
      await store.tidy(keep: 4);
      expect([for (final f in gone) f.existsSync()], everyElement(isFalse));
      expect(writing.existsSync(), isTrue, reason: '正在写的不能动');
      expect([for (final f in fresh) f.existsSync()], [true, true, true, false],
          reason: '加上正在写的一共五张，只留四张，先丢最旧的');

      final later = in_('ab/ancient', 366);
      await store.tidy(keep: 4);
      expect(later.existsSync(), isTrue, reason: '今天整理过了');
    });
  });

  group('先下哪张', () {
    test('按离眼前的远近，不看先来后到；此刻用不上的不下', () async {
      net.gate = Completer();
      final tiles = TileLoader(fetch: net.get);
      // 路过的一级先来、远的先来，眼前的最后才来。
      final passing = [for (var i = 0; i < 30; i++) _Want(double.infinity)];
      for (final (i, by) in passing.indexed) {
        show(tiles, 'https://t/passing/$i.png', by);
      }
      for (var i = 29; i >= 0; i--) {
        show(tiles, 'https://t/here/$i.png', _Want(i / 30));
      }
      await beat();
      expect(net.asked, [for (var i = 0; i < 12; i++) 'https://t/here/$i.png']);

      net.gate!.complete();
      net.gate = null;
      await beat();
      expect(net.asked, [for (var i = 0; i < 30; i++) 'https://t/here/$i.png']);

      // 手势停在了这一级：过一会儿自己就开始下。
      for (final by in passing) {
        by.rank = 1;
      }
      await beat(300);
      expect(net.asked, hasLength(60));
    });

    test('屏幕外的只用剩下的位置，眼前的一来就有空位', () async {
      net.gate = Completer();
      final tiles = loader();
      for (var i = 0; i < 30; i++) {
        show(tiles, 'https://t/near/$i.png', _Want(kOnScreen + 1));
      }
      await settled();
      expect(net.asked, hasLength(8));
      for (var i = 0; i < 30; i++) {
        show(tiles, 'https://t/here/$i.png', _Want(0));
      }
      await settled();
      expect(net.asked.skip(8), hasLength(12));
      expect(net.asked.skip(8), everyElement(contains('/here/')));
    });

    test('磁盘还没查完，屏幕外的不先占位置', () async {
      net.gate = Completer();
      store.gate = Completer();
      final tiles = loader();
      for (var i = 0; i < 12; i++) {
        show(tiles, 'https://t/near/$i.png', _Want(kOnScreen + 1));
        show(tiles, 'https://t/here/$i.png', _Want(0));
      }
      await settled();
      expect(net.asked, isEmpty);
      store.gate!.complete();
      await settled();
      expect(net.asked, hasLength(12));
      expect(net.asked, everyElement(contains('/here/')));
    });

    test('换新的旧图最后才下，而且一次只下两张', () async {
      for (var i = 0; i < 6; i++) {
        await store.write('https://t/old/$i.png', png);
      }
      for (final file in files()) {
        file.setLastModifiedSync(
            DateTime.now().subtract(const Duration(days: 90)));
      }
      net.gate = Completer();
      final tiles = loader();
      final seen = [
        for (var i = 0; i < 6; i++)
          show(tiles, 'https://t/old/$i.png', _Want(0))
      ];
      expect(await Future.wait([for (final s in seen) s.future]),
          everyElement(isTrue));
      expect(net.asked, hasLength(2));
      show(tiles, 'https://t/new.png', _Want(5));
      await settled();
      expect(net.asked.last, 'https://t/new.png');
    });

    test('网挂住时，要换新的旧图不会一张张都去等到超时', () async {
      for (var i = 0; i < 20; i++) {
        await store.write('https://t/old/$i.png', png);
      }
      for (final file in files()) {
        file.setLastModifiedSync(
            DateTime.now().subtract(const Duration(days: 90)));
      }
      net
        ..gate = Completer()
        ..online = false;
      final tiles = loader();
      await Future.wait(
          [for (var i = 0; i < 20; i++) tiles.bytes('https://t/old/$i.png')]);
      net.gate!.complete();
      await settled();
      expect(net.asked, hasLength(2));
    });
  });

  group('不看了', () {
    test('排着队的撤掉；在路上的下完存盘，再要时不用重下', () async {
      net.gate = Completer();
      final tiles = loader();
      final wants = [for (var i = 0; i < 20; i++) _Want(i / 20)];
      final seen = [
        for (final (i, by) in wants.indexed) show(tiles, 'https://t/$i.png', by)
      ];
      await settled();
      expect(net.asked, hasLength(12));
      final flying = net.asked.first;
      expect(tiles.isLoading(flying), isTrue);
      for (final (i, by) in wants.indexed) {
        tiles.unwant('https://t/$i.png', by);
      }
      expect(tiles.isLoading(flying), isFalse);
      net.gate!.complete();
      await settled();
      expect(files(), hasLength(12));

      expect(await show(tiles, flying, _Want(0)).future, isTrue);
      expect(net.asked, hasLength(12));
      expect([for (final s in seen) s.isCompleted], everyElement(isFalse),
          reason: '没人要了，既不出图也不报错');
    });

    test('还在查磁盘就放手了：查出来也不再解码', () async {
      const url = 'https://t/here/1.png';
      await store.write(url, png);
      store.gate = Completer();
      final tiles = loader();
      final by = _Want(0);
      final passed = show(tiles, url, by);
      tiles.unwant(url, by);
      store.gate!.complete();
      await settled();
      expect(await show(tiles, url, _Want(0)).future, isTrue);
      expect(passed.isCompleted, isFalse);
    });

    test('放手以后，趁还在路上又要：接着等同一次下载', () async {
      net.gate = Completer();
      final tiles = loader();
      final by = _Want(0);
      show(tiles, 'https://t/1.png', by);
      await settled();
      tiles.unwant('https://t/1.png', by);
      final again = show(tiles, 'https://t/1.png', by);
      await settled();
      net.gate!.complete();
      expect(await again.future, isTrue);
      expect(net.asked, hasLength(1));
    });

    test('两处要同一张：只下一次；一处放手，另一处照样出图', () async {
      net.gate = Completer();
      final tiles = loader();
      final a = _Want(0), b = _Want(0);
      show(tiles, 'https://t/1.png', a);
      final other = show(tiles, 'https://t/1.png', b);
      await settled();
      tiles.unwant('https://t/1.png', a);
      net.gate!.complete();
      expect(await other.future, isTrue);
      expect(net.asked, hasLength(1));
    });

    test('失败的不会记住，再要一次就重新下', () async {
      net.online = false;
      final tiles = loader();
      expect(await show(tiles, 'https://t/1.png', _Want(0)).future, isFalse);
      net.online = true;
      expect(await show(tiles, 'https://t/1.png', _Want(0)).future, isTrue);
    });
  });

  group('这家没有地图的地方', () {
    test('认得出占位图，拖走再拖回来也认得；没人看了就不记着；海不算', () async {
      final tiles = loader();
      net.body = amapNoMap;
      for (var i = 0; i < 2; i++) {
        final by = _Want(0);
        expect(await show(tiles, 'https://t/1.png', by).future, isTrue);
        expect(tiles.isNoMap('https://t/1.png'), isTrue);
        tiles.unwant('https://t/1.png', by);
        expect(tiles.isNoMap('https://t/1.png'), isFalse);
        await settled();
      }
      expect(net.asked, hasLength(1), reason: '磁盘上有');

      net.body = amapSea;
      expect(amapSea, hasLength(amapNoMap.length));
      expect(await show(tiles, 'https://t/2.png', _Want(0)).future, isTrue);
      expect(tiles.isNoMap('https://t/2.png'), isFalse);
    });

    test('卫星图的占位图是 PNG，碰巧一样大的真照片是 JPEG', () {
      Uint8List file(List<int> head) => Uint8List(4235)..setAll(0, head);
      expect(isNoMapTile(file(const [0x89, 0x50])), isTrue);
      expect(isNoMapTile(file(const [0xFF, 0xD8])), isFalse);
    });
  });
}
