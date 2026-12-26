import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:flutter/foundation.dart';

import '../group/lan_transport.dart';
import '../group/multicast_lock_io.dart';
import '../group/p2p_crypto.dart';
import 'pairing.dart';

/// 把设置从手机搬到车机：手机亮出配对码等着（[SettingsSender]），车机在同一个 Wi-Fi 或热点
/// 里找到它（[PhoneFinder]），凭码取走（[PhoneLink.open]）。
///
/// 一次连接这样走，每句话前面有四个字节的长度：
///
///     手机  EJPAIR、版本、16 字节的连接编号（每次都不同）
///     车机  32 字节，见 [PairingExchange]
///     手机  32 字节
///     车机  加密的 {}       解得开就说明码对；解不开，手机回一个字节「还能试几次」再挂断
///     手机  加密的 {settings, app}
///     车机  加密的 {}       整份收到了。手机到这时才作废配对码，之前断线可以用原来的码重来
///     车机  加密的 {}       可选：把你装着的安装包也给我
///     手机  加密的安装包，一块一块地发
///
/// 能防什么：旁听和事后翻抓包的人猜不出码，也读不到内容；连进来乱猜的人两分钟内最多猜五次，
/// 猜中的机会是二十万分之一。防不了的：站在旁边看见手机屏幕的人，以及故意连着输错、把这个
/// 码弄作废的人（重新出一个就好）。
const int kPairPort = 47840;

const _version = 1;
final _magic = ascii.encode('EJPAIR');
final _question = ascii.encode('EJPAIR?');

/// 比预计的一块安装包、一份带头像的设置都大得多，只为了不让乱来的长度占满内存。
const _maxFrame = 1 << 20;
const _chunk = 32 << 10;

/// 配对码不对。[left] 是还能再试的次数，0 就得让手机换一个码。
class WrongPairingCode implements Exception {
  const WrongPairingCode(this.left);
  final int left;
}

/// 一条连接上按整句收发。换好钥匙以后每句都加密，并且写进方向和次序，挪了位置、
/// 重放一遍都解不开。
class _Wire {
  _Wire(this.socket) : _in = StreamIterator(socket) {
    socket
      ..setOption(SocketOption.tcpNoDelay, true)
      ..done.ignore();
  }

  final Socket socket;
  final StreamIterator<Uint8List> _in;
  Uint8List _rest = Uint8List(0);
  late P2PCrypto _crypto;
  late String _me, _peer;
  int _sent = 0, _heard = 0;

  void secure(Uint8List key, {required bool phone}) {
    _crypto = P2PCrypto(key);
    _me = phone ? 'phone' : 'car';
    _peer = phone ? 'car' : 'phone';
  }

  void write(List<int> frame) => socket
    ..add(Uint8List(4)..buffer.asByteData().setUint32(0, frame.length))
    ..add(frame);

  Future<Uint8List> read([Duration patience = const Duration(seconds: 10)]) async {
    final head = await _take(4, patience);
    final n = ByteData.sublistView(head).getUint32(0);
    if (n > _maxFrame) throw const FormatException('frame too long');
    return _take(n, patience);
  }

  Future<Uint8List> _take(int n, Duration patience) async {
    final got = BytesBuilder()..add(_rest);
    while (got.length < n) {
      if (!await _in.moveNext().timeout(patience)) {
        throw const SocketException.closed();
      }
      got.add(_in.current);
    }
    final all = got.takeBytes();
    _rest = Uint8List.sublistView(all, n);
    return Uint8List.sublistView(all, 0, n);
  }

  void say(Uint8List clear) => write(_crypto.seal(clear, '$_me/${_sent++}'));
  void sayJson(Object o) => say(utf8.encode(jsonEncode(o)));

  /// 解不开返回 null。
  Uint8List? open(Uint8List sealed) => _crypto.open(sealed, '$_peer/${_heard++}');

  Future<Uint8List> hear([Duration patience = const Duration(seconds: 10)]) async =>
      open(await read(patience)) ?? (throw const FormatException('bad frame'));
}

