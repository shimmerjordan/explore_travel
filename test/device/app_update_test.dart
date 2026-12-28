import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:crypto/crypto.dart';
import 'package:explore_journal/services/device/app_update.dart';
import 'package:explore_journal/ui/common/failure.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

/// 一台脾气可调的下载服务器。
class _Depot {
  _Depot._(this._server);
  final ServerSocket _server;
  final files = <String, List<int>>{};

  /// 每次连接发这么多正文就断线；一次断一个，用完了就不再断。
  final cuts = <int>[];
  bool ranges = true;

  /// 要这个文件时转去哪儿。
  final moved = <String, String>{};
  String etag = '"v1"';
  final asked = <String>[];
  int bodyBytes = 0;

  Uri url(String path) => Uri.parse('http://127.0.0.1:${_server.port}/$path');

  static Future<_Depot> open() async {
    final d = _Depot._(await ServerSocket.bind('127.0.0.1', 0));
    d._server.listen(d._serve);
    addTearDown(d._server.close);
    return d;
  }

  Future<void> _serve(Socket s) async {
    s.done.ignore();
    final head = StringBuffer();
    await for (final chunk in s) {
      head.write(latin1.decode(chunk));
      if ('$head'.contains('\r\n\r\n')) break;
    }
    final req = '$head';
    asked.add(req);
    String? header(String name) =>
        RegExp('^$name: (.*)\r\$', multiLine: true, caseSensitive: false)
            .firstMatch(req)?[1];
    if (header('host')!.startsWith('127.0.0.1')) {
      if (moved[req.split(' ')[1].substring(1)] case final to?) {
        s.write('HTTP/1.1 302 Found\r\nLocation: $to\r\n'
            'Content-Length: 0\r\nConnection: close\r\n\r\n');
        return s.close().ignore();
      }
    }
    final body = files[req.split(' ')[1].substring(1)];
    if (body == null) {
      s.write('HTTP/1.1 404 Not Found\r\nContent-Length: 0\r\n'
          'Connection: close\r\n\r\n');
      return s.close().ignore();
    }
    var from = 0;
    final range = RegExp(r'bytes=(\d+)-').firstMatch(header('range') ?? '');
    final same = header('if-range') == null || header('if-range') == etag;
    if (ranges && range != null && same) from = int.parse(range[1]!);
    s.write('HTTP/1.1 ${from > 0 ? '206 Partial Content' : '200 OK'}\r\n'
        'Content-Length: ${body.length - from}\r\nETag: $etag\r\n'
        '${from > 0 ? 'Content-Range: bytes $from-${body.length - 1}/${body.length}\r\n' : ''}'
        'Connection: close\r\n\r\n');
    final n = cuts.isEmpty ? body.length - from : min(cuts.removeAt(0), body.length - from);
    s.add(body.sublist(from, from + n));
    bodyBytes += n;
    await s.flush();
    if (n < body.length - from) {
      await Future<void>.delayed(const Duration(milliseconds: 30));
      s.destroy();
    } else {
      s.close().ignore();
    }
  }
}

/// 不管要去哪个网站，都连到 [port] 上。
class _Everywhere extends HttpOverrides {
  _Everywhere(this.port);
  final int port;

  @override
  HttpClient createHttpClient(SecurityContext? context) =>
      super.createHttpClient(context)
        ..connectionFactory =
            (_, __, ___) => Socket.startConnect('127.0.0.1', port);
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  // 测试框架会把网络请求都换成假的，这里要真的走一遍本机的连接。
  HttpOverrides.global = null;

  final apk = Uint8List.fromList(
      [for (var i = 0; i < 1500000; i++) (i * 31 + (i >> 8)) & 255]);
  final sum = '${sha256.convert(apk)}';
  late _Depot depot;
  late Directory dir;
  late Map<String, Object?> me;

