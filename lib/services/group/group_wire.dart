/// 组队协议 v2 的编解码，全是纯函数。
///
/// 协议只有两样东西：**状态**（只关心最新值：资料、位置、正在放的歌、排行榜
/// 条目）和**消息**（必须送到、按序、只到一次：聊天、语音分块）。格式表见
/// `backends/README.md`，服务端实现是 `backends/server/modules/group.js`。
///
/// 解码的输入来自别人：截断的、乱填的、新版本的都会遇到，一律返回 null 或丢掉
/// 坏的那一截，绝不抛。
library;

import 'dart:convert';
import 'dart:typed_data';

import 'package:crypto/crypto.dart' show sha256;

/// 状态的种类。
abstract final class StateKey {
  static const profile = 0;
  static const position = 1;
  static const song = 2;
  static const leaderboard = 3;
}

/// 发给全员时的目标席位。
const int kToAll = 0xFF;

/// 一条消息载荷（加密之后）的上限，超过的服务端会断开连接。
const int kMaxMessage = 8 * 1024;

/// 一段正文、一块语音的上限：给加密头尾和消息头留出余量。
const int kMaxChunk = 8000;

// ── 帧 ──────────────────────────────────────────────────────────────────

const _cState = 0x01;
const _cMsg = 0x02;
const _cRate = 0x03;
const _sWelcome = 0x10;
const _sPeer = 0x11;
const _sStates = 0x12;
const _sMsg = 0x13;
const _ack = 0x14;
const _hello = 0x20;
const _proof = 0x21;

Uint8List stateFrame(int key, Uint8List payload) => Uint8List(2 + payload.length)
  ..[0] = _cState
  ..[1] = key
  ..setAll(2, payload);

Uint8List msgFrame(int to, int cid, Uint8List payload) {
  final out = Uint8List(6 + payload.length);
  ByteData.sublistView(out)
    ..setUint8(0, _cMsg)
    ..setUint8(1, to)
    ..setUint32(2, cid);
  return out..setAll(6, payload);
}

/// 我多久收一次位置（秒）。只有中继认。
Uint8List rateFrame(int seconds) => Uint8List.fromList([_cRate, seconds]);

Uint8List ackFrame(int cid) {
  final out = Uint8List(5);
  ByteData.sublistView(out)
    ..setUint8(0, _ack)
    ..setUint32(1, cid);
  return out;
}

bool isMsgFrame(Uint8List frame) => frame.isNotEmpty && frame[0] == _cMsg;
bool isAckFrame(Uint8List frame) => frame.isNotEmpty && frame[0] == _ack;

/// 握手时出的题有多长。
const int kNonceLength = 16;

/// 局域网的自我介绍：我是谁、在哪个房间、在哪个端口等人来连。既是直连后的第一
/// 帧，也是广播出去找人的那一包。[nonce] 是给对方出的题，见 [proofFrame]；广播里
/// 用不上。
Uint8List helloFrame(String roomId, String peerId, int port, Uint8List nonce) =>
    Uint8List.fromList([
      _hello,
      port >> 8,
      port & 0xFF,
      ...nonce,
      roomId.length,
      ...ascii.encode(roomId),
      ...utf8.encode(peerId),
    ]);

/// 局域网握手的第二帧：用群组口令封好对方出的题，证明自己真是队里的人。群组号和
/// 身份都在广播里喊着，同一个 Wi-Fi 的人都听得见，光报这两样不算数。
Uint8List proofFrame(Uint8List sealed) => Uint8List(1 + sealed.length)
  ..[0] = _proof
  ..setAll(1, sealed);

typedef WirePeer = ({int slot, bool online, String id});

sealed class WireFrame {}

/// 中继：连上后的第一帧。两个序号是这条连接的起点，照着设就行。
class WelcomeFrame extends WireFrame {
  WelcomeFrame(this.boot, this.stateSeq, this.msgSeq, this.slot, this.peers);
  final int boot, stateSeq, msgSeq, slot;
  final List<WirePeer> peers;
}

class PeerFrame extends WireFrame {
  PeerFrame(this.peer);
  final WirePeer peer;
}

class StatesFrame extends WireFrame {
  StatesFrame(this.seq, this.states);
  final int seq;
  final List<({int slot, int key, Uint8List payload})> states;
}

