import 'package:drift/drift.dart' show OrderingTerm, Value;
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';

import '../../app/providers.dart';
import '../../data/db/database.dart';
import '../../services/group/group_session.dart' show GroupPhase;
import '../../services/music/music_service.dart';
import '../common/empty_state.dart';
import '../common/failure.dart';
import '../common/pixel.dart';
import '../common/status_palette.dart';
import '../widgets/responsive_content.dart';

/// 歌单：没在搜的时候列收藏，搜了就列搜到的。点哪首从哪首放起，放完接着放下一首；
/// 离开这页歌不停，回来还能接着控制。
class MusicScreen extends ConsumerStatefulWidget {
  const MusicScreen({super.key});
  @override
  ConsumerState<MusicScreen> createState() => _MusicScreenState();
}

class _MusicScreenState extends ConsumerState<MusicScreen> {
  final _keyword = TextEditingController();

  /// null 是还没读出来。
  List<SongFavorite>? _favorites;

  /// null 是没在搜。
  List<MusicTrack>? _results;
  bool _searching = false;

  /// 点了、还没开始响的那首。网慢时要等几秒，得让人知道点到了。
  MusicTrack? _loading;

  @override
  void initState() {
    super.initState();
    _loadFavorites();
  }

  @override
  void dispose() {
    _keyword.dispose();
    super.dispose();
  }

  // ── 收藏 ────────────────────────────────────────────────────────────

  Future<void> _loadFavorites() async {
    final db = ref.read(dbProvider);
    final rows = await (db.select(db.songFavorites)
          ..orderBy([(f) => OrderingTerm.desc(f.addedAt)]))
        .get();
    if (mounted) setState(() => _favorites = rows);
  }

  static MusicTrack _trackOf(SongFavorite f) => MusicTrack(
      id: f.songId, name: f.title, artist: f.artist, album: '', source: f.source);

  Iterable<SongFavorite> _savedAs(MusicTrack t) =>
      (_favorites ?? const []).where((f) => _trackOf(f).sameSong(t));

  Future<void> _favorite(MusicTrack t) async {
    final db = ref.read(dbProvider);
    final id = await db.into(db.songFavorites).insert(
        SongFavoritesCompanion.insert(
            songId: t.id,
            title: t.name,
            artist: t.artist,
            source: t.source,
            addedAt: DateTime.now()));
    await _loadFavorites();
    // 位置可能要等好几秒，先收下再补。没给定位权限就不记在哪儿，点个收藏不该弹出权限来。
    final pos =
        await ref.read(locationServiceProvider).currentOnce(ask: false);
    if (pos == null) return;
    await (db.update(db.songFavorites)..where((f) => f.id.equals(id))).write(
        SongFavoritesCompanion(
            lat: Value(pos.latitude), lng: Value(pos.longitude)));
    if (mounted) await _loadFavorites();
  }

  Future<void> _unfavorite(MusicTrack t) async {
    final db = ref.read(dbProvider);
    final messenger = ScaffoldMessenger.of(context);
    final gone = _savedAs(t).toList();
    for (final f in gone) {
      await db.deleteSongFavoriteById(f.id);
    }
    await _loadFavorites();
    messenger
      ..clearSnackBars()
      ..showSnackBar(SnackBar(
        content: Text('已取消收藏「${t.name}」'),
        action: SnackBarAction(
          label: '撤销',
          onPressed: () async {
            final f = gone.first;
            await db.into(db.songFavorites).insert(
                SongFavoritesCompanion.insert(
                    songId: f.songId,
                    title: f.title,
                    artist: f.artist,
                    source: f.source,
                    addedAt: f.addedAt,
                    lat: Value(f.lat),
                    lng: Value(f.lng)));
            if (mounted) await _loadFavorites();
          },
        ),
      ));
  }

  // ── 搜、放 ──────────────────────────────────────────────────────────

