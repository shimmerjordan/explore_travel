import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:drift/drift.dart' show Value;
import 'package:flutter/foundation.dart' show debugPrint, kIsWeb;
import 'package:flutter/widgets.dart'
    show AppLifecycleState, WidgetsBinding, WidgetsBindingObserver;
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../app/providers.dart';
import '../../app/recording_controller.dart' show recordingActiveProvider;
import '../../core/prefs.dart';
import '../../data/db/database.dart';
import '../../models/models.dart' show GroupTransport;
import 'group_chat.dart';
import 'group_music.dart';
import 'group_session.dart';
import 'group_voice.dart';
import 'group_wire.dart';
import 'lan_transport.dart';
import 'p2p_crypto.dart';
import 'relay_transport.dart';

const GroupStatus kGroupOff = (phase: GroupPhase.off, note: null);

/// 组队开着没有、连上没有、为什么没连上。
final groupStatusProvider = StateProvider<GroupStatus>((_) => kGroupOff);

/// 这次组队见过的队友，含已经离开的。
final groupPeersProvider = StateProvider<List<GroupPeer>>((_) => const []);

/// 每位队友走过的点 `[纬度, 经度, 毫秒时刻]`，从旧到新。
final groupTrailsProvider =
    StateProvider<Map<String, List<List<double>>>>((_) => const {});

/// 自己发的消息里还没送到的：true 是正在发，false 是已经不会自动再发了。
final groupUnsentProvider = StateProvider<Map<String, bool>>((_) => const {});

/// 有新消息还没看的会话。
final groupUnreadProvider = StateProvider<Set<String>>((_) => const {});

final groupChatProvider = Provider((ref) => GroupChat(ref.watch(dbProvider)));

final pttProvider = StateNotifierProvider<PttController, PttPhase>((ref) =>
    PttController((audio, length, to) =>
        ref.read(groupLifecycleProvider).sendVoice(audio, length, to: to)));

final voicePlayerProvider =
    StateNotifierProvider<VoicePlayer, String?>((_) => VoicePlayer());

final groupLifecycleProvider = Provider<GroupLifecycle>((ref) {
  final c = GroupLifecycle(ref);
  ref.onDispose(c.dispose);
  return c;
});

/// 决定要不要重新连的全部设置。昵称、颜色、迷雾……改什么都不断线。
typedef _Config = ({
  GroupTransport via,
  String server,
  String token,
  String group,
  String passphrase,
  String self,
});

_Config? _configOf(AppSettings s) {
  final group = (s.groupId ?? '').trim();
  final self = s.selfPeerId ?? '';
  if (kIsWeb || !s.groupAutoConnect || group.isEmpty || self.isEmpty) return null;
  final relay = s.groupTransport == GroupTransport.relay ? s.relayServer : null;
  return (
    via: s.groupTransport,
    server: relay?.url ?? '',
    token: relay?.token ?? '',
    group: group,
    passphrase: s.p2pPassphrase ?? '',
    self: self,
  );
}

/// 照设置把组队开起来、关掉，把收到的东西分给地图、聊天、语音、歌曲和排行榜。
/// 跟着应用走，不属于哪个页面。
class GroupLifecycle with WidgetsBindingObserver {
  GroupLifecycle(this.ref) {
    WidgetsBinding.instance.addObserver(this);
    ref.listen(settingsProvider, (prev, next) {
      if (prev == null || _configOf(prev) != _configOf(next)) reconcile();
      if (prev?.displayName != next.displayName) {
        // 昵称是一个字一个字改的，等手停下来再告诉大家。
        _rename?.cancel();
        _rename = Timer(const Duration(seconds: 2), _publishProfile);
      }
      if (prev?.groupBroadcastMusic != next.groupBroadcastMusic) _music.share();
      if (prev?.groupFollowMusic != next.groupFollowMusic) _music.follow();
    });
    ref.listen(pttProvider, (_, phase) {
      unawaited(ref.read(voicePlayerProvider.notifier).hold(phase != PttPhase.idle));
    });
    // 没在记录、只是开着地图时，地图上自己的位置也告诉队友。记录时由记录那边给，
    // 点更密，也滤掉了跳点。
    ref.listen(currentDisplayPositionProvider, (_, pos) {
      if (pos != null && !ref.read(recordingActiveProvider)) {
        addFix(GroupFix(time: DateTime.now(), lat: pos.lat, lng: pos.lng));
      }
    });
    reconcile();
  }