class RelayedMsg extends WireFrame {
  RelayedMsg(this.seq, this.from, this.cid, this.payload);
  final int seq, from, cid;
  final Uint8List payload;
}

class AckFrame extends WireFrame {
  AckFrame(this.cid);
  final int cid;
}

/// 局域网：对方直接发来的四种帧，来源就是这条连接的对面。
class HelloFrame extends WireFrame {
  HelloFrame(this.roomId, this.peerId, this.port, this.nonce);
  final String roomId, peerId;
  final int port;
  final Uint8List nonce;
}

class ProofFrame extends WireFrame {
  ProofFrame(this.sealed);
  final Uint8List sealed;
}

class DirectState extends WireFrame {
  DirectState(this.key, this.payload);
  final int key;
  final Uint8List payload;
}

class DirectMsg extends WireFrame {
  DirectMsg(this.cid, this.payload);
  final int cid;
  final Uint8List payload;
}

/// 不认识或不完整的帧返回 null。
WireFrame? decodeFrame(Uint8List b) {
  if (b.isEmpty) return null;
  final d = ByteData.sublistView(b);
  switch (b[0]) {
    case _cState when b.length >= 2:
      return DirectState(b[1], Uint8List.sublistView(b, 2));
    case _cMsg when b.length >= 6:
      return DirectMsg(d.getUint32(2), Uint8List.sublistView(b, 6));
    case _sWelcome when b.length >= 14:
      return WelcomeFrame(
          d.getUint32(1), d.getUint32(5), d.getUint32(9), b[13], _peers(b, 14));
    case _sPeer:
      final peers = _peers(b, 1);
      return peers.isEmpty ? null : PeerFrame(peers.first);
    case _sStates when b.length >= 5:
      final states = <({int slot, int key, Uint8List payload})>[];
      for (var i = 5; i + 4 <= b.length;) {
        final end = i + 4 + d.getUint16(i + 2);
        if (end > b.length) return null;
        states.add((
          slot: b[i],
          key: b[i + 1],
          payload: Uint8List.sublistView(b, i + 4, end),
        ));
        i = end;
      }
      return StatesFrame(d.getUint32(1), states);
    case _sMsg when b.length >= 10:
      return RelayedMsg(
          d.getUint32(1), b[5], d.getUint32(6), Uint8List.sublistView(b, 10));
    case _ack when b.length >= 5:
      return AckFrame(d.getUint32(1));
    case _hello when b.length >= 4 + kNonceLength:
      const at = 3 + kNonceLength;
      final end = at + 1 + b[at];
      if (b.length < end) return null;
      return HelloFrame(
        String.fromCharCodes(b, at + 1, end),
        utf8.decode(Uint8List.sublistView(b, end), allowMalformed: true),
        d.getUint16(1),
        Uint8List.sublistView(b, 3, at),
      );
    case _proof:
      return ProofFrame(Uint8List.sublistView(b, 1));
    default:
      return null;
  }
}

List<WirePeer> _peers(Uint8List b, int i) {
  final out = <WirePeer>[];
  while (i + 3 <= b.length) {
    final end = i + 3 + b[i + 2];
    if (end > b.length) break;
    out.add((
      slot: b[i],
      online: b[i + 1] != 0,
      id: utf8.decode(Uint8List.sublistView(b, i + 3, end), allowMalformed: true),
    ));
    i = end;
  }
  return out;
}

// ── 位置 ────────────────────────────────────────────────────────────────

/// 一个定位点（WGS-84）。时间只精确到秒，线上就是这个精度。
class GroupFix {
  GroupFix({
    required DateTime time,
    required this.lat,
    required this.lng,
    this.speed = 0,
    this.heading = 0,
  }) : sec = time.millisecondsSinceEpoch ~/ 1000;

  const GroupFix._(this.sec, this.lat, this.lng, this.speed, this.heading);

  final int sec;
  final double lat, lng;

  /// 米/秒。
  final double speed;

  /// 度，正北为 0，顺时针。
  final double heading;

  DateTime get time => DateTime.fromMillisecondsSinceEpoch(sec * 1000);
}

