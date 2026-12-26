/// 一次组队会话里与「怎么连」无关的那一半：待发队列、去重、最新状态、队友名单、
/// 什么时候发位置。上层（聊天、对讲、地图、音乐、排行榜）只和 [GroupSession]
/// 打交道；中继与局域网两个 [SessionTransport] 只管连上、把帧送到对面。
///
/// 只依赖纯 Dart，弱网测试脚本不起 Flutter 也能跑真代码。
library;

import 'dart:async';
import 'dart:collection' show SplayTreeMap;
import 'dart:convert' show base64Encode;
import 'dart:math' as math;
import 'dart:typed_data';

import '../../core/geo_math.dart';
import '../../core/prefs.dart' show personOf;
import 'group_wire.dart';
import 'p2p_crypto.dart';

enum GroupPhase { off, connecting, online, stopped }

/// [note] 是说给用户听的一句话：连接中时是上次为什么没连上，停下时是为什么停。
typedef GroupStatus = ({GroupPhase phase, String? note});

/// 传输层：连上、断了重连、把帧送到对面。收到的东西原样交给 [GroupSession]。
abstract class SessionTransport {
  void start(GroupSession session);
  Future<void> stop();

  /// 进后台就省着点；回前台别等退避，马上重试。
  void setBackground(bool background);
}

/// 一条连着的通道。中继时对面是服务器，局域网时对面就是那位队友。
abstract class GroupLink {
  void send(Uint8List frame);
}

/// 队友的快照，给界面用。
class GroupPeer {
  const GroupPeer({
    required this.id,
    required this.name,
    required this.color,
    required this.online,
    this.fix,
    this.locked = false,
  });

  final String id, name;
  final int color;
  final bool online;

  /// 最后一次收到的位置；[GroupFix.time] 是他那边定位的时刻。
  final GroupFix? fix;

  /// 收到了他的东西却解不开——两边的口令不一样。
  final bool locked;
}

sealed class GroupEvent {}

/// 连接状态、名单、在线或位置变了，重新读 session 上的快照。
class GroupChanged extends GroupEvent {}

/// 队友走过的新点，从旧到新，每个点只出现一次。
class FixesArrived extends GroupEvent {
  FixesArrived(this.peer, this.fixes);
  final GroupPeer peer;
  final List<GroupFix> fixes;
}

/// 队友的歌或排行榜条目有了新的一份。
class StateArrived extends GroupEvent {
  StateArrived(this.peerId, this.key, this.data);
  final String peerId;
  final int key;
  final Uint8List data;
}

/// 收到一条完整的消息；[text] 与 [voice] 恰有一个。
class MessageArrived extends GroupEvent {
  MessageArrived(this.id, this.from, this.private, this.time,
      {this.text, this.voice, this.length = Duration.zero});
  final String id, from;
  final bool private;
  final DateTime time;
  final String? text;
  final Uint8List? voice;
  final Duration length;
}

/// 自己发的这条已经送出去了（服务器或至少一位队友确认收到）。
class MessageSent extends GroupEvent {
  MessageSent(this.id);
  final String id;
}

/// 到这里为止的消息都已经交给上层。存好之后记下它，下次启动从这里接着收。
class ResumePoint extends GroupEvent {
  ResumePoint(this.cursor);
  final String cursor;
}

/// 配给队友的颜色。自己不在里面，自己是界面主题色。
const _palette = <int>[
  0xFFEF5350, 0xFFAB47BC, 0xFF42A5F5, 0xFFFFA726, 0xFF66BB6A, //
  0xFFEC407A, 0xFF7E57C2, 0xFF26C6DA, 0xFFD4E157,
];

/// 按身份固定下来的颜色，这样同一个人在每台设备上基本都是同一种颜色。
int groupColorOf(String peerId) =>
    _palette[personOf(peerId).codeUnits.fold(0, (h, c) => (h * 31 + c) & 0xFFFFFF) %
        _palette.length];

/// 消息编号同时是聊天记录的 uuid：发的人 + 他的第几条。重启后收到重发的、自己
/// 两台设备互相同步过来的，都认得出是同一条。
String messageId(String peerId, int cid) => '$peerId#${cid.toRadixString(16)}';
int? _cidOf(String id) => int.tryParse(id.split('#').last, radix: 16);

const _mask32 = 0xFFFFFFFF;

