// 排行榜和服务器来往：新 App 对真的 `backends/`，以及新旧互通。没装 node 就跳过。
@Timeout(Duration(seconds: 40))
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:dio/dio.dart';
import 'package:explore_journal/services/leaderboard/leaderboard_model.dart';
import 'package:explore_journal/services/leaderboard/leaderboard_server.dart';
import 'package:explore_journal/services/leaderboard/leaderboard_service.dart';
import 'package:explore_journal/services/security/http_guard.dart';
import 'package:explore_journal/ui/common/failure.dart';
import 'package:flutter_test/flutter_test.dart';

import 'helpers/spawn_backend.dart';

/// 压不动的字节，像真头像那样。
String face(int seed) {
  final r = Random(seed);
  return base64.encode([for (var i = 0; i < 9000; i++) r.nextInt(256)]);
}

/// 一台设备：自己的榜单、自己的钥匙，记着它发了哪些请求。
class Device {
  Device._(this.id, this.docs, this.key, this.board);

  final String id;
  final Directory docs;
  final ({String privateKey, String publicKey}) key;
  final LeaderboardService board;
  final log = <String>[];
  late final server = LeaderboardServer(board, dio: (host) {
    final dio = guardedDio(null, {host});
    dio.interceptors.add(InterceptorsWrapper(onRequest: (o, next) {
      final body = o.data == null ? '' : ' ${jsonEncode(o.data).length}';
      log.add('${o.method} ${o.uri.path}$body');
      next.next(o);
    }));
    return dio;
  });

  double km2 = 0;
  String avatar = '';

  static Future<Device> make(String id) async {
    final docs = await Directory.systemTemp.createTemp('ej-board-');
    addTearDown(() => docs.delete(recursive: true));
    final board = LeaderboardService(documents: () async => docs);
    return Device._(id, docs, await board.generateKeyPair(), board);
  }

  Future<void> publish() async {
    await board.publishSelf(
      peerId: id,
      publicKeyB64: key.publicKey,
      privateKeyB64: key.privateKey,
      displayName: '旅人 $id',
      avatarBase64: avatar,
      km2: km2,
    );
  }

  /// 同步一次，返回这次发了哪些请求。
  Future<List<String>> sync(String url, {String token = ''}) async {
    log.clear();
    await server.sync(url, token: token, me: id, publish: publish);
    return [...log];
  }
}

