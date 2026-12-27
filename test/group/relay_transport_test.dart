// 要真的起一个服务器来连，机器忙的时候花得久一点。
@Timeout(Duration(minutes: 2))
library;

import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:explore_journal/services/group/group_session.dart';
import 'package:explore_journal/services/group/group_wire.dart';
import 'package:explore_journal/services/group/p2p_crypto.dart';
import 'package:explore_journal/services/group/relay_transport.dart';
import 'package:flutter_test/flutter_test.dart';

import '../helpers/spawn_backend.dart';

/// 真客户端 + 真服务端（`node backends/server/server.js`）。没装 node 就跳过。
void main() async {
  final skip = await hasNode() ? false : '没有 node';
  final crypto = P2PCrypto(List.filled(32, 7));

  late SpawnedBackend server;
  final clients = <Client>[];

  Future<Client> join(String id,
      {String? url, String? token, String? resume, Duration? patience}) async {
    final c = Client(id, url ?? server.baseUrl,
        crypto: crypto, token: token, resume: resume, patience: patience);
    clients.add(c);
    return c;
  }

  tearDown(() async {
    for (final c in clients) {
      await c.stop();
    }
    clients.clear();
    await server.stop();
  });

  test('三个人：名单、名字、群聊、私聊、语音、位置都通', () async {
    server = await spawnBackend();
    final a = await join('aaa'), b = await join('bbb'), c = await join('ccc');
    await until(() => [a, b, c].every((x) => x.online == 2));
    a.s.publish(StateKey.profile, encodeProfile((name: '阿甲', color: 0)));
    await until(() => b.s.peers.any((p) => p.name == '阿甲'));

    a.s
      ..sendText('出发 🚙')
      ..sendText('悄悄话', to: 'bbb');
    final clip = Uint8List.fromList(List.generate(90001, (i) => i * 31 & 0xFF));
    b.s.sendVoice(clip, const Duration(seconds: 30));
    a.s.addFix(GroupFix(time: DateTime.now(), lat: 30.5, lng: 103.5, speed: 20));
    await until(() => b.got.length == 2 && c.got.length == 2 && a.got.length == 1);
    expect(b.texts, ['出发 🚙', '悄悄话']);
    expect(c.got.map((m) => m.text), unorderedEquals(['出发 🚙', null]));
    expect(a.got.single.voice, clip);
    expect(a.got.single.length, const Duration(seconds: 30));
    await until(() => c.s.peers.firstWhere((p) => p.id == 'aaa').fix != null);
    final fix = c.s.peers.firstWhere((p) => p.id == 'aaa').fix!;
    expect((fix.lat, fix.lng, fix.speed), (30.5, 103.5, 20));
    await until(() => a.s.pending.isEmpty && b.s.pending.isEmpty);
  }, skip: skip);

  test('断网期间照样说话，恢复后两边都补齐，每句只到一次', () async {
    server = await spawnBackend();
    final line = await FlakyLine.open(server.port);
    addTearDown(line.close);
    final a = await join('aaa', url: line.url), b = await join('bbb');
    await until(() => a.online == 1 && b.online == 1);
    a.s.sendText('1');
    await until(() => b.texts.length == 1);

    line.cut();
    await until(() => b.online == 0 && a.s.status.phase == GroupPhase.connecting);
    a.s
      ..sendText('2')
      ..sendText('3');
    b.s
      ..sendText('你掉线了')
      ..sendText('私下说', to: 'aaa');
    await until(() => b.s.pending.isEmpty);
    expect(a.s.pending, hasLength(2));
    line.restore();
    a.t.setBackground(false);
    await until(() => a.s.pending.isEmpty && a.got.length == 2 && b.got.length == 3);
    expect(b.texts, ['1', '2', '3']);
    expect(a.texts, ['你掉线了', '私下说']);
  }, skip: skip);

  test('正说着话反复断线，一句不丢、不重、不乱序', () async {
    server = await spawnBackend();
    final line = await FlakyLine.open(server.port);
    addTearDown(line.close);
    final a = await join('aaa', url: line.url), b = await join('bbb');
    await until(() => a.online == 1);
    for (var i = 0; i < 60; i++) {
      a.s.sendText('$i');
      if (i == 25) a.s.sendVoice(Uint8List(60000), const Duration(seconds: 20));
      if (i % 9 == 8) line.drop();
      await Future<void>.delayed(const Duration(milliseconds: 15));
      a.t.setBackground(false);
    }
    await until(() => a.s.pending.isEmpty && b.got.length == 61);
    expect(b.texts, [for (var i = 0; i < 60; i++) '$i']);
  }, skip: skip);

  test('连接还在、话却发不出去：等不到回执就换一条', () async {
    server = await spawnBackend();
    final line = await FlakyLine.open(server.port);
    addTearDown(line.close);
    final a = await join('aaa',
        url: line.url, patience: const Duration(milliseconds: 300));
    final b = await join('bbb');
    await until(() => a.online == 1 && b.online == 1);
    a.s.sendText('1');
    await until(() => a.s.pending.isEmpty);

    line.mute();
    a.s.sendText('2');
    await until(() => a.s.pending.isEmpty && b.got.length == 2);
    expect(b.texts, ['1', '2']);
    // 没有等着的回执就不折腾。
    final dials = line.dials;
    await Future<void>.delayed(const Duration(seconds: 1));
    expect(line.dials, dials);
  }, skip: skip);

  test('网真的很慢时多等一会儿，不会没完没了地换连接', () async {
    server = await spawnBackend();
    final line = await FlakyLine.open(server.port);
    addTearDown(line.close);
    final a = await join('aaa',
        url: line.url, patience: const Duration(milliseconds: 300));
    final b = await join('bbb');
    await until(() => a.online == 1 && b.online == 1);
    line.lag = const Duration(milliseconds: 500);
    a.s.sendText('慢慢来');
    await until(() => a.s.pending.isEmpty);
    // 一来一回要 1 秒：等 0.3、0.6 秒的两条都白换了，第三条等 1.2 秒，成了。机器忙的
    // 时候第三条也可能没等到，第四条等 2.4 秒。
    expect(line.dials, inInclusiveRange(3, 4));
    expect(b.texts, ['慢慢来']);
  }, skip: skip);

  test('服务器重启：自己回来，状态和没确认的消息都重发', () async {
    server = await spawnBackend();
    final a = await join('aaa'), b = await join('bbb');
    a.s.publish(StateKey.profile, encodeProfile((name: '阿甲', color: 0)));
    await until(() => a.online == 1 && b.s.peers.singleOrNull?.name == '阿甲');
    final port = server.port;
    await server.stop();
    await until(() => a.s.status.phase == GroupPhase.connecting);
    expect(a.s.status.note, isNotNull);
    a.s.sendText('重启期间说的');
    server = await spawnBackend(port: port);
    a.t.setBackground(false);
    b.t.setBackground(false);
    await until(() => b.texts.contains('重启期间说的') && a.online == 1);
    final late = await join('new');
    await until(() => late.s.peers.any((p) => p.name == '阿甲'));
  }, skip: skip);

  test('App 重启后带着上次的游标回来，错过的都补上', () async {
    server = await spawnBackend();
    final a = await join('aaa');
    var b = await join('bbb');
    await until(() => a.online == 1);
    a.s.sendText('1');
    await until(() => b.got.length == 1);
    final cursor = b.cursor;
    await b.stop();
    await until(() => a.online == 0);
    a.s
      ..sendText('2')
      ..sendText('3', to: 'bbb');
    await until(() => a.s.pending.isEmpty);
    b = await join('bbb', resume: cursor);
    await until(() => b.got.length == 2);
    expect(b.texts, ['2', '3']);
    final stranger = await join('ccc');
    await until(() => stranger.online == 2);
    expect(stranger.got, isEmpty, reason: '第一次来的人不补历史');
  }, skip: skip);

  test('要用户动手才能解决的就停下说明原因，别的一直重试', () async {
    server = await spawnBackend(env: {'GROUP_TOKEN': '口令 1'});
    final bad = await join('aaa', token: 'wrong');
    await until(() => bad.s.status.phase == GroupPhase.stopped);
    expect(bad.s.status.note, contains('访问口令不对'));
    final good = await join('aaa', token: '口令 1');
    await until(() => good.s.status.phase == GroupPhase.online);

    final twin = await join('aaa', token: '口令 1');
    await until(() => good.s.status.phase == GroupPhase.stopped);
    expect(good.s.status.note, '这个身份已在另一台设备上线');
    // 服务器先踢旧的再欢迎新的，两条连接上的话谁先到不一定。
    await until(() => twin.s.status.phase == GroupPhase.online);

    final nowhere = await join('x', url: '不是 地址');
    await until(() => nowhere.s.status.phase == GroupPhase.stopped);
    expect(nowhere.s.status.note, contains('服务器地址不对'));
    final down = await join('y', url: 'http://me:secret@127.0.0.1:9');
    await until(() => down.s.status.note != null);
    expect(down.s.status, (
      phase: GroupPhase.connecting,
      note: '连不上服务器（127.0.0.1:9），正在自动重试'
    ));
  }, skip: skip);

  test('服务器还是旧版（没有这个接口）时说清楚', () async {
    server = await spawnBackend(env: {'EJ_MODULE_GROUP': '0'});
    final a = await join('aaa');
    await until(() => a.s.status.note != null);
    final at = Uri.parse(server.baseUrl).authority;
    expect(a.s.status.note, '服务器版本太旧，请更新服务端镜像（$at），正在自动重试');
  }, skip: skip);

  test('测试连接：一句话说清是哪里的问题，不占席位', () async {
    server = await spawnBackend(env: {'GROUP_TOKEN': '口令 1'});
    expect(await testRelay(server.baseUrl, '口令 1'),
        (ok: true, text: '服务器连得上，口令也对，可以连接了'));
    expect(await testRelay(server.baseUrl, null),
        (ok: false, text: '访问口令不对，请和服务器上的保持一致'));
    expect((await testRelay('ftp://x', null)).text, contains('服务器地址不对'));
    expect((await testRelay('http://127.0.0.1:9', null)).text, '连不上服务器');
    expect((await testRelay('${server.baseUrl}/nope', null)).text,
        '这个地址上没有组队用的服务器');

    // 反向代理没配升级：请求当普通的 GET 转给了服务端。
    final proxy = await HttpServer.bind('127.0.0.1', 0);
    addTearDown(proxy.close);
    proxy.listen((r) async {
      final client = HttpClient();
      final up = await (await client
              .getUrl(Uri.parse('${server.baseUrl}${r.uri}')))
          .close();
      r.response.statusCode = up.statusCode;
      await up.pipe(r.response);
      client.close();
    });
    expect((await testRelay('http://127.0.0.1:${proxy.port}', '口令 1')).text,
        contains('没有转发 WebSocket'));
  }, skip: skip);

  test('填成了网页版的地址：直说，停下来不再重试', () async {
    var asked = 0;
    final web = await HttpServer.bind('127.0.0.1', 0);
    addTearDown(() => web.close(force: true));
    web.listen((r) async {
      if (r.uri.path == '/healthz') {
        r.response.write('{"status":"ok"}');
      } else {
        asked++;
        r.response.write('<!DOCTYPE html>');
      }
      await r.response.close();
    });
    final url = 'http://127.0.0.1:${web.port}';
    const why = '这是网页版的地址，组队用的是另一个，和排行榜是同一台';
    expect(await testRelay(url, null), (ok: false, text: why));
    expect(asked, 1);

    final a = await join('aaa', url: url);
    await until(() => a.s.status.phase == GroupPhase.stopped);
    expect(a.s.status.note, why);
    expect(asked, 2);
  });
}

