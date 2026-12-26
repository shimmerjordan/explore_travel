import 'dart:async';
import 'dart:convert';

import 'package:flutter/foundation.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:just_audio/just_audio.dart';

import '../../app/providers.dart';
import '../device/sound_focus.dart';
import '../music/music_service.dart';
import 'group_session.dart';
import 'group_wire.dart';

/// 队友正在放的一首歌。只在换歌、暂停、拖动时发一次，听的人按起点时刻自己算现在
/// 该放到哪儿。
@immutable
class SharedSong {
  const SharedSong(this.track, this.url, {required this.playing, required this.at});

  final MusicTrack track;
  final String url;
  final bool playing;

  /// 在放时是这首歌从头放起的那个时刻；暂停时是停在第几毫秒。
  final int at;

  Uint8List encode() => utf8.encode(jsonEncode({
        'source': track.source,
        'id': track.id,
        'name': track.name,
        'artist': track.artist,
        'url': url,
        'playing': playing,
        'at': at,
      }));

  /// 什么也没放时发的是空内容，读出来是 null；坏内容也当没放。
  static SharedSong? decode(Uint8List data) {
    try {
      final j = jsonDecode(utf8.decode(data)) as Map<String, dynamic>;
      final url = j['url'] as String;
      if (!url.startsWith('http')) return null;
      return SharedSong(MusicTrack.fromJson(j, j['source'] as String), url,
          playing: j['playing'] as bool, at: j['at'] as int);
    } catch (_) {
      return null;
    }
  }

  /// 现在该放到哪儿。两台设备的钟差一点，算出来比开头还早就从头放。
  Duration positionAt(DateTime now) => Duration(
      milliseconds: playing
          ? (now.millisecondsSinceEpoch - at).clamp(0, 1 << 31)
          : at);

  /// 起点每次算出来都差几毫秒，差得多才是拖动过、或者卡顿过，值得再说一次。
  bool sameAs(SharedSong o) =>
      url == o.url && playing == o.playing && (at - o.at).abs() < 1000;
}

/// 把自己放的歌告诉队友，或者跟着队友放。
class GroupMusic {
  GroupMusic(this.ref, {AudioPlayer Function() player = AudioPlayer.new})
      : _makePlayer = player {
    _focus.addListener(_lend);
    ref.listen(musicServiceProvider, (_, music) {
      _music = music;
      _own?.cancel();
      _own = music.changes.listen((_) {
        share();
        follow();
      });
    }, fireImmediately: true);
  }

  final Ref ref;
  final AudioPlayer Function() _makePlayer;
  late MusicService _music;
  StreamSubscription<void>? _own;
  GroupSession? _session;

  final _focus = SoundFocus.shared;
  bool _lent = false;
  Timer? _back;

  /// 对讲、念话借走声音的那一会儿，歌会停下、过后自己接着放。这不是谁按了暂停：不告诉队友，
  /// 也不趁这时放起队友的歌。
  void _lend() {
    _back?.cancel();
    if (_focus.busy) {
      _lent = true;
    } else if (_lent) {
      // 还回去以后，歌要过一小会儿才响。
      _back = Timer(const Duration(seconds: 1), () {
        _lent = false;
        share();
        follow();
      });
    }
  }

  void attach(GroupSession session) {
    _session = session;
    // 放着歌被系统杀掉的话，服务器上还留着那首，先收回来，不然一上线大家就跟着
    // 放一首其实没人在听的歌。
    session.publish(StateKey.song, Uint8List(0));
    share();
  }

  void detach() {
    _session = null;
    _shared = null;
    _theirs.clear();
    follow();
  }

  // ── 自己放的给队友听 ───────────────────────────────────────────────────

  SharedSong? _shared;