enum SendState { starting, waiting, sent, expired, blocked, offline }

/// 手机一方。出一个配对码，等车机来取一次。
class SettingsSender extends ChangeNotifier {
  SettingsSender(this._settings,
      {this.app,
      this.appFile,
      this.life = const Duration(minutes: 2),
      this.port = kPairPort});

  static const maxWrong = 5;

  final Map<String, dynamic> _settings;

  /// 手机上装着的版本（字段见 AppUpdate.kt）和它的安装包，车机版本旧时可以一起拿走。
  final Map<String, dynamic>? app;
  final File? appFile;
  final Duration life;

  /// 开始之后是实际占到的端口。
  int port;

  final String code = '${_rng.nextInt(1000000)}'.padLeft(6, '0');
  SendState state = SendState.starting;
  int wrong = 0;

  /// 让车机手动填的地址；没连网时是空的。
  List<String> addresses = const [];

  /// 安装包发了多少，0..1；没在发是 null。
  double? appProgress;

  static final _rng = Random.secure();
  final _age = Stopwatch();
  final _sockets = <Socket>{};
  Socket? _trusted;
  ServerSocket? _server;
  RawDatagramSocket? _udp;
  Timer? _timer;
  bool _disposed = false;

  Duration get left => life - _age.elapsed;

  Future<void> start() async {
    for (var i = 0; i < 5 && _server == null; i++) {
      try {
        _server = await ServerSocket.bind(
            InternetAddress.anyIPv4, port == 0 ? 0 : port + i);
      } on SocketException catch (_) {
        // 被别的应用占了，换下一个。
      }
    }
    final server = _server;
    if (server == null) return _finish(SendState.offline);
    port = server.port;
    server.listen((s) => unawaited(_serve(s)), onError: (_) {});
    try {
      _udp = await RawDatagramSocket.bind(
          InternetAddress.anyIPv4, PhoneFinder._shoutPort,
          reuseAddress: true)
        ..listen(_onDatagram, onError: (_) {});
    } on SocketException catch (_) {
      // 听不见对方喊，它还会挨个敲门，也能手动填地址。
    }
    if (_disposed) return _close();
    unawaited(MulticastLock.hold(this, true));
    _age.start();
    state = SendState.waiting;
    _timer = Timer.periodic(const Duration(seconds: 1), (_) => _tick());
    await _tick();
  }

  Future<void> _tick() async {
    if (left <= Duration.zero) return _finish(SendState.expired);
    try {
      // 可能是看到「没连网」之后才去开的热点，所以一直看着。
      final all = await lanAddresses();
      final near = [...all.where(_isWireless)];
      // 车机只可能从 Wi-Fi 或热点连过来，VPN 之类的地址写出来只会让人不知道填哪个。
      addresses = [
        for (final a in (near.isEmpty ? all : near).take(3)) '${a.ip.address}:$port'
      ];
    } on SocketException catch (_) {
      // 正在切换网络，下一秒再看。
    }
    _changed();
  }

  void _changed() {
    if (!_disposed) notifyListeners();
  }

  void _finish(SendState end) {
    if (_disposed || state == end) return;
    state = end;
    _close();
    _changed();
  }

  void _close() {
    _timer?.cancel();
    _udp?.close();
    unawaited(_server?.close());
    unawaited(MulticastLock.hold(this, false));
    for (final s in _sockets.toList()) {
      if (_disposed || s != _trusted) s.destroy();
    }
  }

  @override
  void dispose() {
    _disposed = true;
    _close();
    super.dispose();
  }

  void _onDatagram(RawSocketEvent event) {
    if (event != RawSocketEvent.read) return;
    final d = _udp?.receive();
    if (d == null || !listEquals(d.data, _question)) return;
    try {
      _udp?.send([..._magic, _version, port >> 8, port & 255], d.address, d.port);
    } on SocketException catch (_) {}
  }

