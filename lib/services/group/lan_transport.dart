import 'dart:async';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:flutter/foundation.dart' show visibleForTesting;

import 'group_session.dart';
import 'group_wire.dart';
import 'multicast_lock_io.dart';
import 'p2p_crypto.dart';

typedef LanAddress = ({NetworkInterface nic, InternetAddress ip});

/// 本机在 Wi-Fi、热点、ZeroTier 这类网络里的地址。切换网络的瞬间会抛 [SocketException]。
Future<List<LanAddress>> lanAddresses() async => [
      for (final nic
          in await NetworkInterface.list(type: InternetAddressType.IPv4))
        if (!_cellular.hasMatch(nic.name))
          for (final ip in nic.addresses)
            if (_private.hasMatch(ip.address)) (nic: nic, ip: ip)
    ];

/// 运营商给的内网地址也长成 10.x，在那里面扫描等于骚扰一堆陌生人。
final _cellular =
    RegExp(r'^(v4-)?(rmnet|ccmni|pdp|wwan|seth|cell|dummy|docker|veth)');
final _private = RegExp(
    r'^(10\.|192\.168\.|172\.|100\.(6[4-9]|[7-9]\d|1[01]\d|12[0-7])\.)');

/// 地址的前三段，也就是家用网络里「同一个网段」的那部分。
String net24(String ip) => ip.substring(0, ip.lastIndexOf('.'));

/// 32 个一起，挨个试 [hosts]。
Future<void> sweepHosts(
    Iterable<String> hosts, Future<void> Function(String host) probe,
    {required bool Function() stopped}) async {
  final left = hosts.iterator;
  Future<void> worker() async {
    while (!stopped() && left.moveNext()) {
      await probe(left.current);
    }
  }

  await Future.wait([for (var i = 0; i < 32; i++) worker()]);
}

/// 同一个 Wi-Fi、热点或 ZeroTier / Tailscale 里直接互连：每两台设备之间一条 TCP，
/// 帧和中继用的一样，前面加四个字节的长度。
///
/// 找人靠四条路：组播、广播、挨个试同网段的地址、用户手动填。找到以后由身份小的
/// 一方去连；两边碰巧同时连上时也按这个规则只留一条。
///
/// 连上先互相证明口令一样（[proofFrame]），再认人、再说话：不然同一个 Wi-Fi 里随便
/// 谁报上队友的身份，就能把真的那位挤掉，还替他签收消息。
class LanTransport implements SessionTransport {
  /// [hosts]：用户手动填过的地址，每次开始都先试它们。[discovery]：测试里关掉，
  /// 免得往真实网络里发包。
  LanTransport({this.hosts = const [], this.discovery = true});

  final List<String> hosts;
  final bool discovery;

  /// 每隔这么久没说过话就发个空帧；这么久没听到就当对方走了。
  static const _heartbeat = Duration(seconds: 20);
  static const _dead = Duration(seconds: 60);
  static const _handshake = Duration(seconds: 5);
  static const _maxFrame = 128 * 1024;

  late final GroupSession _session;
  final _ready = Completer<void>();
  ServerSocket? _server;
  RawDatagramSocket? _udp;
  Timer? _timer;
  bool _stopped = false;
  bool _background = false;
  List<LanAddress> _nics = const [];

  final _links = <String, _LanLink>{}; // 每位队友正在用的那条
  final _sockets = <_LanLink>{}; // 所有开着的，包括还没握手的
  final _known = <String, _Address>{};
  final _dialing = <String>{};

  /// 不报身份，就是来问一声谁在：对方回一句就挂，不会把我当成上线的队友，也不会
  /// 把留给我的消息发过来。
  bool get _asking => _session.selfId.isEmpty;

  /// 本机在局域网里的地址，告诉用户「让对方填这个」。
  List<String> get localIps => [for (final n in _nics) n.ip.address];

  int get port => _server?.port ?? 0;

  @visibleForTesting
  int get openSockets => _sockets.length;

  // ── 启停 ──────────────────────────────────────────────────────────────

