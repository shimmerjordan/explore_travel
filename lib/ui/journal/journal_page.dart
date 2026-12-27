import 'dart:async';

import 'package:drift/drift.dart' show Value;
import 'package:flutter/material.dart';
import 'package:flutter_map/flutter_map.dart';
import 'package:flutter_quill/flutter_quill.dart' as q;
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:geolocator/geolocator.dart' show Position;
import 'package:image_picker/image_picker.dart' show ImageSource;
import 'package:intl/intl.dart';
import 'package:latlong2/latlong.dart';

import '../../app/providers.dart';
import '../../core/journal_content.dart';
import '../../data/db/database.dart';
import '../../services/geo/coord_converter.dart';
import '../../services/geo/track_interpolator.dart';
import '../../services/map/base_tile_layer.dart';
import '../../services/media/exif_service.dart';
import '../../services/media/journal_draft.dart';
import '../../services/media/journal_media_store.dart';
import '../common/adaptive.dart';
import '../common/confirm.dart';
import '../common/failure.dart';
import '../common/journal_image.dart';
import 'body_editor.dart';
import 'location_picker.dart';
import 'photo_gallery.dart';
import 'pick_photos.dart';
import 'upload_status.dart';

/// 打开一篇手账。返回这期间手账有没有变过。
Future<bool> openJournalDetail(
        BuildContext context, WidgetRef ref, JournalEntry entry) =>
    _open(context, ref, entry);

/// 新建一篇手账。上次写到一半的会接着写。返回有没有存下来。
Future<bool> showJournalEditor(BuildContext context, WidgetRef ref) =>
    _open(context, ref, null);

Future<bool> _open(
    BuildContext context, WidgetRef ref, JournalEntry? entry) async {
  final changes = ref.read(journalRefreshProvider.notifier);
  final before = changes.state;
  await Navigator.of(context, rootNavigator: true).push<void>(
      MaterialPageRoute(builder: (_) => JournalPage(entry: entry)));
  return changes.state != before;
}

/// 删手账。先从库里删，断网也立刻生效；图床上的图由上传队列慢慢删。
Future<void> deleteJournals(WidgetRef ref, List<JournalEntry> entries) async {
  final db = ref.read(dbProvider);
  final uploads = ref.read(uploadQueueProvider);
  final refresh = ref.read(journalRefreshProvider.notifier);
  await db.transaction(() async {
    for (final e in entries) {
      await db.deleteJournalById(e.id);
    }
  });
  refresh.state++;
  for (final e in entries) {
    await JournalDraft.clear(of: e.uuid);
  }
  await uploads.letGo([
    for (final e in entries) ...journalImages(e.mediaPaths, e.richContent),
  ]);
  await uploads.forget(entries);
}

/// 一篇手账：看、改、新建都是这一页。
class JournalPage extends ConsumerStatefulWidget {
  const JournalPage({super.key, this.entry});

  /// 为空就是新建。
  final JournalEntry? entry;

  @override
  ConsumerState<JournalPage> createState() => _JournalPageState();
}

class _JournalPageState extends ConsumerState<JournalPage> {
  /// 库里的样子；新建时一直为空。
  late JournalEntry? _entry = widget.entry;
  late bool _editing = _entry == null;
  bool get _isNew => _entry == null;

  // 正在填的内容。只在编辑时有意义，进编辑时从 [_entry] 或草稿填好。
  final _title = TextEditingController();
  q.QuillController _body = bodyController('');
  List<String> _photos = [];
  String _level = 'public';
  DateTime _time = DateTime.now();
  JournalPlace? _place;

  String? _titleError;
  bool _locating = false;
  bool _resumed = false; // 接着上次的草稿写
  bool _saving = false;

  /// 开始编辑时的内容，用来判断有没有改过；[_kept] 是上次记进草稿的。
  late Object _before;
  Object? _kept;

  /// 编辑时隔几秒记一次草稿。读过上次的草稿才开始，存好、丢掉就停。
  Timer? _keeping;
  final _scroll = ScrollController();
  late final AppLifecycleListener _lifecycle;

  @override
  void initState() {
    super.initState();
    // 拍照、选图、接电话都会先切到后台，这时进程随时可能被系统杀掉。
    _lifecycle = AppLifecycleListener(onPause: _keep);
    _before = _filled();
    // 点开时手里那一行可能已经旧了，比如刚同步完、照片刚换了地址。
    _isNew ? _start() : _reload();
  }

