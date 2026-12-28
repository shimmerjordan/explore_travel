import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:crypto/crypto.dart' show sha256;

import '../group/p2p_crypto.dart';

/// 换钥匙之前的一句话最多这么长：那时还不知道对面是谁。
const _maxHello = 4 << 10;
const _maxHead = 256 << 10;

/// 一块数据拆成这么大一段一段加密。再大，手机算一段的时间就够界面掉一帧了。
const _piece = 32 << 10;

/// 一句话最多带这么多数据。最大的一份存档也就几兆，照片十几兆。
const kMaxLinkBody = 48 << 20;

/// 一句话：一小段 JSON，后面可以带一块数据。
typedef LinkPacket = ({Map<String, dynamic> head, Uint8List? body});

/// 手机和车机之间的一条 TCP，按整句收发。每段前面有四个字节的长度。
///
/// 先明着说几句，互相认出来、换好钥匙（见 link_auth.dart），[secure] 之后每一段都加密，
/// 并且写进方向和次序：挪了位置、重放一遍、少了一段，都解不开。
class LinkWire {
  LinkWire(this._socket, {required bool car})
      : _me = car ? 'car' : 'phone',
        _peer = car ? 'phone' : 'car',
        peerHost = _socket.remoteAddress.address,
        _in = StreamIterator(_socket) {
    _socket
      ..setOption(SocketOption.tcpNoDelay, true)
      ..done.ignore();
  }

  final Socket _socket;
  final String _me, _peer;

  /// 对方的地址。
  final String peerHost;
  final StreamIterator<Uint8List> _in;
  final _quiet = Stopwatch()..start();
  final _said = BytesBuilder();
  Uint8List _rest = Uint8List(0);
  P2PCrypto? _crypto;
  int _sent = 0, _heard = 0;
  Future<void> _tail = Future.value();
  bool _closed = false;

  /// 多久没从对方那里收到一个字节了。
  Duration get silence => _quiet.elapsed;

  /// 到此为止明着说过的每一句的指纹。两边算出来不一样，就是中间有人改过。
  Uint8List get transcript =>
      Uint8List.fromList(sha256.convert(_said.toBytes()).bytes);

  void secure(Uint8List key) => _crypto = P2PCrypto(key);

  void writePlain(Map<String, Object?> hello) {
    final bytes = utf8.encode(jsonEncode(hello));
    assert(_crypto == null && bytes.length <= _maxHello);
    _remember(bytes);
    _frame(bytes);
  }

  Future<Map<String, dynamic>> readPlain(Duration patience) async {
    final bytes = await _readFrame(_maxHello, patience);
    _remember(bytes);
    return _json(bytes);
  }

  void _remember(Uint8List bytes) => _said
    ..add(_length(bytes.length))
    ..add(bytes);

  /// 前一句还没发完时排在它后面，所以可以随便什么时候调用，不会串在一起。
  Future<void> send(Map<String, Object?> head, [Uint8List? body]) {
    final bytes = utf8.encode(
        jsonEncode(body == null ? head : {...head, 'size': body.length}));
    if (bytes.length > _maxHead || (body?.length ?? 0) > kMaxLinkBody) {
      throw ArgumentError('一句话太长：${bytes.length} + ${body?.length}');
    }
    return _tail = _tail.then((_) async {
      if (_closed) throw const SocketException.closed();
      _seal(bytes);
      if (body != null) {
        for (var at = 0; at < body.length; at += _piece) {
          _seal(Uint8List.sublistView(
              body, at, at + _piece < body.length ? at + _piece : body.length));
          await _socket.flush();
        }
      }
      await _socket.flush();
    })
      ..ignore();
  }

  Future<LinkPacket> read(Duration patience) async {
    final head = _json(await _open(_maxHead, patience));
    final size = head.remove('size');
    if (size == null) return (head: head, body: null);
    if (size is! int || size < 0 || size > kMaxLinkBody) {
      throw const FormatException('bad size');
    }
    final body = Uint8List(size);
    for (var at = 0; at < size;) {
      final piece = await _open(_piece, patience);
      if (piece.isEmpty || at + piece.length > size) {
        throw const FormatException('bad piece');
      }
      body.setAll(at, piece);
      at += piece.length;
    }
    return (head: head, body: body);
  }

  /// 把说过的话送到了再挂断。马上断开的话，对方可能连最后一句都收不到。
  Future<void> finish() async {
    try {
      await _tail;
      await _socket.close().timeout(const Duration(seconds: 2));
      await Future<void>.delayed(const Duration(milliseconds: 500));
    } on Object catch (_) {
      // 对方已经走了。
    }
    close();
  }

  void close() {
    if (_closed) return;
    _closed = true;
    unawaited(_in.cancel());
    _socket.destroy();
  }

  void _seal(Uint8List clear) =>
      _frame(_crypto!.seal(clear, '$_me/${_sent++}'));

  Future<Uint8List> _open(int max, Duration patience) async =>
      // 加密的一段比原文多 29 个字节，见 [P2PCrypto]。
      _crypto!.open(await _readFrame(max + 29, patience), '$_peer/${_heard++}') ??
      (throw const FormatException('bad frame'));

  void _frame(Uint8List bytes) => _socket
    ..add(_length(bytes.length))
    ..add(bytes);

  static Uint8List _length(int n) =>
      Uint8List(4)..buffer.asByteData().setUint32(0, n);

  Future<Uint8List> _readFrame(int max, Duration patience) async {
    final n = ByteData.sublistView(await _take(4, patience)).getUint32(0);
    if (n > max) throw const FormatException('frame too long');
    return _take(n, patience);
  }

  Future<Uint8List> _take(int n, Duration patience) async {
    if (_rest.length < n) {
      final got = BytesBuilder(copy: false)..add(_rest);
      while (got.length < n) {
        if (!await _in.moveNext().timeout(patience)) {
          throw const SocketException.closed();
        }
        _quiet.reset();
        got.add(_in.current);
      }
      _rest = got.takeBytes();
    }
    final out = Uint8List.sublistView(_rest, 0, n);
    _rest = Uint8List.sublistView(_rest, n);
    return out;
  }

  static Map<String, dynamic> _json(List<int> bytes) {
    final m = jsonDecode(utf8.decode(bytes));
    return m is Map<String, dynamic>
        ? m
        : throw const FormatException('not an object');
  }
}