/// 同一条通道上最多这么多条消息等确认。少一点，新的位置就能插在语音中间；
/// 断线时要重发的也少。
const _window = 4;
const _maxOutbox = 200;
const _outboxTtl = Duration(hours: 24);

/// 断线要这么久才一定会被发现（心跳 45 s，再等回应 45 s，留点余量）。断开前这段
/// 时间里发出去的东西，不知道对面收到没有。
const _doubt = Duration(seconds: 100);

const _movingEvery = Duration(seconds: 5);
const _stillEvery = Duration(minutes: 5);
const _movedMeters = 15.0;
const _keepFixes = Duration(minutes: 10);
const _maxTrail = 60;

const _foregroundRate = 2;
const _backgroundRate = 60;

/// 中继那一跳的名字；局域网时跳的名字是对面的身份。
const _relay = '';

/// 局域网里还没见过任何人时发的群消息：给第一个连上来的人。
const _anyone = '*';

class _Peer {
  _Peer(this.id);
  final String id;
  String name = '';
  int color = 0;
  bool online = false;
  bool locked = false;
  GroupFix? fix;
}

class _State {
  _State(this.version, this.plain, this.sealed);
  final int version;
  final Uint8List plain, sealed;
}

typedef _Given = ({int version, DateTime at});

class _Hop {
  _Hop(this.link, this.name);
  final GroupLink link;
  final String name;

  /// 发出去还没确认的消息。
  final inFlight = <int>{};

  /// 每种状态给过对面的是第几版、什么时候给的。
  final given = <int, _Given>{};

  /// 中继的席位表。
  final idOf = <int, String>{};
}

class _Out {
  _Out(this.cid, this.id, this.to, this.sealed, this.waiting, this.queuedAt);
  final int cid;

  /// 所属消息的编号（一段语音的各块共用一个）。
  final String id;
  final String? to;
  final Uint8List sealed;

  /// 还要等哪几跳确认。
  final Set<String> waiting;
  final DateTime queuedAt;
  bool acked = false;
}

class _Clip {
  _Clip(this.seq);

  /// 第一块在中继上的序号：没收全之前，续传的起点不能越过它。
  int seq;
  final parts = SplayTreeMap<int, Uint8List>();
}

class GroupSession {
  /// [direct]：局域网直连，每位队友一条通道。[resume]：上次记下的
  /// [ResumePoint]，只对同一个服务器的同一个房间有效。
  GroupSession({
    required this.selfId,
    required this.roomId,
    required P2PCrypto crypto,
    required this.direct,
    String? resume,
    DateTime Function() now = DateTime.now,
  })  : _crypto = crypto,
        _now = now {
    final m = RegExp(r'^(\d+)\.(\d+)$').firstMatch(resume ?? '');
    if (m != null) {
      _boot = int.parse(m[1]!);
      _msgSeq = int.parse(m[2]!);
    }
    // 以时间打底，重启后不会和以前用过的号撞上。
    _nextCid = _now().millisecondsSinceEpoch ~/ 16 & _mask32;
  }

  final String selfId, roomId;
  final bool direct;
  final P2PCrypto _crypto;
  final DateTime Function() _now;

  final _events = StreamController<GroupEvent>.broadcast();
  final _hops = <GroupLink, _Hop>{};
  final _peers = <String, _Peer>{};
  final _states = <int, _State>{};
  final _outbox = <_Out>[];
  late int _nextCid;
  bool _background = false;
  GroupStatus _status = (phase: GroupPhase.connecting, note: null);

  Stream<GroupEvent> get events => _events.stream;
  GroupStatus get status => _status;

  void _emit(GroupEvent e) {
    if (!_events.isClosed) _events.add(e);
  }

  void setStatus(GroupPhase phase, [String? note]) {
    if (_status == (phase: phase, note: note)) return;
    _status = (phase: phase, note: note);
    _emit(GroupChanged());
  }

  void dispose() {
    _positionTimer?.cancel();
    _events.close();
  }

  // ── 队友 ──────────────────────────────────────────────────────────────

  bool get _company => _peers.values.any((p) => p.online);

  /// 在线的在前，其余按名字。
  List<GroupPeer> get peers {
    final out = _peers.values.map(_snapshot).toList();
    return out
      ..sort((a, b) => a.online == b.online
          ? a.name.compareTo(b.name)
          : (a.online ? -1 : 1));
  }

