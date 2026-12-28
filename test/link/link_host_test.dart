import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:explore_journal/services/link/link_auth.dart';
import 'package:explore_journal/services/link/link_book.dart';
import 'package:explore_journal/services/link/link_host.dart';
import 'package:explore_journal/services/link/link_line.dart';
import 'package:explore_journal/services/link/link_wire.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../support/link_rig.dart' show until;

/// 车机的门：谁进得来，谁进不来。

/// 夹在中间的人：什么都看得见，还能改 [twist] 指定的那一个字节。
class _Tap {
  _Tap._(this._server);
  final ServerSocket _server;
  final seen = BytesBuilder();
  int? twist;
  int _passed = 0;

  int get port => _server.port;

  static Future<_Tap> before(int port, {int? twist}) async {
    final tap = _Tap._(await ServerSocket.bind('127.0.0.1', 0))..twist = twist;
    addTearDown(tap._server.close);
    tap._server.listen((a) async {
      final b = await Socket.connect('127.0.0.1', port);
      void pipe(Socket from, Socket to) {
        from.done.ignore();
        from.listen((d) {
          tap.seen.add(d);
          final out = Uint8List.fromList(d);
          if (tap.twist case final at?
              when at >= tap._passed && at < tap._passed + d.length) {
            out[at - tap._passed] ^= 1;
          }
          tap._passed += d.length;
          to.add(out);
        }, onDone: to.destroy, onError: (_) => to.destroy());
      }

      pipe(a, b);
      pipe(b, a);
    });
    return tap;
  }
}

LinkName _phone([int n = 1]) =>
    (id: '$n'.padLeft(32, '0'), name: '手机 $n');