  final Ref ref;
  late final AppDb _db = ref.read(dbProvider);
  late final GroupChat _chat = ref.read(groupChatProvider);
  late final GroupMusic _music = ref.read(groupMusicProvider);

  _Config? _config;
  GroupSession? _session;
  SessionTransport? _transport;
  StreamSubscription<GroupEvent>? _sub;
  Timer? _rename;
  bool _background = false;
  bool _disposed = false;

  // ── 启停 ──────────────────────────────────────────────────────────────

  Future<void> _queue = Future.value();

  /// 对齐到设置里写的样子。开和关都排在这一条队伍里，后来的等前面的做完；真正动手
  /// 时看的是那一刻的设置，连着改几次也只会落到最后一次上。停在「出错」时再调一次
  /// 就是重新连。
  Future<void> reconcile() => _queue = _queue.then((_) async {
        if (_disposed) return;
        final want = _configOf(ref.read(settingsProvider));
        final stuck = ref.read(groupStatusProvider).phase == GroupPhase.stopped;
        if (want == _config && !stuck) return;
        _setStatus(want == null
            ? kGroupOff
            : (phase: GroupPhase.connecting, note: null));
        await _stop();
        if (want != null && !_disposed) await _start(want);
      }).catchError((Object e, StackTrace st) {
        debugPrint('[组队] 启动失败: $e\n$st');
        _setStatus((phase: GroupPhase.stopped, note: '组队没能启动，请再连一次'));
      });

  Future<void> _start(_Config c) async {
    _config = c;
    final key = await _keyOf(c.passphrase);
    final room = roomIdOf(c.group);
    final lan = c.via == GroupTransport.lan;
    final place = '${c.server}|$room';
    final session = GroupSession(
      // 手机和车机恢复了同一份备份，`selfPeerId` 就是同一个；中继看到同一个编号会踢掉先来的，
      // 两台轮流把对方挤下线。所以对外再带上这台设备自己的编号。
      selfId: '${c.self}~${(await _db.deviceTag()).toRadixString(16)}',
      roomId: room,
      crypto: P2PCrypto(key),
      direct: lan,
      resume: lan ? null : await _resumeAt(place),
    );
    final transport = lan
        ? LanTransport(hosts: await _hosts())
        : RelayTransport(c.server, c.token);
    _session = session;
    _transport = transport;
    _sub = session.events.listen((e) => _onEvent(e, place));
    _publishProfile();
    try {
      await _requeue(session, room);
    } catch (e) {
      debugPrint('[组队] 上次没发完的补不上: $e');
    }
    ref.read(leaderboardSyncProvider).attach(session);
    _music.attach(session);
    session.setBackground(_background);
    transport
      ..setBackground(_background)
      ..start(session);
    _refresh();
    unawaited(_chat.prune().catchError((Object e) => debugPrint('[组队] $e')));
  }

  Future<void> _stop() async {
    final session = _session;
    _config = null;
    _session = null;
    if (session == null) return;
    unawaited(ref.read(pttProvider.notifier).release());
    _music.detach();
    ref.read(leaderboardSyncProvider).detach();
    await _transport?.stop();
    _transport = null;
    await _sub?.cancel();
    session.dispose();
    await _storing; // 已经收到的先存完
    if (_disposed) return;
    ref.read(groupPeersProvider.notifier).state = const [];
    ref.read(groupTrailsProvider.notifier).state = const {};
    _showUnsent();
  }

  bool _isMe(String peerId) =>
      personOf(peerId) == ref.read(settingsProvider).selfPeerId;

