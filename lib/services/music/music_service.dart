import 'dart:async';

import 'package:dio/dio.dart';
import 'package:flutter/foundation.dart';
import 'package:just_audio/just_audio.dart';

import '../security/http_guard.dart';

@immutable
class MusicTrack {
  const MusicTrack({
    required this.id,
    required this.name,
    required this.artist,
    required this.album,
    required this.source,
  });

  final String id;
  final String name;
  final String artist;
  final String album;

  /// 这首歌在哪个曲库里（netease、kuwo……）。编号只在自己的曲库里有意义，取播放
  /// 地址时要一起带上。
  final String source;

  factory MusicTrack.fromJson(Map<String, dynamic> j, String source) =>
      MusicTrack(
        id: j['id'].toString(),
        name: j['name']?.toString() ?? '',
        artist: (j['artist'] is List)
            ? (j['artist'] as List).join('/')
            : j['artist']?.toString() ?? '',
        album: j['album']?.toString() ?? '',
        source: source,
      );

  bool sameSong(MusicTrack o) => id == o.id && source == o.source;
}

/// 找歌、放歌，都走 GD 音乐台这一个接口。
class MusicService {
  MusicService(this.apiBase,
      {Dio? dio, AudioPlayer Function() player = AudioPlayer.new})
      : _dio = dio ??
            guardedDio(BaseOptions(
              connectTimeout: const Duration(seconds: 15),
              receiveTimeout: const Duration(seconds: 15),
            )),
        _makePlayer = player;

  final String apiBase;
  final Dio _dio;
  final AudioPlayer Function() _makePlayer;

  /// 用到才创建：组队时只是来问一句「在放歌吗」，不该为此占一个播放器。
  AudioPlayer get player => _player ??= _makePlayer()
    ..playbackEventStream.listen((_) => _changes.add(null), onError: (_) {})
    ..processingStateStream.listen((s) {
      if (s == ProcessingState.completed) {
        next().catchError((Object e) => debugPrint('[音乐] 接着放失败: $e'));
      }
    });
  AudioPlayer? _player;

  /// 换歌、播放、暂停、拖动、卡顿都会响一下。
  Stream<void> get changes => _changes.stream;
  final _changes = StreamController<void>.broadcast();

  List<MusicTrack> _queue = const [];
  int _at = 0;
  String? _url;

  /// 连着点了几首时只认最后点的那首：取地址有快有慢，先点的可能后回来。
  int _turn = 0;

  /// 正在放、暂停着、或者刚放完的这一首；停了是 null。
  ({MusicTrack track, String url})? get current =>
      _url == null ? null : (track: _queue[_at], url: _url!);

  bool get isPlaying =>
      current != null &&
      player.playing &&
      player.processingState != ProcessingState.completed;

  bool get hasNext => _at + 1 < _queue.length;

  Future<List<MusicTrack>> search(String keyword, {int count = 30}) async {
    const source = 'netease';
    final data = await _call({
      'types': 'search',
      'source': source,
      'name': keyword,
      'count': count,
    });
    return [
      if (data is List)
        for (final j in data.whereType<Map<String, dynamic>>())
          MusicTrack.fromJson(j, source)
    ];
  }

  /// 没有版权、只给会员听的歌取不到地址，返回 null。
  Future<String?> resolveStreamUrl(MusicTrack t) async {
    final data = await _call(
        {'types': 'url', 'source': t.source, 'id': t.id, 'br': '320'});
    final url = data is Map ? data['url']?.toString() ?? '' : '';
    return url.isEmpty ? null : url;
  }

  Future<Object?> _call(Map<String, Object> query) async =>
      (await _dio.get<Object?>(apiBase, queryParameters: query)).data;

  /// 从 [tracks] 的第 [index] 首放起，放完自动接下一首。取不到地址时返回 false，原来
  /// 在放的不受影响。
  ///
  /// 地址轮到了才取：它过二十来分钟就失效，提前把一整列都取好，后面的也放不了。
  Future<bool> play(List<MusicTrack> tracks, int index) async {
    final turn = ++_turn;
    final url = await resolveStreamUrl(tracks[index]);
    if (turn != _turn) return true;
    if (url == null) return false;
    try {
      await player.setUrl(url);
    } catch (_) {
      // 装到一半又点了别的，播放器会报一次「被打断」，那不算失败。
      if (turn == _turn) rethrow;
    }
    if (turn != _turn) return true;
    _queue = tracks;
    _at = index;
    _url = url;
    _changes.add(null);
    // 它要等整首放完才返回，不能等。
    player.play().ignore();
    return true;
  }

  /// 接着放后面的，放不了的跳过；后面没有能放的就停在这首。
  Future<void> next() async {
    final queue = _queue;
    for (var i = _at + 1; i < queue.length; i++) {
      if (await play(queue, i)) return;
    }
  }

  Future<void> pause() => player.pause();

  Future<void> resume() async {
    if (player.processingState == ProcessingState.completed) {
      // 刚放完一首、下一首没接上（多半是断了网），这时候再点就是想接着听。
      if (hasNext) return next();
      await player.seek(Duration.zero);
    }
    player.play().ignore();
  }

  Future<void> stop() async {
    _turn++;
    _queue = const [];
    _at = 0;
    _url = null;
    _changes.add(null);
    await _player?.stop();
  }

  void dispose() {
    _turn++;
    _player?.dispose();
    _changes.close();
  }
}
