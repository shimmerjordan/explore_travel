import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';

import '../group/lan_transport.dart' show lanAddresses;
import '../group/multicast_lock_io.dart';
import 'link_auth.dart';
import 'link_book.dart';
import 'link_finder.dart';
import 'link_line.dart';
import 'link_log.dart';
import 'link_net.dart';
import 'link_wire.dart';

/// 正连着的一台手机。
typedef LinkGuest = ({LinkName phone, LinkLine line});

/// 车机一方：在固定的端口上等手机连进来，认人、配对，把手机要做的事交给 [serve]。
///
/// 界面开着时由界面等；没开着、但正在记录时由录制服务替它等（见 recorder_link.dart）。两边
/// 抢的是同一个端口，占得到的那个才算数。手机上只有开着互联那一页时才等，见 `LinkPhone`。
class LinkHost extends ChangeNotifier {
  LinkHost(this.book,
      {this.kind = LinkKind.car,
      required this.serve,
      this.onTell,
      this.canPair = true,
      this.calling,
      this.port = kLinkPort});

  final LinkBook book;
  final LinkKind kind;
  final Future<LinkReply> Function(LinkAsk ask, LinkName phone) serve;
  final void Function(String what, Map<String, dynamic> args)? onTell;

  /// 有没有屏幕可以亮出配对的数字。
  final bool canPair;

  /// 这台手机是不是也正朝它连过去。两边同时点了对方，都亮数字、都等着输，就谁也动不了：编号
  /// 小的那台接着连，编号大的那台亮数字。
  final bool Function(String id)? calling;

  /// 开始之后是实际占到的端口。
  int port;

  /// 还没证明自己是谁的，最多同时这么多个。
  static const _maxStrangers = 8;

  /// 数字作废以后，过这么久才肯再亮新的：不然就能一直猜下去。
  @visibleForTesting
  static Duration cooldown = const Duration(seconds: 30);

  ServerSocket? _server;
  RawDatagramSocket? _udp;
  final _strangers = <LinkWire>{};
  final _guests = <String, LinkGuest>{};
  final _working = <Future<void>>{};
  LinkCode? _code;
  LinkWire? _asking;
  ({LinkNo why, Stopwatch since})? _shut;
  bool _stopping = false, _disposed = false;

  bool get listening => _server != null && !_stopping;

  /// 没人连着，手头也没有事。
  bool get idle => _guests.isEmpty && _strangers.isEmpty && _working.isEmpty;

  /// 有手机在等着配对，屏幕上该亮出来的数字。
  LinkCode? get code => _asking == null ? null : _code;

  List<LinkGuest> get guests => [..._guests.values];

  /// 占不到端口时返回 false：另一头（界面或录制服务）正等着。
  Future<bool> start() async {
    // 刚叫停的先等它停好，不然会以为还开着。
    await _ending;
    if (_server != null) return true;
    final ServerSocket server;
    try {
      server = await ServerSocket.bind(InternetAddress.anyIPv4, port);
    } on SocketException catch (_) {
      return false;
    }
    if (_disposed) {
      unawaited(server.close());
      return false;
    }
    _stopping = false;
    _server = server;
    port = server.port;
    server.listen((s) => unawaited(_receive(s)), onError: (_) {});
    try {
      _udp = await RawDatagramSocket.bind(InternetAddress.anyIPv4, port,
          reuseAddress: true)
        ..listen(_onDatagram, onError: (_) {});
    } on SocketException catch (_) {
      // 听不见手机喊，它还会挨个敲门，也能照着地址连。
    }
    unawaited(MulticastLock.hold(this, true));
    _changed();
    return true;
  }

  /// 不再等了。手头的事都停下来以后才放开端口，接手的那头不会和这头同时动库。
  ///
  /// [now] = 这个 isolate 马上要没了，返回之前就得关好。它没了以后套接字不会自己关上（要等
  /// 整组内存回收，画迷雾的、管数据库的还活着就一直等不到），端口就谁也接不了手。
  Future<void> stop({bool now = false}) {
    if (_server == null) return Future.value();
    if (_ending case final ending? when !now) return ending;
    return _ending = _stop(now).whenComplete(() => _ending = null);
  }

  Future<void>? _ending;

  Future<void> _stop(bool now) async {
    _stopping = true;
    _udp?.close();
    _udp = null;
    unawaited(MulticastLock.hold(this, false));
    for (final w in _strangers.toList()) {
      w.close();
    }
    for (final g in _guests.values.toList()) {
      g.line.close();
    }
    if (!now) await Future.wait(_working.toList());
    await _server?.close();
    _server = null;
    _stopping = false;
    _changed();
  }

  @override
  void dispose() {
    _disposed = true;
    unawaited(stop());
    super.dispose();
  }

  void _changed() {
    if (!_disposed) notifyListeners();
  }

  void _onDatagram(RawSocketEvent event) {
    if (event != RawSocketEvent.read) return;
    final d = _udp?.receive();
    if (d == null || !isShout(d)) return;
    try {
      _udp?.send(
          utf8.encode(answerShout(book.me, port, kind)), d.address, d.port);
    } on SocketException catch (_) {
      // 应不出去，手机还会敲门。
    }
  }