  /// 自己的播放器、或者「让队友一起听」的开关变了，看看要不要说一声。
  void share() {
    if (_lent) return;
    final now = _music.current;
    SharedSong? song;
    if (now != null && ref.read(settingsProvider).groupBroadcastMusic) {
      final playing = _music.isPlaying;
      final pos = _music.player.position.inMilliseconds;
      song = SharedSong(now.track, now.url,
          playing: playing,
          at: playing ? DateTime.now().millisecondsSinceEpoch - pos : pos);
    }
    final old = _shared;
    if (_session == null || song == old || (song != null && old != null && song.sameAs(old))) {
      return;
    }
    _shared = song;
    _session!.publish(StateKey.song, song?.encode() ?? Uint8List(0));
  }

  // ── 跟着队友放 ─────────────────────────────────────────────────────────

  /// 每位队友在放的歌，刚换过歌的排在后面。
  final _theirs = <String, SharedSong>{};
  SharedSong? _following;
  AudioPlayer? _player;
  Timer? _grace;
  Future<void> _lane = Future.value();

  void onState(String peerId, Uint8List data) {
    _theirs.remove(peerId);
    final song = SharedSong.decode(data);
    if (song != null) _theirs[peerId] = song;
    follow();
  }

  bool get _willing =>
      _session != null &&
      !_music.isPlaying &&
      ref.read(settingsProvider).groupFollowMusic;

  /// 该跟谁的歌：在线的队友里最后换歌的那位。
  ({String who, SharedSong song})? get _target {
    final online = {
      for (final p in _session!.peers)
        if (p.online) p.id: p.name
    };
    for (final MapEntry(:key, :value) in _theirs.entries.toList().reversed) {
      if (value.playing && online.containsKey(key)) {
        return (who: online[key]!, song: value);
      }
    }
    return null;
  }

  /// 歌、名单、开关有变化就来看一遍。对方没有新的动作就什么也不做：自己这边卡了
  /// 一下、落后几秒没关系，一直往前追反而会一直卡。
  void follow() {
    if (_lent && _session != null) return;
    final willing = _willing;
    final target = willing ? _target : null;
    if (identical(target?.song, _following)) {
      _grace?.cancel();
      _grace = null;
      return;
    }
    if (willing &&
        target == null &&
        _session!.status.phase == GroupPhase.connecting) {
      // 只是自己断了一下，多半几秒就回来，歌先别停。
      _grace ??= Timer(const Duration(seconds: 20), () => _apply(null));
      return;
    }
    _grace?.cancel();
    _grace = null;
    _apply(target);
  }

  void _apply(({String who, SharedSong song})? target) {
    final before = _following;
    final song = _following = target?.song;
    ref.read(groupSongProvider.notifier).state =
        song == null ? null : '${target!.who} 在放《${song.track.name}》';
    _lane = _lane.then((_) async {
      if (!identical(song, _following)) return; // 又换了，做最新的那次就行
      if (song == null) return _player?.stop();
      final player = _player ??= _makePlayer();
      if (before?.url != song.url || player.processingState == ProcessingState.idle) {
        await _load(player, song);
      }
      final want = song.positionAt(DateTime.now());
      final length = player.duration;
      if (length != null && want >= length) return player.stop(); // 这首已经放完了
      if ((player.position - want).abs() > const Duration(seconds: 2)) {
        await player.seek(want);
      }
      player.play().ignore();
    }).catchError((Object e) {
      debugPrint('[组队] 跟播失败: $e');
    });
  }

  /// 对方给的地址可能只认他自己的网络，不行就按歌曲编号自己再找一个。
  Future<void> _load(AudioPlayer player, SharedSong song) async {
    try {
      await player.setUrl(song.url);
    } catch (_) {
      final url = await _music.resolveStreamUrl(song.track);
      if (url == null) rethrow;
      await player.setUrl(url);
    }
  }

  void dispose() {
    _focus.removeListener(_lend);
    _back?.cancel();
    _own?.cancel();
    _grace?.cancel();
    _player?.dispose();
  }
}

final groupMusicProvider = Provider<GroupMusic>((ref) {
  final m = GroupMusic(ref);
  ref.onDispose(m.dispose);
  return m;
});

/// 正在跟着放的歌，说给用户看的一句话；没在跟是 null。
final groupSongProvider = StateProvider<String?>((_) => null);
