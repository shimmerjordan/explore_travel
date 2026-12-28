import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:crypto/crypto.dart' show Hmac, sha256;
import 'package:flutter/foundation.dart' show visibleForTesting;

import 'link_wire.dart';
import 'pairing.dart';

/// 两边说的不是同一版话时不连。只加新的问法不用改它，见 [LinkLine]。
const kLinkVersion = 1;

/// 报给对方的名字和编号。编号装好后随机定下，不变。
typedef LinkName = ({String id, String name});

/// 等着被连的那一头是什么；连过去的总是手机。
///
/// 两台手机之间也得有一台当「车机」：开着互联那一页等着。这里的代码说 car，指的都是这一头。
enum LinkKind {
  car('车机', '手机'),
  phone('那台手机', '这台手机');

  const LinkKind(this.there, this.here);

  /// 在连过去的那台手机上，对方叫什么、自己叫什么。两头都是手机时得说清是哪一台。
  final String there, here;

  static LinkKind of({required bool car}) => car ? LinkKind.car : phone;
  static LinkKind? _read(Map<String, dynamic> m) =>
      values.asNameMap()[m['ej']];
}

/// 对方说的「这台手机」是它自己，搬到这边来要对调。和车机之间两头叫法不一样，不用换。
String fromOtherSide(String text) => text.replaceAllMapped(
    RegExp('[这那]台手机'),
    (m) => m[0] == LinkKind.phone.here
        ? LinkKind.phone.there
        : LinkKind.phone.here);

/// 对方为什么不往下走了。
enum LinkNo {
  /// 不认识，要先配对。
  stranger,

  /// 正在和另一台手机配对。
  busy,

  /// 应用没打开，没有屏幕可以亮出数字。
  closed,

  /// 屏幕前的人点了「不让它连」。
  denied,

  /// 两台手机同时点了对方，这一头让给那一头，见 [LinkHost.calling]。
  crossed,

  /// 数字不对。
  wrong,

  /// 数字过期了，或者错太多次作废了。
  expired,
}

class LinkRefused implements Exception {
  const LinkRefused(this.why, [this.left = 0]);
  final LinkNo why;

  /// 数字还能再试几次。
  final int left;

  /// 在连过去的手机上说给人听，[there] 见 [LinkKind]。
  String text(String there) => switch (why) {
        LinkNo.stranger => '$there不认得这台手机了，重新配对一次',
        LinkNo.busy => '$there正在和别的手机配对，或者刚输错太多次，过半分钟再来',
        LinkNo.closed => '$there上没有打开 Explore Journal，没法亮出数字。先在$there上打开它',
        LinkNo.denied => '$there上点了「不让它连」。点错了的话，过半分钟再来',
        LinkNo.crossed => '两台手机同时点了对方，看哪一台亮出了数字',
        LinkNo.wrong => '数字不对，还能再试 $left 次',
        LinkNo.expired => '这组数字作废了，再点一次$there的名字换一组新的',
      };

  static LinkRefused? read(Map<String, dynamic> m) {
    if (m['no'] == null) return null;
    final why = LinkNo.values.asNameMap()[m['no']];
    if (why == null) throw const FormatException('unknown refusal');
    return LinkRefused(why, m['left'] is int ? m['left'] as int : 0);
  }

  @override
  String toString() => 'LinkRefused(${why.name}, $left)';
}

/// 车机屏幕上正亮着的 6 位数。
class LinkCode {
  LinkCode(this.phone);

  @visibleForTesting
  static Duration life = const Duration(minutes: 2);
  static const maxWrong = 5;

  final LinkName phone;
  final String digits =
      '${ByteData.sublistView(randomBytes(4)).getUint32(0) % 1000000}'
          .padLeft(6, '0');
  final _age = Stopwatch()..start();
  int wrong = 0;

  Duration get left => life - _age.elapsed;
  bool get alive => wrong < maxWrong && left > Duration.zero;
}

/// 手机连上了一台车机，对方已经报过名字。
///
/// 车机先开口，所以敲一下门就知道那头是谁。接着有两条路：
///
///     车机  {ej, v, id, name, pub}          ej 是 [LinkKind]，pub 是这次连接现挑的一个点
///     手机  {v, id, name, pub}              认识：往下互相证明都留着配对时的那把钥匙
///     车机  {proof} 或者 {no: 'stranger'}
///     手机  {proof}
///
///     手机  {v, id, name, pub, pair: true}  头一次见：请车机亮出 6 位数
///     车机  {life} 或者 {no: …}
///     手机  {msg}                           见 [PairingExchange]
///     车机  {msg}
///     手机  {proof}
///     车机  {proof} 或者 {no: 'wrong', left}，错了从 msg 那句重来
///
/// 证明里带着前面说过的每一句的指纹，中间有人改过一个字就对不上。钥匙每次连接都重新算，
/// 以后就算配对的钥匙泄露了，以前抓下来的包也解不开。
///
/// 旁听的人猜不出 6 位数，也读不到内容；冒充手机的人一个码最多猜五次，而且每次都要车机屏幕
/// 上弹出数字来。防不了的是坐在车里看着屏幕的人。
class CarDoor {
  CarDoor._(this._wire, this.car, this.kind, this._pub, this._version);

