import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:explore_journal/services/device/settings_transfer.dart';
import 'package:flutter/foundation.dart' show listEquals;
import 'package:flutter_test/flutter_test.dart';

/// 夹在两台设备中间的人：什么都看得见，原样转发，还能在中途掐断。
class _Tap {
  _Tap._(this._server);
  final ServerSocket _server;
  final seen = BytesBuilder();

  /// 手机说过这么多字节之后就把线掐断。
  int? cutAfter;
  int _fromPhone = 0;

  int get port => _server.port;

  static Future<_Tap> before(int phonePort) async {
    final tap = _Tap._(await ServerSocket.bind('127.0.0.1', 0));
    tap._server.listen((car) async {
      final phone = await Socket.connect('127.0.0.1', phonePort);
      car.done.ignore();
      phone.done.ignore();
      car.listen((d) {
        tap.seen.add(d);
        phone.add(d);
      }, onDone: phone.destroy, onError: (_) {});
      phone.listen((d) {
        tap.seen.add(d);
        tap._fromPhone += d.length;
        if (tap.cutAfter case final n? when tap._fromPhone > n) {
          car.destroy();
          phone.destroy();
        } else {
          car.add(d);
        }
      }, onDone: car.close, onError: (_) {});
    });
    return tap;
  }

  Future<void> close() => _server.close();
}