  Future<void> _receive(Socket socket) async {
    LinkWire? wire;
    try {
      if (_stopping ||
          _strangers.length >= _maxStrangers ||
          !await _fromNearby(socket)) {
        return socket.destroy();
      }
      wire = LinkWire(socket, car: true);
      _strangers.add(wire);
      final knock = await PhoneKnock.hear(wire, book.me, kind);
      final phone = knock.phone, now = DateTime.now();
      if (knock.wantsPairing) {
        final token = await _pair(wire, knock);
        if (token == null) return;
        await book.add(
            LinkPeer(phone.id, phone.name,
                guest: true, kind: LinkKind.phone, seen: now),
            token);
        LinkLog.add('和「${phone.name}」配对好了');
      } else {
        final token = await book.tokenOf(phone.id);
        if (token == null) return knock.refuse(LinkNo.stranger);
        if (!await knock.admit(token)) return;
        await _keep(phone, (p) => p.copyWith(
            name: phone.name, guest: true, kind: LinkKind.phone, seen: now));
      }
      if (_stopping) return;
      _open(wire, phone);
      _strangers.remove(wire);
      wire = null;
    } on Object catch (e) {
      // 敲一下门就走的、说胡话的、数字没输对的，都到这里为止。
      if (e is! SocketException && e is! TimeoutException) {
        debugPrint('[互联] 没认成: $e');
      }
    } finally {
      if (wire != null) {
        _strangers.remove(wire);
        unawaited(wire.finish());
      }
    }
  }

  /// 只接同一个局域网里来的。移动网络那头也能给车机一个内网地址，从那里来的不理。子网有多大
  /// 这里问不出来，前两段一样就算。
  Future<bool> _fromNearby(Socket socket) async {
    String net16(InternetAddress a) => a.address.split('.').take(2).join('.');
    try {
      final from = socket.remoteAddress;
      return from.isLoopback ||
          (await lanAddresses()).any((a) => net16(a.ip) == net16(from));
    } on SocketException catch (_) {
      // 正在切换网络，它会再来的。
      return false;
    }
  }

  /// 没配成返回 null，已经告诉手机为什么了。
  Future<Uint8List?> _pair(LinkWire wire, PhoneKnock knock) async {
    final phone = knock.phone;
    final shut = _shut;
    final no = !canPair
        ? LinkNo.closed
        : book.me.id.compareTo(phone.id) < 0 &&
                (calling?.call(phone.id) ?? false)
            ? LinkNo.crossed
            : shut != null && shut.since.elapsed < cooldown
                ? shut.why
                : _asking != null && _code?.phone.id != phone.id
                    ? LinkNo.busy
                    : null;
    if (no != null) {
      knock.refuse(no);
      return null;
    }
    // 同一台手机断了又连上来，接着用原来的数字。
    final old = _code;
    final code = old != null && old.alive && old.phone.id == phone.id
        ? old
        : LinkCode(phone);
    _asking?.close();
    _asking = wire;
    _code = code;
    _changed();
    try {
      final token = await knock.check(code);
      _code = null;
      return token;
    } on LinkRefused catch (e) {
      LinkLog.add('「${phone.name}」没配成：${code.wrong} 次输错');
      if (code.wrong >= LinkCode.maxWrong) _shutFor(LinkNo.busy);
      if (_code == code) _code = null;
      debugPrint('[互联] 配对作废: $e');
      return null;
    } finally {
      if (_asking == wire) {
        _asking = null;
        _changed();
      }
    }
  }

  void _shutFor(LinkNo why) =>
      _shut = (why: why, since: Stopwatch()..start());

  /// 屏幕前的人点了「不让它连」。
  void deny() {
    final wire = _asking;
    if (wire == null) return;
    LinkLog.add('没让「${_code?.phone.name}」连');
    _asking = null;
    _code = null;
    _shutFor(LinkNo.denied);
    wire.writePlain({'no': LinkNo.denied.name});
    unawaited(wire.finish());
    _changed();
  }

  void _open(LinkWire wire, LinkName phone) {
    // 手机换了网络又连上来，旧的那条自己还不知道断了。
    _guests.remove(phone.id)?.line.close();
    late final LinkLine line;
    line = LinkLine(wire, peer: '手机', onTell: onTell, serve: (ask) {
      final work = serve(ask, phone);
      if (ask.what == 'synced') work.then((_) => _synced(phone)).ignore();
      final quiet = work.then<void>((_) {}, onError: (Object _) {});
      _working.add(quiet);
      quiet.whenComplete(() => _working.remove(quiet));
      return work;
    });
    _guests[phone.id] = (phone: phone, line: line);
    LinkLog.add('「${phone.name}」连上了');
    line.done.then((_) {
      if (identical(_guests[phone.id]?.line, line)) {
        _guests.remove(phone.id);
        // 它做到一半的事不会再有下文了。
        onTell?.call('step', const {});
        LinkLog.add('「${phone.name}」断开了');
      }
      _changed();
    });
    _changed();
  }

  Future<void> _synced(LinkName phone) async {
    await _keep(phone, (p) => p.copyWith(synced: DateTime.now()));
    _changed();
  }

  Future<void> _keep(
      LinkName phone, LinkPeer Function(LinkPeer) change) async {
    final peer = book[phone.id];
    if (peer != null) await book.update(change(peer));
  }

  /// 不再认这台手机。
  Future<void> forget(String id) async {
    _guests[id]?.line.close();
    await book.forget(id);
    _changed();
  }
}
