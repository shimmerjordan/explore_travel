import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:explore_journal/services/group/group_session.dart';
import 'package:explore_journal/services/group/group_wire.dart';
import 'package:explore_journal/services/group/p2p_crypto.dart';
import 'package:flutter_test/flutter_test.dart';

/// 会话层的规则，不碰网络。中继那一侧用手写的字节喂；真服务端的往返在
/// `relay_transport_test.dart`。
void main() {
  final open = P2PCrypto(null);
  const room = '0123456789abcdef0123';

  GroupSession session(String id,
          {bool direct = false,
          String? resume,
          P2PCrypto? crypto,
          DateTime Function()? now}) =>
      GroupSession(
          selfId: id,
          roomId: room,
          crypto: crypto ?? open,
          direct: direct,
          resume: resume,
          now: now ?? DateTime.now);

  /// 假时钟下的用例：[pass] 让时间过去几秒，定时器照走。
  void timed(String name,
          Future<void> Function(GroupSession s, DateTime Function() now, Future<void> Function(int) pass)
              body) =>
      testWidgets(name, (tester) async {
        DateTime now() => tester.binding.clock.now();
        final s = session('me', now: now);
        await body(s, now, (sec) => tester.pump(Duration(seconds: sec)));
        s.dispose();
      });

  group('经中继', () {
    test('连上就报名字；没有别人时别的都先留着，有人来了再发', () async {
      final s = session('me');
      final link = FakeRelay()..attach(s);
      s
        ..publish(StateKey.profile, encodeProfile((name: '我', color: 0)))
        ..publish(StateKey.song, Uint8List.fromList([1]));
      expect(link.sent, isEmpty);
      link.welcome();
      expect(link.keys, [StateKey.profile]);
      expect(s.status.phase, GroupPhase.online);
      link.peer(1, 'bob', online: true);
      expect(link.keys, [StateKey.profile, StateKey.song]);
      s.publish(StateKey.song, Uint8List.fromList([1]));
      expect(link.keys, hasLength(2), reason: '内容没变就不发');
    });

    test('最多四条在途，按序；确认一条补一条；发完了报「已发出」', () async {
      final s = session('me');
      final link = FakeRelay()..attach(s)..welcome();
      final events = record(s);
      final ids = [for (var i = 0; i < 6; i++) s.sendText('$i')!];
      expect(link.texts, ['0', '1', '2', '3']);
      expect(s.pending, ids.toSet());
      link.ack(link.cids.first);
      expect(link.texts.last, '4');
      expect(s.pending, isNot(contains(ids.first)));
      await pumpEventQueue();
      expect([for (final e in events.whereType<MessageSent>()) e.id], [ids.first]);
    });

    test('断线：没确认的从头按序重发，消息号不变；离线时说的话也排着', () {
      final s = session('me');
      final a = FakeRelay()..attach(s)..welcome();
      s
        ..sendText('1')
        ..sendText('2');
      a.ack(a.cids.first);
      s.linkClosed(a);
      s.sendText('3');
      final b = FakeRelay()..attach(s)..welcome();
      expect(b.texts, ['2', '3']);
      expect(b.cids.first, a.cids[1]);
    });

    timed('重连：服务器还记得就不重发状态，除非没把握送到；换了服务器就全部重发', (s, now, pass) async {
      final a = FakeRelay()..attach(s)..welcome(peers: [(1, 'bob', true)]);
      s.publish(StateKey.profile, encodeProfile((name: '我', color: 0)));
      await pass(300);
      s
        ..publish(StateKey.leaderboard, Uint8List.fromList([9]))
        ..linkClosed(a);
      final b = FakeRelay()..attach(s)..welcome(peers: [(1, 'bob', true)]);
      expect(b.keys, [StateKey.leaderboard]);
      s.linkClosed(b);
      final c = FakeRelay()..attach(s)..welcome(boot: 99, peers: [(1, 'bob', true)]);
      expect(c.keys, [StateKey.profile, StateKey.leaderboard]);
    });

    test('游标：重连时说清楚收到哪儿了，收了一半的语音不算收到', () async {
      final s = session('me');
      final events = record(s);
      expect(s.since, isNull);
      final link = FakeRelay()..attach(s)..welcome(msgSeq: 10, peers: [(1, 'bob', true)]);
      final bob = GroupSender('bob', open);
      link.text(11, 1, bob, '一');
      final voice = encodeVoice(Uint8List(20000),
          private: false, time: DateTime.now(), length: const Duration(seconds: 7));
      link
        ..msg(12, 1, bob, 100, voice[0])
        ..text(13, 1, bob, '二')
        ..msg(14, 1, bob, 101, voice[1]);
      expect(s.since, '7.0.14');
      await pumpEventQueue();
      List<String> marks() => [for (final e in events.whereType<ResumePoint>()) e.cursor];
      expect(marks(), ['7.10', '7.11']);
      link.msg(15, 1, bob, 102, voice[2]);
      await pumpEventQueue();
      expect(marks(), ['7.10', '7.11', '7.15']);
      final clip = events.whereType<MessageArrived>().last;
      expect(clip.voice, hasLength(20000));
      expect(clip.length, const Duration(seconds: 7));
      expect(clip.id, messageId('bob', 100));

      final again = session('me', resume: marks().last);
      expect(again.since, '7.0.15');
      expect(session('me', resume: 'garbage').since, isNull);
    });

    test('同一条再来一遍只交给上层一次', () async {
      final s = session('me');
      final events = record(s);
      final link = FakeRelay()..attach(s)..welcome(peers: [(1, 'bob', true), (2, 'eve', true)]);
      final bob = GroupSender('bob', open);
      link
        ..text(1, 1, bob, '到了', cid: 5)
        ..text(2, 1, bob, '到了', cid: 5)
        // 换了服务器，同一条又来一次，席位号也变了。
        ..welcome(boot: 8, peers: [(3, 'bob', true), (1, 'eve', true)])
        ..text(1, 3, bob, '到了', cid: 5)
        ..text(2, 1, GroupSender('eve', open), '我也到了', cid: 5);
      await pumpEventQueue();
      expect([for (final e in events.whereType<MessageArrived>()) (e.from, e.text)],
          [('bob', '到了'), ('eve', '我也到了')]);
    });

    test('私聊只给他一个人；他还没在房间露过面就先留着，不挡别的消息', () {
      final s = session('me');
      final link = FakeRelay()..attach(s)..welcome(peers: [(1, 'bob', true)]);
      s
        ..sendText('给阿强', to: 'qiang')
        ..sendText('给阿宝', to: 'bob')
        ..sendText('大家好');
      expect(link.targets, [1, kToAll]);
      link.peer(4, 'qiang', online: true);
      expect(link.targets, [1, kToAll, 4]);
      expect((decodeBody(link.bodies.last) as TextBody).private, isTrue);
    });

    test('花名册里断线的人还在，席位让给别人的就没了', () {
      final s = session('me');
      final link = FakeRelay()..attach(s)..welcome(peers: [(1, 'bob', true), (2, 'eve', false)]);
      expect([for (final p in s.peers) (p.id, p.online)], [('bob', true), ('eve', false)]);
      link.peer(2, 'new', online: true);
      expect([for (final p in s.peers) p.id], unorderedEquals(['bob', 'new']));
      s.linkClosed(link);
      expect(s.peers.any((p) => p.online), isFalse, reason: '自己掉线了，谁在线都不好说');
    });

    test('进后台告诉服务器少发位置，重连后还记得', () {
      final s = session('me');
      final a = FakeRelay()..attach(s)..welcome();
      s.setBackground(true);
      expect(a.sent.last, rateFrame(60));
      s.linkClosed(a);
      final b = FakeRelay()..attach(s)..welcome();
      expect(b.sent.first, rateFrame(60));
      s.setBackground(false);
      expect(b.sent.last, rateFrame(2));
    });

    test('积压到两百条就不再收，不会悄悄丢掉前面的', () {
      final s = session('me');
      for (var i = 0; i < 200; i++) {
        expect(s.sendText('$i'), isNotNull);
      }
      expect(s.sendText('再来一条'), isNull);
      final link = FakeRelay()..attach(s)..welcome();
      while (link.cids.length < 200) {
        link.ack(link.cids[link.acked]);
      }
      expect(link.texts, [for (var i = 0; i < 200; i++) '$i']);
    });

    test('重启后沿用原来的编号重发', () {
      final s = session('me');
      final id = messageId('me', 0xABC);
      expect(s.sendText('上次没发出去的', resend: id), id);
      final link = FakeRelay()..attach(s)..welcome();
      expect(link.cids, [0xABC]);
      expect(s.sendText('新的'), isNot(id));
    });

    test('坏载荷不影响后面的；离谱的发送时间换成收到的时间', () async {
      final now = DateTime(2026, 12, 25, 12);
      final s = session('me', now: () => now);
      final events = record(s);
      final bob = GroupSender('bob', open);
      final link = FakeRelay()..attach(s)..welcome(peers: [(1, 'bob', true)]);
      link
        ..raw([0x13, 0, 0, 0, 1, 1, 0, 0, 0, 1])
        ..raw([0x13, 0, 0, 0, 2, 9, 0, 0, 0, 1, 0, 1])
        ..raw([0x12, 0, 0, 0, 1, 1, 1, 0, 1, 0])
        ..raw([0x55, 1, 2, 3])
        ..msg(3, 1, bob, 3, Uint8List.fromList([77, 0, 0, 0, 0, 1]))
        ..msg(4, 1, bob, 4,
            encodeText('早', private: false, time: now.subtract(const Duration(hours: 2))))
        ..msg(5, 1, bob, 5, encodeText('错', private: false, time: DateTime(2020)));
      await pumpEventQueue();
      expect([for (final e in events.whereType<MessageArrived>()) (e.text, e.time)],
          [('早', now.subtract(const Duration(hours: 2))), ('错', now)]);
    });
  });

  group('什么时候发位置', () {
    // 一秒约 25 米，差不多 90 公里/小时。
    GroupFix drive(DateTime t0, int s) =>
        GroupFix(time: t0.add(Duration(seconds: s)), lat: 30 + s * 0.000225, lng: 103);

    timed('没有别人在一帧都不发，有人上线立刻发一次', (s, now, pass) async {
      final t0 = now();
      final link = FakeRelay()..attach(s)..welcome();
      for (var i = 0; i < 60; i++) {
        s.addFix(drive(t0, i));
        await pass(1);
      }
      expect(link.positions, isEmpty);
      link.peer(1, 'bob', online: true);
      expect(link.positions, hasLength(1));
      expect(link.positions.last.first.sec, drive(t0, 59).sec);
      expect(link.positions.last.length, greaterThan(20), reason: '顺带把刚走过的一段给他');
    });

    timed('开车每 5 秒一帧，每帧盖住前三帧；停着 5 分钟才补一次', (s, now, pass) async {
      final t0 = now();
      final link = FakeRelay()..attach(s)..welcome(peers: [(1, 'bob', true)]);
      for (var i = 0; i < 60; i++) {
        s.addFix(drive(t0, i));
        await pass(1);
      }
      expect(link.positions.length, inInclusiveRange(12, 13));
      for (final p in link.positions.skip(3)) {
        expect(p.first.sec - p.last.sec, inInclusiveRange(13, 15));
      }
      final n = link.positions.length;
      final here = drive(t0, 60);
      for (var i = 60; i < 660; i++) {
        s.addFix(GroupFix(
            time: t0.add(Duration(seconds: i)), lat: here.lat + (i % 3) * 1e-5, lng: 103));
        await pass(1);
      }
      expect(link.positions.length - n, inInclusiveRange(2, 3));
    });

    timed('停下来之前的最后一段也会发出去，不用等下一个定位点', (s, now, pass) async {
      final t0 = now();
      final link = FakeRelay()..attach(s)..welcome(peers: [(1, 'bob', true)]);
      s.addFix(drive(t0, 0));
      await pass(2);
      s.addFix(drive(t0, 2));
      expect(link.positions, hasLength(1));
      await pass(3);
      expect(link.positions, hasLength(2));
      expect(link.positions.last.first.sec, drive(t0, 2).sec);
    });

    timed('断线一分钟：连回来的第一帧把整段补上，包括断开前没把握的', (s, now, pass) async {
      final t0 = now();
      final a = FakeRelay()..attach(s)..welcome(peers: [(1, 'bob', true)]);
      for (var i = 0; i < 240; i++) {
        if (i == 180) s.linkClosed(a);
        s.addFix(drive(t0, i));
        await pass(1);
      }
      final b = FakeRelay()..attach(s)..welcome(peers: [(1, 'bob', true)]);
      final p = b.positions.single;
      expect(p.first.sec, drive(t0, 239).sec);
      expect(p.last.sec, lessThanOrEqualTo(drive(t0, 85).sec));
      expect(p.length, lessThanOrEqualTo(62));
    });

    test('收的一侧：每个点只交一次；对方时钟往回拨大段时间后还能继续', () async {
      final s = session('me');
      final events = record(s);
      final link = FakeRelay()..attach(s)..welcome(peers: [(1, 'bob', true)]);
      final t0 = DateTime(2026, 5, 1);
      Uint8List wire(List<int> secs) =>
          encodePosition([for (final x in secs) drive(t0, x)]);
      link
        ..state(1, 1, 'bob', StateKey.position, wire([10, 8, 6]))
        ..state(2, 1, 'bob', StateKey.position, wire([15, 12, 10, 8]))
        ..state(3, 1, 'bob', StateKey.position, wire([15, 12, 10, 8]))
        ..state(4, 1, 'bob', StateKey.position, wire([-3600, -3605]));
      await pumpEventQueue();
      expect([
        for (final e in events.whereType<FixesArrived>())
          [for (final f in e.fixes) f.time.difference(t0).inSeconds]
      ], [
        [6, 8, 10],
        [12, 15],
        [-3605, -3600],
      ]);
      expect(s.peers.single.fix!.time.difference(t0).inSeconds, -3600);
    });
  });

  group('局域网直连', () {
    test('两台互通：名字、群聊、私聊、语音各到一次', () async {
      final a = session('a', direct: true), b = session('b', direct: true);
      final c = session('c', direct: true);
      a.publish(StateKey.profile, encodeProfile((name: '阿甲', color: 0)));
      final got = {b: record(b), c: record(c)};
      Wire(a, b);
      Wire(a, c);
      a
        ..sendText('大家好')
        ..sendText('悄悄话', to: 'b')
        ..sendVoice(Uint8List.fromList(List.generate(30000, (i) => i & 0xFF)),
            const Duration(seconds: 10));
      await pumpEventQueue(times: 200);
      List<Object?> texts(GroupSession s) => [
            for (final m in got[s]!.whereType<MessageArrived>())
              m.text ?? m.voice!.length
          ];
      expect(texts(b), ['大家好', '悄悄话', 30000]);
      expect(texts(c), ['大家好', 30000], reason: '私聊不会发给别人');
      expect(b.peers.single.name, '阿甲');
      expect(a.pending, isEmpty);
    });

    test('不在场的人连回来补给他；从没见过人时，给第一个连上来的', () async {
      final a = session('a', direct: true);
      final b = session('b', direct: true), c = session('c', direct: true);
      final gotB = record(b), gotC = record(c);
      a.sendText('有人吗');
      expect(a.pending, hasLength(1));
      final ab = Wire(a, b);
      await pumpEventQueue(times: 50);
      expect(a.pending, isEmpty);
      Wire(a, c);
      ab.cut();
      a.sendText('阿乙掉线了');
      await pumpEventQueue(times: 50);
      expect(a.pending, isEmpty, reason: '在场的收到了就算发出');
      Wire(a, b);
      await pumpEventQueue(times: 50);
      List<String?> texts(List<GroupEvent> e) =>
          [for (final m in e.whereType<MessageArrived>()) m.text];
      expect(texts(gotB), ['有人吗', '阿乙掉线了']);
      expect(texts(gotC), ['阿乙掉线了']);
    });

    test('有人走了再没回来，欠他的消息不会把新消息堵死', () async {
      final a = session('a', direct: true);
      final b = session('b', direct: true), c = session('c', direct: true);
      Wire(a, b).cut();
      Wire(a, c);
      final got = record(c);
      for (var i = 0; i < 300; i++) {
        expect(a.sendText('$i'), isNotNull);
        await pumpEventQueue(times: 5);
      }
      expect(got.whereType<MessageArrived>(), hasLength(300));
    });
  });

  test('口令不一致：认得出是口令问题；旧口令留下的状态不算数', () async {
    final k1 = P2PCrypto(List.filled(32, 1)), k2 = P2PCrypto(List.filled(32, 2));
    final s = session('me', crypto: k1);
    final events = record(s);
    final link = FakeRelay()..attach(s)..welcome(peers: [(1, 'bob', true)]);
    final profile = encodeProfile((name: '阿宝', color: 0));
    link
      ..state(1, 1, 'bob', StateKey.profile, profile, crypto: k2)
      ..text(1, 1, GroupSender('bob', k2), '看不懂');
    expect(s.peers.single.locked, isTrue);
    link
      ..state(2, 1, 'bob', StateKey.profile, profile, crypto: k1)
      ..state(3, 1, 'bob', StateKey.song, Uint8List(3), crypto: k2);
    expect((s.peers.single.locked, s.peers.single.name), (false, '阿宝'));
    await pumpEventQueue();
    expect(events.whereType<MessageArrived>(), isEmpty);
    expect(events.whereType<StateArrived>(), isEmpty);
  });

  test('九个人以内颜色各不相同', () {
    final s = session('me');
    FakeRelay()
      ..attach(s)
      ..welcome(peers: [for (var i = 0; i < 9; i++) (i, 'peer$i', true)]);
    expect({for (final p in s.peers) p.color}, hasLength(9));
  });
}

