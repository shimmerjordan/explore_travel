import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:dio/dio.dart';
import 'package:drift/native.dart';
import 'package:explore_journal/app/providers.dart';
import 'package:explore_journal/data/db/database.dart';
import 'package:explore_journal/services/music/music_service.dart';
import 'package:explore_journal/ui/music/music_screen.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:geolocator/geolocator.dart';
import 'package:just_audio/just_audio.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../support/screens.dart';

/// 假的 GD 音乐台：编号是「没有」开头的取不到地址，[gate] 里有的要等放行。
class _Gd implements HttpClientAdapter {
  final asked = <Map<String, String>>[];
  final gate = <String, Completer<void>>{};
  bool offline = false;

  @override
  Future<ResponseBody> fetch(RequestOptions o, Stream<Uint8List>? _,
      Future<void>? __) async {
    final q = o.uri.queryParameters;
    asked.add(q);
    if (offline) {
      throw DioException.connectionError(requestOptions: o, reason: '断网');
    }
    await gate[q['id']]?.future;
    final body = switch (q['types']) {
      'search' => [
          for (final id in ['1', '没有2', '3'])
            {'id': id, 'name': '歌$id', 'artist': ['甲', '乙'], 'album': '专辑'}
        ],
      'url' => {'url': q['id']!.startsWith('没有') ? '' : 'https://a/${q['id']}'},
      _ => throw StateError('没有这种请求 ${q['types']}'),
    };
    return ResponseBody.fromString(jsonEncode(body), 200, headers: {
      Headers.contentTypeHeader: [Headers.jsonContentType]
    });
  }

  @override
  void close({bool force = false}) {}
}

class _Player extends Fake implements AudioPlayer {
  final log = <String>[];
  final _events = StreamController<PlaybackEvent>.broadcast();
  final _states = StreamController<ProcessingState>.broadcast();

  @override
  bool playing = false;
  @override
  ProcessingState processingState = ProcessingState.idle;
  @override
  Stream<PlaybackEvent> get playbackEventStream => _events.stream;
  @override
  Stream<ProcessingState> get processingStateStream => _states.stream;

  void _to(ProcessingState s) {
    processingState = s;
    _states.add(s);
    _events.add(PlaybackEvent());
  }

  void finish() => _to(ProcessingState.completed);

  @override
  Future<Duration?> setUrl(String url,
      {Map<String, String>? headers,
      Duration? initialPosition,
      bool preload = true,
      dynamic tag}) async {
    log.add(url);
    _to(ProcessingState.ready);
    return null;
  }

  /// 真的播放器也是整首放完才返回。
  @override
  Future<void> play() {
    playing = true;
    _events.add(PlaybackEvent());
    return Completer<void>().future;
  }

  @override
  Future<void> pause() async {
    playing = false;
    _events.add(PlaybackEvent());
  }

  @override
  Future<void> seek(Duration? p, {int? index}) async {
    log.add('从头');
    _to(ProcessingState.ready);
  }

  @override
  Future<void> stop() async {
    playing = false;
    _to(ProcessingState.idle);
  }

  @override
  Future<void> dispose() async => log.add('释放');
}

class _NoGps extends GeolocatorPlatform {
  Position? here;
  @override
  Future<LocationPermission> checkPermission() async =>
      LocationPermission.always;
  @override
  Future<bool> isLocationServiceEnabled() async => true;
  @override
  Future<Position?> getLastKnownPosition(
          {bool forceLocationManager = false}) async =>
      here;
  @override
  Future<Position> getCurrentPosition({LocationSettings? locationSettings}) =>
      Future.error(TimeoutException('无信号'));
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late _Gd gd;
  late _Player speaker;
  late MusicService music;
  late AppDb db;
  setUp(() {
    SharedPreferences.setMockInitialValues({});
    gd = _Gd();
    speaker = _Player();
    music = MusicService('https://gd/api.php',
        dio: Dio()..httpClientAdapter = gd, player: () => speaker);
    db = AppDb.forTesting(NativeDatabase.memory());
  });
  tearDown(() => db.close());

  test('搜到的歌还是找同一个接口取播放地址', () async {
    final found = await music.search('随便');
    expect(found.map((t) => t.artist), everyElement('甲/乙'));
    expect(await music.play(found, 0), isTrue);
    expect(gd.asked.last,
        {'types': 'url', 'source': 'netease', 'id': '1', 'br': '320'});
    expect(speaker.log, ['https://a/1']);
    expect(music.isPlaying, isTrue);
  });