  GroupPeer _snapshot(_Peer p) => GroupPeer(
        id: p.id,
        name: personOf(p.id) == personOf(selfId)
            ? '我的另一台设备'
            : p.name.isNotEmpty
            ? p.name
            : '队友 ${p.id.substring(0, math.min(4, p.id.length))}',
        color: p.color,
        online: p.online,
        fix: p.fix,
        locked: p.locked,
      );

  _Peer _peer(String id) => _peers.putIfAbsent(id, () {
        final p = _Peer(id);
        _recolor(p, groupColorOf(id));
        return p;
      });

  /// 想要的颜色被别人占了就往后挪一种，地图上才分得清谁是谁。同一个人的两台设备同色。
  void _recolor(_Peer p, int want) {
    final used = {
      for (final o in _peers.values)
        if (personOf(o.id) != personOf(p.id)) o.color
    };
    final from = _palette.indexOf(want);
    p.color = used.contains(want)
        ? [for (var i = 1; i < _palette.length; i++) _palette[(from + i) % _palette.length]]
            .firstWhere((c) => !used.contains(c), orElse: () => want)
        : want;
  }

  // ── 传输层交上来的事 ───────────────────────────────────────────────────

  int _boot = 0, _stateSeq = 0, _msgSeq = 0;

  /// 上一条中继连接给过服务器哪些状态、什么时候断的。
  Map<int, _Given> _lastGiven = {};
  DateTime _lostAt = DateTime.fromMillisecondsSinceEpoch(0);

  /// 重连时告诉中继从哪里接着给；第一次来是 null。
  String? get since => _boot == 0 ? null : '$_boot.$_stateSeq.$_msgSeq';

  /// 局域网握手：答 [to] 出的题 [nonce]，证明我们用的是同一个口令。没设口令时谁都
  /// 答得出来。
  Uint8List prove(Uint8List nonce, String to) =>
      _crypto.seal(Uint8List(0), _handshakeContext(nonce, selfId, to));

  /// [from] 答对了我们出的 [nonce] 没有。
  bool proven(Uint8List sealed, Uint8List nonce, String from) =>
      _crypto.open(sealed, _handshakeContext(nonce, from, selfId)) != null;

  static String _handshakeContext(Uint8List nonce, String from, String to) =>
      'h${base64Encode(nonce)}|$from|$to';

  /// 局域网：有人自称 [peerId]，口令却和我们的不一样。多半是真队友填错了，告诉用户；
  /// 真的那位正连着的话，就是别人冒充的，不理。
  void peerRefused(String peerId) {
    final peer = _peer(peerId);
    if (peer.online || peer.locked) return;
    peer.locked = true;
    _emit(GroupChanged());
  }

  /// 局域网：和 [peerId] 连上了，已经确认是他。
  void peerUp(GroupLink link, String peerId) {
    final hop = _hops[link] = _Hop(link, peerId);
    _peer(peerId)
      ..online = true
      ..locked = false;
    for (final m in _outbox) {
      if (m.waiting.remove(_anyone)) m.waiting.add(peerId);
    }
    _onCompany(hop);
  }

  void linkClosed(GroupLink link) {
    final hop = _hops.remove(link);
    if (hop == null) return;
    if (direct) {
      _peers[hop.name]?.online = _hops.values.any((h) => h.name == hop.name);
    } else {
      _lastGiven = hop.given;
      _lostAt = _now();
      for (final p in _peers.values) {
        p.online = false;
      }
    }
    // 下一帧位置要把没把握送到的那一段也带上。
    _frames.removeWhere((f) => _now().difference(f.at) < _doubt);
    _emit(GroupChanged());
  }

  /// 坏的、不认识的帧直接忽略：对方可能是更新的版本。
  void receive(GroupLink link, Uint8List bytes) {
    final frame = decodeFrame(bytes);
    final hop = _hops[link];
    switch (frame) {
      case WelcomeFrame():
        _onWelcome(link, frame);
      case PeerFrame(:final peer) when hop != null:
        final came = peer.online && !(_peers[peer.id]?.online ?? false);
        _seat(hop, peer);
        if (came) {
          _onCompany(hop);
        } else {
          _emit(GroupChanged());
        }
      case StatesFrame() when hop != null:
        for (final s in frame.states) {
          _onState(hop.idOf[s.slot], s.key, s.payload);
        }
        _stateSeq = frame.seq;
      case RelayedMsg() when hop != null:
        _msgSeq = frame.seq;
        _onMessage(hop.idOf[frame.from], frame.cid, frame.payload);
        _markResume();
      case AckFrame(:final cid) when hop != null:
        _onAck(hop, cid);
      case DirectState() when hop != null && direct:
        _onState(hop.name, frame.key, frame.payload);
      case DirectMsg() when hop != null && direct:
        _onMessage(hop.name, frame.cid, frame.payload);
        link.send(ackFrame(frame.cid));
      default:
        break;
    }
  }