  @override
  void start(GroupSession session) {
    _session = session;
    unawaited(_open().whenComplete(_ready.complete));
  }

  Future<void> _open() async {
    for (var i = 0; i < kMeshPortTries && _server == null; i++) {
      try {
        _server = await ServerSocket.bind(InternetAddress.anyIPv4, kMeshPort + i);
      } on SocketException catch (_) {}
    }
    final server = _server;
    if (server == null) {
      _session.setStatus(GroupPhase.stopped, '局域网端口被别的应用占用了，重启手机后再试');
      return;
    }
    if (_stopped) {
      await server.close();
      return;
    }
    server.listen((s) => _adopt(s, outgoing: false), onError: (_) {});
    if (discovery) {
      try {
        _udp = await RawDatagramSocket.bind(InternetAddress.anyIPv4, kDiscoveryPort,
            reuseAddress: true)
          ..broadcastEnabled = true
          ..multicastLoopback = false
          ..multicastHops = 8 // ZeroTier 可能多绕几跳
          ..listen(_onDatagram, onError: (_) {});
      } on SocketException catch (_) {
        // 收不到广播也还能扫描、能手动填。
      }
      if (_stopped) return _udp?.close();
      if (!_background) unawaited(MulticastLock.hold(this, true));
    }
    for (final h in hosts) {
      unawaited(connectTo(h));
    }
    await _readNics();
    _restartClock();
    await _tick();
  }

  @override
  Future<void> stop() async {
    _stopped = true;
    _timer?.cancel();
    _udp?.close();
    for (final l in _sockets.toList()) {
      l.socket.destroy();
    }
    await _server?.close();
    await MulticastLock.hold(this, false);
  }

  @override
  void setBackground(bool background) {
    if (_background == background) return;
    _background = background;
    if (_server == null || _stopped) return;
    unawaited(MulticastLock.hold(this, !background));
    _restartClock();
    if (!background) {
      _beaconAt = _scanAt = DateTime.now();
      _scanEvery = const Duration(minutes: 1);
      for (final a in _known.values) {
        a.retryAt = DateTime.now();
      }
      unawaited(_tick());
    }
  }

  void _restartClock() {
    _timer?.cancel();
    if (_stopped) return;
    _timer = Timer.periodic(
        _background ? _heartbeat : const Duration(seconds: 5), (_) => _tick());
  }

  // ── 每隔几秒看一遍 ─────────────────────────────────────────────────────

  final _startedAt = DateTime.now();
  DateTime _beaconAt = DateTime.now();
  DateTime _scanAt = DateTime.now().add(const Duration(seconds: 3));
  Duration _scanEvery = const Duration(minutes: 1);

  Future<void> _tick() async {
    final now = DateTime.now();
    for (final l in _sockets.toList()) {
      if (now.difference(l.heardAt) > (l.peerId == null ? _handshake : _dead)) {
        l.socket.destroy();
      } else if (l.peerId != null && now.difference(l.sentAt) >= _heartbeat) {
        l.send(Uint8List(0));
      }
    }
    for (final MapEntry(key: id, value: a) in _known.entries.toList()) {
      if (!_asking && !_links.containsKey(id) && !now.isBefore(a.retryAt)) {
        unawaited(_redial(a));
      }
    }
    if (!discovery || now.isBefore(_beaconAt)) return;
    // 刚开始找得勤一点，之后只是照顾晚来的人。
    _beaconAt = now.add(_background
        ? const Duration(minutes: 1)
        : now.difference(_startedAt) < const Duration(minutes: 1)
            ? const Duration(seconds: 5)
            : const Duration(seconds: 15));
    await _readNics();
    if (_stopped) return;
    _beacon();
    if (_links.isEmpty && !_background && !now.isBefore(_scanAt)) {
      _scanAt = now.add(_scanEvery);
      _scanEvery = Duration(minutes: min(10, _scanEvery.inMinutes * 2));
      unawaited(_scan());
    }
  }

