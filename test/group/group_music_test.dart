import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:explore_journal/app/providers.dart';
import 'package:explore_journal/core/prefs.dart';
import 'package:explore_journal/services/device/sound_focus.dart';
import 'package:explore_journal/services/group/group_music.dart';
import 'package:explore_journal/services/group/group_session.dart';
import 'package:explore_journal/services/group/group_wire.dart';
import 'package:explore_journal/services/group/p2p_crypto.dart';
import 'package:explore_journal/services/leaderboard/leaderboard_model.dart';
import 'package:explore_journal/services/leaderboard/leaderboard_sync.dart';
import 'package:explore_journal/services/music/music_service.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:just_audio/just_audio.dart';

import '../support/fake_sound.dart';

class FakePlayer extends Fake implements AudioPlayer {
  final log = <String>[];
  final dead = <String>{};

  @override
  Duration position = Duration.zero;
  @override
  Duration? duration = const Duration(minutes: 4);
  @override
  ProcessingState processingState = ProcessingState.idle;

  @override
  Future<Duration?> setUrl(String url,
      {Map<String, String>? headers,
      Duration? initialPosition,
      bool preload = true,
      dynamic tag}) async {
    if (dead.contains(url)) throw PlayerException(0, '打不开');
    log.add('load $url');
    processingState = ProcessingState.ready;
    position = Duration.zero;
    return duration;
  }

  @override
  Future<void> seek(Duration? p, {int? index}) async {
    position = p!;
    log.add('seek ${p.inSeconds}');
  }

  @override
  Future<void> play() async => log.add('play');
  @override
  Future<void> stop() async {
    log.add('stop');
    processingState = ProcessingState.idle;
  }

  @override
  Future<void> dispose() async {}
}

class FakeMusic extends Fake implements MusicService {
  final _changes = StreamController<void>.broadcast(sync: true);
  @override
  final FakePlayer player = FakePlayer();
  @override
  ({MusicTrack track, String url})? current;
  @override
  bool isPlaying = false;

  @override
  Stream<void> get changes => _changes.stream;
  void changed() => _changes.add(null);

  @override
  Future<String?> resolveStreamUrl(MusicTrack t, {String br = '320'}) async =>
      'http://自己找的/${t.id}';
}

class Wire extends GroupLink {
  final sent = <Uint8List>[];
  @override
  void send(Uint8List frame) => sent.add(frame);

  /// 说过几次自己在放什么。
  int get songs => sent
      .where((f) => decodeFrame(f) is DirectState && f[1] == StateKey.song)
      .length;
}

class _Prefs implements PrefsStore {
  AppSettings saved =
      const AppSettings(selfPeerId: 'me', groupBroadcastMusic: true);
  @override
  Future<AppSettings> load() async => saved;
  @override
  Future<void> save(AppSettings s, {bool byUser = true}) async => saved = s;
}

final track = MusicTrack(
    id: '7', name: '平凡之路', artist: '朴树', album: '', source: 'netease');