  void _onWelcome(GroupLink link, WelcomeFrame w) {
    final hop = _Hop(link, _relay);
    if (w.boot == _boot) {
      // 服务器还记得我们，有把握送到了的状态不用再发一遍。
      for (final MapEntry(:key, value: g) in _lastGiven.entries) {
        if (_lostAt.difference(g.at) > _doubt) hop.given[key] = g;
      }
    } else {
      // 换了一套序号，收了一半的语音不知道对应哪里，续传只好从头算。
      for (final c in _clips.values) {
        c.seq = 1;
      }
    }
    _boot = w.boot;
    _stateSeq = w.stateSeq;
    _msgSeq = w.msgSeq;
    _hops
      ..clear()
      ..[link] = hop;
    for (final p in _peers.values) {
      p.online = false;
    }
    for (final p in w.peers) {
      _seat(hop, p);
    }
    if (_background) link.send(rateFrame(_backgroundRate));
    setStatus(GroupPhase.online);
    _markResume();
    _onCompany(hop);
  }

  void _seat(_Hop hop, WirePeer p) {
    hop.idOf.removeWhere((slot, id) => slot != p.slot && id == p.id);
    final before = hop.idOf[p.slot];
    // 席位让给了别人，原来那位早就离开了。
    if (before != null && before != p.id) _peers.remove(before);
    hop.idOf[p.slot] = p.id;
    _peer(p.id).online = p.online;
  }

  /// 通道刚通、或者有人来了：把欠着没发的都发出去。
  void _onCompany(_Hop hop) {
    _positionDue(now: true);
    _flushStates(hop);
    _pump(hop);
    _emit(GroupChanged());
  }

  // ── 状态 ──────────────────────────────────────────────────────────────

  static String _stateContext(int key, String from) => 's$key|$from';
  static String _messageContext(int cid, String from) => 'm$cid|$from';

  /// 发布自己的一份状态，盖掉上一份；内容没变就什么也不发。
  void publish(int key, Uint8List plain) {
    final old = _states[key];
    if (old != null && _same(old.plain, plain)) return;
    _states[key] = _State((old?.version ?? 0) + 1, plain,
        _crypto.seal(plain, _stateContext(key, selfId)));
    _hops.values.forEach(_flushStates);
  }

  void _flushStates(_Hop hop) {
    for (final MapEntry(:key, value: st) in _states.entries) {
      if (hop.given[key]?.version == st.version) continue;
      // 没有别人在，除了名字都先留着，等有人来了再发。
      if (key != StateKey.profile && !_company) continue;
      hop.link.send(stateFrame(key, st.sealed));
      hop.given[key] = (version: st.version, at: _now());
    }
  }

  void _onState(String? from, int key, Uint8List sealed) {
    if (from == null) return;
    final peer = _peer(from);
    final plain = _crypto.open(sealed, _stateContext(key, from));
    // 只看资料：它每次连上都会重发。别的状态和消息可能是他换口令之前留在服务器
    // 上的，解不开不说明现在两边口令不一样。
    if (key == StateKey.profile && peer.locked != (plain == null)) {
      peer.locked = plain == null;
      _emit(GroupChanged());
    }
    if (plain == null) return;
    switch (key) {
      case StateKey.profile:
        final p = decodeProfile(plain);
        if (p == null) return;
        peer.name = p.name;
        if (_palette.contains(p.color)) _recolor(peer, p.color);
        _emit(GroupChanged());
      case StateKey.position:
        _onPosition(peer, plain);
      default:
        _emit(StateArrived(from, key, plain));
    }
  }

  // ── 位置 ──────────────────────────────────────────────────────────────

  /// 自己最近走过的点，从旧到新。
  final _fixes = <GroupFix>[];

