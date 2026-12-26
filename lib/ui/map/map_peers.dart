// 地图上的人：右上角自己的资料卡、队友标记与轨迹。
part of 'map_screen.dart';

class _ProfileCard extends ConsumerWidget {
  final VoidCallback onTap;

  /// 只留头像。
  final bool compact;
  const _ProfileCard({required this.onTap, this.compact = false});
  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final (name, photo, id) = ref.watch(settingsProvider
        .select((s) => (s.displayName, s.avatarBase64, s.selfPeerId)));
    return Semantics(
      button: true,
      // 头像里的字也会被读进来（「旅 旅人」），所以整块画面排除，只留这一句。
      label: '$name，查看个人资料',
      child: Material(
        color: MapChrome.glass,
        borderRadius: BorderRadius.circular(6),
        child: InkWell(
          borderRadius: BorderRadius.circular(6),
          onTap: onTap,
          // ExcludeSemantics 只包画面，包住 InkWell 的话读屏能读不能点。
          child: ExcludeSemantics(
            child: Padding(
              padding: const EdgeInsets.all(8),
              child: Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  UserAvatar(radius: 16, b64: photo, name: name, id: id),
                  // 长昵称截断：右上角要和左上那排按钮共用一行。
                  if (!compact)
                    Container(
                      constraints: const BoxConstraints(maxWidth: 100),
                      padding: const EdgeInsets.only(left: 8, right: 4),
                      child: Text(name,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: const TextStyle(
                              color: MapChrome.onChrome,
                              fontSize: 13,
                              fontWeight: FontWeight.w500)),
                    ),
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }
}

class _PeerTrailsLayer extends ConsumerWidget {
  final LatLng Function(double, double) toDisplay;
  const _PeerTrailsLayer({required this.toDisplay});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final peers = ref.watch(groupPeersProvider);
    final trails = ref.watch(groupTrailsProvider);
    // 只订阅队友覆盖项：整份 settings 里主题 / 地图源 / AI 配置随便动一项都会
    // notify，没必要为此把全部队友轨迹重画一遍。PeerOverrideX 的解析规则只
    // 依赖 peerOverrides，用一个只带该字段的壳复用它，免得在这儿再抄一份
    // visible / color / name 的解析。
    final overrides =
        ref.watch(settingsProvider.select((s) => s.peerOverrides));
    final s = AppSettings(peerOverrides: overrides);
    final level = ref.watch(settingsProvider.select((s) => s.trailLevel));
    if (peers.isEmpty) return const SizedBox.shrink();
    // Look up the peer's avatar from the leaderboard — entries are signed
    // snapshots that travel on the same mesh as locations, so by the time a
    // peer is on the map their avatar (if they set one) is already in our
    // local store. Self peers won't be here but they're not rendered as
    // remote markers anyway.
    final lbEntries = ref.read(leaderboardServiceProvider).current;
    final lines = <({List<LatLng> points, Color color})>[];
    final markers = <Marker>[];
    for (final p in peers) {
      if (!s.peerVisible(p.id)) continue;
      final color = Color(s.peerColor(p.id) ?? p.color);
      final name = s.peerName(p.id) ?? p.name;
      for (final run in TrackLink.runs(
          trails[p.id] ?? const [],
          (c) => (
                lat: c[0],
                lng: c[1],
                tMs: c[2].toInt(),
                flags: 0,
                accuracy: null,
              ))) {
        lines.add((
          points: [for (final c in run) toDisplay(c[0], c[1])],
          color: color,
        ));
      }
      if (p.fix case final fix?) {
        final entry = lbEntries
            .where((e) => e.peerId == personOf(p.id))
            .firstOrNull;
        markers.add(Marker(
          point: toDisplay(fix.lat, fix.lng),
          width: 44,
          height: 44,
          child: _PeerMarker(
            online: p.online,
            at: fix.time,
            color: color,
            name: name,
            avatarB64: entry?.avatarBase64 ?? '',
          ),
        ));
      }
    }
    return Stack(
      children: [
        if (lines.isNotEmpty)
          TrailOpacity(
              level: level, child: TrailLines(lines: lines, level: level)),
        if (markers.isNotEmpty) MarkerLayer(markers: markers),
      ],
    );
  }
}

/// 队友标记的说明：地图上只是一个彩色头像圈加一颗在线小点，读屏得听出这是谁、
/// 在不在线、位置是什么时候的。
///
/// 公开函数便于在 widget test 里直接断言（[_PeerMarker] 是库私有部件）。
String peerMarkerLabel(
        {required String name, required bool online, required DateTime at}) =>
    '$name，${online ? '在线' : '已离线'}，${fmtClock(at)} 在这里';

class _PeerMarker extends StatelessWidget {
  final bool online;
  final DateTime at;
  final Color color;
  final String name;
  final String avatarB64;
  const _PeerMarker(
      {required this.online,
      required this.at,
      required this.color,
      required this.name,
      this.avatarB64 = ''});
  @override
  Widget build(BuildContext context) {
    final initial = name.isEmpty ? '?' : name.characters.first;
    final label = peerMarkerLabel(name: name, online: online, at: at);
    final shown = online ? color : color.withValues(alpha: 0.45);
    final avatar = avatarImage(avatarB64);
    final avatarImg = avatar == null
        ? null
        : DecorationImage(
            image: avatar, fit: BoxFit.cover, onError: (_, __) {});
    return Tooltip(
      message: label,
      // tooltip 与下面的 label 是同一句话，两个都留会被念两遍。
      excludeFromSemantics: true,
      child: Semantics(
        label: '队友 $label',
        // 头像的兜底首字母是「没有照片时的替代画面」，从不是信息。
        excludeSemantics: true,
        child: Stack(
          alignment: Alignment.bottomRight,
          children: [
            Container(
              decoration: BoxDecoration(
                color: avatarImg == null ? shown : null,
                image: avatarImg,
                shape: BoxShape.circle,
                border: Border.all(
                    color: online ? shown : MapChrome.onChromeMuted, width: 3),
                boxShadow: [
                  BoxShadow(
                      color: Colors.black.withValues(alpha: 0.4), blurRadius: 6),
                ],
              ),
              alignment: Alignment.center,
              child: avatarImg != null
                  ? null
                  : Text(initial,
                      style: const TextStyle(
                          color: MapChrome.onChrome,
                          fontWeight: FontWeight.bold,
                          fontSize: 16)),
            ),
            if (online)
              Container(
                width: 10,
                height: 10,
                decoration: BoxDecoration(
                  color: MapChrome.online,
                  shape: BoxShape.circle,
                  border: Border.all(color: MapChrome.markerRing, width: 1.5),
                ),
              ),
          ],
        ),
      ),
    );
  }
}