List<GroupEvent> record(GroupSession s) {
  final out = <GroupEvent>[];
  s.events.listen(out.add);
  return out;
}

/// 以别人的身份封一条消息。
class GroupSender {
  GroupSender(this.id, this.crypto);
  final String id;
  final P2PCrypto crypto;
}

/// 手写字节的中继对端：记下会话发来的帧，按需回话。
class FakeRelay implements GroupLink {
  late GroupSession session;
  final sent = <Uint8List>[];
  int acked = 0;
  static final _none = P2PCrypto(null);

  void attach(GroupSession s) => session = s;

  @override
  void send(Uint8List frame) => sent.add(frame);

  Iterable<Uint8List> _of(int type) => sent.where((f) => f[0] == type);
  List<int> get keys => [for (final f in _of(1)) f[1]];
  List<int> get cids =>
      [for (final f in _of(2)) ByteData.sublistView(f).getUint32(2)];
  List<int> get targets => [for (final f in _of(2)) f[1]];
  List<Uint8List> get bodies => [for (final f in _of(2)) Uint8List.sublistView(f, 7)];
  List<String> get texts => [for (final b in bodies) (decodeBody(b) as TextBody).text];
  List<List<GroupFix>> get positions => [
        for (final f in _of(1))
          if (f[1] == StateKey.position) decodePosition(Uint8List.sublistView(f, 3))!
      ];