  final LinkWire _wire;
  final LinkName car;
  final LinkKind kind;
  final Uint8List _pub;
  final Object? _version;

  static Future<CarDoor> knock(LinkWire wire,
      {Duration patience = const Duration(seconds: 5)}) async {
    final m = await wire.readPlain(patience);
    final (car, kind) = readHost(m);
    return CarDoor._(wire, car, kind, _bytes(m['pub']), m['v']);
  }

  void _greet(LinkName me, Uint8List secret, [Map<String, Object?> more = const {}]) {
    if (_version != kLinkVersion) {
      throw StateError('两台设备的应用版本差太多，先都更新到最新');
    }
    _wire.writePlain({..._hello(me, secret), ...more});
  }

  /// 进门。车机不认得这台手机，或者它证明不了自己是原来那台时，抛 [LinkRefused]。
  Future<void> enter(LinkName me, Uint8List token) async {
    final secret = randomBytes(32);
    _greet(me, secret);
    final said = _wire.transcript;
    final m = await _wire.readPlain(const Duration(seconds: 10));
    if (LinkRefused.read(m) case final no?) throw no;
    if (!_same(_bytes(m['proof']), _mac(token, 'car', said))) {
      throw const LinkRefused(LinkNo.stranger);
    }
    _wire
      ..writePlain({'proof': base64Encode(_mac(token, 'phone', said))})
      ..secure(_sessionKey(token, secret, _pub, said));
  }

  /// 请车机亮出数字。
  Future<PairingTalk> pair(LinkName me) async {
    _greet(me, randomBytes(32), {'pair': true});
    final m = await _wire.readPlain(const Duration(seconds: 10));
    if (LinkRefused.read(m) case final no?) throw no;
    return PairingTalk._(_wire, Duration(seconds: m['life'] as int));
  }
}

/// 车机已经亮出数字，等人在手机上输进来。
class PairingTalk {
  PairingTalk._(this._wire, this.life) {
    _listen();
  }

  final LinkWire _wire;
  final Duration life;
  final _age = Stopwatch()..start();
  final _over = Completer<Object>();
  late Future<Map<String, dynamic>> _next;
  bool _asking = false;

  Duration get left => life - _age.elapsed;

  /// 还没输完，车机那头就结束了：有人点了「不让它连」、过期了，或者断开了。
  Future<Object> get over => _over.future;

  void _listen() {
    // 要比车机多等一会儿，过期由那头说了算。
    _next = _wire.readPlain(left + const Duration(seconds: 10));
    _next.then((m) {
      if (!_asking) _fold(LinkRefused.read(m) ?? const FormatException('early'));
    }, onError: (Object e) {
      if (!_asking) _fold(e);
    });
  }

  void _fold(Object why) {
    if (!_over.isCompleted) _over.complete(why);
  }

  /// 数字对了，返回以后认这台车机用的钥匙。不对就抛 [LinkRefused]，还有次数的话可以再来。
  Future<Uint8List> answer(String digits) async {
    _asking = true;
    final mine = PairingExchange(digits, _sid(_wire), initiator: true);
    _wire.writePlain({'msg': base64Encode(mine.message)});
    final m = await _next;
    if (LinkRefused.read(m) case final no?) throw no;
    final key = mine.finish(_bytes(m['msg']));
    if (key == null) throw const FormatException('bad point');
    final said = _wire.transcript;
    _wire.writePlain({'proof': base64Encode(_mac(key, 'phone', said))});
    final reply = await _wire.readPlain(const Duration(seconds: 10));
    if (LinkRefused.read(reply) case final no?) {
      _asking = false;
      if (no.left > 0) _listen();
      throw no;
    }
    if (!_same(_bytes(reply['proof']), _mac(key, 'car', said))) {
      throw const LinkRefused(LinkNo.stranger);
    }
    _wire.secure(_mac(key, 'session', said));
    return _mac(key, 'token', said);
  }
}

/// 有手机来敲车机的门。
class PhoneKnock {
  PhoneKnock._(this._wire, this.phone, this.wantsPairing, this._pub,
      this._secret, this._said);

  final LinkWire _wire;
  final LinkName phone;

  /// 头一次见，要这边亮出数字。
  final bool wantsPairing;
  final Uint8List _pub, _secret, _said;