  Future<void> _readNics() async {
    try {
      _nics = await lanAddresses();
    } on SocketException catch (_) {
      return; // 切换网络的瞬间会失败，用上次的
    }
    if (_stopped) return;
    if (_nics.isEmpty && _links.isEmpty) {
      _session.setStatus(GroupPhase.connecting, '没有连上 Wi-Fi 或热点');
    } else {
      _session.setStatus(GroupPhase.online);
    }
  }

  // ── 找人 ──────────────────────────────────────────────────────────────

  Uint8List _hello([Uint8List? nonce]) => helloFrame(
      _session.roomId, _session.selfId, port, nonce ?? Uint8List(kNonceLength));

  void _beacon() {
    final udp = _udp;
    if (udp == null) return;
    void send(InternetAddress to) {
      try {
        udp.send(_hello(), to, kDiscoveryPort);
      } on SocketException catch (_) {
        // 这个网口此刻不通，换下一个。
      }
    }

    final group = InternetAddress(kMcastGroup);
    for (final (:nic, :ip) in _nics) {
      try {
        udp.joinMulticast(group, nic);
      } on SocketException catch (_) {
        // 已经加入过
      } on OSError catch (_) {}
      try {
        // 组播默认只从一个网口出去，热点、ZeroTier 那边就收不到。
        udp.setRawOption(RawSocketOption(RawSocketOption.levelIPv4,
            RawSocketOption.IPv4MulticastInterface, ip.rawAddress));
      } on SocketException catch (_) {
      } on OSError catch (_) {}
      send(group);
      send(InternetAddress('${net24(ip.address)}.255'));
    }
    send(InternetAddress('255.255.255.255'));
  }

  void _onDatagram(RawSocketEvent event) {
    if (event != RawSocketEvent.read) return;
    final d = _udp?.receive();
    if (d == null) return;
    final h = decodeFrame(d.data);
    if (h is! HelloFrame || h.roomId != _session.roomId) return;
    if (h.peerId == _session.selfId || _links.containsKey(h.peerId)) return;
    final asked = h.peerId.isEmpty;
    final mine = !asked && _session.selfId.compareTo(h.peerId) < 0;
    if (!asked) {
      _known[h.peerId] = _Address(d.address.address, h.port)
        // 该他来连我。万一他那边连不过来，过一会儿换我试。
        ..retryAt = DateTime.now().add(Duration(seconds: mine ? 0 : 8));
      if (_asking) return;
    }
    if (mine) {
      unawaited(_redial(_known[h.peerId]!));
    } else {
      try {
        _udp?.send(_hello(), d.address, kDiscoveryPort);
      } on SocketException catch (_) {}
    }
  }

  /// 挨个试同网段的地址，给组播和广播都被路由器拦掉的网络兜底。
  Future<void> _scan() async {
    final self = localIps.toSet();
    final talking = {for (final l in _links.values) l.socket.remoteAddress.address};
    final targets = [
      for (final net in {for (final ip in self) net24(ip)})
        // Tailscale 的地址是散着给的，挨着扫没有意义。
        if (!net.startsWith('100.'))
          for (var i = 1; i < 255; i++)
            if (!self.contains('$net.$i') && !talking.contains('$net.$i')) '$net.$i'
    ];
    await sweepHosts(targets,
        (h) => _dial(h, kMeshPort, const Duration(milliseconds: 600)),
        stopped: () => _stopped);
  }

  /// 用户点了「再找一次」：马上广播加扫描，扫完返回。
  Future<void> scanNow() async {
    if (_server == null || _stopped) return;
    await _readNics();
    _beacon();
    await _scan();
  }

