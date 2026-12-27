import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';

import 'package:explore_journal/models/models.dart';
import 'package:explore_journal/services/map/tile_http.dart';
import 'package:explore_journal/services/map/tile_providers.dart';

/// 够格当一张图的最短内容。
final List<int> _png = [0x89, 0x50, ...List.filled(20, 0)];

const _down = SocketException('断了');

/// 域名查出什么、哪个地址连不连得上，由测试说了算。连得上的都连到本机那台真服务器。
base class _Net extends IOOverrides {
  final List<String> asked = [], dialed = [];

  /// 没写的查不到。
  final Map<String, Future<List<InternetAddress>>> names = {};

  /// 没写的连得上。
  final Map<String, Future<Socket>> hosts = {};

  void answer(String name, String ip) =>
      names[name] = Future.value([InternetAddress(ip)]);

  Future<List<InternetAddress>> lookup(String host,
      {InternetAddressType type = InternetAddressType.any}) {
    expect(type, InternetAddressType.IPv4);
    asked.add(host);
    return names[host] ?? Future.error(_down);
  }

  Future<Socket> server(int port) =>
      super.socketConnect(InternetAddress.loopbackIPv4, port);

  @override
  Future<Socket> socketConnect(host, int port,
      {sourceAddress, int sourcePort = 0, Duration? timeout}) {
    final to = host is InternetAddress ? host.address : host as String;
    dialed.add(to);
    return hosts[to] ?? server(port);
  }
}

/// 电脑上用环境变量设了代理。
base class _Proxy extends HttpOverrides {
  _Proxy(this.port);
  final int port;
  @override
  String findProxyFromEnvironment(Uri url, Map<String, String>? environment) =>
      'PROXY 127.0.0.1:$port';
}