  String manifest({int build = 9, String? sha, int format = 1}) => jsonEncode({
        'format': format,
        'version': '0.3.0',
        'build': build,
        'minSdk': 24,
        'notes': '地图更快了\n',
        'packages': [
          {
            'abis': ['arm64-v8a', 'armeabi-v7a', 'x86_64'],
            'url': 'all.apk',
            'size': apk.length * 3,
            'sha256': '0' * 64,
          },
          {
            'abis': ['arm64-v8a'],
            'url': 'arm64.apk',
            'size': apk.length,
            'sha256': sha ?? sum,
          },
        ],
      });

  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    depot = await _Depot.open();
    depot.files['app/arm64.apk'] = apk;
    depot.files['app/latest.json'] = utf8.encode(manifest());
    dir = Directory.systemTemp.createTempSync('upd');
    addTearDown(() => dir.deleteSync(recursive: true));
    me = {
      'package': 'ej', 'version': '0.2.0', 'build': 5, 'minSdk': 24, //
      'signer': 'ours', 'size': 100, 'free': 1 << 40,
      'online': true, 'metered': false, 'mayInstall': true,
    };
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(const MethodChannel('explorejournal/update'),
            (call) async => call.method == 'self' ? me : null);
  });

  group('清单', () {
    final from = Uri.parse('https://ej.example.com/sub/app/latest.json');

    test('按设备的处理器挑，同样能用的取小的，地址相对清单自己', () {
      final r = AppRelease.parse(manifest(), from);
      expect((r.version, r.build, r.minSdk, r.notes), ('0.3.0', 9, 24, '地图更快了'));
      expect(r.packageFor(['arm64-v8a', 'armeabi-v7a'])!.url,
          Uri.parse('https://ej.example.com/sub/app/arm64.apk'));
      expect(r.packageFor(['x86_64'])!.url.path, endsWith('all.apk'));
      expect(r.packageFor(['riscv64']), isNull);
    });

    test('文档里给的样例能用', () {
      final doc = File('docs/car.md').readAsStringSync();
      final sample = RegExp(r'```json\n(.*?)```', dotAll: true).firstMatch(doc)![1]!;
      final r = AppRelease.parse(sample, from);
      expect(r.packageFor(['arm64-v8a'])!.url.path, endsWith('android-arm64.apk'));
      expect(r.packageFor(['armeabi-v7a'])!.url.path, endsWith('android-universal.apk'));
      expect(r.notes, isNotEmpty);
    });

    test('不是清单、写坏了的都认得出来', () {
      for (final bad in [
        '<!DOCTYPE html><html></html>',
        '[]',
        '{}',
        manifest(sha: 'xyz'),
        manifest().replaceFirst('"size":${apk.length}}', '"size":0}').replaceFirst(
            '"size":${apk.length},', '"size":-1,'),
        manifest().replaceFirst('"build":9', '"build":"9"'),
        manifest().replaceFirst('"arm64.apk"', '"file:///data/x.apk"'),
      ]) {
        expect(() => AppRelease.parse(bad, from), throwsFormatException,
            reason: bad);
      }
      expect(() => AppRelease.parse(manifest(format: 2), from), throwsStateError);
    });

    test('自己的服务器：局域网可以用 http，公网必须加密', () {
      expect(updateUrlFor(null), isNull);
      expect(updateUrlFor('  '), isNull);
      expect('${updateUrlFor('192.168.1.9:48080')}',
          'http://192.168.1.9:48080/app/latest.json');
      expect('${updateUrlFor('http://nas:48080/ej')}',
          'http://nas:48080/ej/app/latest.json');
      expect('${updateUrlFor('https://ej.example.com/')}',
          'https://ej.example.com/app/latest.json');
      expect('${updateUrlFor('8.8.8.8:48080')}',
          'https://8.8.8.8:48080/app/latest.json');
      for (final open in [
        'http://ej.example.com', 'http://8.8.8.8:48080', //
        'http://172.32.0.1', 'http://[2408:4001::1]:48080',
      ]) {
        expect(() => updateUrlFor(open), throwsStateError, reason: open);
      }
    });
  });

  group('下载', () {
    late HttpClient client;
    setUp(() => client = HttpClient());
    tearDown(() => client.close(force: true));

    Future<File> fetch({int waits = 5, AppPackage? p}) async {
      final part = File('${dir.path}/x.part');
      await fetchPackage(
          p ?? AppPackage(const [], depot.url('app/arm64.apk'), apk.length, sum),
          part,
          client: client,
          onBytes: (_) {},
          mayGo: () async {},
          stop: Completer<void>().future,
          waits: List.filled(waits, const Duration(milliseconds: 5)));
      return part;
    }

    test('断多少次都接着下，不重复下已经有的', () async {
      depot.cuts.addAll([400000, 1, 0, 300000, 500000]);
      final got = await fetch();
      expect(sha256.convert(got.readAsBytesSync()), sha256.convert(apk));
      expect(depot.asked, hasLength(6));
      expect(depot.asked[1], contains('if-range: "v1"'));
      expect(depot.asked[1], contains('accept-encoding: identity'));
      // 断线时已经发出、还没收到的那一小截允许重来。
      expect(depot.bodyBytes, lessThan(apk.length + 5 * 70000));
    });

    test('服务器不会接着发，就从头收，也不会拼坏', () async {
      depot
        ..ranges = false
        ..cuts.addAll([400000, 900000]);
      final got = await fetch();
      expect(sha256.convert(got.readAsBytesSync()), sha256.convert(apk));
    });

    test('下到一半服务器换了文件，从头收新的', () async {
      depot.cuts.add(400000);
      File('${dir.path}/x.part').writeAsBytesSync(List.filled(200000, 7));
      File('${dir.path}/x.part.etag').writeAsStringSync('"old"');
      final got = await fetch();
      expect(sha256.convert(got.readAsBytesSync()), sha256.convert(apk));
    });

    test('一直一个字节都拿不到才放弃，已经下的留着', () async {
      File('${dir.path}/x.part').writeAsBytesSync(apk.sublist(0, 1000));
      File('${dir.path}/x.part.etag').writeAsStringSync('"v1"');
      depot.cuts.addAll(List.filled(20, 0));
      await expectLater(fetch(waits: 3), throwsA(isA<IOException>()));
      expect(depot.asked, hasLength(4));
      expect(File('${dir.path}/x.part').lengthSync(), 1000);
    });

    test('服务器上没有了、内容比说好的长，都直说', () async {
      await expectLater(
          fetch(p: AppPackage(const [], depot.url('app/no.apk'), 10, sum)),
          throwsStateError);
      await expectLater(
          fetch(p: AppPackage(const [], depot.url('app/arm64.apk'), 10, sum)),
          throwsStateError);
    });
  });

  group('整个流程', () {
    Future<AppUpdater> open({String? server, Uri? github}) async {
      final u = AppUpdater(
          server: () => server,
          abis: const ['arm64-v8a', 'armeabi-v7a'],
          sdk: 28,
          dir: () async => Directory('${dir.path}/update'),
          github: github ?? depot.url('none/latest.json'),
          waits: List.filled(3, const Duration(milliseconds: 5)));
      addTearDown(u.dispose);
      await u.ready;
      return u;
    }

    UpdateState of(AppUpdater u) {
      late UpdateState now;
      u.addListener((s) => now = s)();
      return now;
    }

    test('先问自己的服务器，没有再问 GitHub；请求里没有设备信息', () async {
      final mine = await open(server: '${depot.url('')}');
      await mine.check();
      expect(of(mine).step, UpdateStep.available);
      expect(of(mine).package!.size, apk.length);
      expect(depot.asked, hasLength(1));
      final sent = depot.asked.single.toLowerCase();
      expect(
          {
            for (final l in const LineSplitter().convert(sent).skip(1))
              if (l.isNotEmpty) l.split(':').first
          },
          {'user-agent', 'accept-encoding', 'host'});
      expect(sent, contains('user-agent: dart/'));

      final other = await open(
          server: '${depot.url('empty')}', github: depot.url('app/latest.json'));
      await other.check();
      expect(of(other).step, UpdateStep.available);
    });

    test('清单被转到不加密的公网地址：路上谁都能改，不用它', () async {
      HttpOverrides.global = _Everywhere(depot.url('').port);
      addTearDown(() => HttpOverrides.global = null);
      depot.moved['app/latest.json'] = 'http://ej.example.com/app/latest.json';
      final u = await open(server: '${depot.url('')}');
      await u.check();
      expect(of(u).step, UpdateStep.none);
      expect(describeFailure(of(u).error), contains('不加密'));

      depot.moved['app/latest.json'] = 'http://nas.local/app/latest.json';
      await u.check();
      expect(of(u).step, UpdateStep.available);
    });

    test('没有新的就说已经是最新，都连不上就说清楚为什么', () async {
      me['build'] = 9;
      final u = await open(server: '${depot.url('')}');
      await u.check();
      expect(of(u).step, UpdateStep.latest);

      final none = await open(server: '${depot.url('empty')}');
      await none.check();
      expect(of(none).step, UpdateStep.none);
      expect(describeFailure(of(none).error), contains('自己的服务器上还没有放安装包'));
    });

    test('下好、核对过才能装；退出去再进来还认得', () async {
      final u = await open(server: '${depot.url('')}');
      await u.check();
      depot.cuts.add(700000);
      await u.download();
      expect(of(u).step, UpdateStep.ready);

      final again = await open();
      expect(of(again).step, UpdateStep.ready);
      expect(of(again).release!.version, '0.3.0');

      // 装上以后再打开：下载的东西清掉。
      me['build'] = 9;
      final updated = await open();
      expect(of(updated).step, UpdateStep.none);
      expect(Directory('${dir.path}/update').existsSync(), isFalse);
    });

    test('从手机拿来的能装；退出去就清掉，不白占地方', () async {
      final u = await open();
      await u.adopt(releaseFromPhone({...me, 'build': 9, 'abis': ['arm64-v8a']}),
          (f) async => f.writeAsBytesSync(apk));
      expect(of(u).step, UpdateStep.ready);
      final again = await open();
      expect(of(again).step, UpdateStep.none);
      expect(Directory('${dir.path}/update').existsSync(), isFalse);
    });

    test('下到一半被杀掉，再进来接着下', () async {
      final u = await open(server: '${depot.url('')}');
      await u.check();
      depot.cuts.addAll([600000, 0, 0, 0, 0]);
      await u.download();
      expect(of(u).step, UpdateStep.available);
      expect(of(u).error, isNotNull);
      final have = of(u).received;
      expect(have, inInclusiveRange(1, 600000));

      final again = await open(server: '${depot.url('')}');
      expect(of(again).step, UpdateStep.available);
      expect(of(again).received, have);
      depot.asked.clear();
      await again.download();
      expect(depot.asked.single, contains('range: bytes=$have-'));
      expect(of(again).step, UpdateStep.ready);
    });

    test('内容和清单对不上就删掉，不会拿去装', () async {
      depot.files['app/latest.json'] = utf8.encode(manifest(sha: 'a' * 64));
      final u = await open(server: '${depot.url('')}');
      await u.check();
      await u.download();
      expect(of(u).step, UpdateStep.available);
      expect(of(u).received, 0);
      expect(describeFailure(of(u).error), contains('对不上'));
      expect(
          Directory('${dir.path}/update')
              .listSync()
              .where((f) => f.path.contains('.apk')),
          isEmpty);
    });

    test('Wi-Fi 换成流量就停下，点了继续才用流量下', () async {
      final u = await open(server: '${depot.url('')}');
      await u.check();
      depot.cuts.add(300000);
      final going = u.download();
      me['metered'] = true;
      await going;
      expect(of(u).step, UpdateStep.available);
      expect(describeFailure(of(u).error), contains('流量'));
      await u.download(onMetered: true);
      expect(of(u).step, UpdateStep.ready);
    });

    test('点暂停马上停，哪怕正等着重试', () async {
      final u = AppUpdater(
          server: () => '${depot.url('')}',
          abis: const ['arm64-v8a'],
          sdk: 28,
          dir: () async => Directory('${dir.path}/update'),
          waits: List.filled(3, const Duration(minutes: 5)));
      addTearDown(u.dispose);
      await u.check();
      depot.cuts.add(300000);
      final going = u.download();
      await Future<void>.delayed(const Duration(milliseconds: 300));
      expect(of(u).step, UpdateStep.downloading);
      u.pause();
      await going.timeout(const Duration(seconds: 2));
      expect(of(u).step, UpdateStep.available);
      expect(of(u).error, isNull);
      expect(of(u).received, greaterThan(0));
    });

    test('空间不够先说，不白下', () async {
      me['free'] = 1 << 20;
      final u = await open(server: '${depot.url('')}');
      await u.check();
      depot.asked.clear();
      await u.download();
      expect(depot.asked, isEmpty);
      expect(describeFailure(of(u).error), contains('空间不够，还差'));
    });

    test('自动检查：打开就查，回来不满六个钟头不再查，关掉、断网都不联网', () async {
      final u = await open(server: '${depot.url('empty')}');
      await u.checkAuto();
      expect(depot.asked, hasLength(2));
      expect(of(u).step, UpdateStep.none);
      expect(of(u).error, isNull);
      await u.checkAuto(); // 冷启动每次都查
      expect(depot.asked, hasLength(4));
      await u.checkAuto(resumed: true); // 刚查过，从后台回来不再查
      expect(depot.asked, hasLength(4));

      SharedPreferences.setMockInitialValues({AppUpdater.kDaily: false});
      await u.checkAuto();
      expect(depot.asked, hasLength(4));

      final long = DateTime.now()
          .subtract(const Duration(hours: 7))
          .millisecondsSinceEpoch;
      SharedPreferences.setMockInitialValues({'update.checked_at': long});
      me['online'] = false;
      await u.checkAuto(resumed: true);
      expect(depot.asked, hasLength(4)); // 断网不查
      me['online'] = true;
      await u.checkAuto(resumed: true);
      expect(depot.asked, hasLength(6)); // 隔够了就再查
    });

    test('「忽略此版本」只挡这一版的提示，版本号或 build 号变了重新算', () async {
      final u = await open(server: '${depot.url('')}');
      await u.checkAuto();
      expect(of(u).step, UpdateStep.available);
      expect(await u.isSkipped(), isFalse);
      await u.skipVersion();
      expect(await u.isSkipped(), isTrue);
      // 版本号没变、只是 build 号升了（pre 重新打包），也算新的一版。
      depot.files['app/latest.json'] = utf8.encode(manifest(build: 10));
      await u.check();
      expect(of(u).release!.version, '0.3.0');
      expect(await u.isSkipped(), isFalse);
      await u.skipVersion();
      expect(await u.isSkipped(), isTrue);
      depot.files['app/latest.json'] =
          utf8.encode(manifest(build: 10).replaceFirst('"0.3.0"', '"0.4.0"'));
      await u.check();
      expect(of(u).release!.version, '0.4.0');
      expect(await u.isSkipped(), isFalse);
    });

    test('GitHub 那头是发布列表时，预发布也认得出来', () async {
      depot.files['releases'] = utf8.encode(jsonEncode([
        {
          'draft': true,
          'assets': [
            {'name': 'latest.json', 'browser_download_url': '${depot.url('none')}'}
          ],
        },
        {
          'prerelease': true,
          'tag_name': 'v0.3.0-pre.1',
          'assets': [
            {'name': 'notes.txt', 'browser_download_url': '${depot.url('empty')}'},
            {
              'name': 'latest.json',
              'browser_download_url': '${depot.url('app/latest.json')}'
            },
          ],
        },
      ]));
      final u = await open(github: depot.url('releases'));
      await u.check();
      expect(of(u).step, UpdateStep.available);
      expect(of(u).release!.version, '0.3.0');

      // 列表里全是草稿、没有清单可拿时，说清楚原因，不炸。
      depot.files['releases'] = utf8.encode(jsonEncode([
        {'draft': true, 'assets': []},
      ]));
      Directory('${dir.path}/update').deleteSync(recursive: true);
      final none = await open(github: depot.url('releases'));
      await none.check();
      expect(of(none).step, UpdateStep.none);
      expect(of(none).error, isNotNull);
    });

    test('装好更新后再打开，记得是更新到了哪一版', () async {
      final inner = Directory('${dir.path}/update')..createSync(recursive: true);
      File('${inner.path}/release.json').writeAsStringSync(jsonEncode({
        'from': '${depot.url('')}/app/latest.json',
        'body': manifest(),
      }));
      me['build'] = 9;
      final u = await open(server: '${depot.url('')}');
      expect(u.justUpdated, '0.3.0');
      expect(of(u).step, UpdateStep.none);
    });
  });

  test('装之前先挑明装不了的原因', () {
    final ours = {...me, 'free': 1 << 40};
    final next = {...me, 'build': 9};
    String? why(Map<String, Object?>? apk, {Map<String, Object?>? device, int sdk = 28}) =>
        whyNotInstall(device ?? ours, apk, sdk: sdk, size: 40 << 20);
    expect(why(next), isNull);
    expect(why(null), contains('重新下载'));
    expect(why({...next, 'package': 'other'}), contains('不是'));
    expect(why({...next, 'signer': 'theirs'}), contains('签名'));
    expect(why({...next, 'build': 4}), contains('旧'));
    expect(why({...next, 'minSdk': 30}), contains('安卓系统'));
    expect(why(next, device: {...ours, 'free': 100 << 20}), '空间不够，还差 30 MB。'
        '到「设置 → 存储空间」清一清再来');
  });
}