  Future<void> _serve(Socket socket) async {
    if (_sockets.length >= 16) return socket.destroy();
    _sockets.add(socket);
    final wire = _Wire(socket);
    try {
      final sid = List.generate(16, (_) => _rng.nextInt(256));
      wire.write([..._magic, _version, ...sid]);
      final theirs = await wire.read();
      final mine = PairingExchange(code, sid, initiator: false);
      final key = mine.finish(theirs);
      if (key == null) return;
      wire
        ..write(mine.message)
        ..secure(key, phone: true);
      final proof = await wire.read();
      // 从这里到记下对错，中间没有等待：同时连进来一堆也多猜不了一次。
      if (state != SendState.waiting) return;
      if (wire.open(proof) == null) {
        wrong++;
        wire.write([maxWrong - wrong]);
        final last = wrong >= maxWrong;
        // 先不收新的，把这句话送出去再关。
        if (last) state = SendState.blocked;
        _changed();
        await socket.close();
        if (last) _close();
        return;
      }
      _trusted = socket;
      wire.sayJson({'settings': _settings, if (appFile != null) 'app': app});
      await wire.hear();
      _finish(SendState.sent);
      if (appFile != null) await _serveApp(wire, appFile!);
    } catch (_) {
      // 对方断了，或者说的不是这套话。码还没过期就接着等。
    } finally {
      _sockets.remove(socket);
      socket.destroy();
    }
  }

  /// 车机上的人还要看一眼、点一下，所以多等一会儿。
  Future<void> _serveApp(_Wire wire, File file) async {
    await wire.hear(const Duration(minutes: 10));
    final size = await file.length();
    final f = await file.open();
    try {
      for (var at = 0; at < size; at += _chunk) {
        wire.say(await f.read(_chunk));
        await wire.socket.flush();
        appProgress = min(1, (at + _chunk) / size);
        _changed();
      }
      await wire.socket.close();
    } finally {
      await f.close();
      appProgress = null;
      _changed();
    }
  }
}

/// 车机一方：在局域网里找正亮着配对码的手机，找到一台报一台。
///
/// 先喊一声（广播），手机直接回话，所以车机系统拦不拦广播都不要紧；路由器不转发时再挨个
/// 敲门。都不行就只能照着手机上的地址手动填。
class PhoneFinder {
  PhoneFinder(this.onFound);
  final void Function(String host, int port) onFound;

  /// 测试里只在这个地址和端口上喊、应：不往真实网络里发包，几份测试同时跑也不会找到别人那台。
  @visibleForTesting
  static (String, int)? shoutTo;

  static int get _shoutPort => shoutTo?.$2 ?? kPairPort;

  RawDatagramSocket? _udp;
  Timer? _timer;
  int _round = 0;
  bool _found = false, _stopped = false, _sweeping = false;

  Future<void> start() async {
    try {
      _udp = await RawDatagramSocket.bind(InternetAddress.anyIPv4, 0)
        ..broadcastEnabled = true
        ..listen(_onDatagram, onError: (_) {});
    } on SocketException catch (_) {}
    if (_stopped) return _udp?.close();
    _timer = Timer.periodic(const Duration(seconds: 1), (_) => _look());
    await _look();
  }

  void stop() {
    _stopped = true;
    _timer?.cancel();
    _udp?.close();
  }

  Future<void> _look() async {
    final List<LanAddress> mine;
    try {
      mine = shoutTo == null ? await lanAddresses() : const [];
    } on SocketException catch (_) {
      return;
    }
    if (_stopped) return;
    for (final host in {
      shoutTo?.$1 ?? '255.255.255.255',
      for (final a in mine.where(_isWireless)) '${net24(a.ip.address)}.255',
    }) {
      try {
        _udp?.send(_question, InternetAddress(host), _shoutPort);
      } on SocketException catch (_) {
        // 这个网口此刻不通。
      }
    }
    // 喊了两秒没人应就去敲门，之后每 15 秒再敲一遍。
    if (!_found && !_sweeping && _round++ % 15 == 2) {
      _sweeping = true;
      final self = {for (final a in mine) a.ip.address};
      await sweepHosts([
        for (final net in {
          for (final a in mine.where(_isWireless)) net24(a.ip.address)
        })
          for (var i = 1; i < 255; i++)
            if (!self.contains('$net.$i')) '$net.$i'
      ], _knock, stopped: () => _stopped || _found);
      _sweeping = false;
    }
  }