/// [fixes] 从新到旧。第一个写全，其余只写和前一个的差：一两个丢帧靠后面的帧
/// 补上，走路开车每点三四个字节。
Uint8List encodePosition(List<GroupFix> fixes) {
  final now = fixes.first;
  final head = ByteData(15)
    ..setUint8(0, 1)
    ..setUint32(1, now.sec)
    ..setInt32(5, (now.lat * 1e6).round())
    ..setInt32(9, (now.lng * 1e6).round())
    ..setUint8(13, _whole(now.speed * 2).clamp(0, 255))
    ..setUint8(14, _whole(now.heading * 256 / 360) & 0xFF);
  final out = BytesBuilder()..add(head.buffer.asUint8List());
  void varint(int v) {
    while (v > 0x7F) {
      out.addByte(v & 0x7F | 0x80);
      v >>= 7;
    }
    out.addByte(v);
  }

  void signed(int v) => varint(v < 0 ? -v * 2 - 1 : v * 2);

  // 差值取自各点各自取整后的坐标，误差不会一路累积下去。
  for (var i = 1; i < fixes.length; i++) {
    final a = fixes[i - 1], b = fixes[i];
    varint(a.sec - b.sec);
    signed(_e5(b.lat) - _e5(a.lat));
    signed(_e5(b.lng) - _e5(a.lng));
  }
  return out.takeBytes();
}

int _e5(double deg) => ((deg * 1e6).round() / 10).round();

/// 停着不动时，有的机型报的速度和方向是 NaN。
int _whole(double v) => v.isFinite ? v.round() : 0;

/// 从新到旧；开头不完整或坐标越界返回 null，尾巴坏了就只留好的那些点。
List<GroupFix>? decodePosition(Uint8List b) {
  if (b.length < 15 || b[0] != 1) return null;
  final d = ByteData.sublistView(b);
  final first = GroupFix._(d.getUint32(1), d.getInt32(5) / 1e6,
      d.getInt32(9) / 1e6, b[13] / 2, b[14] * 360 / 256);
  if (first.lat.abs() > 90 || first.lng.abs() > 180) return null;
  final out = [first];
  var i = 15;
  int? varint() {
    var v = 0;
    for (var shift = 0; shift < 35 && i < b.length; shift += 7) {
      final x = b[i++];
      v |= (x & 0x7F) << shift;
      if (x < 0x80) return v;
    }
    return null;
  }

  int? signed() {
    final v = varint();
    return v == null ? null : (v.isOdd ? -(v ~/ 2) - 1 : v ~/ 2);
  }

  var sec = first.sec, lat = _e5(first.lat), lng = _e5(first.lng);
  while (i < b.length) {
    final dt = varint(), dLat = signed(), dLng = signed();
    if (dt == null || dLat == null || dLng == null) break;
    sec -= dt;
    lat += dLat;
    lng += dLng;
    if (sec < 0 || lat.abs() > 90e5 || lng.abs() > 180e5) break;
    out.add(GroupFix._(sec, lat / 1e5, lng / 1e5, 0, 0));
  }
  return out;
}

// ── 个人资料 ─────────────────────────────────────────────────────────────

typedef GroupProfile = ({String name, int color});

Uint8List encodeProfile(GroupProfile p) {
  final head = ByteData(5)
    ..setUint8(0, 1)
    ..setUint32(1, p.color);
  final name = String.fromCharCodes(p.name.trim().runes.take(40));
  return Uint8List.fromList([...head.buffer.asUint8List(), ...utf8.encode(name)]);
}

GroupProfile? decodeProfile(Uint8List b) {
  if (b.length < 5 || b[0] != 1) return null;
  return (
    name: utf8.decode(Uint8List.sublistView(b, 5), allowMalformed: true).trim(),
    color: ByteData.sublistView(b).getUint32(1),
  );
}

// ── 消息正文 ─────────────────────────────────────────────────────────────

const _bodyText = 1;
const _bodyVoice = 2;
const _privateFlag = 0x80;

/// 解密之后的一条消息。[private] 写在密文里：中继只负责投递，收到的人要靠它
/// 分清这句是私聊还是群聊。
sealed class GroupBody {
  GroupBody(this.private, this.time);
  final bool private;

  /// 发送方按下发送的时刻。
  final DateTime time;
}

class TextBody extends GroupBody {
  TextBody(super.private, super.time, this.text);
  final String text;
}

/// 一段语音的第 [index] 块（共 [total] 块）。各块的消息号连着，所以减去
/// [index] 就是这段语音的编号，不用另外带。
class VoiceBody extends GroupBody {
  VoiceBody(super.private, super.time, this.index, this.total, this.length, this.data);
  final int index, total;
  final Duration length;
  final Uint8List data;
}