  @override
  void dispose() {
    _keeping?.cancel();
    _lifecycle.dispose();
    _title.dispose();
    _body.dispose();
    _scroll.dispose();
    super.dispose();
  }

  // ─── 表单 ───

  Object _filled() => (
        _title.text.trim(),
        bodyJson(_body),
        _photos.join('\n'),
        _level,
        _place?.from == PlaceFrom.picked ? (_place!.lat, _place!.lng) : null,
      );

  bool get _changed => _filled() != _before;

  void _fill(JournalDraft d) {
    _title.text = d.title;
    _body.dispose();
    _body = bodyController(d.body);
    _photos = [...d.photos];
    _level = d.level;
    _time = d.time;
    _place = d.place;
    _titleError = null;
  }

  JournalDraft _draft() => JournalDraft(
      title: _title.text,
      body: bodyJson(_body),
      photos: _photos,
      level: _level,
      time: _time,
      place: _place);

  /// 车一熄火就断电，等不到切后台那一下，所以不能只在离开时存草稿。
  void _startKeeping() {
    _kept = _filled();
    _keeping?.cancel();
    _keeping = Timer.periodic(const Duration(seconds: 3), (_) => _keep());
  }

  void _stopKeeping() {
    _keeping?.cancel();
    _keeping = null;
  }

  Future<void> _keep() async {
    if (_keeping == null || _saving) return;
    final now = _filled();
    if (now == _kept) return;
    _kept = now;
    await (_changed
        ? _draft().save(of: _entry?.uuid)
        : JournalDraft.clear(of: _entry?.uuid));
  }

  /// 新建：页面立刻能写，草稿和定位随后补上（室内定位可能要十几秒）。
  Future<void> _start() async {
    final draft = await JournalDraft.load();
    if (!mounted) return;
    setState(() {
      if (draft == null) return;
      _fill(draft);
      _resumed = true;
    });
    _startKeeping();
    for (final path in await photosLeftBehind()) {
      await _addPhoto(path);
    }
    await _locate();
  }

  Future<void> _locate() async {
    if (!mounted || _place != null) return;
    final here = ref.read(currentDisplayPositionProvider);
    if (here != null) {
      setState(() => _place =
          (lat: here.lat, lng: here.lng, from: PlaceFrom.here, note: null));
      return;
    }
    setState(() => _locating = true);
    final Position? fix;
    try {
      fix = await ref.read(locationServiceProvider).currentOnce();
    } catch (e) {
      debugPrint('[Journal] 定位失败：$e');
      if (mounted) setState(() => _locating = false);
      return;
    }
    if (!mounted) return;
    setState(() {
      _locating = false;
      if (fix == null || _place != null) return;
      _place = (
        lat: fix.latitude,
        lng: fix.longitude,
        from: PlaceFrom.here,
        note: null
      );
    });
  }

  Future<void> _edit() async {
    // 拿旧的一份来改，存的时候会把别的设备刚改的内容盖回去。
    await _reload();
    final draft = await JournalDraft.load(of: _entry!.uuid);
    if (!mounted) return;
    setState(() {
      _fillSaved();
      _editing = true;
      _before = _filled();
      _resumed = draft != null;
      if (draft != null) _fill(draft);
    });
    _startKeeping();
  }

  /// 填成库里存着的样子。
  void _fillSaved() {
    final e = _entry!;
    _fill(JournalDraft(
        title: e.title,
        body: e.richContent,
        photos: photoStrip(e.mediaPaths),
        level: e.level,
        time: e.time,
        place: (lat: e.lat, lng: e.lng, from: PlaceFrom.saved, note: null)));
  }

  Future<void> _addPhotos(ImageSource source) async {
    final picked = await pickPhotos(context, source,
        many: source == ImageSource.gallery);
    for (final path in picked) {
      await _addPhoto(path);
    }
  }

  /// 新手账还停在「此刻所在」的，改用照片里的时间和位置；照片只有时间，就按当时的轨迹推算。
  Future<void> _addPhoto(String path) async {
    if (!mounted) return;
    final db = ref.read(dbProvider);
    final meta = await ExifService.read(path);
    final kept = await JournalMediaStore.persist(path);
    final adopt = _place == null || _place!.from == PlaceFrom.here;
    InterpolatedPosition? guess;
    if (adopt && meta.place == null && meta.time != null) {
      guess = await TrackInterpolator.positionAt(db, meta.time!);
    }
    if (!mounted) return;
    setState(() {
      if (!_photos.contains(kept)) _photos.add(kept);
      if (!adopt) return;
      if (meta.place case final at?) {
        _place = (
          lat: at.lat,
          lng: at.lng,
          from: PlaceFrom.photo,
          note: '位置取自照片'
        );
      } else if (guess != null) {
        _place = (
          lat: guess.lat,
          lng: guess.lng,
          from: PlaceFrom.photo,
          note: '位置由当时的轨迹推算，前后差 ${guess.gap.inMinutes} 分钟'
        );
      }
      if (_place?.from == PlaceFrom.photo) _time = meta.time ?? _time;
    });
  }