void main() {
  /// 一台按 [answer] 回话的服务器，返回它的端口。
  Future<int> serve(
      FutureOr<void> Function(HttpRequest request, int nth) answer,
      {SecurityContext? secure}) async {
    final server = secure == null
        ? await HttpServer.bind(InternetAddress.loopbackIPv4, 0)
        : await HttpServer.bindSecure(InternetAddress.loopbackIPv4, 0, secure);
    addTearDown(() => server.close(force: true));
    var n = 0;
    server.listen((request) => answer(request, n++));
    return server.port;
  }

  void reply(HttpRequest request, [List<int>? body]) => request.response
    ..add(body ?? _png)
    ..close();

  group('取一张', () {
    test('不回话的、只回了头的、回到一半不动了的：到点都放手', () async {
      const head = 'HTTP/1.1 200 OK\r\ncontent-length: 1000\r\n\r\n';
      for (final said in ['', head, '$head${'x' * 100}']) {
        final server = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
        addTearDown(server.close);
        server.listen((socket) => socket.listen((_) => socket.write(said)));
        final http = TileHttp(
            connect: const Duration(milliseconds: 300),
            stall: const Duration(milliseconds: 300));
        final watch = Stopwatch()..start();
        await expectLater(
            http
                .get('http://127.0.0.1:${server.port}/1.png')
                .timeout(const Duration(seconds: 5)),
            throwsException);
        expect(watch.elapsedMilliseconds, inInclusiveRange(250, 2000),
            reason: '回了 ${said.length} 个字节');
      }
    });

    test('服务器先一步关了连接：换一条马上再试，不当成失败', () async {
      final port = await serve((request, nth) async {
        if (nth > 0) return reply(request);
        (await request.response.detachSocket(writeHeaders: false)).destroy();
      });
      expect(await TileHttp().get('http://127.0.0.1:$port/1.png'), _png);
    });

    test('热点的登录网页不是图：算失败', () async {
      final port = await serve((request, _) =>
          reply(request, utf8.encode('<html><body>请先登录</body></html>')));
      await expectLater(TileHttp().get('http://127.0.0.1:$port/1.png'),
          throwsFormatException);
    });

    test('服务器说没有这张：算失败，不重试', () async {
      var asked = 0;
      final port = await serve((request, _) {
        asked++;
        request.response
          ..statusCode = 404
          ..close();
      });
      await expectLater(
          TileHttp().get('http://127.0.0.1:$port/1.png'), throwsException);
      expect(asked, 1);
    });
  });

  group('连服务器', () {
    late _Net net;
    late int port;
    late List<String> came; // 服务器收到的都是要哪个域名的
    late Set<int> lines; // 从几条连接来的
    late bool keep; // 答完留着连接
    late Map<String, FutureOr<void> Function(HttpRequest)> special; // 哪个域名另有答法
    setUp(() async {
      net = _Net();
      came = [];
      lines = {};
      keep = true;
      special = {};
      port = await serve((request, _) {
        came.add(request.headers.host!);
        lines.add(request.connectionInfo!.remotePort);
        request.response.persistentConnection = keep;
        (special[request.headers.host] ?? reply)(request);
      });
    });

    TileHttp http(
            {Duration patience = const Duration(milliseconds: 150),
            Duration fresh = const Duration(minutes: 1),
            Duration connect = const Duration(seconds: 6),
            Duration stall = const Duration(seconds: 8),
            Duration slow = const Duration(seconds: 4)}) =>
        TileHttp(
            patience: patience,
            fresh: fresh,
            connect: connect,
            stall: stall,
            slow: slow,
            lookup: net.lookup);

    /// 五秒还没有结果就算错：比连接本身的时限短，卡住了、傻等了都会露出来。
    Future<void> get(TileHttp from, String host) =>
        IOOverrides.runWithIOOverrides(
                () => from.get('http://$host:$port/1.png'), net)
            .timeout(const Duration(seconds: 5));
    String mt(int n) => 'mt$n.google.com';

    test('一屏的图一起来：域名只查一次，几个子域名共用；各要各的域名', () async {
      net.names[mt(0)] = Future.delayed(
          const Duration(milliseconds: 30), () => [InternetAddress('1.1.1.1')]);
      final from = http();
      await Future.wait([for (var i = 0; i < 8; i++) get(from, mt(i % 4))]);
      expect(net.asked, [mt(0)]);
      expect(net.dialed.toSet(), {'1.1.1.1'});
      expect(came, unorderedEquals([for (var i = 0; i < 8; i++) mt(i % 4)]));
    });

    test('头一个域名没回音：换一个问', () async {
      net.names[mt(0)] = Completer<List<InternetAddress>>().future;
      net.answer(mt(1), '1.1.1.1');
      await get(http(), mt(3));
      expect(net.asked, [mt(0), mt(1)]);
      expect(came, [mt(3)]);
    });

    test('地址过期了又查不动：先用旧的，后来的不用再等；迟到的答案照样换上', () async {
      keep = false; // 每张都得新建连接
      const fresh = Duration(seconds: 1);
      final from = http(fresh: fresh);
      net.answer(mt(0), '1.1.1.1');
      await get(from, mt(0));

      await Future<void>.delayed(fresh);
      final late_ = Completer<List<InternetAddress>>();
      for (var i = 0; i < 4; i++) {
        net.names[mt(i)] = late_.future;
      }
      net.asked.clear();
      await get(from, mt(1));
      await get(from, mt(2));
      expect(net.asked, [mt(0)]);
      expect(net.dialed, ['1.1.1.1', '1.1.1.1', '1.1.1.1']);

      late_.complete([InternetAddress('2.2.2.2')]);
      await get(from, mt(3));
      expect(net.asked, [mt(0)]);
      expect(net.dialed.last, '2.2.2.2');
    });

    test('头一台连不上：换下一台；晚到的那条关掉', () async {
      net.names['t.test'] = Future.value(
          [InternetAddress('1.1.1.1'), InternetAddress('2.2.2.2')]);
      final stuck = Completer<Socket>();
      net.hosts['1.1.1.1'] = stuck.future;
      await get(http(), 't.test');
      expect(net.dialed, ['1.1.1.1', '2.2.2.2']);

      final shut = Completer<void>();
      final other = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(other.close);
      other.listen((socket) => socket.listen((_) {}, onDone: shut.complete));
      stuck.complete(await net.server(other.port));
      await shut.future.timeout(const Duration(seconds: 2));
    });

    test('查不到、查到的都连不上：让系统按它的办法连', () async {
      await get(http(), 'six.test');
      expect(net.dialed, ['six.test']);

      net.dialed.clear();
      net.names['bad.test'] = Future.value(
          [for (var i = 1; i < 9; i++) InternetAddress('1.1.1.$i')]);
      for (var i = 1; i < 9; i++) {
        net.hosts['1.1.1.$i'] = Future.error(_down)..ignore();
      }
      await get(http(), 'bad.test');
      expect(net.dialed, ['1.1.1.1', '1.1.1.2', '1.1.1.3', 'bad.test']);
    });

    test('没网：马上失败，不挨个等', () async {
      net.hosts[mt(0)] = Future.error(_down)..ignore();
      await expectLater(get(http(patience: const Duration(seconds: 10)), mt(0)),
          throwsA(isNot(isA<TimeoutException>())));
    });

    test('用完的连接留着，下一张接着用', () async {
      net.answer('t.test', '1.1.1.1');
      final from = http();
      for (var i = 0; i < 3; i++) {
        await get(from, 't.test');
      }
      expect(lines, hasLength(1));
      expect(net.dialed, hasLength(1));
    });

    test('别的图等不到回音：正在连的也不等了，马上重连', () async {
      for (final said in ['', 'HTTP/1.1 200 OK\r\ncontent-length: 9\r\n\r\n']) {
        final silent = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
        addTearDown(silent.close);
        silent.listen((socket) => socket.listen((_) => socket.write(said)));
        final stuck = Completer<Socket>();
        net
          ..answer('t.test', '1.1.1.1')
          ..answer('stuck.test', '2.2.2.2')
          ..hosts['2.2.2.2'] = stuck.future
          ..hosts['stuck.test'] = Completer<Socket>().future;

        final from = http(stall: const Duration(milliseconds: 300));
        final hung = IOOverrides.runWithIOOverrides(
            () => from.get('http://t.test:${silent.port}/1.png'), net);
        final waiting = get(from, 'stuck.test');
        await Future<void>.delayed(const Duration(milliseconds: 200));
        net.hosts.clear();
        await expectLater(hung, throwsException);
        await waiting;

        final shut = Completer<void>();
        final other = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
        addTearDown(other.close);
        other.listen((socket) => socket.listen((_) {}, onDone: shut.complete));
        stuck.complete(await net.server(other.port));
        await shut.future.timeout(const Duration(seconds: 2));
      }
    });

    group('迟迟没有回音', () {
      // 机器忙的时候，本机来回一趟也可能要几十毫秒，这里的时间都得比它长得多。
      const slow = Duration(milliseconds: 100);
      setUp(() => net.answer(mt(0), '1.1.1.1'));
      Future<void> after(int ms, HttpRequest request) =>
          Future.delayed(Duration(milliseconds: ms), () => reply(request));

      test('换个子域名再要一份，先到的算数；还没有就再换一个', () async {
        final from = http(slow: slow);
        special[mt(2)] = (_) {};
        await get(from, mt(2));
        expect(came, [mt(2), mt(3)]);

        came.clear();
        special[mt(3)] = (_) {};
        await get(from, mt(2));
        expect(came, [mt(2), mt(3), mt(0)]);
      });

      test('四个都没有回音，才算取不到', () async {
        for (var i = 0; i < 4; i++) {
          special[mt(i)] = (_) {};
        }
        final from = http(slow: slow, stall: const Duration(seconds: 1));
        await expectLater(
            get(from, mt(1)), throwsA(isNot(isA<TimeoutException>())));
        expect(came, [mt(1), mt(2), mt(3), mt(0)]);
      });

      test('有一份说没有：不再多要，已经在路上的等它来', () async {
        special[mt(0)] = (request) async {
          await Future<void>.delayed(const Duration(milliseconds: 600));
          request.response.statusCode = 404;
          await request.response.close();
        };
        special[mt(1)] = (request) => after(800, request);
        await get(http(slow: const Duration(milliseconds: 200)), mt(0));
        expect(came, [mt(0), mt(1)]);
      });

      test('断网了：连着的没回音，新的连不上，闲着的连接都丢掉', () async {
        const soon = Duration(seconds: 1);
        final from = http(slow: slow, connect: soon, stall: soon);
        await Future.wait([get(from, mt(0)), get(from, mt(0))]);
        expect(lines, hasLength(2));

        special[mt(0)] = (_) {};
        for (final to in ['1.1.1.1', for (var i = 0; i < 4; i++) mt(i)]) {
          net.hosts[to] = Completer<Socket>().future;
        }
        await expectLater(
            get(from, mt(0)), throwsA(isNot(isA<TimeoutException>())));

        special.clear();
        net.hosts.clear();
        await get(from, mt(0));
        expect(lines, hasLength(3));
      });

      test('有一份到了，卡住的那份不算断网：别的连接照用', () async {
        final from = http(slow: slow, stall: const Duration(milliseconds: 500));
        special[mt(0)] = (_) {};
        await get(from, mt(0));
        await Future<void>.delayed(const Duration(milliseconds: 500));
        final before = lines.length;
        await get(from, mt(1));
        expect(lines, hasLength(before));
      });

      test('网络本来就慢：不多要；快起来了，又等不了那么久', () async {
        final from = http(slow: slow);
        for (var i = 0; i < 4; i++) {
          special[mt(i)] = (request) => after(i.isEven ? 200 : 400, request);
        }
        Future<void> many(int n) => Future.wait([
              for (var k = 0; k < 4; k++)
                () async {
                  for (var i = 0; i < n; i++) {
                    await get(from, mt(k));
                  }
                }()
            ]);
        await many(5);
        came.clear();
        await many(2);
        expect(came, hasLength(8));

        special.clear();
        await many(10);
        came.clear();
        special[mt(1)] = (request) => after(500, request);
        await get(from, mt(1));
        expect(came, [mt(1), mt(2)]);
      });

      test('头一屏全都慢一点：还不知道平常多快，先不多要', () async {
        final from = http(slow: const Duration(milliseconds: 500));
        for (var i = 0; i < 4; i++) {
          special[mt(i)] = (request) => after(700, request);
        }
        await Future.wait([for (var i = 0; i < 8; i++) get(from, mt(i % 4))]);
        expect(came, hasLength(8));
      });

      test('头一屏就卡住一张：别的都到了，就看得出是它不对', () async {
        final from = http(slow: const Duration(milliseconds: 500));
        special[mt(0)] = (_) {};
        final watch = Stopwatch()..start();
        final stuck = get(from, mt(0)).then((_) => watch.elapsedMilliseconds);
        for (var i = 0; i < 10; i++) {
          await get(from, mt(1 + i % 3));
        }
        expect(await stuck, inInclusiveRange(490, 900));
      });

      test('平常再快，慢这么一点也不算迟迟没有回音', () async {
        final from = http(slow: const Duration(milliseconds: 200));
        for (var i = 0; i < 40; i++) {
          await get(from, mt(0));
        }
        came.clear();
        special[mt(0)] = (request) => after(60, request);
        await get(from, mt(0));
        expect(came, [mt(0)]);
      });

      test('只有一个域名的，再要也是问同一台：不多要', () async {
        special['t.test'] = (request) => after(200, request);
        await get(http(slow: slow), 't.test');
        expect(came, ['t.test']);
      });

      test('有回音、只是没有这张：不去问别的子域名，别的连接也照用', () async {
        final from = http(slow: slow);
        await get(from, mt(1));
        came.clear();
        special[mt(0)] = (request) => request.response
          ..statusCode = 404
          ..close();
        await expectLater(
            get(from, mt(0)), throwsA(isNot(isA<TimeoutException>())));
        await Future<void>.delayed(slow * 4);
        expect(came, [mt(0)]);
        final before = lines.length;
        await get(from, mt(1));
        expect(lines, hasLength(before));
      });
    });

    test('设了代理的照走代理，不自己去查去连', () async {
      await HttpOverrides.runWithHttpOverrides(
          () => get(http(), 't.test'), _Proxy(port));
      expect(came, ['t.test']);
      expect([...net.asked, ...net.dialed], isEmpty);
    });

    test('加密的照样核对证书：写的不是这个域名就不收', () async {
      final secure = await serve((request, _) => reply(request),
          secure: SecurityContext()
            ..useCertificateChainBytes(utf8.encode(_cert))
            ..usePrivateKeyBytes(utf8.encode(_key)));
      SecurityContext.defaultContext
          .setTrustedCertificatesBytes(utf8.encode(_cert));
      net
        ..answer('tiles.test', '1.1.1.1')
        ..answer('other.test', '1.1.1.1');
      Future<List<int>> ask(String host) => IOOverrides.runWithIOOverrides(
          () => http().get('https://$host:$secure/1.png'), net);
      expect(await ask('tiles.test'), _png);
      await expectLater(ask('other.test'), throwsException);
    });
  });

  test('写着几个子域名的，几个算一组；别的域名自己一组', () {
    for (final provider in MapProvider.values) {
      for (final style in MapStyle.values) {
        final from = rasterTileTemplate(provider: provider, style: style);
        final hosts = {
          for (var x = 0; x < 4; x++) Uri.parse(tileUrl(from, x, 0, 3)).host
        };
        for (final host in hosts) {
          expect(twinHosts(host), unorderedEquals(hosts), reason: host);
          expect(twinHosts(host).first, twinHosts(hosts.first).first);
        }
      }
    }
    expect(twinHosts('wprd01.is.autonavi.com'), hasLength(4));
    for (final host in ['tile1.nas.lan', 't2.tianditu.gov.cn', '10.0.0.5']) {
      expect(twinHosts(host), [host]);
    }
  });
}