void main() {
  late LinkHost host;
  final asked = <String>[];
  Completer<void>? hold;

  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    FlutterSecureStorage.setMockInitialValues({});
    LinkCode.life = const Duration(minutes: 2);
    LinkHost.cooldown = const Duration(seconds: 30);
    asked.clear();
    hold = null;
    host = LinkHost(await LinkBook.open('坦克 400'), port: 0,
        serve: (ask, phone) async {
      asked.add('${phone.name}:${ask.what}');
      if (ask.what == 'slow') await hold!.future;
      return (data: {'you': phone.name}, body: ask.body);
    });
    expect(await host.start(), isTrue);
    addTearDown(host.dispose);
  });

  Future<LinkWire> dial([int? port]) async {
    final w = LinkWire(await Socket.connect('127.0.0.1', port ?? host.port),
        car: false);
    addTearDown(w.close);
    return w;
  }

  Future<(LinkWire, PairingTalk)> ask([int n = 1, int? port]) async {
    final w = await dial(port);
    return (w, await (await CarDoor.knock(w)).pair(_phone(n)));
  }

  Future<Uint8List> pair([int n = 1]) async {
    final (w, talk) = await ask(n);
    final token = await talk.answer(host.code!.digits);
    await until(() => host.guests.any((g) => g.phone.id == _phone(n).id));
    w.close();
    return token;
  }

  String wrong([int by = 1]) =>
      '${(int.parse(host.code!.digits) + by) % 1000000}'.padLeft(6, '0');

  Matcher refused(LinkNo why, [int? left]) =>
      throwsA(isA<LinkRefused>()
          .having((e) => e.why, 'why', why)
          .having((e) => e.left, 'left', left ?? anything));

  test('输对数字就配好；以后拿着钥匙直接进门，也能好好说话', () async {
    final (_, talk) = await ask();
    expect(host.code!.digits, matches(RegExp(r'^\d{6}$')));
    expect(host.code!.phone, _phone());
    final token = await talk.answer(host.code!.digits);
    await until(() => host.guests.isNotEmpty);
    expect(host.code, isNull, reason: '配好了，屏幕上的数字该收起来');
    final peer = host.book.guests.single;
    expect((peer.name, peer.kind), ('手机 1', LinkKind.phone));

    final w = await dial();
    final door = await CarDoor.knock(w);
    expect(door.car.name, '坦克 400');
    await door.enter(_phone(), token);
    final line = LinkLine(w, peer: '车机');
    addTearDown(line.close);
    final body = Uint8List.fromList([for (var i = 0; i < 200000; i++) i & 255]);
    final r = await line.ask('echo', body: body);
    expect(r.head['you'], '手机 1');
    expect(r.body, body);
    // 同一台手机又连上来，旧的那条不留着。
    expect(host.guests, hasLength(1));
  });

  test('输错会说还剩几次，第五次作废，之后一阵子谁来都不亮新的', () async {
    final (_, talk) = await ask();
    for (var i = 1; i <= 4; i++) {
      await expectLater(
          talk.answer(wrong(i)), refused(LinkNo.wrong, 5 - i));
    }
    final right = host.code!.digits;
    await expectLater(talk.answer(wrong(5)), refused(LinkNo.expired));
    await until(() => host.code == null);
    await expectLater(ask(), refused(LinkNo.busy));
    await expectLater(ask(2), refused(LinkNo.busy));
    expect(host.book.peers, isEmpty);

    LinkHost.cooldown = Duration.zero;
    await ask();
    expect(host.code!.digits, isNot(right));
  });

  test('一百个连接同时冒充同一台手机来猜，一共也只能猜五次', () async {
    LinkHost.cooldown = const Duration(minutes: 1);
    final (_, first) = await ask();
    final digits = host.code!;
    var guessed = 0;
    Object? last;
    await Future.wait([
      for (var i = 1; i <= 100; i++)
        () async {
          try {
            final (_, talk) = await ask();
            await talk.answer(wrong(i));
            fail('不该猜中');
          } on LinkRefused catch (e) {
            if (e.why == LinkNo.wrong) guessed++;
            last = e;
          } on Object catch (e) {
            last = e;
          }
        }(),
    ]);
    expect(last, isNotNull);
    expect(digits.wrong, lessThanOrEqualTo(5));
    expect(guessed, lessThanOrEqualTo(4));
    first.over.ignore();
    expect(host.guests, isEmpty);
  });

  test('过期作废，手机那头知道', () async {
    LinkCode.life = const Duration(seconds: 1);
    final (_, talk) = await ask();
    expect(
        await talk.over,
        isA<LinkRefused>().having((e) => e.why, 'why', LinkNo.expired));
    await until(() => host.code == null);
  });

  test('手机断了又连上来，还是原来那组数字；这时别的手机插不进来', () async {
    final (w, talk) = await ask();
    final digits = host.code!.digits;
    await expectLater(ask(2), refused(LinkNo.busy));
    expect(host.code!.digits, digits);

    w.close();
    talk.over.ignore();
    await until(() => host.code == null);
    final (_, again) = await ask();
    expect(host.code!.digits, digits);
    await again.answer(digits);
    await until(() => host.guests.isNotEmpty);
  });

  test('屏幕前的人点了「不让它连」，手机马上知道，过一阵才能再来', () async {
    final (_, talk) = await ask();
    host.deny();
    expect(host.code, isNull);
    expect(await talk.over,
        isA<LinkRefused>().having((e) => e.why, 'why', LinkNo.denied));
    await expectLater(ask(), refused(LinkNo.denied));
  });

  for (final (what, id, calling, shows) in [
    ('这台编号小，接着连它的，那头让一让', '0' * 32, true, false),
    ('这台编号大，亮数字', 'f' * 32, true, true),
    ('没在连它，照样亮数字', '0' * 32, false, true),
  ]) {
    test('那台手机来配对时，这台也正朝它连过去：$what', () async {
      SharedPreferences.setMockInitialValues({'link.id': id});
      final both = LinkHost(await LinkBook.open('手机'),
          kind: LinkKind.phone,
          serve: host.serve,
          calling: (to) => calling && to == _phone().id,
          port: 0);
      addTearDown(both.dispose);
      await both.start();
      final knock = await CarDoor.knock(await dial(both.port));
      expect(knock.kind, LinkKind.phone);
      if (shows) {
        await knock.pair(_phone());
      } else {
        await expectLater(knock.pair(_phone()), refused(LinkNo.crossed));
      }
      expect(both.code != null, shows);
    });
  }

  test('没有屏幕亮数字的时候不配对，认识的照样进来', () async {
    final token = await pair();
    final shut = LinkHost(host.book,
        serve: host.serve, canPair: false, port: 0);
    addTearDown(shut.dispose);
    await shut.start();
    await expectLater(ask(2, shut.port), refused(LinkNo.closed));
    await (await CarDoor.knock(await dial(shut.port))).enter(_phone(), token);
  });

  test('没有钥匙冒充不了手机，也冒充不了车机', () async {
    final token = await pair();
    final bad = Uint8List.fromList(token)..[0] ^= 1;
    // 冒充手机：车机的证明对不上，手机先不干；硬把错的证明递过去，车机也不收。
    await expectLater(
        (await CarDoor.knock(await dial())).enter(_phone(), bad),
        refused(LinkNo.stranger));
    // 没配对过的手机。
    await expectLater(
        (await CarDoor.knock(await dial())).enter(_phone(7), token),
        refused(LinkNo.stranger));

    // 冒充车机：报一样的名字和编号，没有钥匙。
    final fake = await ServerSocket.bind('127.0.0.1', 0);
    addTearDown(fake.close);
    fake.listen((s) async {
      final knock =
          await PhoneKnock.hear(LinkWire(s, car: true), host.book.me);
      await knock.admit(bad).catchError((Object _) => false);
    });
    await expectLater(
        (await CarDoor.knock(await dial(fake.port))).enter(_phone(), token),
        refused(LinkNo.stranger));
    expect(asked, isEmpty);
  });

  test('旁边的人看得到每个字节，里面没有数字、没有钥匙，也没有内容', () async {
    final tap = await _Tap.before(host.port);
    final (w, talk) = await ask(1, tap.port);
    final digits = host.code!.digits;
    await expectLater(talk.answer(wrong()), refused(LinkNo.wrong, 4));
    final token = await talk.answer(digits);
    final line = LinkLine(w, peer: '车机');
    addTearDown(line.close);
    await line.ask('settings',
        args: {'secret': 'very-secret'}, body: utf8.encode('webdavPass'));
    final seen = latin1.decode(tap.seen.toBytes());
    for (final what in [digits, 'very-secret', 'webdavPass', base64Encode(token)]) {
      expect(seen, isNot(contains(what)));
    }
  });

  test('改动握手里任何一个字节，两边都不会当成连上了', () async {
    final token = await pair();
    // 走一遍正常的，看握手一共多长。
    final plain = await _Tap.before(host.port);
    await (await CarDoor.knock(await dial(plain.port))).enter(_phone(), token);
    await until(() => host.guests.isNotEmpty);
    final length = plain.seen.length;
    expect(length, greaterThan(200));
    for (var at = 0; at < length; at += 7) {
      final before = asked.length;
      final tap = await _Tap.before(host.port, twist: at);
      LinkWire? w;
      try {
        w = await dial(tap.port);
        final door =
            await CarDoor.knock(w, patience: const Duration(milliseconds: 300));
        await door
            .enter(_phone(), token)
            .timeout(const Duration(milliseconds: 300));
        final line = LinkLine(w, peer: '车机');
        await line.ask('x').timeout(const Duration(milliseconds: 300));
        fail('改了第 $at 个字节，居然还能说话');
      } on TestFailure {
        rethrow;
      } on Object catch (_) {
        w?.close();
      }
      expect(asked.length, before, reason: '第 $at 个字节');
    }
  }, timeout: const Timeout(Duration(minutes: 2)));

  test('连进来说胡话、报一个大得离谱的长度，都不影响正经来的', () async {
    for (final junk in [
      utf8.encode('GET / HTTP/1.1\r\n\r\n'),
      [0xff, 0xff, 0xff, 0xff, 1, 2, 3],
      [0, 0, 0, 2, 123, 125],
      [0, 0, 0, 32, ...List.filled(32, 0)],
    ]) {
      final c = await Socket.connect('127.0.0.1', host.port);
      c.done.ignore();
      c.add(junk);
      await c.drain<void>().timeout(const Duration(seconds: 3));
      c.destroy();
    }
    await pair();
  });

  test('版本差太多就说清楚，不硬连', () async {
    final old = await ServerSocket.bind('127.0.0.1', 0);
    addTearDown(old.close);
    old.listen((s) => LinkWire(s, car: true)
        .writePlain({'ej': 'car', 'v': 99, 'id': 'a' * 32, 'name': '车', 'pub': base64Encode(Uint8List(32)..[0] = 9)}));
    final door = await CarDoor.knock(await dial(old.port));
    await expectLater(
        door.pair(_phone()),
        throwsA(isA<StateError>()
            .having((e) => e.message, 'message', contains('更新到最新'))));
  });

  test('不等了：手头的事做完才放开端口', () async {
    final token = await pair();
    final w = await dial();
    await (await CarDoor.knock(w)).enter(_phone(), token);
    final line = LinkLine(w, peer: '车机');
    hold = Completer();
    line.ask('slow').ignore();
    await until(() => asked.contains('手机 1:slow'));
    var stopped = false;
    final stopping = host.stop().then((_) => stopped = true);
    await line.done;
    await Future<void>.delayed(const Duration(milliseconds: 100));
    expect(stopped, isFalse);
    expect(host.listening, isFalse);
    hold!.complete();
    await stopping;
    final again = await ServerSocket.bind('0.0.0.0', host.port);
    await again.close();
  });

  test('刚叫停又要接着等：等它停好了再开，不会以为还开着', () async {
    final token = await pair();
    final w = await dial();
    await (await CarDoor.knock(w)).enter(_phone(), token);
    hold = Completer();
    LinkLine(w, peer: '车机').ask('slow').ignore();
    await until(() => asked.contains('手机 1:slow'));
    unawaited(host.stop());
    final again = host.start();
    hold!.complete();
    expect(await again, isTrue);
    await Future<void>.delayed(const Duration(milliseconds: 50));
    expect(host.listening, isTrue);
    await (await CarDoor.knock(await dial())).enter(_phone(), token);
  });

  for (final (how, stopping) in [('', false), ('正慢慢停着也一样，', true)]) {
    test('界面马上要没了：$how手头有事也不等，端口当场放开', () async {
      final token = await pair();
      final w = await dial();
      await (await CarDoor.knock(w)).enter(_phone(), token);
      final line = LinkLine(w, peer: '车机');
      hold = Completer();
      line.ask('slow').ignore();
      await until(() => asked.contains('手机 1:slow'));
      if (stopping) unawaited(host.stop());
      await host.stop(now: true).timeout(const Duration(seconds: 2));
      await (await ServerSocket.bind('0.0.0.0', host.port)).close();
      await line.done.timeout(const Duration(seconds: 2));
      hold!.complete();
    });
  }

  test('忘掉一台手机，它就进不来了', () async {
    final token = await pair();
    await host.forget(_phone().id);
    await expectLater((await CarDoor.knock(await dial())).enter(_phone(), token),
        refused(LinkNo.stranger));
  });
}
