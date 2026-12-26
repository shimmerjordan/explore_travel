import 'dart:io';
import 'dart:typed_data';

import 'package:explore_journal/services/group/group_session.dart';
import 'package:explore_journal/services/group/group_wire.dart';
import 'package:explore_journal/services/group/lan_transport.dart';
import 'package:explore_journal/services/group/p2p_crypto.dart';
import 'package:flutter_test/flutter_test.dart';

/// 两三台设备在同一台机器上用回环地址互连。关掉广播和扫描，不往真实网络发包。
void main() {
  final devices = <Device>[];
  Device device(String id, {String room = '车队', int? key = 7}) {
    final d = Device(id, room, key);
    devices.add(d);
    return d;
  }

  tearDown(() async {
    for (final d in devices) {
      await d.stop();
    }
    devices.clear();
  });

  test('互相连上，群聊、私聊、语音每样只到一次', () async {
    final a = device('aaa'), b = device('bbb'), c = device('ccc');
    await until(() => devices.every((d) => d.t.port != 0));
    a.s.publish(StateKey.profile, encodeProfile((name: '阿甲', color: 0)));
    expect((await b.t.connectTo('127.0.0.1:${a.t.port}')).ok, isTrue);
    expect((await a.t.connectTo('127.0.0.1:${c.t.port}')).ok, isTrue);
    await until(() => a.online == 2 && b.online == 1 && c.online == 1);
    expect(b.s.peers.single.name, '阿甲');

    final clip = Uint8List.fromList(List.generate(100001, (i) => i * 7 & 0xFF));
    a.s
      ..sendText('大家好')
      ..sendText('悄悄话', to: 'bbb')
      ..sendVoice(clip, const Duration(seconds: 9));
    c.s.sendText('收到');
    await until(() => b.got.length == 3 && c.got.length == 2 && a.got.length == 1);
    await Future<void>.delayed(const Duration(milliseconds: 100));
    expect(b.got.map((m) => m.text), ['大家好', '悄悄话', null]);
    expect(b.got.last.voice, clip);
    expect(c.got.map((m) => m.text), ['大家好', null]);
    expect(a.s.pending, isEmpty);
  });

  test('测试连接只是问一声：不算上线，也不把留着的话交出去', () async {
    final a = device('aaa'), asker = device('');
    await until(() => a.t.port != 0 && asker.t.port != 0);
    a.s.sendText('留给队友的');
    expect((await asker.t.connectTo('127.0.0.1:${a.t.port}')).ok, isTrue);
    await until(() => a.t.openSockets + asker.t.openSockets == 0);
    expect(a.s.peers, isEmpty);
    expect(a.s.pending, hasLength(1));
    expect(asker.got, isEmpty);
  });

  test('两边同时去连，最后只留一条，话也只到一次', () async {
    for (var round = 0; round < 5; round++) {
      final a = device('a$round'), b = device('b$round');
      await until(() => a.t.port != 0 && b.t.port != 0);
      await Future.wait([
        a.t.connectTo('127.0.0.1:${b.t.port}'),
        b.t.connectTo('127.0.0.1:${a.t.port}'),
        a.t.connectTo('127.0.0.1:${b.t.port}'),
      ]);
      a.s.sendText('$round');
      b.s.sendText('回 $round');
      await until(() => a.got.length == 1 && b.got.length == 1);
      await until(() => a.t.openSockets == 1 && b.t.openSockets == 1);
      await Future<void>.delayed(const Duration(milliseconds: 100));
      expect((a.got.length, b.got.length), (1, 1));
      await a.stop();
      await b.stop();
      devices.clear();
    }
  });

  test('对方断开又回来：自己重连，中间说的话补给他', () async {
    final a = device('aaa');
    var b = device('bbb');
    await until(() => a.t.port != 0 && b.t.port != 0);
    final port = b.t.port;
    await a.t.connectTo('127.0.0.1:$port');
    await until(() => a.online == 1);
    await b.stop();
    await until(() => a.online == 0);
    a.s.sendText('你掉线了');
    b = device('bbb');
    await until(() => b.t.port == port);
    await until(() => b.got.isNotEmpty, seconds: 20);
    expect(b.got.single.text, '你掉线了');
    await until(() => a.s.pending.isEmpty);
  });

  test('停止后端口放开、别人连进来的那条也断掉', () async {
    final a = device('aaa'), b = device('bbb');
    await until(() => a.t.port != 0 && b.t.port != 0);
    final port = a.t.port;
    await b.t.connectTo('127.0.0.1:$port');
    await until(() => b.online == 1);
    await a.stop();
    await until(() => b.online == 0);
    await (await ServerSocket.bind(InternetAddress.anyIPv4, port)).close();
  });

  test('手动加队友：每种失败都说得清楚', () async {
    final a = device('aaa'), other = device('bbb', room: '别的车队');
    await until(() => a.t.port != 0 && other.t.port != 0);
    Future<String> tryTo(String s) async {
      final r = await a.t.connectTo(s);
      expect(r.ok, isFalse);
      return r.text;
    }

    expect(await tryTo('不是 地址'), contains('格式不对'));
    expect(await tryTo('127.0.0.1:${other.t.port}'), contains('群组 ID 和你不一样'));
    expect(await tryTo('127.0.0.1:9'), contains('连不上 127.0.0.1'));
    expect(a.online, 0);
  });

  test('口令不一样：连不上，两边都看得到是口令的问题；改对了就好', () async {
    final a = device('aaa');
    for (final key in [8, null]) {
      final b = device('bbb', key: key);
      await until(() => a.t.port != 0 && b.t.port != 0);
      a.s.sendText('你好', to: 'bbb');
      final r = await b.t.connectTo('127.0.0.1:${a.t.port}');
      expect(r.ok, isFalse);
      expect(r.text, contains('口令和你不一样'));
      await until(() => a.s.peers.length == 1);
      for (final d in [a, b]) {
        final other = d.s.peers.single;
        expect((other.online, other.locked), (false, true));
      }
      await b.stop();
    }
    final b = device('bbb');
    await until(() => b.t.port != 0);
    expect((await b.t.connectTo('127.0.0.1:${a.t.port}')).ok, isTrue);
    await until(() => b.got.length == 2);
    expect((a.s.peers.single.online, a.s.peers.single.locked), (true, false));
  });

  test('都没设口令也连得上', () async {
    final a = device('aaa', key: null), b = device('bbb', key: null);
    await until(() => a.t.port != 0 && b.t.port != 0);
    expect((await b.t.connectTo('127.0.0.1:${a.t.port}')).ok, isTrue);
    await until(() => a.online == 1);
  });

  test('同一个 Wi-Fi 的外人报上队友的身份：挤不掉真的那位，也签收不了他的消息', () async {
    final a = device('aaa'), b = device('bbb');
    await until(() => a.t.port != 0 && b.t.port != 0);
    await b.t.connectTo('127.0.0.1:${a.t.port}');
    await until(() => a.online == 1 && b.online == 1);
    final room = roomIdOf('车队');

    // 听广播就能知道群组号和身份；把听来的证明再放一遍也没用，每次的题都不一样。
    final heard = b.s.prove(Uint8List(kNonceLength), 'aaa');
    for (final (id, proof) in [
      ('bbb', Uint8List.fromList([0])),
      ('bbb', heard),
      ('ccc', heard),
    ]) {
      final s = await Socket.connect('127.0.0.1', a.t.port);
      void send(Uint8List f) => s
        ..add([0, 0, 0, f.length])
        ..add(f);
      send(helloFrame(room, id, 1, Uint8List(kNonceLength)));
      send(proofFrame(proof));
      for (var cid = 0; cid < 3; cid++) {
        send(ackFrame(cid));
      }
      await s.drain<void>().timeout(const Duration(seconds: 5));
      s.destroy();
    }
    expect(a.s.peers.firstWhere((p) => p.id == 'bbb').locked, isFalse);
    expect(a.online, 1);
    a.s.sendText('还在吗');
    await until(() => b.got.length == 1 && a.s.pending.isEmpty);
  });

  test('连进来的不是自己人：乱七八糟的数据只会让它自己被断开', () async {
    final a = device('aaa');
    await until(() => a.t.port != 0);
    for (final junk in [
      'GET / HTTP/1.1\r\n\r\n'.codeUnits,
      [0, 0, 0, 2, 1, 1],
      [0xFF, 0xFF, 0xFF, 0xFF, 0],
      [0, 0, 0, 0, 0, 0, 0, 1, 0x20],
    ]) {
      final s = await Socket.connect('127.0.0.1', a.t.port);
      s.add(junk);
      await s.drain<void>().timeout(const Duration(seconds: 5));
      s.destroy();
    }
    expect(a.online, 0);
    final b = device('bbb');
    await until(() => b.t.port != 0);
    expect((await b.t.connectTo('127.0.0.1:${a.t.port}')).ok, isTrue);
  });
}

Future<void> until(bool Function() ok, {int seconds = 10}) async {
  final deadline = DateTime.now().add(Duration(seconds: seconds));
  while (!ok()) {
    if (DateTime.now().isAfter(deadline)) fail('等不到条件成立');
    await Future<void>.delayed(const Duration(milliseconds: 10));
  }
}

class Device {
  Device(String id, String room, int? key)
      : s = GroupSession(
            selfId: id,
            roomId: roomIdOf(room),
            crypto: P2PCrypto(key == null ? null : List.filled(32, key)),
            direct: true),
        t = LanTransport(discovery: false) {
    s.events.listen((e) {
      if (e is MessageArrived) got.add(e);
    });
    t.start(s);
  }

  final GroupSession s;
  final LanTransport t;
  final got = <MessageArrived>[];
  bool _stopped = false;

  int get online => s.peers.where((p) => p.online).length;

  Future<void> stop() async {
    if (_stopped) return;
    _stopped = true;
    await t.stop();
    s.dispose();
  }
}