  /// 最近发出去的位置帧：什么时候发的、发到了哪个点。
  final _frames = <({DateTime at, GroupFix fix})>[];
  Timer? _positionTimer;

  /// 自己的一个新定位点。发不发、什么时候发由这里决定，调用方来一个给一个。
  void addFix(GroupFix fix) {
    if (!fix.lat.isFinite || !fix.lng.isFinite) return;
    if (_fixes.isNotEmpty && fix.sec <= _fixes.last.sec) {
      if (_fixes.last.sec - fix.sec < 60) return;
      // 时钟被往回拨过，之前的点没法再比先后。
      _fixes.clear();
      _frames.clear();
    }
    _fixes.add(fix);
    final oldest = fix.sec - _keepFixes.inSeconds;
    if (_fixes.first.sec < oldest) _fixes.removeWhere((f) => f.sec < oldest);
    _positionDue();
  }

  /// 到点就发，没到点就定个闹钟。[now]：有人刚来，不等。
  void _positionDue({bool now = false}) {
    _positionTimer?.cancel();
    if (_fixes.isEmpty || !_company) return;
    final fix = _fixes.last;
    final last = _frames.lastOrNull;
    if (last != null) {
      if (fix.sec <= last.fix.sec) return; // 没有更新的位置可说
      final moved =
          haversineMeters(last.fix.lat, last.fix.lng, fix.lat, fix.lng) >=
              _movedMeters;
      final wait = (moved ? _movingEvery : _stillEvery) - _now().difference(last.at);
      if (!now && wait > Duration.zero) {
        _positionTimer = Timer(wait, _positionDue);
        return;
      }
    }
    // 从倒数第三帧那里开始带，丢一两帧轨迹也不断；点太多就均匀地稀一稀。
    final from = _frames.isEmpty ? 0 : _frames[math.max(0, _frames.length - 3)].fix.sec;
    final span = fix.sec - math.max(from, _fixes.first.sec);
    final step = math.max(2, (span / _maxTrail).ceil());
    final trail = [fix];
    for (final f in _fixes.reversed) {
      if (f.sec < from) break;
      if (trail.last.sec - f.sec >= step) trail.add(f);
    }
    _frames.add((at: _now(), fix: fix));
    if (_frames.length > 32) _frames.removeAt(0);
    publish(StateKey.position, encodePosition(trail));
  }

  void _onPosition(_Peer peer, Uint8List plain) {
    final fixes = decodePosition(plain);
    if (fixes == null) return;
    var known = peer.fix?.sec ?? 0;
    // 比已知的早一大截，是他的时钟校准过了，从头算。
    if (known - fixes.first.sec > 60) known = 0;
    if (fixes.first.sec <= known) return;
    peer.fix = fixes.first;
    _emit(FixesArrived(_snapshot(peer),
        [for (final f in fixes.reversed) if (f.sec > known) f]));
    _emit(GroupChanged());
  }

  /// 退到后台时别人的位置一分钟才要一次；自己的照发，队友还要看到我。
  void setBackground(bool background) {
    if (_background == background) return;
    _background = background;
    if (direct) return;
    for (final hop in _hops.values) {
      hop.link.send(rateFrame(background ? _backgroundRate : _foregroundRate));
    }
  }

  // ── 发消息 ─────────────────────────────────────────────────────────────

  /// 还没有任何人确认收到的消息。
  Set<String> get pending =>
      {for (final m in _outbox) if (!m.acked) m.id};

  /// 排队发出，断线期间也收下，连上自动补。返回消息编号；积压太多收不下时返回
  /// null。[resend] 是上次没发完的那条的编号：沿用原来的号，对方收过的话会认出来。
  String? sendText(String text, {String? to, DateTime? time, String? resend}) =>
      _enqueue([encodeText(text, private: to != null, time: time ?? _now())], to, resend);

  String? sendVoice(Uint8List audio, Duration length,
          {String? to, DateTime? time, String? resend}) =>
      _enqueue(
          encodeVoice(audio, private: to != null, time: time ?? _now(), length: length),
          to,
          resend);