  test('放完接着放下一首，放不了的跳过；放到头停住，再点从头放', () async {
    final found = await music.search('随便');
    await music.play(found, 0);
    speaker.finish();
    await pumpEventQueue();
    expect(speaker.log, ['https://a/1', 'https://a/3']);
    expect(music.current!.track.id, '3');
    expect(music.hasNext, isFalse);

    speaker.finish();
    await pumpEventQueue();
    expect(music.isPlaying, isFalse);
    expect(music.current!.track.id, '3', reason: '停在最后一首，不凭空消失');
    await music.resume();
    expect(speaker.log.last, '从头');
    expect(music.isPlaying, isTrue);
  });

  test('点了放不了的歌：说得出来，正在放的不受影响', () async {
    final found = await music.search('随便');
    await music.play(found, 0);
    expect(await music.play(found, 1), isFalse);
    expect(music.current!.track.id, '1');
    expect(music.isPlaying, isTrue);
  });

  test('下一首没接上是因为断网：再点一下就接着放', () async {
    final found = await music.search('随便');
    await music.play(found, 0);
    gd.offline = true;
    speaker.finish();
    await pumpEventQueue();
    expect(music.isPlaying, isFalse);
    await expectLater(music.resume(), throwsA(isA<DioException>()));
    gd.offline = false;
    await music.resume();
    expect(music.current!.track.id, '3');
  });

  test('连着点两首，先点的地址后回来也不会抢过去', () async {
    final found = await music.search('随便');
    gd.gate['1'] = Completer();
    final slow = music.play(found, 0);
    await music.play(found, 2);
    gd.gate['1']!.complete();
    await slow;
    expect(speaker.log, ['https://a/3']);
    expect(music.current!.track.id, '3');
  });

  test('改别的设置不会换掉正在放歌的播放器', () async {
    final app = ProviderContainer();
    addTearDown(app.dispose);
    final before = app.read(musicServiceProvider);
    await pumpEventQueue(); // 设置是异步读出来的
    app
        .read(settingsProvider.notifier)
        .update((s) => s.copyWith(groupBroadcastMusic: true));
    expect(app.read(musicServiceProvider), same(before));
  });

  for (final MapEntry(key: name, value: size) in screens.entries) {
    testWidgets('歌单（$name）：搜、放、收藏、离开再回来', (tester) async {
      final gps = GeolocatorPlatform.instance = _NoGps();
      final overrides = [musicServiceProvider.overrideWithValue(music)];
      await openPage(tester, size, const MusicScreen(),
          db: db, overrides: overrides);
      expect(find.text('还没有收藏的歌'), findsOneWidget);

      await tester.enterText(find.byType(TextField), '随便');
      await tester.testTextInput.receiveAction(TextInputAction.search);
      await settle(tester);
      await tester.tap(find.text('歌1'));
      await settle(tester);
      expect(find.byTooltip('暂停'), findsOneWidget);

      gps.here = Position(
          latitude: 30,
          longitude: 104,
          timestamp: DateTime.now(),
          accuracy: 5,
          altitude: 0,
          altitudeAccuracy: 0,
          heading: 0,
          headingAccuracy: 0,
          speed: 0,
          speedAccuracy: 0);
      await tester.tap(find.byTooltip('收藏').first);
      await settle(tester);
      await tester.tap(find.byTooltip('回到收藏'));
      await settle(tester);
      expect(find.byTooltip('取消收藏'), findsOneWidget);
      expect(find.byTooltip('看看在哪儿收藏的'), findsOneWidget);

      await tester.tap(find.byTooltip('取消收藏'));
      await settle(tester);
      expect(await db.select(db.songFavorites).get(), isEmpty);
      await tester.tap(find.text('撤销'));
      await settle(tester);
      final back = (await db.select(db.songFavorites).get()).single;
      expect((back.title, back.lat != null), ('歌1', true));

      await tester.pageBack();
      await settle(tester);
      expect(find.text('地图'), findsOneWidget);
      expect(music.isPlaying, isTrue, reason: '离开歌单页歌不能停');
      expect(tester.takeException(), isNull);
      // 数据库的收尾定时器要在测试框架检查之前跑完。
      await tester.pumpWidget(const SizedBox());
      await tester.pump(const Duration(seconds: 5));
    });
  }
}
