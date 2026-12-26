import 'dart:async';
import 'dart:io';
import 'dart:ui' as ui;

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_cache_manager/flutter_cache_manager.dart';
import 'package:flutter_map/flutter_map.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:latlong2/latlong.dart';

import 'package:explore_journal/models/models.dart';
import 'package:explore_journal/services/map/cached_tile_provider.dart';
import 'package:explore_journal/services/map/tile_providers.dart';

/// 假的瓦片服务器：和高德一样说「一小时后过期」，再装作已经过了两小时。
class _FakeTiles extends FileService {
  _FakeTiles(this.body);
  final Uint8List body;
  int requests = 0;
  bool online = true;
  Completer<FileServiceResponse>? hang;

  @override
  Future<FileServiceResponse> get(String url,
      {Map<String, String>? headers}) async {
    if (hang case final h?) return h.future;
    if (!online) throw const SocketException('offline');
    requests++;
    return _Resp(body);
  }
}

class _Resp implements FileServiceResponse {
  _Resp(this.body);
  final Uint8List body;
  @override
  Stream<List<int>> get content => Stream.value(body);
  @override
  int get contentLength => body.length;
  @override
  int get statusCode => 200;
  @override
  DateTime get validTill => DateTime.now().subtract(const Duration(hours: 1));
  @override
  String? get eTag => null;
  @override
  String get fileExtension => '.png';
}

/// 一张真能解码的底图。
Future<Uint8List> _png() async {
  final rec = ui.PictureRecorder();
  Canvas(rec).drawColor(const Color(0xFFEAE6DE), BlendMode.src);
  final img = await rec.endRecording().toImage(256, 256);
  final png = await img.toByteData(format: ui.ImageByteFormat.png);
  return png!.buffer.asUint8List();
}