/// 只给上面那个测试用的自签证书，写的是 tiles.test。
const _cert = '''
-----BEGIN CERTIFICATE-----
MIIBmTCCAT6gAwIBAgIUHiFz1ETE/R+on4lTjW7FFl91+jMwCgYIKoZIzj0EAwIw
FTETMBEGA1UEAwwKdGlsZXMudGVzdDAgFw0yNjEyMjcwODAzMzVaGA8yMTI2MTIw
MzA4MDMzNVowFTETMBEGA1UEAwwKdGlsZXMudGVzdDBZMBMGByqGSM49AgEGCCqG
SM49AwEHA0IABFj0UgeSYexOx73RnQt1jItl5wMgtM8apXx14mM+LJu5fuzYHzc2
dDGwUUBTdR7jW5rHni6hPHBJ4JH8CTmxrOSjajBoMB0GA1UdDgQWBBRLA0vkRqnk
GqpWZM7o8NXytQMf9TAfBgNVHSMEGDAWgBRLA0vkRqnkGqpWZM7o8NXytQMf9TAP
BgNVHRMBAf8EBTADAQH/MBUGA1UdEQQOMAyCCnRpbGVzLnRlc3QwCgYIKoZIzj0E
AwIDSQAwRgIhAJLkxZz29LlQyAksqTmthkxKN95XOy3+MaSQskEDlODyAiEA2Td9
jiiFoydVVQ2ta8ZzV1k4uEq1F5o3YD1GF+d28dE=
-----END CERTIFICATE-----
''';
const _key = '''
-----BEGIN PRIVATE KEY-----
MIGHAgEAMBMGByqGSM49AgEGCCqGSM49AwEHBG0wawIBAQQgA/D37vqe+WO4sjfV
73rplq4aoEFmV0KeeHTQGFjxojWhRANCAARY9FIHkmHsTse90Z0LdYyLZecDILTP
GqV8deJjPiybuX7s2B83NnQxsFFAU3Ue41uax54uoTxwSeCR/Ak5sazk
-----END PRIVATE KEY-----
''';