  Future<void> _pickPlace() async {
    if (!mounted) return; // 提示条上的按钮，页面关了还点得到
    final at = await showLocationPicker(context,
        initialLat: _place?.lat, initialLng: _place?.lng);
    if (at == null || !mounted) return;
    setState(() {
      _place =
          (lat: at.lat, lng: at.lng, from: PlaceFrom.picked, note: '自己选的位置');
    });
  }

  // ─── 保存、放弃、删除 ───

  /// 没写标题就拿正文第一行；只有照片就用时间，和从照片批量新建的一样。什么都没有返回空。
  String? _titleToSave() {
    final own = _title.text.trim();
    if (own.isNotEmpty) return own;
    final body = bodyJson(_body);
    final words = quillToPreview(body, image: '').split('\n').first.trim();
    if (words.isNotEmpty) return words.characters.take(20).toString();
    return journalImages(_photos.join('\n'), body).isEmpty
        ? null
        : _fmtTime.format(_time);
  }

  Future<void> _save() async {
    if (_saving || !mounted) return;
    final title = _titleToSave();
    if (title == null) {
      setState(() => _titleError = '写点什么，或者放张照片');
      _scroll.jumpTo(0);
      return;
    }
    final place = _place;
    if (place == null) {
      // 没有位置就不存：悄悄存成 0,0 会把手账钉到几内亚湾。
      ScaffoldMessenger.of(context).showSnackBar(SnackBar(
        content: Text(_locating ? '还没定到位置，等一下或自己选一个' : '没有定到位置，自己选一个'),
        action: SnackBarAction(label: '在地图上选', onPressed: _pickPlace),
      ));
      return;
    }
    _saving = true;
    final db = ref.read(dbProvider);
    final uploads = ref.read(uploadQueueProvider);
    final refresh = ref.read(journalRefreshProvider.notifier);
    final row = JournalEntriesCompanion(
      title: Value(title),
      richContent: Value(bodyJson(_body)),
      mediaPaths: Value(_photos.join('\n')),
      level: Value(_level),
      lat: Value(place.lat),
      lng: Value(place.lng),
    );
    final int layer =
        _entry?.layerId ?? ref.read(effectiveActiveLayerIdProvider);
    try {
      final old = _entry;
      final kept = old != null && await db.updateJournal(old.id, row);
      // 编辑的工夫里，别的设备把它删了、同步了过来：刚写的不能丢，存成新的一篇。
      final id = kept
          ? old.id
          : await db.insertJournal(
              row.copyWith(time: Value(_time), layerId: Value(layer)));
      _stopKeeping();
      await JournalDraft.clear(of: old?.uuid);
      final saved = await db.journalById(id);
      refresh.state++;
      if (saved != null) {
        if (old != null) {
          final now = journalImages(saved.mediaPaths, saved.richContent);
          await uploads.letGo(journalImages(old.mediaPaths, old.richContent)
              .where((src) => !now.contains(src)));
        }
        await uploads.enqueue(saved);
      }
      if (!mounted) return;
      if (old == null) {
        Navigator.pop(context);
      } else {
        setState(() {
          _entry = saved ?? old;
          _editing = false;
        });
      }
    } catch (e, st) {
      if (mounted) {
        showFailure(context, action: '保存', error: e, stack: st, onRetry: _save);
      }
    } finally {
      _saving = false;
    }
  }