  void raw(List<int> b) => session.receive(this, Uint8List.fromList(b));

  static List<int> _u32(int v) =>
      (ByteData(4)..setUint32(0, v)).buffer.asUint8List();
  static List<int> _peer((int, String, bool) p) =>
      [p.$1, p.$3 ? 1 : 0, p.$2.length, ...ascii.encode(p.$2)];

  void welcome({int boot = 7, int msgSeq = 0, List<(int, String, bool)> peers = const []}) =>
      raw([0x10, ..._u32(boot), ..._u32(0), ..._u32(msgSeq), 200, ...peers.expand(_peer)]);

  void peer(int slot, String id, {required bool online}) =>
      raw([0x11, ..._peer((slot, id, online))]);

  void ack(int cid) {
    acked++;
    raw([0x14, ..._u32(cid)]);
  }

  void state(int seq, int slot, String from, int key, Uint8List plain, {P2PCrypto? crypto}) {
    final p = (crypto ?? _none).seal(plain, 's$key|$from');
    raw([0x12, ..._u32(seq), slot, key, p.length >> 8, p.length & 0xFF, ...p]);
  }

  void msg(int seq, int slot, GroupSender from, int cid, Uint8List body) =>
      raw([0x13, ..._u32(seq), slot, ..._u32(cid), ...from.crypto.seal(body, 'm$cid|${from.id}')]);

  void text(int seq, int slot, GroupSender from, String text, {int? cid}) =>
      msg(seq, slot, from, cid ?? seq, encodeText(text, private: false, time: DateTime.now()));
}

/// 两个会话之间的一根线，帧异步送到，和真 socket 一样。
class Wire {
  Wire(this.a, this.b) {
    toB = WireEnd(this, b);
    toA = WireEnd(this, a);
    toB.reply = toA;
    toA.reply = toB;
    a.peerUp(toB, b.selfId);
    b.peerUp(toA, a.selfId);
  }

  final GroupSession a, b;
  late final WireEnd toA, toB;
  bool open = true;

  void cut() {
    open = false;
    a.linkClosed(toB);
    b.linkClosed(toA);
  }
}

class WireEnd implements GroupLink {
  WireEnd(this.wire, this.to);
  final Wire wire;
  final GroupSession to;
  late final WireEnd reply;

  @override
  void send(Uint8List frame) => scheduleMicrotask(() {
        if (wire.open) to.receive(reply, frame);
      });
}
