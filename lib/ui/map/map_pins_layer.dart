// 手账气泡层：查当前视口里的手账，画成图钉，处理点开与隐藏。
part of 'map_screen.dart';

/// 手账气泡藏了哪些。只管这一次打开 App，不存盘：下次都回来，免得忘了自己藏过。
final _pinFilterProvider =
    StateProvider<({bool all, Set<int> ids})>((_) => (all: false, ids: {}));

class _JournalPinsLayer extends ConsumerStatefulWidget {
  const _JournalPinsLayer({required this.toDisplay, required this.toWgs});
  final LatLng Function(double lat, double lng) toDisplay;
  final LatLng Function(double lat, double lng) toWgs;

  @override
  ConsumerState<_JournalPinsLayer> createState() => _JournalPinsLayerState();
}

class _JournalPinsLayerState extends ConsumerState<_JournalPinsLayer> {
  /// 一屏最多画这么多，再多也分不清谁是谁。
  static const int _limit = 200;

  List<db_t.JournalSpot> _spots = const [];

  /// 上次查的范围（显示坐标，比视口大一圈），以及当时的缩放。
  LatLngBounds? _loaded;
  double _loadedZoom = 0;
  Timer? _settle;
  int _query = 0;

  // 图钉子树的缓存：平移每帧都会走到 build，但只有缩放跨档、数据或隐藏名单变了才重建
  // 图钉（里面有照片缩略图）。
  Widget? _pins;
  double? _pinsBucket;
  Object? _pinsFilter;

  /// 建好的图钉。地图挪了重新查一次，大半还是原来那些，内容没变的直接沿用。
  final _built = <int, (db_t.JournalSpot, Marker)>{};

  @override
  void dispose() {
    _settle?.cancel();
    super.dispose();
  }

  bool _covers(MapCamera camera) {
    final loaded = _loaded;
    if (loaded == null || !loaded.containsBounds(camera.visibleBounds)) {
      return false;
    }
    // 上次就没装下，放大后该给眼前这块补上。
    return _spots.length < _limit || camera.zoom < _loadedZoom + 1;
  }

  Future<void> _load() async {
    if (!mounted) return;
    final camera = MapCamera.of(context);
    final v = camera.visibleBounds;
    final padLat = (v.north - v.south) / 2, padLng = (v.east - v.west) / 2;
    final area = LatLngBounds.unsafe(
      north: math.min(v.north + padLat, 90),
      south: math.max(v.south - padLat, -90),
      east: math.min(v.east + padLng, 180),
      west: math.max(v.west - padLng, -180),
    );
    _loaded = area;
    _loadedZoom = camera.zoom;
    final sw = widget.toWgs(area.south, area.west);
    final ne = widget.toWgs(area.north, area.east);
    final mine = ++_query;
    final spots = await ref.read(dbProvider).journalSpotsIn(
        south: sw.latitude,
        north: ne.latitude,
        west: sw.longitude,
        east: ne.longitude,
        limit: _limit);
    if (!mounted || mine != _query) return;
    setState(() {
      _spots = spots;
      _pins = null;
    });
  }

  @override
  Widget build(BuildContext context) {
    ref.listen<int>(journalRefreshProvider, (_, __) => _load());
    // 换底图会换坐标系，气泡得跟着挪。
    ref.listen(
        settingsProvider.select((s) => s.mapProvider),
        (_, __) => setState(() {
              _pins = null;
              _built.clear();
            }));
    final filter = ref.watch(_pinFilterProvider);
    final camera = MapCamera.of(context);
    if (!_covers(camera)) {
      _settle?.cancel();
      _settle = Timer(const Duration(milliseconds: 250), _load);
    }
    // 网页上每帧重建图钉是缩放卡顿的主因，那里不随缩放变大小。
    final bucket = kIsWeb ? 16.0 : (camera.zoom * 10).round() / 10;
    if (_pins == null || bucket != _pinsBucket || filter != _pinsFilter) {
      if (bucket != _pinsBucket) _built.clear();
      _pinsBucket = bucket;
      _pinsFilter = filter;
      // 跟着地图一起缩放，但不小于还认得出的约 12 像素。
      final scale = math.pow(2.0, bucket - 16.0).toDouble().clamp(0.28, 3.0);
      final reuse = {..._built};
      _built.clear();
      for (final s in _spots) {
        final old = reuse[s.id];
        _built[s.id] =
            old != null && old.$1 == s ? old : (s, _marker(s, scale));
      }
      _pins = MarkerLayer(markers: [
        if (!filter.all)
          for (final (s, marker) in _built.values)
            if (!filter.ids.contains(s.id)) marker,
      ]);
    }
    return _pins!;
  }

  Marker _marker(db_t.JournalSpot s, double scale) => Marker(
        key: ValueKey(s.id),
        point: widget.toDisplay(s.lat, s.lng),
        width: 44 * scale,
        height: 54 * scale,
        // 图钉整个在坐标点上方，针尖正好落在点上；地图转了也保持直立。
        alignment: Alignment.topCenter,
        rotate: true,
        child: Semantics(
          button: true,
          onLongPressHint: '隐藏这条手账气泡',
          child: GestureDetector(
            onTap: () => _open(s.id),
            onLongPress: () => _offerHide(s),
            // 阴影、圆形裁剪加照片：把栅格存下来，平移时只挪图层不重画。
            child: RepaintBoundary(
              child: FittedBox(
                alignment: Alignment.bottomCenter,
                child: _JournalPin(entry: _pinEntry(s)),
              ),
            ),
          ),
        ),
      );

  /// 图钉部件收整行，这里只填它会画的标题和照片。正文是空的，不能拿去编辑，
  /// 点开时按 id 重新取。
  static db_t.JournalEntry _pinEntry(db_t.JournalSpot s) => db_t.JournalEntry(
        id: s.id,
        uuid: '',
        time: s.time,
        lat: s.lat,
        lng: s.lng,
        title: s.title,
        richContent: '',
        mediaPaths: s.mediaPaths,
        layerId: 0,
        level: 'public',
      );

  Future<void> _open(int id) async {
    final entry = await ref.read(dbProvider).journalById(id);
    if (!mounted) return;
    if (entry != null) await journal_ui.openJournalDetail(context, ref, entry);
    if (mounted) await _load();
  }

  void _offerHide(db_t.JournalSpot s) {
    void hide(({bool all, Set<int> ids}) next) {
      Navigator.of(context, rootNavigator: true).pop();
      ref.read(_pinFilterProvider.notifier).state = next;
    }

    final now = ref.read(_pinFilterProvider);
    showAppSheet<void>(
      context: context,
      title: s.title,
      builder: (_) => Column(
        children: [
          ListTile(
            leading: const Icon(Icons.visibility_off_outlined),
            title: const Text('隐藏这个气泡'),
            onTap: () => hide((all: false, ids: {...now.ids, s.id})),
          ),
          ListTile(
            leading: const Icon(Icons.visibility_off_rounded),
            title: const Text('隐藏全部气泡'),
            subtitle: const Text('在图层里可以重新打开'),
            onTap: () => hide((all: true, ids: const {})),
          ),
        ],
      ),
    );
  }
}
