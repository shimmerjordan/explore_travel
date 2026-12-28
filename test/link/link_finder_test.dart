import 'dart:async';
import 'dart:io';

import 'package:explore_journal/services/link/link_auth.dart' show LinkKind;
import 'package:explore_journal/services/link/link_book.dart';
import 'package:explore_journal/services/link/link_finder.dart';
import 'package:explore_journal/services/link/link_host.dart';
import 'package:explore_journal/services/link/link_net.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

/// 手机怎么找到车机：三种接法都要找得着，也不能把别的设备认成车机。

class _Net extends LinkNet {
  _Net(
      {this.mine = const [],
      this.at = const {},
      this.heard = const [],
      this.miss = const Duration(milliseconds: 2)});

  final List<LinkLan> mine;

  /// 局域网里的地址 → 它其实是本机的哪个端口。没写的地址上没人。
  final Map<String, int> at;
  final List<LinkHeard> heard;

  /// 敲一个没人的地址要等多久。
  final Duration miss;
  final dialed = <String>[];

  @override
  Future<List<LinkLan>> lans() async => mine;

  @override
  Stream<LinkHeard> shout(List<LinkLan> lans) => Stream.fromIterable(heard);

  @override
  Future<Socket> dial(String host, int port, Duration patience) async {
    dialed.add(host);
    final to = at[host];
    if (to == null) {
      await Future<void>.delayed(miss);
      throw const SocketException('unreachable');
    }
    return Socket.connect('127.0.0.1', to);
  }
}

/// 真的开着一台叫 [name] 的车机，或者在等另一台手机的手机。
Future<LinkHost> _car(String name, [LinkKind kind = LinkKind.car]) async {
  SharedPreferences.setMockInitialValues({});
  final host = LinkHost(await LinkBook.open(name),
      kind: kind,
      port: 0,
      serve: (ask, phone) async => (data: const <String, Object?>{}, body: null));
  expect(await host.start(), isTrue);
  addTearDown(host.dispose);
  return host;
}

/// 端口碰巧一样的别的东西，来人就说 [text]。
Future<int> _stranger(String text) async {
  final s = await ServerSocket.bind('127.0.0.1', 0);
  addTearDown(s.close);
  s.listen((c) {
    c.done.ignore();
    c
      ..write(text)
      ..close();
  });
  return s.port;
}