void main() {
  late ProviderContainer app;
  late FakeMusic own;
  late FakePlayer speaker;
  late GroupMusic music;
  late GroupSession session;
  final crypto = P2PCrypto(null);

  setUp(() async {
    own = FakeMusic();
    speaker = FakePlayer();
    app = ProviderContainer(overrides: [
      prefsStoreProvider.overrideWithValue(_Prefs()),
      musicServiceProvider.overrideWithValue(own),
      groupMusicProvider.overrideWith((ref) {
        final m = GroupMusic(ref, player: () => speaker);
        ref.onDispose(m.dispose);
        return m;
      }),
    ]);
    app.read(settingsProvider);
    await pumpEventQueue();
    session = GroupSession(selfId: 'me', roomId: 'r', crypto: crypto, direct: true)
      ..setStatus(GroupPhase.online);
    music = app.read(groupMusicProvider)..attach(session);
  });
  tearDown(() {
    app.dispose();
    session.dispose();
  });

  int now() => DateTime.now().millisecondsSinceEpoch;
  SharedSong song({int ago = 30, bool playing = true, String url = 'http://a/1'}) =>
      SharedSong(track, url, playing: playing, at: now() - ago * 1000);

  /// 有人在线，并且说自己在放 [s]。
  void hears(String peer, SharedSong? s) =>
      music.onState(peer, s?.encode() ?? Uint8List(0));

  Future<void> set(AppSettings Function(AppSettings) f) =>
      app.read(settingsProvider.notifier).update(f);

  test('线上格式往返；坏内容、不是网址的都当没放', () {
    final s = song();
    final back = SharedSong.decode(s.encode())!;
    expect((back.track.name, back.track.source, back.url, back.at),
        ('平凡之路', 'netease', s.url, s.at));
    expect(back.sameAs(s), isTrue);
    expect(SharedSong.decode(Uint8List(0)), isNull);
    expect(SharedSong.decode(utf8.encode('{"url":"file:///etc/passwd"}')), isNull);
    expect(SharedSong.decode(Uint8List.fromList([1, 2, 3])), isNull);
    final t = DateTime.now();
    expect(SharedSong(track, 'http://a', playing: true, at: now() + 60000)
        .positionAt(t), Duration.zero, reason: '对方的钟快一分钟');
  });

  test('自己放歌：换歌、暂停、拖动各说一次，放着的时候不说', () {
    final link = Wire();
    session.peerUp(link, 'jia');
    final base = link.songs; // 刚连上时收回上次没来得及收回的那首
    own
      ..current = (track: track, url: 'http://a/1')
      ..isPlaying = true
      ..changed();
    expect(link.songs, base + 1);
    for (var i = 0; i < 20; i++) {
      own.changed(); // 播放器动不动就响一下
    }
    expect(link.songs, base + 1);
    own.player.position = const Duration(seconds: 90);
    own.changed();
    expect(link.songs, base + 2, reason: '拖动过');
    own
      ..isPlaying = false
      ..changed();
    expect(link.songs, base + 3);
    own
      ..current = null
      ..changed();
    expect(link.songs, base + 4);
  });

  test('对讲、念话借走声音，自己的歌停一会儿：不算暂停，也不趁空放队友的', () async {
    FakeSound();
    final link = Wire();
    session.peerUp(link, 'jia');
    own
      ..current = (track: track, url: 'http://b/1')
      ..isPlaying = true
      ..changed();
    hears('jia', song());
    final base = link.songs;

    final loan = SoundFocus.shared.borrow();
    own
      ..isPlaying = false // 系统让它停的
      ..changed();
    await pumpEventQueue();
    loan.giveBack();
    own.changed();
    await pumpEventQueue();
    expect((link.songs, speaker.log.length), (base, 0));

    own // 过一会儿自己接着放
      ..isPlaying = true
      ..player.position = const Duration(seconds: 20)
      ..changed();
    expect(link.songs, base, reason: '刚响，等稳了再说');
    await Future<void>.delayed(const Duration(milliseconds: 1100));
    expect(link.songs, base + 1, reason: '停过一会儿，放到的位置变了');
    expect(speaker.log, isEmpty);
  });

  test('跟着放的时候借走声音：队友换歌等还了再跟；离队马上停', () async {
    FakeSound();
    session.peerUp(Wire(), 'jia');
    hears('jia', song(ago: 0));
    await pumpEventQueue();
    var loan = SoundFocus.shared.borrow();
    hears('jia', song(ago: 0, url: 'http://a/2'));
    await pumpEventQueue();
    expect(speaker.log, ['load http://a/1', 'play']);
    loan.giveBack();
    await Future<void>.delayed(const Duration(milliseconds: 1100));
    expect(speaker.log, contains('load http://a/2'));
    loan = SoundFocus.shared.borrow();
    music.detach();
    await pumpEventQueue();
    expect(speaker.log.last, 'stop');
    loan.giveBack();
  });

  test('跟着队友放：从对方现在的位置放起，对方没新动作就不动', () async {
    session.peerUp(Wire(), 'jia');
    hears('jia', song(ago: 30));
    await pumpEventQueue();
    expect(speaker.log, ['load http://a/1', 'seek 30', 'play']);
    expect(app.read(groupSongProvider), contains('在放《平凡之路》'));
    speaker.position = const Duration(seconds: 12); // 这边卡过，落后了
    music.follow();
    await pumpEventQueue();
    expect(speaker.log, hasLength(3));

    hears('jia', song(ago: 30, playing: false));
    await pumpEventQueue();
    expect(speaker.log.last, 'stop');
    expect(app.read(groupSongProvider), isNull);
  });

  test('自己放歌、关掉开关、对方下线：都停下', () async {
    final link = Wire();
    session.peerUp(link, 'jia');
    hears('jia', song());
    await pumpEventQueue();
    own
      ..current = (track: track, url: 'http://b/1')
      ..isPlaying = true
      ..changed();
    await pumpEventQueue();
    expect(speaker.log.last, 'stop');
    own
      ..isPlaying = false
      ..changed();
    await pumpEventQueue();
    expect(speaker.log.last, 'play');

    await set((s) => s.copyWith(groupFollowMusic: false));
    music.follow();
    await pumpEventQueue();
    expect(speaker.log.last, 'stop');
    await set((s) => s.copyWith(groupFollowMusic: true));
    music.follow();
    await pumpEventQueue();
    expect(speaker.log.last, 'play');

    session.linkClosed(link);
    music.follow();
    await pumpEventQueue();
    expect(speaker.log.last, 'stop');
  });

  test('自己断线：歌先接着放；这时自己放歌或关掉开关，还是马上停', () async {
    final link = Wire();
    session.peerUp(link, 'jia');
    hears('jia', song());
    await pumpEventQueue();
    session
      ..linkClosed(link)
      ..setStatus(GroupPhase.connecting);
    music.follow();
    await pumpEventQueue();
    expect(speaker.log.last, 'play');
    own
      ..current = (track: track, url: 'http://b/1')
      ..isPlaying = true
      ..changed();
    await pumpEventQueue();
    expect(speaker.log.last, 'stop');
  });

  test('对方的地址这边打不开：按歌曲编号自己再找一个', () async {
    session.peerUp(Wire(), 'jia');
    speaker.dead.add('http://只有他能开/1');
    hears('jia', song(ago: 0, url: 'http://只有他能开/1'));
    await pumpEventQueue();
    expect(speaker.log, ['load http://自己找的/7', 'play']);
  });

  test('对方那首早就放完了：不出声', () async {
    session.peerUp(Wire(), 'jia');
    hears('jia', song(ago: 600));
    await pumpEventQueue();
    expect(speaker.log, ['load http://a/1', 'stop']);
  });

  group('排行榜', () {
    LeaderboardEntry entry(String avatar) => LeaderboardEntry(
          peerId: 'jia',
          publicKey: 'k',
          displayName: '阿甲',
          avatarBase64: avatar,
          globalKm2: 12.5,
          globalPercent: 0.01,
          monthKm2: const {'2026-12': 3.0},
          statsAt: DateTime.utc(2026, 12, 25),
          signature: 's',
        );

    test('压着传，原样读回来', () {
      final e = entry('QUJD' * 5000);
      final data = LeaderboardSync.encode(e);
      expect(data.length, lessThan(2000));
      expect(LeaderboardSync.decode(data)!.toJson(), e.toJson());
    });

    test('坏内容、能撑爆内存的压缩包都不要', () {
      expect(LeaderboardSync.decode(Uint8List.fromList([1, 2, 3])), isNull);
      final bomb = Uint8List.fromList(gzip.encode(Uint8List(50 * 1024 * 1024)));
      expect(bomb.length, lessThan(64 * 1024), reason: '服务器拦不住它');
      expect(LeaderboardSync.decode(bomb), isNull);
    });
  });
}