  /// 离开编辑：没动过就直接走，动过先问。
  Future<void> _leave() async {
    if (_saving) return; // 存完自己会走
    if (!_isNew) {
      if (_changed &&
          !await confirmAction(context,
              title: '放弃这次修改？', message: '刚才改的还没有保存。', action: '放弃')) {
        return;
      }
      _stopKeeping();
      await JournalDraft.clear(of: _entry!.uuid);
      if (mounted) setState(() => _editing = false);
      return;
    }
    if (!_changed) {
      // 草稿还没读出来就点了关闭，不能当成「写空了」。
      if (_keeping != null) await JournalDraft.clear();
    } else {
      final keep = await showDialog<bool>(
        context: context,
        builder: (context) => AlertDialog(
          title: const Text('还没有保存'),
          content: const Text('留作草稿，下次点「新建」接着写。'),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(context, false),
              child: const Text('不要了'),
            ),
            FilledButton(
              onPressed: () => Navigator.pop(context, true),
              child: const Text('留作草稿'),
            ),
          ],
        ),
      );
      if (keep == null) return; // 点了旁边：接着写
      _stopKeeping();
      keep ? await _draft().save() : await JournalDraft.clear();
    }
    if (mounted) Navigator.pop(context);
  }

  Future<void> _startOver() async {
    if (!await confirmAction(context,
        title: _isNew ? '清空重写？' : '不要这些修改？',
        message: '上次没写完的内容会丢掉。',
        action: _isNew ? '清空' : '不要了')) {
      return;
    }
    await JournalDraft.clear(of: _entry?.uuid);
    if (!mounted) return;
    setState(() {
      _isNew
          ? _fill(JournalDraft(
              title: '',
              body: '',
              photos: const [],
              level: 'public',
              time: DateTime.now()))
          : _fillSaved();
      _resumed = false;
    });
    await _locate();
  }

  Future<void> _delete() async {
    final e = _entry!;
    if (!await confirmAction(context,
        title: '删除这篇手账？',
        message: '「${e.title}」会从所有同步的设备上删掉，不能恢复。',
        action: '删除')) {
      return;
    }
    if (!mounted) return;
    final navigator = Navigator.of(context);
    await deleteJournals(ref, [e]);
    if (mounted) navigator.pop();
  }

  /// 照片传完换了地址、同步改了内容，看的那份跟着换。正在编辑的不动，存的时候以手里的为准。
  Future<void> _reload() async {
    final id = _entry?.id;
    if (id == null) return;
    final now = await ref.read(dbProvider).journalById(id);
    if (mounted && now != null) setState(() => _entry = now);
  }

  // ─── 界面 ───

  @override
  Widget build(BuildContext context) {
    ref.listen(journalRefreshProvider, (_, __) => _reload());
    final wide = context.isWide;
    final (side, main) = _editing ? _editParts() : _viewParts();
    return PopScope(
      canPop: !_editing,
      onPopInvokedWithResult: (didPop, _) {
        if (!didPop) _leave();
      },
      child: Scaffold(
        appBar: _bar(wide),
        body: Column(children: [
          Expanded(
            child: wide
                ? Row(crossAxisAlignment: CrossAxisAlignment.start, children: [
                    SizedBox(
                      width: MediaQuery.sizeOf(context).width * 0.36,
                      child: ListView(
                          padding: const EdgeInsets.fromLTRB(16, 8, 8, 24),
                          children: side),
                    ),
                    Expanded(
                      child: ListView(
                        controller: _scroll,
                        padding: const EdgeInsets.fromLTRB(16, 8, 24, 24),
                        children: [
                          Align(
                            alignment: Alignment.topLeft,
                            child: ConstrainedBox(
                              constraints: const BoxConstraints(maxWidth: 720),
                              child: Column(
                                  crossAxisAlignment:
                                      CrossAxisAlignment.stretch,
                                  children: main),
                            ),
                          ),
                        ],
                      ),
                    ),
                  ])
                : ListView(
                    controller: _scroll,
                    padding: const EdgeInsets.fromLTRB(16, 8, 16, 32),
                    children: [...main, const SizedBox(height: 16), ...side],
                  ),
          ),
          // 贴着键盘，写长文时不用滚回去找格式按钮。
          if (_editing)
            Material(
              color: Theme.of(context).colorScheme.surfaceContainerHigh,
              child: SafeArea(
                top: false,
                child: BodyToolbar(_body, key: ObjectKey(_body)),
              ),
            ),
        ]),
      ),
    );
  }

  AppBar _bar(bool wide) => AppBar(
        leading: _editing
            ? IconButton(
                icon: const Icon(Icons.close_rounded),
                tooltip: '关闭',
                onPressed: _leave,
              )
            : null,
        title: Text(switch ((_isNew, _editing)) {
          (true, _) => '新建手账',
          (_, true) => '编辑手账',
          _ => '手账',
        }),
        actions: [
          if (_editing)
            FilledButton(onPressed: _save, child: const Text('保存'))
          else if (!ref.watch(viewOnlyProvider)) ...[
            IconButton(
              tooltip: '编辑',
              icon: const Icon(Icons.edit_outlined),
              onPressed: _edit,
            ),
            IconButton(
              tooltip: '删除',
              icon: const Icon(Icons.delete_outline),
              onPressed: _delete,
            ),
          ],
          // 车机的悬浮球常停在右上角，按钮让开它。
          SizedBox(width: wide ? 72 : 8),
        ],
      );

  /// [images] 里传在公开图床上的有几张。
  static int _public(List<String> images) => images
      .where((s) => isRemoteImage(s) && !s.startsWith('gh-private://'))
      .length;

  /// 宽屏分两栏：左边是「在哪、什么样」，右边是文字。窄屏上文字在前，其余接在后面。
  (List<Widget> side, List<Widget> main) _viewParts() {
    final e = _entry!;
    final photos = photoStrip(e.mediaPaths);
    final cs = Theme.of(context).colorScheme;
    return (
      [
        _MapStrip(lat: e.lat, lng: e.lng),
        if (photos.isNotEmpty) ...[
          const SizedBox(height: 12),
          Wrap(spacing: 8, runSpacing: 8, children: [
            for (final (i, src) in photos.indexed)
              _Tile(
                src: src,
                onTap: () => showPhotoGallery(context, photos, i),
              ),
          ]),
        ],
        UploadStatusLine(e, action: true),
      ],
      [
        Text(e.title.isEmpty ? '（没有标题）' : e.title,
            style: Theme.of(context)
                .textTheme
                .titleLarge
                ?.copyWith(fontWeight: FontWeight.w700)),
        const SizedBox(height: 6),
        _line(
          Icons.access_time_rounded,
          _fmtTime.format(e.time),
          tail: ref.watch(_onGithub) && e.level == 'private'
              ? switch (_public(journalImages(e.mediaPaths, e.richContent))) {
                  0 => '仅自己可见',
                  final n => '有 $n 张在公开图床上',
                }
              : null,
        ),
        const SizedBox(height: 12),
        if (e.richContent.isEmpty)
          Text('没有正文', style: TextStyle(color: cs.onSurfaceVariant))
        else
          BodyReader(e.richContent, key: ValueKey(e.richContent)),
      ],
    );
  }

  (List<Widget> side, List<Widget> main) _editParts() {
    final cs = Theme.of(context).colorScheme;
    final place = _place;
    return (
      [
        if (place != null)
          Semantics(
            button: true,
            label: '在地图上改位置',
            child: GestureDetector(
              behavior: HitTestBehavior.opaque,
              onTap: _pickPlace,
              child: _MapStrip(lat: place.lat, lng: place.lng),
            ),
          ),
        Row(children: [
          Expanded(
            child: Text(
              place == null
                  ? (_locating ? '正在定位…' : '没有定到位置')
                  : place.note ?? (_isNew ? '你现在的位置' : '当时的位置'),
              style: TextStyle(fontSize: 13, color: cs.onSurfaceVariant),
            ),
          ),
          TextButton.icon(
            icon: const Icon(Icons.map_outlined, size: 18),
            label: const Text('在地图上选'),
            onPressed: _pickPlace,
          ),
        ]),
        const SizedBox(height: 4),
        Wrap(spacing: 8, runSpacing: 8, children: [
          for (final src in _photos)
            _Tile(
              src: src,
              onTap: () =>
                  showPhotoGallery(context, _photos, _photos.indexOf(src)),
              onRemove: () => setState(() => _photos.remove(src)),
            ),
        ]),
        const SizedBox(height: 8),
        Wrap(spacing: 8, runSpacing: 8, children: [
          OutlinedButton.icon(
            onPressed: () => _addPhotos(ImageSource.camera),
            icon: const Icon(Icons.camera_alt_outlined, size: 18),
            label: const Text('拍照'),
          ),
          OutlinedButton.icon(
            onPressed: () => _addPhotos(ImageSource.gallery),
            icon: const Icon(Icons.photo_library_outlined, size: 18),
            label: const Text('从相册选'),
          ),
        ]),
        // 公开还是私有只决定照片传到哪个 GitHub 仓库，别的图床用不上。
        if (ref.watch(_onGithub))
          SwitchListTile(
            contentPadding: EdgeInsets.zero,
            title: const Text('照片仅自己可见'),
            subtitle: const Text('传到私有图床，别人拿到地址也打不开'),
            value: _level == 'private',
            onChanged: (on) =>
                setState(() => _level = on ? 'private' : 'public'),
          ),
      ],
      [
        if (_resumed)
          Row(children: [
            Expanded(
              child: Text('接着上次没写完的',
                  style: TextStyle(fontSize: 13, color: cs.onSurfaceVariant)),
            ),
            TextButton(
                onPressed: _startOver,
                child: Text(_isNew ? '清空重写' : '不要这些修改')),
          ]),
        TextField(
          controller: _title,
          textInputAction: TextInputAction.next,
          style: Theme.of(context).textTheme.titleLarge,
          decoration: InputDecoration(hintText: '标题', errorText: _titleError),
          onChanged: (_) {
            if (_titleError != null) setState(() => _titleError = null);
          },
        ),
        const SizedBox(height: 8),
        _line(Icons.access_time_rounded, _fmtTime.format(_time)),
        const SizedBox(height: 12),
        BodyEditor(_body, key: ObjectKey(_body), scroll: _scroll),
      ],
    );
  }

  Widget _line(IconData icon, String text, {String? tail}) {
    final color = Theme.of(context).colorScheme.onSurfaceVariant;
    final style = TextStyle(fontSize: 13, color: color);
    return Wrap(
        spacing: 5,
        crossAxisAlignment: WrapCrossAlignment.center,
        children: [
          Icon(icon, size: 15, color: color),
          Text(text, style: style),
          if (tail != null) ...[
            const SizedBox(width: 8),
            Icon(Icons.lock_outline, size: 15, color: color),
            Text(tail, style: style),
          ],
        ]);
  }
}