void main() {
  var nodeAvailable = false;
  setUpAll(() async => nodeAvailable = await hasNode());

  Future<String?> backend([Map<String, String> env = const {}]) async {
    if (!nodeAvailable) {
      markTestSkipped('node not available');
      return null;
    }
    final b = await spawnBackend(env: {
      'LB_READS_PER_MIN': '100000',
      'LB_WRITES_PER_MIN': '100000',
      ...env,
    });
    addTearDown(b.stop);
    return b.baseUrl;
  }

  group('对新服务端', () {
    test('两台设备互相看见；头像取一次、没换不重传；没变就只问一声', () async {
      final url = await backend();
      if (url == null) return;
      final a = await Device.make('a')
        ..km2 = 12.3
        ..avatar = face(1);
      final b = await Device.make('b')
        ..km2 = 45.6
        ..avatar = face(2);

      final first = await a.sync(url);
      expect(first, hasLength(2));
      expect(first.first, 'GET /entries');
      expect(first.last, startsWith('POST /entries 12'), reason: '第一次整份交');
      expect(await b.sync(url),
          ['GET /entries', startsWith('GET /avatars/'), startsWith('POST ')]);
      expect(b.board['a']!.toJson(), a.board['a']!.toJson());
      expect(await b.board.verify(b.board['a']!), isTrue);

      // 自己刚交的那份让榜单变过了，再问一次才拿到最新的编号，之后就只剩一声「没变」。
      expect(await b.sync(url), ['GET /entries']);
      expect(await b.sync(url), ['GET /entries']);
      expect((b.server.rank, b.server.total), (1, 2));

      // 成绩变了、头像没换：几百字节就交上去，别人也不用再下一遍头像。
      a.km2 = 99;
      await a.sync(url);
      final again = a.log.singleWhere((l) => l.startsWith('POST'));
      expect(int.parse(again.split(' ').last), lessThan(500));
      expect(a.server.rank, 1);
      expect(await b.sync(url), ['GET /entries']);
      expect(b.board['a']!.globalKm2, 99);
      expect(b.board['a']!.avatarBase64, a.avatar);
      expect(b.server.rank, 2);
    });

    test('重算之后变小了：服务器和别人那里都跟着变小', () async {
      final url = await backend();
      if (url == null) return;
      final a = await Device.make('a')
        ..km2 = 120;
      final b = await Device.make('b')
        ..km2 = 1;
      await a.sync(url);
      await b.sync(url);
      expect(b.board['a']!.globalKm2, 120);
      a.km2 = 7.5;
      await a.sync(url);
      await b.sync(url);
      expect(b.board['a']!.globalKm2, 7.5);
    });

    test('同一个人的两台设备：各算各的，后刷新的那台说了算，不会卡住', () async {
      final url = await backend();
      if (url == null) return;
      final phone = await Device.make('me')
        ..km2 = 120;
      final docs = await Directory.systemTemp.createTemp('ej-board-');
      addTearDown(() => docs.delete(recursive: true));
      final car = Device._('me', docs, phone.key,
          LeaderboardService(documents: () async => docs))
        ..km2 = 3;
      await phone.sync(url);
      await car.sync(url);
      expect(car.board['me']!.globalKm2, 3);
      await phone.sync(url);
      expect(phone.board['me']!.globalKm2, 120);
      final other = await Device.make('b')
        ..km2 = 1;
      await other.sync(url);
      expect(other.board['me']!.globalKm2, 120);
    });

    test('一百名开外：名次听服务器的；从前百掉出去的人，旧的大数会被换掉', () async {
      final url = await backend();
      if (url == null) return;
      final dio = guardedDio();
      Future<void> crowd(Device d, double km2) async {
        d.km2 = km2;
        await d.publish();
        await dio.post<dynamic>('$url/entries', data: d.board[d.id]!.toJson());
      }

      final star = await Device.make('star');
      await crowd(star, 5000);
      final me = await Device.make('me')
        ..km2 = 0.5;
      await me.sync(url);
      expect(me.board['star']!.globalKm2, 5000);
      for (var i = 0; i < 105; i++) {
        await crowd(await Device.make('p$i'), 1000.0 + i);
      }
      await crowd(star, 0.001);

      await me.sync(url);
      expect((me.server.rank, me.server.total), (106, 107));
      expect(me.board['star']!.globalKm2, 0.001);
      expect(me.board.current, hasLength(102), reason: '前一百、自己、问来的那位');
      expect(me.log.where((l) => l.startsWith('GET /entries/')),
          ['GET /entries/star']);
    });

    test('旧 App 取整份榜单：字段一个不少，签名都验得过', () async {
      final url = await backend();
      if (url == null) return;
      final a = await Device.make('a')
        ..km2 = 12.3
        ..avatar = face(1);
      await a.sync(url);
      final r = await guardedDio().get<List<dynamic>>('$url/entries');
      final all = r.data!
          .cast<Map<String, dynamic>>()
          .map(LeaderboardEntry.fromJson)
          .toList();
      expect(all.single.toJson(), a.board['a']!.toJson());
      expect(await a.board.verify(all.single), isTrue);
    });

    test('口令不对、地址不对，说得出是哪里不对；自己那行照样是新的', () async {
      final url = await backend({'LB_WRITE_TOKEN': 'sekrit'});
      if (url == null) return;
      final a = await Device.make('a')
        ..km2 = 12.3;
      Future<String> why(String url, [String token = '']) async {
        try {
          await a.sync(url, token: token);
          return '';
        } catch (e) {
          return failureMessage('更新', e);
        }
      }

      expect(await why(url, 'wrong'), '更新失败 · 服务器的访问口令不对');
      expect(await why(url, 'sekrit'), '');
      expect(await why('$url/nope'), '更新失败 · 这个地址上没有排行榜服务');
      final web = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(() => web.close(force: true));
      web.listen((q) => q.response
        ..write(q.uri.path == '/healthz' ? '{"status":"ok"}' : '<!DOCTYPE html>')
        ..close());
      expect(await why('http://127.0.0.1:${web.port}'),
          '更新失败 · 这是网页版的地址，排行榜用的是另一个，和组队是同一台');
      expect(await why('不是地址 '), '更新失败 · 服务器地址填得不对');
      expect(await why('http://127.0.0.1:1'), '更新失败 · 网络连不上');
      final full = await backend({'LB_MAX_MB': '0.0001'});
      expect(await why(full!), '更新失败 · 服务器上的榜单已经满了');
      expect(a.board['a']!.globalKm2, 12.3);
    });
  });

  group('对别的服务端', () {
    /// 起一个假的，[answer] 决定怎么回。
    Future<String> stub(
        FutureOr<void> Function(HttpRequest q, String body) answer) async {
      final s = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(() => s.close(force: true));
      s.listen((q) async {
        await answer(q, await utf8.decodeStream(q));
        await q.response.close();
      });
      return 'http://127.0.0.1:${s.port}';
    }

    test('旧服务端：不认得新参数，回整份，头像写在里面；交的时候也总是整份', () async {
      final store = <String, Map<String, dynamic>>{};
      final url = await stub((q, body) {
        q.response.headers.contentType = ContentType.json;
        if (q.method == 'POST') {
          final e = jsonDecode(body) as Map<String, dynamic>;
          if (!e.containsKey('avatarBase64')) {
            q.response.statusCode = 422;
            return;
          }
          store['${e['peerId']}'] = e;
          q.response.write('{"accepted":true,"reason":""}');
        } else {
          q.response.write(jsonEncode(store.values.toList()));
        }
      });
      final a = await Device.make('a')
        ..km2 = 12.3
        ..avatar = face(1);
      final b = await Device.make('b')
        ..km2 = 45.6
        ..avatar = face(2);
      await a.sync(url);
      expect(await b.sync(url), ['GET /entries', startsWith('POST ')]);
      expect(b.board['a']!.toJson(), a.board['a']!.toJson());
      a.km2 = 13;
      await a.sync(url);
      expect(store['a']!['globalKm2'], 13);
      a.km2 = 14;
      await a.sync(url);
      expect(store['a']!['globalKm2'], 14);
      expect((b.server.rank, b.server.total), (null, 1));
    });

    test('取到一半断网：取到的先收着，下次只补缺的', () async {
      final people = [
        for (var i = 0; i < 20; i++)
          await Device.make('p$i')
            ..km2 = 100.0 - i
            ..avatar = face(i)
      ];
      for (final p in people) {
        await p.publish();
      }
      var left = 9;
      var asked = 0;
      final url = await stub((q, body) {
        final r = q.response..headers.contentType = ContentType.json;
        if (q.method == 'POST') {
          r.write('{"accepted":true,"reason":"","rank":21,"total":21}');
        } else if (q.uri.path == '/entries') {
          r.headers.set('etag', '"x"');
          r.write(jsonEncode([
            for (final (i, p) in people.indexed)
              {
                ...p.board[p.id]!.toJson(),
                'avatar': p.board[p.id]!.avatarId,
                'rank': i + 1,
              }..remove('avatarBase64')
          ]));
        } else {
          asked++;
          if (left-- <= 0) {
            r.statusCode = 502;
            return;
          }
          r.add(base64.decode(people
              .firstWhere((p) => q.uri.path.contains(p.board[p.id]!.avatarId))
              .avatar));
        }
      });
      final me = await Device.make('me')
        ..km2 = 1;
      await expectLater(me.sync(url), throwsA(isA<DioException>()));
      expect(me.board.current, hasLength(10), reason: '自己和取到的九个');
      expect(asked, lessThan(15), reason: '断了就不再一个个地试');
      left = 100;
      asked = 0;
      await me.sync(url);
      expect(me.board.current, hasLength(21));
      expect(asked, 11);
    });
  });
}