  /// 口令没变就不用再算一遍钥匙。
  Future<List<int>?> _keyOf(String passphrase) async {
    if (passphrase.isEmpty) return null;
    if (_key?.passphrase != passphrase) {
      _key = (
        passphrase: passphrase,
        key: await P2PCrypto.deriveKey(passphrase)
      );
    }
    return _key!.key;
  }

  ({String passphrase, List<int> key})? _key;

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    final background = switch (state) {
      AppLifecycleState.resumed => false,
      // 来电、下拉通知栏、分屏时点了另一边，都只是暂时没有焦点。
      AppLifecycleState.inactive => _background,
      _ => true,
    };
    if (background == _background) return;
    _background = background;
    if (background) unawaited(ref.read(pttProvider.notifier).release());
    _session?.setBackground(background);
    _transport?.setBackground(background);
  }

  void dispose() {
    _disposed = true;
    WidgetsBinding.instance.removeObserver(this);
    _rename?.cancel();
    _sub?.cancel();
    unawaited(_transport?.stop());
    _session?.dispose();
  }

  // ── 收到的东西 ─────────────────────────────────────────────────────────

  Future<void> _storing = Future.value();

  void _onEvent(GroupEvent e, String place) {
    switch (e) {
      case GroupChanged():
        _refresh();
        _music.follow();
      case FixesArrived(:final peer, :final fixes):
        _addTrail(peer, fixes);
      case StateArrived(:final peerId, :final key, :final data):
        if (key == StateKey.song) _music.onState(peerId, data);
        if (key == StateKey.leaderboard) {
          unawaited(ref.read(leaderboardSyncProvider).onState(data));
        }
      case MessageSent(:final id):
        _unsent.remove(id);
        _showUnsent();
        _store(_saveUnsent);
      case MessageArrived():
        _store(() => _onMessage(e));
      case ResumePoint(:final cursor):
        // 排在消息后面存：先断电的话，这条消息下次还会再来，不会丢。
        _store(() => _db.writeMeta(_resumeKey, '$place|$cursor'));
    }
  }

  void _store(Future<void> Function() job) {
    _storing = _storing.then((_) => job()).catchError((Object e, StackTrace st) {
      debugPrint('[组队] 没存进去: $e\n$st');
    });
  }

  static const _resumeKey = 'group_resume';

  /// 上次在这个服务器的这个房间收到了哪里。
  Future<String?> _resumeAt(String place) async {
    final saved = await _db.readMeta(_resumeKey);
    return saved != null && saved.startsWith('$place|')
        ? saved.substring(place.length + 1)
        : null;
  }

  void _setStatus(GroupStatus s) {
    if (!_disposed) ref.read(groupStatusProvider.notifier).state = s;
  }

  void _refresh() {
    final s = _session;
    if (s == null || _disposed) return;
    _setStatus(s.status);
    ref.read(groupPeersProvider.notifier).state = s.peers;
  }

  Future<void> _onMessage(MessageArrived m) async {
    final settings = ref.read(settingsProvider);
    final peerId = m.private ? m.from : kGroupChat;
    final voice = m.voice;
    final content =
        voice == null ? m.text! : await _chat.keepVoice(m.id, voice, m.length);
    final fresh = await _chat.save(
      id: m.id,
      peerId: peerId,
      author: settings.peerName(m.from) ?? _nameOf(m.from),
      time: m.time,
      mine: _isMe(m.from),
      content: content,
    );
    // 自己在另一台设备上说的，不用再提醒自己，更不能在车里又放一遍。
    if (!fresh || _disposed || _isMe(m.from)) return;
    ref.read(groupUnreadProvider.notifier).update((s) => {...s, peerId});
    // 断线很久才补收到的语音只进聊天记录，一口气放出来没有意义。
    final file = GroupChat.voiceOf(content)?.file;
    if (file != null &&
        DateTime.now().difference(m.time) < const Duration(minutes: 10)) {
      final f = await _chat.voiceFile(file);
      if (f != null) ref.read(voicePlayerProvider.notifier).enqueue(f.path);
    }
  }

  String _nameOf(String peerId) =>
      ref
          .read(groupPeersProvider)
          .where((p) => p.id == peerId)
          .firstOrNull
          ?.name ??
      '队友';

  static const _maxTrail = 600;
  final _kept = <String, DateTime>{};

  void _addTrail(GroupPeer peer, List<GroupFix> fixes) {
    ref.read(groupTrailsProvider.notifier).update((all) {
      final line = [
        // 时间倒退说明他的钟校准过，之前的点接不上了。
        if (all[peer.id] case final old?
            when old.last[2] < fixes.first.time.millisecondsSinceEpoch)
          ...old,
        for (final f in fixes)
          [f.lat, f.lng, f.time.millisecondsSinceEpoch.toDouble()],
      ];
      return {
        ...all,
        peer.id: line.length > _maxTrail ? line.sublist(line.length - _maxTrail) : line,
      };
    });
    // 自己另一台设备走过的，云同步会带过来，不当队友的存。
    if (_isMe(peer.id)) return;
    // 回放要用，存一份稀一点的。
    final rows = <PeerLocationsCompanion>[];
    for (final f in fixes) {
      final last = _kept[peer.id];
      if (last != null && f.time.difference(last).abs() < const Duration(seconds: 5)) {
        continue;
      }
      _kept[peer.id] = f.time;
      rows.add(PeerLocationsCompanion.insert(
        peerId: peer.id,
        peerName: Value(peer.name),
        lat: f.lat,
        lng: f.lng,
        time: f.time.isAfter(DateTime.now()) ? DateTime.now() : f.time,
      ));
    }
    if (rows.isNotEmpty) {
      _store(() => _db.batch((b) => b.insertAll(_db.peerLocations, rows)));
    }
  }

  // ── 发出去的东西 ───────────────────────────────────────────────────────

  void _publishProfile() {
    final s = ref.read(settingsProvider);
    // 同一个人的手机和车机在队里是两行，得分得出来。
    final name = ref.read(deviceProvider).isCar
        ? '${s.displayName}（车机）'
        : s.displayName;
    _session?.publish(StateKey.profile,
        encodeProfile((name: name, color: groupColorOf(s.selfPeerId ?? ''))));
  }

  /// 自己走到的一个新位置。发不发、多久发一次由会话决定。
  void addFix(GroupFix fix) => _session?.addFix(fix);

  /// [to] 为空是说给全队。没连上时先排着，连上自动发。
  Future<void> sendText(String text, {String? to}) async {
    for (final part in splitText(text)) {
      await _send(
          to, (s, time) => s.sendText(part, to: to, time: time), (_) async => part);
    }
  }

  Future<void> sendVoice(Uint8List audio, Duration length, {String? to}) => _send(
      to,
      (s, time) => s.sendVoice(audio, length, to: to, time: time),
      (id) => _chat.keepVoice(id, audio, length));

  /// 先排上队，再按拿到的编号写进聊天记录。
  Future<void> _send(String? to, String? Function(GroupSession, DateTime) enqueue,
      Future<String> Function(String id) content) async {
    final session = _session;
    if (session == null) throw StateError('组队没有开启');
    final now = DateTime.now();
    final id = enqueue(session, now);
    if (id == null) throw StateError('没发出去的消息太多了，等网络恢复再说');
    _unsent[id] = session.roomId;
    _showUnsent();
    await _chat.save(
      id: id,
      peerId: to ?? kGroupChat,
      author: ref.read(settingsProvider).displayName,
      time: now,
      mine: true,
      content: await content(id),
    );
    _store(_saveUnsent);
  }

  // ── 还没送到的 ─────────────────────────────────────────────────────────

  /// 消息编号 → 发到哪个房间。存在库里，应用被杀掉、车机断电之后还能接着发。
  final _unsent = <String, String>{};
  static const _unsentKey = 'group_unsent';

  Future<void> _saveUnsent() =>
      _db.writeMeta(_unsentKey, _unsent.isEmpty ? null : jsonEncode(_unsent));

  void _showUnsent() {
    if (_disposed) return;
    final sending = _session?.pending ?? const <String>{};
    ref.read(groupUnsentProvider.notifier).state = {
      for (final id in _unsent.keys) id: sending.contains(id)
    };
  }

  /// 把上次没送到的重新排上队。
  Future<void> _requeue(GroupSession session, String room) async {
    final saved = await _db.readMeta(_unsentKey);
    if (saved != null) {
      _unsent.addAll((jsonDecode(saved) as Map).cast<String, String>());
    }
    final rows = <ChatMessage>[];
    for (final MapEntry(key: id, value: where) in _unsent.entries.toList()) {
      final m = await _chat.find(id);
      if (m == null) {
        _unsent.remove(id); // 聊天记录清空过
      } else if (where == room) {
        rows.add(m);
      }
    }
    rows.sort((a, b) => a.id.compareTo(b.id));
    for (final m in rows) {
      // 隔了一天的话再突然冒出来没有意义，留在那儿由用户决定要不要重发。
      if (DateTime.now().difference(m.time) < const Duration(hours: 24)) {
        await _resend(session, m);
      }
    }
    _showUnsent();
  }

  /// 用原来的编号再发一次，对方收过的话会认出来。
  Future<void> _resend(GroupSession session, ChatMessage m) async {
    final to = m.peerId == kGroupChat ? null : m.peerId;
    final voice = GroupChat.voiceOf(m.content);
    if (voice == null) {
      session.sendText(m.content, to: to, time: m.time, resend: m.uuid);
      return;
    }
    final file = await _chat.voiceFile(voice.file);
    if (file == null) return;
    session.sendVoice(await file.readAsBytes(), Duration(seconds: voice.seconds),
        to: to, time: m.time, resend: m.uuid);
  }

  /// 用户点了「没发出去」。
  Future<void> resend(ChatMessage m) async {
    final session = _session;
    if (session == null) throw StateError('组队没有开启');
    await _resend(session, m);
    _unsent[m.uuid] = session.roomId;
    _showUnsent();
    _store(_saveUnsent);
  }

  // ── 局域网 ─────────────────────────────────────────────────────────────

  static const _hostsKey = 'group_hosts';

  Future<List<String>> _hosts() async {
    final saved = await _db.readMeta(_hostsKey);
    return saved == null ? const [] : saved.split('\n');
  }

  LanTransport? get _lan => switch (_transport) {
        final LanTransport t => t,
        _ => null,
      };

  List<String> get lanIps => _lan?.localIps ?? const [];

  /// 连用户填的地址，连上了就记住，下次一开始先试它。
  Future<({bool ok, String text})> addHost(String input) async {
    final lan = _lan;
    if (lan == null) return (ok: false, text: '先点「连接」，再加队友');
    final r = await lan.connectTo(input);
    if (r.ok) {
      final host = input.trim();
      final others = (await _hosts()).where((h) => h != host).take(7);
      await _db.writeMeta(_hostsKey, [host, ...others].join('\n'));
    }
    return r;
  }

  Future<void> scanLan() async => _lan?.scanNow();

  /// 「测试连接」：按填的内容把真正会走的路走一遍，不影响正在用的连接。
  Future<({bool ok, String text})> test({
    required GroupTransport via,
    required String group,
    required String server,
    required String token,
  }) async =>
      via == GroupTransport.relay
          ? testRelay(server, token)
          : testLan(roomIdOf(group), await _hosts());
}

/// 一条消息最多八千来字节，长文章拆成几条，不从一个字中间切开。
List<String> splitText(String text) {
  final out = <String>[];
  final piece = StringBuffer();
  var bytes = 0;
  for (final r in text.runes) {
    final n = r < 0x80 ? 1 : r < 0x800 ? 2 : r < 0x10000 ? 3 : 4;
    if (bytes + n > kMaxChunk) {
      out.add(piece.toString());
      piece.clear();
      bytes = 0;
    }
    piece.writeCharCode(r);
    bytes += n;
  }
  if (piece.isNotEmpty) out.add(piece.toString());
  return out;
}
