import 'dart:async';
import 'dart:convert';
import 'dart:io';

import '../group/lan_transport.dart' show sweepHosts;
import 'link_auth.dart';
import 'link_net.dart';
import 'link_wire.dart';

/// 在附近找到的一台，等着被连的车机或者手机。
class FoundCar {
  const FoundCar(this.car, this.host, this.port, [this.kind = LinkKind.car]);
  final LinkName car;
  final String host;
  final int port;
  final LinkKind kind;
}

/// 手机一方：在局域网里找车机。
///
///   1. 敲上次的地址和网关（车机开热点时，网关就是车机），同时喊一声，听见的车机会应；
///   2. 有的热点不转发广播，还没找到就把同网段的地址挨个敲一遍。
class LinkFinder {
  const LinkFinder([this.net = const LinkNet()]);
  final LinkNet net;

  /// 找一轮，找到一台报一台，找完了关上。不想找了就取消订阅。[sweep] 为假只做第一步，
  /// 几个包的事，可以在后台悄悄地做。[me] 是自己的编号：手机自己也等着的时候，听得见自己喊。
  Stream<FoundCar> look(
      {String? me, Iterable<String> known = const [], bool sweep = true}) {
    final out = StreamController<FoundCar>();
    final seen = <String>{};
    void report(FoundCar? c) {
      if (c == null || c.car.id == me || out.isClosed) return;
      if (seen.add(c.car.id)) out.add(c);
    }

    Future<void> run() async {
      final lans = await net.lans();
      await Future.wait([
        for (final host in {
          ...known,
          for (final l in lans)
            if (l.gateway case final gateway?) gateway,
        })
          knock(host, kLinkPort, const Duration(milliseconds: 1500)).then(report),
        if (lans.isNotEmpty)
          net.shout(lans).forEach((heard) => report(_read(heard))),
      ]);
      if (sweep && seen.isEmpty) {
        await sweepHosts(
            neighbours(lans),
            (host) async => report(await knock(
                host, kLinkPort, const Duration(milliseconds: 400))),
            stopped: () => out.isClosed || seen.isNotEmpty);
      }
    }

    out
      ..onListen = () {
        run().catchError((Object _) {}).whenComplete(out.close);
      }
      // 不能把 close 交回去等：它要等取消做完，取消又在等它。
      ..onCancel = () => unawaited(out.close());
    return out.stream;
  }

  /// 敲一个地址，那头是车机就报上它的名字，不是就返回 null。
  Future<FoundCar?> knock(String host, int port, Duration patience) async {
    LinkWire? wire;
    try {
      wire = LinkWire(await net.dial(host, port, patience), car: false);
      final door = await CarDoor.knock(wire, patience: const Duration(seconds: 2));
      return FoundCar(door.car, host, port, door.kind);
    } on Object catch (_) {
      // 这个地址上没人，或者是别的东西。
      return null;
    } finally {
      wire?.close();
    }
  }

  static FoundCar? _read(LinkHeard heard) {
    try {
      final m = jsonDecode(heard.text) as Map<String, dynamic>;
      final (car, kind) = readHost(m);
      return FoundCar(car, heard.host, m['port'] as int, kind);
    } on Object catch (_) {
      return null;
    }
  }
}

/// 车机一方应这一声。
String answerShout(LinkName me, int port, [LinkKind kind = LinkKind.car]) =>
    jsonEncode({
      'ej': kind.name,
      'v': kLinkVersion,
      'id': me.id,
      'name': me.name,
      'port': port,
    });

/// 是不是手机喊的那一声。
bool isShout(Datagram d) =>
    d.data.length == kLinkShout.length &&
    utf8.decode(d.data, allowMalformed: true) == kLinkShout;