final _fmtTime = DateFormat('yyyy-MM-dd HH:mm');

final _onGithub =
    settingsProvider.select((s) => s.imgHostKind == 'github');

/// 照片栏里的一格。编辑时右上角带删除。
class _Tile extends StatelessWidget {
  const _Tile({required this.src, required this.onTap, this.onRemove});

  final String src;
  final VoidCallback onTap;
  final VoidCallback? onRemove;

  @override
  Widget build(BuildContext context) => Stack(children: [
        GestureDetector(
          onTap: onTap,
          child: ClipRRect(
            borderRadius: BorderRadius.circular(4),
            child: JournalImage(src, width: 96, height: 96),
          ),
        ),
        if (onRemove != null)
          Positioned(
            top: 0,
            right: 0,
            // 看着小，按得到的范围是整个 48 见方。
            child: IconButton(
              tooltip: '去掉这张',
              onPressed: onRemove,
              icon: const CircleAvatar(
                radius: 12,
                backgroundColor: Colors.black54,
                child: Icon(Icons.close, size: 16, color: Colors.white),
              ),
            ),
          ),
      ]);
}

/// 一条静态小地图，标出手账的位置。不能拖：它在一长页中间，会抢走上下滚动。
class _MapStrip extends ConsumerWidget {
  const _MapStrip({required this.lat, required this.lng});