Uint8List encodeText(String text, {required bool private, required DateTime time}) =>
    _body(_bodyText, private, time, utf8.encode(text));

/// 把一段录音切成一串消息正文。
List<Uint8List> encodeVoice(Uint8List audio,
    {required bool private, required DateTime time, required Duration length}) {
  final total = (audio.length + kMaxChunk - 1) ~/ kMaxChunk;
  final tenths = (length.inMilliseconds / 100).round().clamp(0, 0xFFFF);
  return [
    for (var i = 0; i < total; i++)
      _body(_bodyVoice, private, time, [
        i,
        total,
        tenths >> 8,
        tenths & 0xFF,
        ...Uint8List.sublistView(audio, i * kMaxChunk,
            (i + 1) * kMaxChunk > audio.length ? audio.length : (i + 1) * kMaxChunk),
      ]),
  ];
}

Uint8List _body(int kind, bool private, DateTime time, List<int> rest) {
  final head = ByteData(5)
    ..setUint8(0, private ? kind | _privateFlag : kind)
    ..setUint32(1, time.millisecondsSinceEpoch ~/ 1000);
  return Uint8List.fromList([...head.buffer.asUint8List(), ...rest]);
}

GroupBody? decodeBody(Uint8List b) {
  if (b.length < 5) return null;
  final private = b[0] & _privateFlag != 0;
  final time = DateTime.fromMillisecondsSinceEpoch(
      ByteData.sublistView(b).getUint32(1) * 1000);
  switch (b[0] & ~_privateFlag) {
    case _bodyText:
      return TextBody(private, time,
          utf8.decode(Uint8List.sublistView(b, 5), allowMalformed: true));
    case _bodyVoice when b.length > 9 && b[5] < b[6]:
      return VoiceBody(private, time, b[5], b[6],
          Duration(milliseconds: (b[7] << 8 | b[8]) * 100),
          Uint8List.sublistView(b, 9));
    default:
      return null;
  }
}

// ── 地址与房间 ───────────────────────────────────────────────────────────

/// 局域网发现用的组播组与端口。
const String kMcastGroup = '239.42.42.42';
const int kDiscoveryPort = 47829;

/// 局域网直连监听的端口；被占用就往后试几个。
const int kMeshPort = 47830;
const int kMeshPortTries = 5;

/// 房间号：群组 ID 去掉空白、不分大小写后的摘要。用户爱写中文就写中文，服务器
/// 只看得到摘要。口令不参与，这样口令不一致的人也进得来同一个房间，才能提示
/// 「队友的口令和你不一样」，而不是两边都以为对方没上线。
String roomIdOf(String groupId) {
  final name = groupId.toLowerCase().replaceAll(RegExp(r'\s'), '');
  return sha256.convert(utf8.encode(name)).toString().substring(0, 20);
}

/// 把用户填的服务器地址变成 WebSocket 地址；认不出来返回 null。
///
/// 没写 http(s) 时按 https 处理（隧道和反向代理都是），只有内网 IP 例外——那里
/// 基本不会有证书。
Uri? relayUri(String input, String path, [Map<String, String>? query]) {
  var s = input.trim().replaceAll('：', ':');
  if (!s.contains('://')) {
    final local =
        RegExp(r'^(localhost|127\.|10\.|192\.168\.|172\.(1[6-9]|2\d|3[01])\.)');
    s = '${local.hasMatch(s) ? 'ws' : 'wss'}://$s';
  }
  final uri = Uri.tryParse(s);
  final scheme =
      const {'http': 'ws', 'https': 'wss', 'ws': 'ws', 'wss': 'wss'}[uri?.scheme];
  if (scheme == null || uri!.host.isEmpty || uri.host.contains(RegExp(r'[\s%]'))) {
    return null;
  }
  // 有人会把完整的接口地址粘进来。
  final prefix =
      uri.path.replaceFirst(RegExp(r'(/group/v\d+(/\w+)?)?/*$'), '');
  return Uri(
    scheme: scheme,
    userInfo: uri.userInfo,
    host: uri.host,
    port: uri.hasPort ? uri.port : null,
    path: '$prefix$path',
    queryParameters: query,
  );
}
