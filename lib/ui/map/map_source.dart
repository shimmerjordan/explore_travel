// 底图用哪家的，以及加载慢、加载不出来、这家没有地图时说一声。
part of 'map_screen.dart';

/// 左上的胶囊：正在用哪家的地图，点开换。
class _MapSourceChip extends ConsumerWidget {
  const _MapSourceChip();

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final name =
        ref.watch(settingsProvider.select((s) => s.mapProvider)).label;
    return _MapChip(
      label: '地图供应商：$name，点按更换',
      onTap: () => _showMapSourceSheet(context),
      leading: const Icon(Icons.public_rounded,
          color: MapChrome.onChrome, size: 18),
      text: name,
    );
  }
}

void _showMapSourceSheet(BuildContext context) => showAppSheet<void>(
      context: context,
      title: '地图供应商',
      builder: (_) => const _MapSourceSheet(),
    );

/// 四家地图选一家，点了就换。
class _MapSourceSheet extends ConsumerWidget {
  const _MapSourceSheet();

  static String _about(MapProvider p) => switch (p) {
        MapProvider.amap => '国内最快，路名最全；国外放大了是空白',
        MapProvider.google => '国外更细，国内要能连上 Google',
        MapProvider.osm => '国内常打不开，可以填一个镜像地址',
        MapProvider.ovital => '用自己电脑上奥维的瓦块服务',
      };

  Future<void> _pick(
      BuildContext context, WidgetRef ref, MapProvider p) async {
    bool ready() =>
        p != MapProvider.ovital ||
        normalizeTileTemplate(ref.read(settingsProvider).ovitalTileUrl) != null;
    // 奥维没有公开的地址，得先填自己那台电脑的；填好了直接换过去。
    if (!ready()) {
      await showMapKeysSheet(context);
      SettingField.commit(); // 弹层还在收起，刚打的字可能还没存
    }
    if (!context.mounted || !ready()) return;
    ref
        .read(settingsProvider.notifier)
        .update((s) => s.copyWith(mapProvider: p));
    Navigator.pop(context);
  }

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final using = ref.watch(settingsProvider.select((s) => s.mapProvider));
    return Column(
      children: [
        for (final p in const [
          MapProvider.amap,
          MapProvider.google,
          MapProvider.osm,
          MapProvider.ovital,
        ])
          ListTile(
            title: Text(p.label),
            subtitle: Text(_about(p)),
            selected: p == using,
            trailing: p == using ? const Icon(Icons.check_rounded) : null,
            onTap: () => _pick(context, ref, p),
          ),
        const Divider(height: 1),
        ListTile(
          leading: const Icon(Icons.key_rounded),
          title: const Text('地图地址与密钥'),
          subtitle: const Text('OSM 镜像、奥维地址、高德密钥'),
          trailing: const Icon(Icons.chevron_right_rounded),
          onTap: () => showMapKeysSheet(context),
        ),
        const SizedBox(height: 8),
      ],
    );
  }
}

/// 屏幕上的底图还没齐时说一声：在加载第几格，有几格加载不出来，或者这家在这里没有地图。
///
/// 网快的时候一眨眼就齐了，等够 0.6 秒才说。
class _TileNote extends ConsumerStatefulWidget {
  const _TileNote(this.status, {required this.brief});
  final ValueListenable<TileStatus> status;

  /// 窄窗里只说半句，不然要折成三行，盖住上面的胶囊。
  final bool brief;

  @override
  ConsumerState<_TileNote> createState() => _TileNoteState();
}

class _TileNoteState extends ConsumerState<_TileNote> {
  Timer? _patience;
  bool _slow = false;

  @override
  void initState() {
    super.initState();
    widget.status.addListener(_onStatus);
  }

  @override
  void dispose() {
    widget.status.removeListener(_onStatus);
    _patience?.cancel();
    super.dispose();
  }

  void _onStatus() => setState(() {
        if (widget.status.value.waiting == 0) {
          _patience?.cancel();
          _patience = null;
          _slow = false;
        } else {
          _patience ??= Timer(const Duration(milliseconds: 600),
              () => setState(() => _slow = true));
        }
      });

  @override
  Widget build(BuildContext context) {
    final (:total, :waiting, :failed, :noMap) = widget.status.value;
    if (waiting > 0) {
      if (!_slow) return const SizedBox.shrink();
      return IgnorePointer(
        child: Semantics(
          label: '正在加载地图',
          liveRegion: true,
          excludeSemantics: true,
          child: _MapNote(
            '正在加载地图 ${total - waiting - failed}/$total',
            leading: const SizedBox.square(
              dimension: 14,
              child: CircularProgressIndicator(
                  strokeWidth: 2, color: MapChrome.onChrome),
            ),
          ),
        ),
      );
    }
    // 缺几格不稀奇，国境线外、海边都有；整屏都没有，才看着像卡住了。
    final nothing = total > 0 && noMap == total;
    if (failed == 0 && !nothing) return const SizedBox.shrink();
    final provider = ref.watch(settingsProvider.select((s) => s.mapProvider));
    // 高德取不到，多半是眼下没网，换哪家都一样；别家才可能是那一家连不上。
    final swap = nothing || provider != MapProvider.amap;
    final (icon, what, then) = nothing
        ? (
            Icons.wrong_location_outlined,
            '${provider.label}没有这里的地图',
            '点这里换一家'
          )
        : (
            Icons.cloud_off_rounded,
            '$failed 格加载不出来',
            swap ? '点这里换一家地图' : '网好了会自动补上'
          );
    final note = _MapNote(
      widget.brief ? what : '$what，$then',
      leading: Icon(icon, size: 16, color: MapChrome.onChrome),
    );
    return Semantics(
      button: swap,
      label: nothing ? '$what，$then' : '有 $failed 格地图加载不出来，$then',
      liveRegion: true,
      excludeSemantics: true,
      child: !swap
          ? IgnorePointer(child: note)
          : GestureDetector(
              behavior: HitTestBehavior.opaque,
              onTap: () => _showMapSourceSheet(context),
              child: ConstrainedBox(
                constraints: const BoxConstraints(minHeight: 48),
                child: Center(heightFactor: 1, child: note),
              ),
            ),
    );
  }
}