  /// 连用户手动填的地址（可以带端口）。返回一句结果；[ok] 为真时已经连上。
  Future<({bool ok, String text})> connectTo(String input) async {
    final m = RegExp(r'^\s*([^\s:]+)(?::(\d{1,5}))?\s*$')
        .firstMatch(input.replaceAll('：', ':'));
    if (m == null) return (ok: false, text: '地址格式不对，应该像 192.168.1.5');
    if (_server == null || _stopped) return (ok: false, text: '先点「连接」，再加队友');
    final host = m[1]!;
    final ports = m[2] != null
        ? [int.parse(m[2]!)]
        : [for (var i = 0; i < kMeshPortTries; i++) kMeshPort + i];
    for (final p in ports) {
      final link = await _dial(host, p, const Duration(seconds: 4));
      if (link == null) continue;
      switch (await link.greeting.future) {
        case HelloFrame(:final roomId) when roomId != _session.roomId:
          return (ok: false, text: '找到了 $host，但对方的群组 ID 和你不一样');
        case HelloFrame(:final peerId) when peerId == _session.selfId:
          return (ok: false, text: '$host 是这台设备自己的地址，要填队友的');
        case HelloFrame() when link.refused:
          return (ok: false, text: '找到了 $host，但对方的群组口令和你不一样');
        case HelloFrame():
          return (ok: true, text: '连上了 $host');
        case null:
          break;
      }
    }
    return (ok: false, text: '连不上 $host，请确认对方也开着组队、和你在同一个网络');
  }

  Future<void> _redial(_Address a) async {
    a.retryAt = DateTime.now().add(a.wait);
    a.wait = Duration(seconds: min(60, a.wait.inSeconds * 2));
    await _dial(a.host, a.port, const Duration(seconds: 5));
  }

  Future<_LanLink?> _dial(String host, int port, Duration timeout) async {
    if (!_dialing.add('$host:$port')) return null;
    try {
      final socket = await Socket.connect(host, port, timeout: timeout);
      if (_stopped) {
        socket.destroy();
        return null;
      }
      final link = _adopt(socket, outgoing: true);
      return link..send(_hello(link.nonce));
    } on SocketException catch (_) {
      return null;
    } finally {
      _dialing.remove('$host:$port');
    }
  }

  // ── 连接 ──────────────────────────────────────────────────────────────

  _LanLink _adopt(Socket socket, {required bool outgoing}) {
    final link = _LanLink(socket, outgoing: outgoing);
    _sockets.add(link);
    socket.setOption(SocketOption.tcpNoDelay, true);
    socket.done.ignore();
    void gone() {
      socket.destroy();
      _sockets.remove(link);
      if (!link.greeting.isCompleted) link.greeting.complete(null);
      final id = link.peerId;
      if (id != null && _links[id] == link) {
        _links.remove(id);
        _known[id]?.retryNow();
      }
      _session.linkClosed(link);
    }

    var rest = Uint8List(0);
    socket.listen((data) {
      link.heardAt = DateTime.now();
      rest = rest.isEmpty ? data : (BytesBuilder()..add(rest)..add(data)).takeBytes();
      var i = 0;
      while (rest.length - i >= 4) {
        final n = ByteData.sublistView(rest).getUint32(i);
        if (n > _maxFrame) return gone();
        if (rest.length - i - 4 < n) break;
        if (n > 0) _onFrame(link, Uint8List.sublistView(rest, i + 4, i + 4 + n));
        i += 4 + n;
      }
      rest = Uint8List.sublistView(rest, i);
    }, onDone: gone, onError: (_) => gone(), cancelOnError: true);
    return link;
  }

  void _onFrame(_LanLink link, Uint8List frame) {
    if (link.peerId != null) return _session.receive(link, frame);
    final f = decodeFrame(frame), claim = link.claim;
    if (f is HelloFrame && claim == null) {
      link.claim = f;
      _onHello(link, f);
    } else if (f is ProofFrame && claim != null && !link.greeting.isCompleted) {
      link.refused = !_session.proven(f.sealed, link.nonce, claim.peerId);
      link.greeting.complete(claim);
      if (!link.refused) return _welcome(link, claim);
      _session.peerRefused(claim.peerId);
      _hangUp(link);
    } else {
      link.socket.destroy();
    }
  }