  Future<void> _search() async {
    final keyword = _keyword.text.trim();
    if (keyword.isEmpty) return _clearSearch();
    setState(() => _searching = true);
    try {
      final found = await ref.read(musicServiceProvider).search(keyword);
      // 等结果的工夫可能已经清掉、或者改成搜别的了。
      if (mounted && _keyword.text.trim() == keyword) {
        setState(() => _results = found);
      }
    } catch (e, st) {
      if (mounted) {
        showFailure(context,
            action: '搜歌', error: e, stack: st, onRetry: _search);
      }
    } finally {
      if (mounted) setState(() => _searching = false);
    }
  }

  void _clearSearch() {
    _keyword.clear();
    setState(() => _results = null);
  }

  Future<void> _play(List<MusicTrack> list, int index) async {
    final t = list[index];
    setState(() => _loading = t);
    try {
      final ok = await ref.read(musicServiceProvider).play(list, index);
      if (!ok && mounted) {
        ScaffoldMessenger.of(context)
          ..clearSnackBars()
          ..showSnackBar(SnackBar(content: Text('「${t.name}」放不了，换一首试试')));
      }
    } catch (e, st) {
      if (mounted) {
        showFailure(context,
            action: '播放',
            error: e,
            stack: st,
            onRetry: () => _play(list, index));
      }
    } finally {
      if (mounted && identical(_loading, t)) setState(() => _loading = null);
    }
  }

  // ── 界面 ────────────────────────────────────────────────────────────

  @override
  Widget build(BuildContext context) => Scaffold(
        appBar: AppBar(
          title: const Text('歌单'),
          actions: const [_ShareButton()],
        ),
        body: SafeArea(
          child: ResponsiveContent(
            child: Column(children: [
              Padding(
                padding: const EdgeInsets.fromLTRB(16, 8, 16, 8),
                child: TextField(
                  controller: _keyword,
                  textInputAction: TextInputAction.search,
                  onSubmitted: (_) => _search(),
                  decoration: InputDecoration(
                    hintText: '搜歌名或歌手',
                    prefixIcon: const Icon(Icons.search),
                    suffixIcon: _results == null
                        ? null
                        : IconButton(
                            tooltip: '回到收藏',
                            icon: const Icon(Icons.close),
                            onPressed: _clearSearch,
                          ),
                  ),
                ),
              ),
              SizedBox(
                  height: 4,
                  child: _searching ? const LinearProgressIndicator() : null),
              Expanded(child: _list()),
              StreamBuilder<void>(
                stream: ref.watch(musicServiceProvider).changes,
                builder: (context, _) => _playerBar(),
              ),
            ]),
          ),
        ),
      );

  Widget _list() {
    final favorites = _favorites, results = _results;
    if (results == null && favorites == null) return const LoadingState();
    // 老数据里同一首可能收藏过几遍，只列最近那次。
    final songs = results ?? [];
    final rows = <SongFavorite?>[for (final _ in songs) null];
    if (results == null) {
      for (final f in favorites!) {
        final t = _trackOf(f);
        if (songs.any(t.sameSong)) continue;
        songs.add(t);
        rows.add(f);
      }
    }
    if (songs.isEmpty) {
      return SingleChildScrollView(
        child: results == null
            ? const EmptyState(
                sprite: PixelSprites.note,
                title: '还没有收藏的歌',
                hint: '在上面搜一首，点红心收下。收藏时会记住你在哪儿。',
              )
            : const EmptyState(title: '没有搜到', hint: '换个歌名或歌手试试。'),
      );
    }
    return ListView.builder(
      itemCount: songs.length + 1,
      itemBuilder: (context, i) => i < songs.length
          ? _song(songs, i, rows[i])
          : Padding(
              padding: const EdgeInsets.all(16),
              child: Text('歌曲来自 GD 音乐台',
                  textAlign: TextAlign.center,
                  style: Theme.of(context).textTheme.bodySmall),
            ),
    );
  }