  /// WGS-84。
  final double lat, lng;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final s = ref.watch(settingsProvider);
    var at = LatLng(lat, lng);
    if (CoordConverter.needsGcj02(s.mapProvider)) {
      final g = CoordConverter.wgs84ToGcj02(lat, lng);
      at = LatLng(g.lat, g.lng);
    }
    final cs = Theme.of(context).colorScheme;
    return ClipRRect(
      borderRadius: BorderRadius.circular(6),
      child: SizedBox(
        height: 140,
        child: IgnorePointer(
          child: FlutterMap(
            // 地图只在创建时取一次中心，换了位置要重建。
            key: ValueKey(at),
            options: MapOptions(
              initialCenter: at,
              initialZoom: 14,
              interactionOptions:
                  const InteractionOptions(flags: InteractiveFlag.none),
            ),
            children: [
              BaseTileLayer(
                provider: s.mapProvider,
                style: s.mapStyle,
                customOsmUrl: s.customOsmTileUrl,
                ovitalUrl: s.ovitalTileUrl,
                small: true,
              ),
              MarkerLayer(markers: [
                Marker(
                  point: at,
                  width: 34,
                  height: 34,
                  child: DecoratedBox(
                    decoration: BoxDecoration(
                      color: cs.primary,
                      shape: BoxShape.circle,
                      border: Border.all(color: Colors.white, width: 2.5),
                    ),
                    child:
                        Icon(Icons.place_rounded, color: cs.onPrimary, size: 20),
                  ),
                ),
              ]),
            ],
          ),
        ),
      ),
    );
  }
}