void main() {
  setUp(() => FlutterSecureStorage.setMockInitialValues({}));

  Future<List<String>> look(_Net net,
          {List<String> known = const [], bool sweep = true}) async =>
      [
        await for (final f in LinkFinder(net).look(known: known, sweep: sweep))
          '${f.car.name}@${f.host}',
      ];

  test('车机开热点：网关就是它，敲一下就到，不去打扰别的地址', () async {
    final car = await _car('坦克 400');
    final net = _Net(
        mine: const [LinkLan('192.168.43.20', gateway: '192.168.43.1')],
        at: {'192.168.43.1': car.port});
    expect(await look(net), ['坦克 400@192.168.43.1']);
    expect(net.dialed, ['192.168.43.1']);
  });

  test('手机开热点：喊一声，车机应了就是它，端口照它报的', () async {
    final car = await _car('坦克 400');
    final found = await LinkFinder(_Net(mine: const [
      LinkLan('192.168.43.1')
    ], heard: [
      (host: '192.168.43.77', text: answerShout(car.book.me, 50001)),
    ])).look().toList();
    expect(found.single.car, car.book.me);
    expect((found.single.host, found.single.port), ('192.168.43.77', 50001));
  });

  test('热点不转发广播：把同网段挨个敲一遍，敲到就停', () async {
    final car = await _car('坦克 400');
    final net = _Net(
        mine: const [LinkLan('192.168.43.1')],
        at: {'192.168.43.77': car.port},
        miss: const Duration(milliseconds: 250));
    expect(await look(net), ['坦克 400@192.168.43.77']);
    expect(net.dialed, isNot(contains('192.168.43.1')), reason: '不敲自己');
    expect(net.dialed.length, lessThan(200));
  });

  test('悄悄找的时候只敲上次的地址和网关，不扫网段', () async {
    final net = _Net(
        mine: const [LinkLan('192.168.43.20', gateway: '192.168.43.1')]);
    expect(await look(net, known: ['192.168.43.9'], sweep: false), isEmpty);
    expect(net.dialed, unorderedEquals(['192.168.43.9', '192.168.43.1']));
  });

  test('同一台从几条路找到，只报一次；有两台就都报', () async {
    final a = await _car('坦克 400'), b = await _car('另一台');
    expect(
        await look(
            _Net(mine: const [
              LinkLan('192.168.43.20', gateway: '192.168.43.1')
            ], at: {
              '192.168.43.1': a.port,
              '192.168.43.9': a.port,
              '192.168.43.8': b.port,
            }, heard: [
              (host: '192.168.43.1', text: answerShout(a.book.me, a.port)),
            ]),
            known: ['192.168.43.9', '192.168.43.8']),
        unorderedEquals([startsWith('坦克 400@'), '另一台@192.168.43.8']));
  });

  test('另一台手机也找得到，说得清是手机；听见自己应声、敲到自己的门，都不算', () async {
    final a = await _car('另一台', LinkKind.phone);
    final self = await _car('这台', LinkKind.phone);
    for (final heard in [true, false]) {
      final found = await LinkFinder(_Net(mine: const [
        LinkLan('192.168.43.20')
      ], at: {
        '192.168.43.20': self.port,
        '192.168.43.30': a.port,
      }, heard: [
        if (heard) ...[
          (
            host: '192.168.43.20',
            text: answerShout(self.book.me, self.port, LinkKind.phone)
          ),
          (
            host: '192.168.43.30',
            text: answerShout(a.book.me, a.port, LinkKind.phone)
          ),
        ],
      ])).look(me: self.book.me.id, known: ['192.168.43.20']).toList();
      expect(found.single.car, a.book.me, reason: heard ? '喊的' : '挨个敲的');
      expect(found.single.kind, LinkKind.phone);
    }
  });

  test('路由器、别的应用，都不会当成车机', () async {
    final web = await _stranger('HTTP/1.1 400 Bad Request\r\n\r\n');
    final mute = await _stranger('');
    expect(
        await look(
            _Net(mine: const [
              LinkLan('192.168.1.20', gateway: '192.168.1.1')
            ], at: {
              '192.168.1.1': web,
              '192.168.1.2': mute,
            }, heard: const [
              (host: '192.168.1.3', text: 'EJLINK?'),
              (host: '192.168.1.4', text: '{"ej":"watch","id":"0123456789abcdef","name":"x","port":1}'),
              (host: '192.168.1.5', text: '{"ej":"car","id":"../../etc","name":"x","port":1}'),
              (host: '192.168.1.6', text: '{"ej":"car","id":"0123456789abcdef","name":"x"}'),
            ]),
            known: ['192.168.1.2'],
            sweep: false),
        isEmpty);
  });

  test('不想找了，扫到一半也马上停', () async {
    final net = _Net(
        mine: const [LinkLan('192.168.43.1')],
        miss: const Duration(milliseconds: 200));
    final sub = LinkFinder(net).look().listen(null);
    while (net.dialed.isEmpty) {
      await Future<void>.delayed(const Duration(milliseconds: 1));
    }
    await sub.cancel();
    final then = net.dialed.length;
    await Future<void>.delayed(const Duration(milliseconds: 500));
    expect(net.dialed.length, lessThanOrEqualTo(then + 32), reason: '正敲着的那一批');
    expect(net.dialed.length, lessThan(253));
  });

  test('网段怎么算：广播地址、是不是同一个网', () {
    expect(const LinkLan('192.168.43.20').everyone, '192.168.43.255');
    expect(const LinkLan('172.20.10.5', bits: 28).everyone, '172.20.10.15');
    expect(const LinkLan('10.1.2.3', bits: 16).everyone, '10.1.255.255');
    expect(const LinkLan('172.20.10.5', bits: 28).holds('172.20.10.1'), isTrue);
    expect(const LinkLan('172.20.10.5', bits: 28).holds('172.20.10.17'), isFalse);
    final all = neighbours(const [
      LinkLan('192.168.43.20'),
      LinkLan('192.168.43.21'),
      LinkLan('10.0.0.7'),
    ]).toList();
    expect(all.toSet(), hasLength(all.length), reason: '同一个网段只扫一遍');
    expect(all, hasLength(252 + 253));
  });
}