void main() {
  final binding = TestWidgetsFlutterBinding.ensureInitialized();
  late Directory tmp;
  var n = 0;

  setUp(() {
    tmp = Directory.systemTemp.createTempSync('ej_tiles');
    binding.defaultBinaryMessenger.setMockMethodCallHandler(
        const MethodChannel('plugins.flutter.io/path_provider'),
        (_) async => tmp.path);
  });
  tearDown(() {
    binding.defaultBinaryMessenger.setMockMethodCallHandler(
        const MethodChannel('plugins.flutter.io/path_provider'), null);
    tmp.deleteSync(recursive: true);
  });

  CacheManager cache(FileService service) {
    final c = CacheManager(Config('tiles${n++}', fileService: service));
    addTearDown(c.dispose); // 索引是攒着写的，删目录前先写完
    return c;
  }

  test('服务器说一小时过期，入库后至少管 59 天', () async {
    final c = cache(TileFileService(_FakeTiles(Uint8List(4))));
    final f = await c.downloadFile('https://t/1.png');
    expect(f.validTill.difference(DateTime.now()).inDays,
        greaterThanOrEqualTo(59));
  });

  test('过期的图先给出来、后台换新；断网也照样给', () async {
    final net = _FakeTiles(Uint8List.fromList([1, 2, 3]));
    // 不经过 TileFileService：老版本存下来的图全是「一小时过期」。
    final c = cache(net);
    expect(await cachedTileBytes('https://t/1.png', cache: c), [1, 2, 3]);
    expect(net.requests, 1);
    expect(await cachedTileBytes('https://t/1.png', cache: c), [1, 2, 3]);
    await Future<void>.delayed(const Duration(milliseconds: 50));
    expect(net.requests, 2, reason: '旧图先用，同时在后台重新下载');

    net.online = false;
    expect(await cachedTileBytes('https://t/1.png', cache: c), [1, 2, 3]);
    await expectLater(
        cachedTileBytes('https://t/2.png', cache: c), throwsA(anything));
  });

  testWidgets('断电留下的空文件：丢掉重新下载，不会一直空着', (tester) async {
    await tester.runAsync(() async {
      final png = await _png();
      final net = _FakeTiles(png);
      final c = cache(TileFileService(net));
      const url = 'https://t/15/1/2.png';
      Future<void> powerCut() async =>
          (await c.getFileFromCache(url))!.file.writeAsBytesSync(const []);

      await c.downloadFile(url);
      await powerCut();
      expect(await cachedTileBytes(url, cache: c), png);
      expect(net.requests, 2);

      await powerCut();
      final image = CachedTileProvider(cache: c).getImage(
          const TileCoordinates(1, 2, 15),
          TileLayer(urlTemplate: 'https://t/{z}/{x}/{y}.png'));
      Future<bool> loads() async {
        final done = Completer<bool>();
        image.resolve(ImageConfiguration.empty).addListener(ImageStreamListener(
            (_, __) => done.complete(true),
            onError: (_, __) => done.complete(false)));
        return done.future;
      }

      expect(await loads(), isFalse);
      dropBrokenTile(image);
      await Future<void>.delayed(const Duration(milliseconds: 50));
      expect(await loads(), isTrue);
      expect(net.requests, 3);
    });
  });

  testWidgets('挂死的连接 10 秒后放手，不一直占着下载位', (tester) async {
    final net = _FakeTiles(Uint8List(0))..hang = Completer();
    Object? err;
    unawaited(() async {
      try {
        await TileFileService(net).get('https://t/1.png');
      } catch (e) {
        err = e;
      }
    }());
    await tester.pump(const Duration(seconds: 9));
    expect(err, isNull);
    await tester.pump(const Duration(seconds: 2));
    expect(err, isA<TimeoutException>());
  });

  testWidgets('有格子没出来：隔几秒自己再试；在后台不试，回来立刻试', (tester) async {
    await tester.pumpWidget(MaterialApp(
      home: FlutterMap(
        options:
            const MapOptions(initialCenter: LatLng(30, 104), initialZoom: 12),
        children: [
          buildTileLayer(provider: MapProvider.amap, style: MapStyle.standard),
        ],
      ),
    ));
    final start = tileRetry.value;
    tileRetry.onTileError();
    await tester.pump(const Duration(seconds: 4));
    expect(tileRetry.value, start);
    await tester.pump(const Duration(seconds: 2));
    expect(tileRetry.value, start + 1);

    tileRetry.onTileError(); // 第二轮等 10 秒
    await tester.pump(const Duration(seconds: 6));
    expect(tileRetry.value, start + 1);
    binding.handleAppLifecycleStateChanged(AppLifecycleState.paused);
    await tester.pump(const Duration(minutes: 5));
    expect(tileRetry.value, start + 1, reason: '在后台不试');
    binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
    expect(tileRetry.value, start + 2);
    // 页面拆掉后不留定时器（留了的话测试框架会报错）。
    tileRetry.onTileError();
  });

  /// 车机那么大的一屏底图，参数和应用里的一样。
  Widget screen(WidgetTester tester, CacheManager c, [MapController? ctrl]) {
    tester.view.physicalSize = const Size(1368, 540);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    return MaterialApp(
      home: FlutterMap(
        key: UniqueKey(),
        mapController: ctrl,
        options: const MapOptions(
            initialCenter: LatLng(30.66, 104.06), initialZoom: 15),
        children: [
          TileLayer(
            urlTemplate: 'https://t/{z}/{x}/{y}.png',
            tileProvider: CachedTileProvider(cache: c),
            keepBuffer: kNativeTileKeepBuffer,
            panBuffer: kNativeTilePanBuffer,
            tileUpdateTransformer: baseTileUpdates(),
            tileDisplay: const TileDisplay.instantaneous(),
          ),
        ],
      ),
    );
  }

  Future<void> tick(WidgetTester tester) async {
    await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 20)));
    await tester.pump(const Duration(milliseconds: 100));
  }

  /// 屏上空着几格。
  int blank(WidgetTester tester) => tester
      .widgetList<RawImage>(find.byType(RawImage))
      .where((w) => w.image == null)
      .length;

  testWidgets('一屏拖走再拖回：两小时后重来，旧设置全部重下，现在一张都不用', (tester) async {
    final body = await tester.runAsync(_png);

    // 每次都是新开 App：内存里的图清空，磁盘缓存还在。
    // [due] 是还应该有几次请求：旧图会先显示出来，光看屏幕不知道后台还在重下。
    Future<int> visit(_FakeTiles net, CacheManager c, {int due = 0}) async {
      final before = net.requests;
      PaintingBinding.instance.imageCache.clear();
      PaintingBinding.instance.imageCache.clearLiveImages();
      await tester.pumpWidget(screen(tester, c));
      // 等到每一格都有图、又连续一段时间没有新请求为止：下载是十个一批排队的。
      Future<void> settle() async {
        var quiet = 0;
        for (var i = 0; i < 1000 && quiet < 15; i++) {
          final seen = net.requests;
          await tick(tester);
          quiet = net.requests == seen && blank(tester) == 0 ? quiet + 1 : 0;
        }
        expect(blank(tester), 0);
      }

      await settle();
      await tester.dragFrom(const Offset(1300, 270), const Offset(-1200, 0));
      await settle();
      await tester.dragFrom(const Offset(60, 270), const Offset(1200, 0));
      await settle();
      await tester.pumpWidget(const SizedBox());
      for (var i = 0; i < 500 && net.requests - before < due; i++) {
        await tick(tester);
      }
      return net.requests - before;
    }

    final results = <String, (int, int)>{};
    for (final (name, wrap) in [
      ('旧：照服务器的一小时', false),
      ('新：60 天', true),
    ]) {
      final net = _FakeTiles(body!);
      final c = cache(wrap ? TileFileService(net) : net);
      final first = await visit(net, c);
      results[name] = (first, await visit(net, c, due: wrap ? 0 : first));
    }
    debugPrint('[TILES] 首次 / 两小时后重来的请求数：$results');
    final (oldFirst, oldAgain) = results.values.first;
    final (newFirst, newAgain) = results.values.last;
    expect(newFirst, oldFirst);
    expect(oldAgain, oldFirst);
    expect(newAgain, 0);
  });

  testWidgets('跳回刚看过的地方：图都还在内存里，底图也不会空着', (tester) async {
    final net = _FakeTiles((await tester.runAsync(_png))!);
    final ctrl = MapController();
    await tester.pumpWidget(screen(tester, cache(TileFileService(net)), ctrl));
    const home = LatLng(30.66, 104.06), away = LatLng(30, 103);
    for (final at in [home, away, home, away]) {
      ctrl.move(at, 15);
      for (var i = 0; i < 200 && (i < 3 || blank(tester) > 0); i++) {
        await tick(tester);
      }
      expect(find.byType(RawImage), findsWidgets);
      expect(blank(tester), 0);
    }
    await tester.pumpWidget(const SizedBox());
    await tester.pump(kTileTimeout); // 下载和缓存整理的计时器走完
  });
}