  Widget _song(List<MusicTrack> songs, int i, SongFavorite? favorite) {
    final cs = Theme.of(context).colorScheme;
    final t = songs[i];
    final saved = favorite != null || _savedAs(t).isNotEmpty;
    return ListTile(
      leading: _loading?.sameSong(t) ?? false
          ? const SizedBox.square(
              dimension: 24, child: CircularProgressIndicator(strokeWidth: 2.5))
          : const Icon(Icons.music_note),
      title: Text(t.name, maxLines: 1, overflow: TextOverflow.ellipsis),
      subtitle: Text(
          t.album.isEmpty ? t.artist : '${t.artist} · ${t.album}',
          maxLines: 1,
          overflow: TextOverflow.ellipsis),
      onTap: () => _play(songs, i),
      trailing: Row(mainAxisSize: MainAxisSize.min, children: [
        if (favorite?.lat case final lat?)
          IconButton(
            tooltip: '看看在哪儿收藏的',
            icon: const Icon(Icons.place_outlined),
            onPressed: () {
              ref.read(mapFocusProvider.notifier).state =
                  (lat: lat, lng: favorite!.lng!, zoom: 16);
              context.go('/');
            },
          ),
        IconButton(
          tooltip: saved ? '取消收藏' : '收藏',
          // 红心是高亮，不是「危险」：用专门留给它的珊瑚色，别跟删除同色。
          icon: Icon(saved ? Icons.favorite : Icons.favorite_border,
              color: saved ? cs.tertiary : null),
          onPressed: () => saved ? _unfavorite(t) : _favorite(t),
        ),
      ]),
    );
  }

  Widget _playerBar() {
    final music = ref.read(musicServiceProvider);
    final now = music.current?.track;
    if (now == null) return const SizedBox.shrink();
    final text = Theme.of(context).textTheme;
    final playing = music.isPlaying;
    return Material(
      color: Theme.of(context).colorScheme.surfaceContainerHigh,
      child: Padding(
        padding: const EdgeInsets.fromLTRB(16, 8, 8, 8),
        child: Row(children: [
          Expanded(
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(now.name,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: text.titleMedium),
                Text(now.artist,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: text.bodySmall),
              ],
            ),
          ),
          IconButton(
            tooltip: playing ? '暂停' : '继续放',
            iconSize: 32,
            icon: Icon(playing ? Icons.pause : Icons.play_arrow),
            onPressed: () => _control(playing ? music.pause : music.resume),
          ),
          IconButton(
            tooltip: '下一首',
            icon: const Icon(Icons.skip_next),
            onPressed: music.hasNext ? () => _control(music.next) : null,
          ),
          IconButton(
            tooltip: '不听了',
            icon: const Icon(Icons.stop),
            onPressed: () => _control(music.stop),
          ),
        ]),
      ),
    );
  }

  Future<void> _control(Future<void> Function() action) async {
    try {
      await action();
    } catch (e, st) {
      if (mounted) showFailure(context, action: '播放', error: e, stack: st);
    }
  }
}

/// 「让队友一起听」。没在组队时点不了，但留着，好让人知道有这回事。
class _ShareButton extends ConsumerWidget {
  const _ShareButton();

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final on = ref.watch(settingsProvider.select((s) => s.groupBroadcastMusic));
    final phase = ref.watch(groupStatusProvider.select((s) => s.phase));
    final inGroup =
        phase == GroupPhase.online || phase == GroupPhase.connecting;
    return IconButton(
      icon: Icon(on && inGroup ? Icons.cast_connected : Icons.cast,
          color: on && inGroup ? Theme.of(context).status.success : null),
      tooltip: !inGroup
          ? '先开组队，才能让队友一起听'
          : on
              ? '队友正跟着听，点一下停止'
              : '让队友一起听',
      onPressed: inGroup
          ? () => ref
              .read(settingsProvider.notifier)
              .update((p) => p.copyWith(groupBroadcastMusic: !on))
          : null,
    );
  }
}