  String? _enqueue(List<Uint8List> bodies, String? to, String? resend) {
    final now = _now();
    _outbox.removeWhere((m) => now.difference(m.queuedAt) > _outboxTtl);
    // 只差不在场的人没收到的，不该挡住新消息。
    while (_outbox.length + bodies.length > _maxOutbox) {
      final i = _outbox.indexWhere((m) => m.acked);
      if (i < 0) return null;
      _outbox.removeAt(i);
    }
    final first = resend == null ? _nextCid : _cidOf(resend) ?? _nextCid;
    if (first == _nextCid) _nextCid = (_nextCid + bodies.length) & _mask32;
    final id = messageId(selfId, first);
    final waiting = !direct
        ? {_relay}
        : to != null
            ? {to}
            : _peers.isEmpty
                ? {_anyone}
                : _peers.keys.toSet();
    for (final (i, body) in bodies.indexed) {
      final cid = (first + i) & _mask32;
      _outbox.add(_Out(cid, id, to,
          _crypto.seal(body, _messageContext(cid, selfId)), {...waiting}, now));
    }
    _hops.values.toList().forEach(_pump);
    return id;
  }

  /// 按顺序往这条通道上补到 [_window] 条在途。
  void _pump(_Hop hop) {
    for (final m in _outbox) {
      if (hop.inFlight.length >= _window) return;
      if (!m.waiting.contains(hop.name) || hop.inFlight.contains(m.cid)) continue;
      var slot = kToAll;
      if (!direct && m.to != null) {
        final seat = hop.idOf.entries.where((e) => e.value == m.to).firstOrNull;
        if (seat == null) continue; // 收件人还没在这个房间露过面，等他来
        slot = seat.key;
      }
      hop.inFlight.add(m.cid);
      hop.link.send(msgFrame(slot, m.cid, m.sealed));
    }
  }

  void _onAck(_Hop hop, int cid) {
    hop.inFlight.remove(cid);
    final m = _outbox.where((m) => m.cid == cid).firstOrNull;
    if (m != null) {
      final first = !m.acked;
      m
        ..acked = true
        ..waiting.remove(hop.name);
      if (m.waiting.isEmpty) _outbox.remove(m);
      if (first && !pending.contains(m.id)) _emit(MessageSent(m.id));
    }
    _pump(hop);
  }

  // ── 收消息 ─────────────────────────────────────────────────────────────

  /// 收过的消息，挡住重发。
  final _seen = <(String, int)>{};
  final _clips = <(String, int), _Clip>{};
  String? _resume;

  void _onMessage(String? from, int cid, Uint8List sealed) {
    if (from == null || !_seen.add((from, cid))) return;
    if (_seen.length > 4096) _seen.remove(_seen.first);
    final plain = _crypto.open(sealed, _messageContext(cid, from));
    if (plain == null) return;
    switch (decodeBody(plain)) {
      case TextBody(:final private, :final time, :final text):
        _emit(MessageArrived(messageId(from, cid), from, private, _sane(time),
            text: text));
      case final VoiceBody v:
        _onVoice(from, (cid - v.index) & _mask32, v);
      case null:
        break;
    }
  }

  void _onVoice(String from, int first, VoiceBody v) {
    final clip = _clips.putIfAbsent((from, first), () => _Clip(_msgSeq));
    clip.parts[v.index] = v.data;
    if (clip.parts.length < v.total) {
      // 说到一半再也没回来的，别一直占着地方。
      if (_clips.length > 16) _clips.remove(_clips.keys.first);
      return;
    }
    _clips.remove((from, first));
    final audio = BytesBuilder(copy: false);
    clip.parts.values.forEach(audio.add);
    _emit(MessageArrived(messageId(from, first), from, v.private, _sane(v.time),
        voice: audio.takeBytes(), length: v.length));
  }

  /// 环里最多留一天，超出这个范围只能是对方的时钟不准，用收到的时刻。
  DateTime _sane(DateTime t) {
    final now = _now();
    return t.isAfter(now) || now.difference(t) > const Duration(hours: 25) ? now : t;
  }

  void _markResume() {
    final done = _clips.values.fold(_msgSeq, (s, c) => math.min(s, c.seq - 1));
    final cursor = '$_boot.$done';
    if (cursor == _resume) return;
    _resume = cursor;
    _emit(ResumePoint(cursor));
  }
}

bool _same(Uint8List a, Uint8List b) {
  if (a.length != b.length) return false;
  for (var i = 0; i < a.length; i++) {
    if (a[i] != b[i]) return false;
  }
  return true;
}