  void _onHello(_LanLink link, HelloFrame h) {
    if (!link.outgoing) link.send(_hello(link.nonce));
    final teammate = h.roomId == _session.roomId &&
        h.peerId != _session.selfId &&
        h.peerId.isNotEmpty;
    if (teammate && !_asking) {
      return link.send(proofFrame(_session.prove(h.nonce, h.peerId)));
    }
    if (teammate) {
      _known[h.peerId] = _Address(link.socket.remoteAddress.address, h.port);
    }
    // 群组不同也先回一句再挂，对方好知道问题出在哪儿。
    link.greeting.complete(h);
    _hangUp(link);
  }

  void _welcome(_LanLink link, HelloFrame h) {
    final old = _links[h.peerId];
    if (old != null) {
      // 两边同时连上了：都留身份小的一方发起的那条。同一方又连一次，说明旧的
      // 已经断了，留新的。
      final smaller = _session.selfId.compareTo(h.peerId) < 0;
      if (old.outgoing != link.outgoing && old.outgoing == smaller) {
        return _hangUp(link);
      }
      old.socket.destroy();
      _session.linkClosed(old);
    }
    link.peerId = h.peerId;
    _links[h.peerId] = link;
    _known[h.peerId] = _Address(link.socket.remoteAddress.address, h.port);
    _session
      ..setStatus(GroupPhase.online)
      ..peerUp(link, h.peerId);
  }

  /// 把刚写的话送出去再断。
  void _hangUp(_LanLink link) =>
      link.socket.close().whenComplete(link.socket.destroy).ignore();
}

/// 「测试连接」：看看网络通不通、同一个网络里有没有同群组的队友。只问不加入。
Future<({bool ok, String text})> testLan(String roomId, List<String> hosts) async {
  final session = GroupSession(
      selfId: '', roomId: roomId, crypto: P2PCrypto(null), direct: true);
  final lan = LanTransport(hosts: hosts)..start(session);
  try {
    await lan._ready.future;
    if (lan.port == 0) return (ok: false, text: session.status.note ?? '局域网用不了');
    if (lan.localIps.isEmpty) {
      return (ok: false, text: '没有连上 Wi-Fi 或热点，先和队友连到同一个网络');
    }
    await lan.scanNow();
    // 广播的回话可能还在路上。
    if (lan._known.isEmpty) await Future<void>.delayed(const Duration(seconds: 2));
    final n = lan._known.length;
    return n > 0
        ? (ok: true, text: '找到 $n 位队友，可以连接了')
        : (
            ok: true,
            text: '网络正常，还没找到队友。让他们也点「连接」，'
                '或者手动填你的地址 ${lan.localIps.join('、')}'
          );
  } finally {
    await lan.stop();
    session.dispose();
  }
}

/// 见过的队友在哪里、下次什么时候再去找他。
class _Address {
  _Address(this.host, this.port);
  final String host;
  final int port;
  DateTime retryAt = DateTime.now();
  Duration wait = const Duration(seconds: 2);

  void retryNow() {
    wait = const Duration(seconds: 2);
    retryAt = DateTime.now();
  }
}

class _LanLink implements GroupLink {
  _LanLink(this.socket, {required this.outgoing});
  final Socket socket;
  final bool outgoing;

  /// 给对面出的题。
  final nonce = Uint8List.fromList(
      List.generate(kNonceLength, (_) => Random.secure().nextInt(256)));

  /// 对面说自己是谁，还没核实。
  HelloFrame? claim;

  /// 核实过之后才有。
  String? peerId;

  /// 对面的口令和我们的不一样。
  bool refused = false;

  /// 问出结果了：对方的自我介绍；没等到就断了是 null。
  final greeting = Completer<HelloFrame?>();
  DateTime heardAt = DateTime.now();
  DateTime sentAt = DateTime.now();

  @override
  void send(Uint8List frame) {
    sentAt = DateTime.now();
    final out = Uint8List(4 + frame.length);
    ByteData.sublistView(out).setUint32(0, frame.length);
    // 不 flush：写不动的连接由心跳判断，等它会把后面的消息全堵住。
    socket.add(out..setAll(4, frame));
  }
}