Future<void> until(bool Function() ok, {int seconds = 15}) async {
  final deadline = DateTime.now().add(Duration(seconds: seconds));
  while (!ok()) {
    if (DateTime.now().isAfter(deadline)) fail('等不到条件成立');
    await Future<void>.delayed(const Duration(milliseconds: 10));
  }
}

class Client {
  Client(String id, String url,
      {required P2PCrypto crypto, String? token, String? resume, Duration? patience})
      : s = GroupSession(
            selfId: id,
            roomId: roomIdOf('联调'),
            crypto: crypto,
            direct: false,
            resume: resume),
        t = RelayTransport(url, token,
            patience: patience ?? const Duration(seconds: 15)) {
    s.events.listen((e) {
      if (e is MessageArrived) got.add(e);
      if (e is ResumePoint) cursor = e.cursor;
    });
    t.start(s);
  }

  final GroupSession s;
  final RelayTransport t;
  final got = <MessageArrived>[];
  String? cursor;

  int get online => s.peers.where((p) => p.online).length;
  List<String> get texts => [for (final m in got) if (m.text != null) m.text!];

  Future<void> stop() async {
    await t.stop();
    s.dispose();
  }
}

/// 夹在中间的一段线路，能掐断、能恢复、能装死、能变慢。
class FlakyLine {
  FlakyLine._(this._server, this._target) {
    _server.listen((s) async {
      if (_down) return s.destroy();
      dials++;
      final up = await Socket.connect('127.0.0.1', _target);
      _open.addAll([s, up]);
      s.listen((d) => _pass(s, up, d), onDone: up.destroy, onError: (_) => up.destroy());
      up.listen((d) => _pass(up, s, d), onDone: s.destroy, onError: (_) => s.destroy());
      s.done.ignore();
      up.done.ignore();
    });
  }

  static Future<FlakyLine> open(int target) async =>
      FlakyLine._(await ServerSocket.bind('127.0.0.1', 0), target);

  final ServerSocket _server;
  final int _target;
  final _open = <Socket>[];
  final _muted = <Socket>{};
  bool _down = false;

  /// 拨通过几次。
  int dials = 0;

  /// 每一段数据在路上多花的时间。
  Duration lag = Duration.zero;

  Future<void> _pass(Socket from, Socket to, List<int> data) async {
    if (lag > Duration.zero) await Future<void>.delayed(lag);
    if (_open.contains(to) && !_muted.contains(from)) to.add(data);
  }

  /// 已经连着的都成了黑洞：不断开，也不再过东西。新拨的照常。
  void mute() => _muted.addAll(_open);

  String get url => 'http://127.0.0.1:${_server.port}';

  void drop() {
    for (final s in _open) {
      s.destroy();
    }
    _open.clear();
  }

  void cut() {
    _down = true;
    drop();
  }

  void restore() => _down = false;

  Future<void> close() async {
    drop();
    await _server.close();
  }
}