  Future<void> _knock(String host) async {
    try {
      final s = await Socket.connect(host, kPairPort,
          timeout: const Duration(milliseconds: 600));
      try {
        if (_isPhone(await _Wire(s).read(const Duration(seconds: 2)))) {
          _report(host, kPairPort);
        }
      } finally {
        s.destroy();
      }
    } catch (_) {
      // 这个地址上没人，或者不是手机。
    }
  }

  void _onDatagram(RawSocketEvent event) {
    if (event != RawSocketEvent.read) return;
    final d = _udp?.receive();
    if (d == null || d.data.length != _magic.length + 3 || !_isPhone(d.data)) return;
    final [hi, lo] = d.data.sublist(_magic.length + 1);
    _report(d.address.address, hi << 8 | lo);
  }

  void _report(String host, int port) {
    if (_stopped) return;
    _found = true;
    onFound(host, port);
  }
}

/// 是不是 Wi-Fi 或热点的网口。车机上别的网口后面连着车上的其他控制器，不去打扰。
bool _isWireless(LanAddress a) => _wireless.hasMatch(a.nic.name);
final _wireless = RegExp(r'^(s?wlan|mlan|wifi|softap|ap|uap|p2p|wl|en|bridge)');

bool _isPhone(List<int> greeting) =>
    greeting.length > _magic.length &&
    listEquals(greeting.sublist(0, _magic.length), _magic);

/// 车机一方：码对上了，设置也已经整份收到。连接还留着，好接着要安装包。
class PhoneLink {
  PhoneLink._(this._wire, Map<String, dynamic> m)
      : settings = m['settings'] as Map<String, dynamic>,
        app = m['app'] as Map<String, dynamic>?;

  final _Wire _wire;
  final Map<String, dynamic> settings;
  final Map<String, dynamic>? app;

  /// 码不对时抛 [WrongPairingCode]。
  static Future<PhoneLink> open(String host, int port, String code) async {
    final socket =
        await Socket.connect(host, port, timeout: const Duration(seconds: 5));
    final wire = _Wire(socket);
    try {
      final hello = await wire.read();
      if (!_isPhone(hello)) throw StateError('这个地址上不是正在等配对的手机');
      if (hello[_magic.length] != _version) {
        throw StateError('两台设备的应用版本差太多，先都更新到最新再搬');
      }
      final mine = PairingExchange(code, hello.sublist(_magic.length + 1),
          initiator: true);
      wire.write(mine.message);
      final key = mine.finish(await wire.read());
      if (key == null) throw const FormatException('bad key');
      wire
        ..secure(key, phone: false)
        ..sayJson(const {});
      final reply = await wire.read();
      if (reply.length == 1) throw WrongPairingCode(reply[0]);
      final clear = wire.open(reply);
      if (clear == null) throw const FormatException('bad frame');
      final link =
          PhoneLink._(wire, jsonDecode(utf8.decode(clear)) as Map<String, dynamic>);
      wire.sayJson(const {});
      await socket.flush();
      return link;
    } catch (_) {
      socket.destroy();
      rethrow;
    }
  }

  /// 把手机上的安装包取到 [to]。
  Future<void> fetchApp(File to, void Function(int bytes) onBytes) async {
    final size = app!['size'] as int;
    final out = await to.open(mode: FileMode.write);
    try {
      _wire.sayJson(const {});
      for (var have = 0; have < size;) {
        final chunk = await _wire.hear();
        await out.writeFrom(chunk);
        onBytes(have += chunk.length);
      }
    } finally {
      await out.close();
    }
  }

  void close() => _wire.socket.destroy();
}