  static Future<PhoneKnock> hear(LinkWire wire, LinkName me,
      [LinkKind kind = LinkKind.car]) async {
    final secret = randomBytes(32);
    wire.writePlain({'ej': kind.name, ..._hello(me, secret)});
    final m = await wire.readPlain(const Duration(seconds: 10));
    return PhoneKnock._(wire, readName(m), m['pair'] == true, _bytes(m['pub']),
        secret, wire.transcript);
  }

  void refuse(LinkNo why, [int left = 0]) => _wire
      .writePlain({'no': why.name, if (why == LinkNo.wrong) 'left': left});

  /// 认识的手机。它证明不了自己是原来那台时返回 false。
  Future<bool> admit(Uint8List token) async {
    _wire.writePlain({'proof': base64Encode(_mac(token, 'car', _said))});
    final m = await _wire.readPlain(const Duration(seconds: 10));
    if (!_same(_bytes(m['proof']), _mac(token, 'phone', _said))) return false;
    _wire.secure(_sessionKey(token, _secret, _pub, _said));
    return true;
  }

  /// 屏幕上亮着 [code]，等手机上输对，返回以后认它用的钥匙。没成就抛 [LinkRefused]。
  Future<Uint8List> check(LinkCode code) async {
    try {
      return await _check(code);
    } on TimeoutException {
      refuse(LinkNo.expired);
      throw const LinkRefused(LinkNo.expired);
    }
  }

  Future<Uint8List> _check(LinkCode code) async {
    _wire.writePlain({'life': code.left.inSeconds});
    while (true) {
      final sid = _sid(_wire);
      final m = await _wire.readPlain(code.left);
      final mine = PairingExchange(code.digits, sid, initiator: false);
      final key = mine.finish(_bytes(m['msg']));
      if (key == null) throw const FormatException('bad point');
      _wire.writePlain({'msg': base64Encode(mine.message)});
      final said = _wire.transcript;
      final proof = await _wire.readPlain(const Duration(seconds: 10));
      // 从这里到记下对错，中间没有等待：同时连进来一堆也多猜不了一次。
      if (code.alive && _same(_bytes(proof['proof']), _mac(key, 'phone', said))) {
        _wire
          ..writePlain({'proof': base64Encode(_mac(key, 'car', said))})
          ..secure(_mac(key, 'session', said));
        return _mac(key, 'token', said);
      }
      code.wrong++;
      if (!code.alive) {
        refuse(LinkNo.expired);
        throw const LinkRefused(LinkNo.expired);
      }
      refuse(LinkNo.wrong, LinkCode.maxWrong - code.wrong);
    }
  }
}

Map<String, Object?> _hello(LinkName me, Uint8List secret) => {
      'v': kLinkVersion,
      'id': me.id,
      'name': me.name,
      'pub': base64Encode(x25519(secret, _base)),
    };

/// X25519 的基点。
final _base = Uint8List(32)..[0] = 9;

/// 等着的那一头报的：是谁、是车机还是手机。
(LinkName, LinkKind) readHost(Map<String, dynamic> m) {
  final kind = LinkKind._read(m);
  if (kind == null) throw StateError('这个地址上不是 Explore Journal');
  return (readName(m), kind);
}

/// 对方报的名字和编号。
LinkName readName(Map<String, dynamic> m) {
  final id = m['id'], name = m['name'];
  if (id is! String || !_id.hasMatch(id) || name is! String) {
    throw const FormatException('bad name');
  }
  return (id: id, name: tidyName(name));
}

final _id = RegExp(r'^[0-9a-f]{16,64}$');

/// 名字要显示在另一台设备上，不让它带换行，也不让它太长。
String tidyName(String name) {
  final s = name.replaceAll(RegExp(r'[\x00-\x1f\x7f\s]+'), ' ').trim();
  return s.runes.length <= 24
      ? s
      : '${String.fromCharCodes(s.runes.take(23))}…';
}

Uint8List _bytes(Object? v) =>
    v is String ? base64Decode(v) : throw const FormatException('no bytes');

/// 每输一次都用新的编号。
Uint8List _sid(LinkWire wire) => Uint8List.sublistView(wire.transcript, 0, 16);

Uint8List _mac(List<int> key, String what, Uint8List said) =>
    Uint8List.fromList(
        Hmac(sha256, key).convert([...utf8.encode(what), 0, ...said]).bytes);

Uint8List _sessionKey(
    Uint8List token, Uint8List mine, Uint8List theirs, Uint8List said) {
  final point = sharedPoint(mine, theirs);
  if (point == null) throw const FormatException('bad point');
  return _mac([...token, ...point], 'session', said);
}

bool _same(Uint8List a, Uint8List b) {
  if (a.length != b.length) return false;
  var diff = 0;
  for (var i = 0; i < a.length; i++) {
    diff |= a[i] ^ b[i];
  }
  return diff == 0;
}
