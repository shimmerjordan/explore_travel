import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/services.dart';

import '../group/lan_transport.dart' show LanAddress, lanAddresses, net24;

/// 车机在这个端口上等手机，TCP 和 UDP 都是它。不换备用的：录制服务和界面靠谁占得到它来分工。
const int kLinkPort = 47841;

/// 喊的这一声，听见的车机会报上名字。
const kLinkShout = 'EJLINK?';

/// 本机在一个局域网里的地址。
class LinkLan {
  const LinkLan(this.ip, {this.bits = 24, this.gateway});
  final String ip;
  final int bits;
  final String? gateway;

  /// 这个网段的广播地址。
  String get everyone {
    final n = _number(ip) | (1 << (32 - bits)) - 1;
    return [for (var s = 24; s >= 0; s -= 8) n >> s & 255].join('.');
  }

  bool holds(String other) =>
      _number(ip) >> (32 - bits) == _number(other) >> (32 - bits);

  static int _number(String ip) =>
      ip.split('.').fold(0, (n, part) => n << 8 | int.parse(part));
}

typedef LinkHeard = ({String host, String text});

/// 手机这一侧怎么走到车机：看有哪些局域网、连一个地址、喊一声。
///
/// 三种接法都要通：手机开热点给车机、车机开热点给手机、两台在同一个 Wi-Fi 里。第二种最麻烦：
/// 车机的热点多半上不了网，安卓就把默认的路留给流量，普通的连接到不了车机，得指名走 Wi-Fi。
/// 这个开关 Dart 没有，由原生一侧（LinkNet.kt）代劳。
class LinkNet {
  const LinkNet();

  static const _channel = MethodChannel('explorejournal/link');

  static Future<T?> _call<T>(String method, [Object? args]) async {
    if (!Platform.isAndroid) return null;
    try {
      return await _channel.invokeMethod<T>(method, args);
    } on MissingPluginException {
      return null;
    }
  }

  Future<List<LinkLan>> lans() async {
    final wifi = [
      for (final m in await _call<List<Object?>>('lans') ?? const [])
        if (m is Map)
          LinkLan(m['ip'] as String,
              bits: m['bits'] as int, gateway: m['gateway'] as String?),
    ];
    try {
      // 自己开的热点，系统不把它算作「网络」，只能从网口里看出来。
      for (final a in await lanAddresses()) {
        if (isWireless(a) && wifi.every((w) => w.ip != a.ip.address)) {
          wifi.add(LinkLan(a.ip.address));
        }
      }
    } on SocketException catch (_) {
      // 正在切换网络。
    }
    return wifi;
  }

  /// 连不上时抛 [SocketException]。
  Future<Socket> dial(String host, int port, Duration patience) async {
    int? through;
    try {
      through = await _call<int>('dial',
          {'host': host, 'port': port, 'ms': patience.inMilliseconds});
    } on PlatformException catch (e) {
      throw SocketException(e.message ?? 'unreachable');
    }
    return through == null
        ? Socket.connect(host, port, timeout: patience)
        : Socket.connect(InternetAddress.loopbackIPv4, through,
            timeout: patience);
  }

  /// 在每个局域网里喊几声，应了的一个个报上来。最多一秒半。
  Stream<LinkHeard> shout(List<LinkLan> lans) {
    final out = StreamController<LinkHeard>();
    Future<void> native() async {
      final heard = await _call<List<Object?>>(
          'shout', {'text': kLinkShout, 'port': kLinkPort, 'ms': 1500});
      for (final m in heard ?? const []) {
        if (m is Map && !out.isClosed) {
          out.add((host: m['host'] as String, text: m['text'] as String));
        }
      }
    }

    Future.wait([
      native().catchError((Object _) {}),
      _shout(
          {
            '255.255.255.255',
            for (final l in lans) ...[l.everyone, if (l.gateway case final g?) g],
          },
          kLinkPort,
          out),
    ]).whenComplete(out.close);
    return out.stream;
  }

  static Future<void> _shout(
      Set<String> hosts, int port, StreamController<LinkHeard> out) async {
    final RawDatagramSocket udp;
    try {
      udp = await RawDatagramSocket.bind(InternetAddress.anyIPv4, 0);
    } on SocketException catch (_) {
      return;
    }
    udp
      ..broadcastEnabled = true
      ..listen((event) {
        if (event != RawSocketEvent.read) return;
        final d = udp.receive();
        if (d == null || out.isClosed) return;
        out.add((
          host: d.address.address,
          text: utf8.decode(d.data, allowMalformed: true),
        ));
      }, onError: (_) {});
    for (var i = 0; i < 3 && !out.isClosed; i++) {
      for (final host in hosts) {
        try {
          udp.send(utf8.encode(kLinkShout), InternetAddress(host), port);
        } on SocketException catch (_) {
          // 这个网口此刻不通。
        }
      }
      await Future<void>.delayed(const Duration(milliseconds: 500));
    }
    udp.close();
  }

  /// 用户给这台设备起的名字，没有就是型号。
  Future<String?> deviceName() async {
    try {
      return await _call<String>('name');
    } on PlatformException catch (_) {
      return null;
    }
  }

  /// 系统替这个应用记下的日志，闪退的原因多半只有那里有。
  Future<String?> systemLog() async {
    try {
      return await _call<String>('logs');
    } on PlatformException catch (e) {
      return '读不到：${e.message}';
    }
  }
}

/// 是不是 Wi-Fi 或热点的网口。别的网口后面可能是车上的其他控制器，不主动去打扰。
bool isWireless(LanAddress a) => _wireless.hasMatch(a.nic.name);
final _wireless = RegExp(r'^(s?wlan|mlan|wifi|softap|ap|uap|p2p|wl|en|bridge)');

/// 同网段里除了自己的每一个地址，只管最后一段。
Iterable<String> neighbours(Iterable<LinkLan> lans) sync* {
  final mine = {for (final l in lans) l.ip};
  for (final net in {for (final l in lans) net24(l.ip)}) {
    for (var i = 1; i < 255; i++) {
      if (!mine.contains('$net.$i')) yield '$net.$i';
    }
  }
}