void main() {
  const settings = {'webdavPass': 'very-secret', 'groupId': '一起走'};

  Future<SettingsSender> phone({Duration? life, File? app}) async {
    final s = SettingsSender(settings,
        port: 0,
        life: life ?? const Duration(minutes: 2),
        appFile: app,
        app: app == null ? null : {'build': 9, 'size': app.lengthSync()});
    addTearDown(s.dispose);
    await s.start();
    return s;
  }

  String wrongOf(String code, [int by = 1]) =>
      '${(int.parse(code) + by) % 1000000}'.padLeft(6, '0');

  Future<void> settle(bool Function() done) async {
    for (var i = 0; i < 200 && !done(); i++) {
      await Future<void>.delayed(const Duration(milliseconds: 20));
    }
    expect(done(), isTrue);
  }

  test('码对就整份收到；用过一次就作废', () async {
    final s = await phone();
    expect(s.code, matches(RegExp(r'^\d{6}$')));
    expect(s.state, SendState.waiting);
    final link = await PhoneLink.open('127.0.0.1', s.port, s.code);
    addTearDown(link.close);
    expect(link.settings, settings);
    await settle(() => s.state == SendState.sent);
    await expectLater(PhoneLink.open('127.0.0.1', s.port, s.code),
        throwsA(isA<SocketException>()));
  });

  test('输错会说还剩几次，错五次就作废，再输对也没用', () async {
    final s = await phone();
    for (var i = 1; i <= 5; i++) {
      await expectLater(
          PhoneLink.open('127.0.0.1', s.port, wrongOf(s.code, i)),
          throwsA(isA<WrongPairingCode>()
              .having((e) => e.left, 'left', 5 - i)));
    }
    await settle(() => s.state == SendState.blocked);
    await expectLater(PhoneLink.open('127.0.0.1', s.port, s.code),
        throwsA(isA<SocketException>()));
  });

  test('一百个连接同时来猜，也一共只能猜五次', () async {
    final s = await phone();
    var refused = 0, wrong = 0;
    await Future.wait([
      for (var i = 1; i <= 100; i++)
        () async {
          try {
            await PhoneLink.open('127.0.0.1', s.port, wrongOf(s.code, i));
            fail('不该猜中');
          } on WrongPairingCode {
            wrong++;
          } on SocketException {
            refused++;
          }
        }()
    ]);
    expect(wrong, lessThanOrEqualTo(5));
    expect(wrong + refused, 100);
    expect(s.wrong, 5);
    expect(s.state, SendState.blocked);
  });

  test('过期就关门', () async {
    final s = await phone(life: const Duration(milliseconds: 300));
    await settle(() => s.state == SendState.expired);
    await expectLater(PhoneLink.open('127.0.0.1', s.port, s.code),
        throwsA(isA<SocketException>()));
  });

  test('传到一半断线：车机一项都没拿到，手机还等着，用原来的码能重来', () async {
    final s = await phone();
    final tap = await _Tap.before(s.port);
    addTearDown(tap.close);
    // 前两句（问候和换钥匙）放行，第三句是设置。
    tap.cutAfter = 80;
    await expectLater(
        PhoneLink.open('127.0.0.1', tap.port, s.code), throwsA(anything));
    expect(s.state, SendState.waiting);
    expect(s.wrong, 0);

    final link = await PhoneLink.open('127.0.0.1', s.port, s.code);
    addTearDown(link.close);
    expect(link.settings, settings);
  });

  test('中间的人看得到每个字节，里面没有配对码也没有内容，两次也没有重样的', () async {
    final s = await phone();
    final tap = await _Tap.before(s.port);
    addTearDown(tap.close);
    await expectLater(PhoneLink.open('127.0.0.1', tap.port, wrongOf(s.code)),
        throwsA(isA<WrongPairingCode>()));
    final link = await PhoneLink.open('127.0.0.1', tap.port, s.code);
    addTearDown(link.close);
    final wire = latin1.decode(tap.seen.toBytes());
    expect(wire, isNot(contains(s.code)));
    expect(wire, isNot(contains('very-secret')));
    expect(wire, isNot(contains('webdavPass')));
  });

  test('改过一个字节就不认，不会收下改坏的设置', () async {
    final s = await phone();
    final evil = await ServerSocket.bind('127.0.0.1', 0);
    addTearDown(evil.close);
    evil.listen((car) async {
      final phone = await Socket.connect('127.0.0.1', s.port);
      car.done.ignore();
      phone.done.ignore();
      var n = 0;
      car.listen(phone.add, onDone: phone.destroy, onError: (_) {});
      phone.listen((d) {
        final out = Uint8List.fromList(d);
        // 前两句 27 + 36 字节，之后是设置。
        if ((n += d.length) > 80) out[out.length - 5] ^= 1;
        car.add(out);
      }, onDone: car.destroy, onError: (_) {});
    });
    await expectLater(PhoneLink.open('127.0.0.1', evil.port, s.code),
        throwsA(isA<FormatException>()));
    expect(s.state, SendState.waiting, reason: '没人确认收到，码还能用');
  });

  test('连进来说胡话、报一个大得离谱的长度，都不影响正经来取的', () async {
    final s = await phone();
    for (final junk in [
      utf8.encode('GET / HTTP/1.1\r\n\r\n'),
      [0xff, 0xff, 0xff, 0xff, 1, 2, 3],
      [0, 0, 0, 32, ...List.filled(32, 0)],
    ]) {
      final c = await Socket.connect('127.0.0.1', s.port);
      c.add(junk);
      await c.drain<void>().timeout(const Duration(seconds: 3));
      c.destroy();
    }
    final link = await PhoneLink.open('127.0.0.1', s.port, s.code);
    addTearDown(link.close);
    expect(link.settings, settings);
  });

  test('安装包一字不差地送到', () async {
    final dir = Directory.systemTemp.createTempSync('pair');
    addTearDown(() => dir.deleteSync(recursive: true));
    final bytes = Uint8List.fromList(
        [for (var i = 0; i < 300001; i++) (i * 7 + (i >> 9)) & 255]);
    final apk = File('${dir.path}/base.apk')..writeAsBytesSync(bytes);
    final s = await phone(app: apk);
    final link = await PhoneLink.open('127.0.0.1', s.port, s.code);
    addTearDown(link.close);
    expect(link.app, {'build': 9, 'size': 300001});
    final to = File('${dir.path}/got.apk');
    final seen = <int>[];
    await link.fetchApp(to, seen.add);
    expect(listEquals(to.readAsBytesSync(), bytes), isTrue);
    expect(seen.last, bytes.length);
    await settle(() => s.appProgress == null);
  });

  test('喊一声就能找到手机，不用知道地址', () async {
    PhoneFinder.shoutTo = ('127.0.0.1', 20000 + pid % 10000);
    final s = SettingsSender(settings);
    addTearDown(s.dispose);
    await s.start();
    final found = <int>[];
    final finder = PhoneFinder((_, port) => found.add(port));
    addTearDown(finder.stop);
    await finder.start();
    await settle(() => found.isNotEmpty);
    expect(found.first, s.port);
  });
}
