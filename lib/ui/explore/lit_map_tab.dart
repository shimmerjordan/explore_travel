import 'package:flutter/material.dart';
import 'package:flutter_map/flutter_map.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:latlong2/latlong.dart';

import '../../app/providers.dart';
import '../../models/models.dart';
import '../../services/geo/admin_regions.dart';
import '../../services/map/tile_providers.dart';
import '../common/empty_state.dart';
import '../common/pixel.dart';
import 'figure.dart';

/// 点亮的颜色，和「世界迷雾」一样是青色。
const _lit = Color(0xFF4DD0E1);

/// 「点亮地图」：去过的市整块亮起来。
class LitMapTab extends ConsumerStatefulWidget {
  const LitMapTab({super.key, required this.places, required this.onDownload});

  final AdminMapData places;
  final VoidCallback? onDownload;

  @override
  ConsumerState<LitMapTab> createState() => _LitMapTabState();
}

class _LitMapTabState extends ConsumerState<LitMapTab>
    with AutomaticKeepAliveClientMixin {
  /// Base-map override for THIS tab only. Amap has no useful rendering
  /// outside China, so foreign lit countries need Google / OSM.
  MapProvider? _provider;

  // Keep the map alive across tab flips — reloading tiles on every switch
  // reads as jank.
  @override
  bool get wantKeepAlive => true;

  @override
  Widget build(BuildContext context) {
    super.build(context);
    final places = widget.places;
    if (!places.hasIndex) {
      return EmptyState(
        title: '还没有地图边界',
        hint: '下载以后，走过的市会在地图上整块亮起来。只下载去过的地方。',
        sprite: PixelSprites.map,
        actionLabel: '下载',
        onAction: widget.onDownload,
      );
    }
    final s = ref.watch(settingsProvider);
    final provider = _provider ?? s.mapProvider;
    // Major regions label first; the rest appear as you zoom in.
    final byArea = [...places.lit]
      ..sort((a, b) => b.areaScore.compareTo(a.areaScore));
    final major = byArea.take((byArea.length / 3).ceil()).toSet();
    return Stack(
      children: [
        FlutterMap(
          options: MapOptions(
            initialCenter: places.lit.isEmpty
                ? const LatLng(34.5, 108.0)
                : places.lit.first.center,
            initialZoom: places.lit.isEmpty ? 3.6 : 5.2,
            minZoom: 2.5,
            maxZoom: 12,
            backgroundColor: const Color(0xFF0B1620),
            interactionOptions: const InteractionOptions(
              // A stats-preview map: pinch/pan only, no rotation.
              flags: InteractiveFlag.all & ~InteractiveFlag.rotate,
            ),
          ),
          children: [
            // Dark blue-grey base: dim enough that lit polygons glow, but
            // bright enough that coastlines/roads/labels stay readable
            // (the previous pass was near-black, "看不清底色").
            ColorFiltered(
              colorFilter: const ColorFilter.matrix([
                0.066, 0.222, 0.022, 0, 16, //
                0.066, 0.222, 0.022, 0, 22, //
                0.066, 0.222, 0.022, 0, 34, //
                0, 0, 0, 1, 0,
              ]),
              child: buildTileLayer(
                provider: provider,
                style: s.mapStyle,
                customOsmUrl: s.customOsmTileUrl,
                ovitalUrl: s.ovitalTileUrl,
              ),
            ),
            PolygonLayer(
              // NO runtime simplification: it runs per polygon, so two
              // neighbours' shared border simplifies differently and shows
              // gaps/overlap slivers. Rings are already grid-quantised in
              // the store (which preserves shared edges exactly), and the
              // zoom-jank fix is _ZoomGated below.
              simplificationTolerance: 0,
              polygons: [
                for (final r in places.lit)
                  for (final ring in r.rings)
                    Polygon(
                      points: ring,
                      color: _lit.withValues(alpha: 0.34),
                      borderColor: _lit,
                      borderStrokeWidth: 1.4,
                    ),
              ],
            ),
            // Labels rebuild ONLY when the 0.5-zoom bucket flips — the old
            // per-move setState rebuilt every polygon each frame (缩放特别卡).
            _ZoomGated(
              builder: (zoom) => zoom < 6.0
                  ? const SizedBox.shrink()
                  : MarkerLayer(
                      markers: [
                        for (final r in places.lit)
                          if (zoom >= 7.5 || major.contains(r))
                            Marker(
                              point: r.center,
                              width: 110,
                              height: 24,
                              child: IgnorePointer(
                                child: Text(
                                  r.name,
                                  textAlign: TextAlign.center,
                                  maxLines: 1,
                                  overflow: TextOverflow.ellipsis,
                                  style: const TextStyle(
                                    fontSize: 12,
                                    fontWeight: FontWeight.w600,
                                    color: Colors.white70,
                                    shadows: [
                                      Shadow(
                                          blurRadius: 3, color: Colors.black),
                                    ],
                                  ),
                                ),
                              ),
                            ),
                      ],
                    ),
            ),
          ],
        ),
        Positioned(
          top: 10,
          right: 10,
          child: FilledButton.tonalIcon(
            // 按枚举顺序轮着换，以后加了新底图不用改这里。
            onPressed: () => setState(() => _provider = MapProvider
                .values[(provider.index + 1) % MapProvider.values.length]),
            icon: const Icon(Icons.layers_outlined, size: 18),
            label: Text(provider.label),
          ),
        ),
        Positioned(
          left: 12,
          right: 12,
          bottom: 12,
          child: Container(
            padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 10),
            decoration: BoxDecoration(
              color: const Color(0xE0121E28),
              borderRadius: BorderRadius.circular(10),
              border: Border.all(color: _lit.withValues(alpha: 0.35)),
            ),
            child: Row(
              children: [
                for (final (n, what) in places.counts)
                  Figure(n, what, color: _lit, soft: Colors.white70)
              ],
            ),
          ),
        ),
      ],
    );
  }
}

/// Rebuild-limiter for zoom-dependent layers inside a FlutterMap: its own
/// build runs per camera frame (MapCamera.of subscribes it), but [builder]
/// only re-runs when the zoom crosses a 0.5 step — pan and sub-step zoom
/// return the cached subtree untouched. Same pattern as the map screen's
/// pin scaler; a plain setState-per-move here rebuilt every marker each
/// frame and made pinch-zoom stutter.
class _ZoomGated extends StatefulWidget {
  final Widget Function(double zoomBucket) builder;
  const _ZoomGated({required this.builder});

  @override
  State<_ZoomGated> createState() => _ZoomGatedState();
}

class _ZoomGatedState extends State<_ZoomGated> {
  double? _bucket;
  Widget? _cached;

  @override
  void didUpdateWidget(_ZoomGated old) {
    super.didUpdateWidget(old);
    _cached = null;
  }

  @override
  Widget build(BuildContext context) {
    final z = MapCamera.of(context).zoom;
    final b = (z * 2).round() / 2;
    if (b != _bucket || _cached == null) {
      _bucket = b;
      _cached = widget.builder(b);
    }
    return _cached!;
  }
}
