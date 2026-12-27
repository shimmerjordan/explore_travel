import 'package:flutter/material.dart';
import 'package:flutter_map/flutter_map.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../app/providers.dart';
import '../../services/ai/chat_session.dart';
import '../../services/ai/trip_plan.dart';
import '../../services/map/base_tile_layer.dart';
import '../common/format.dart';
import '../companion/chat_view.dart';

/// 一份方案：正文，加上画着路线的小地图。写给地图用的数据不给人看。
class TripReply extends StatelessWidget {
  const TripReply(this.message, {super.key});

  final AiMessage message;

  @override
  Widget build(BuildContext context) {
    final (:prose, :plan, :drawing) =
        splitTripReply(message.text, streaming: message.streaming);
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        ChatMarkdown(prose, writing: message.streaming && !drawing),
        if (drawing)
          Padding(
            padding: const EdgeInsets.only(top: 8),
            child: Text('正在把路线画到地图上…',
                style: TextStyle(
                    fontSize: 14,
                    color: Theme.of(context).colorScheme.onSurfaceVariant)),
          ),
        if (plan != null) TripCard(plan),
      ],
    );
  }
}

Color _colorOf(String type) => switch (type) {
      '景点' => const Color(0xFF26A69A),
      '餐饮' => const Color(0xFFFFA726),
      '住宿' => const Color(0xFFBA68C8),
      '交通' => const Color(0xFF42A5F5),
      '出发地' => const Color(0xFFEF5350),
      _ => const Color(0xFF90A4AE),
    };

/// 路线小地图：按先后编号，点一下看名字。
class TripCard extends ConsumerWidget {
  const TripCard(this.plan, {super.key});

  final TripPlan plan;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final cs = Theme.of(context).colorScheme;
    final s = ref.watch(settingsProvider);
    final points = [for (final stop in plan.stops) stop.at];
    // 出发地可能在千里之外，按它缩放的话，要去的几处就挤成一个点了。
    final there = [
      for (final stop in plan.stops)
        if (stop.type != '出发地') stop.at,
    ];
    final walk = walkingEffort(plan.walkingKm);
    return Card(
      margin: const EdgeInsets.only(top: 10, bottom: 4),
      clipBehavior: Clip.antiAlias,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          SizedBox(
            height: 220,
            child: FlutterMap(
              options: MapOptions(
                initialCameraFit: CameraFit.coordinates(
                  coordinates: there.isEmpty ? points : there,
                  padding: const EdgeInsets.all(32),
                  maxZoom: 15,
                ),
                interactionOptions: const InteractionOptions(
                  // 一个手指留给列表滚动，两个手指才动地图。
                  flags: InteractiveFlag.pinchZoom |
                      InteractiveFlag.pinchMove |
                      InteractiveFlag.doubleTapZoom,
                ),
              ),
              children: [
                BaseTileLayer(
                  provider: s.mapProvider,
                  style: s.mapStyle,
                  customOsmUrl: s.customOsmTileUrl,
                  ovitalUrl: s.ovitalTileUrl,
                  small: true,
                ),
                PolylineLayer(polylines: [
                  Polyline(points: points, color: cs.primary, strokeWidth: 3),
                ]),
                MarkerLayer(markers: [
                  for (final (i, stop) in plan.stops.indexed)
                    Marker(
                      point: stop.at,
                      width: 32,
                      height: 32,
                      child: Tooltip(
                        message: '${stop.name} · ${stop.type}',
                        triggerMode: TooltipTriggerMode.tap,
                        child: DecoratedBox(
                          decoration: BoxDecoration(
                            color: _colorOf(stop.type),
                            shape: BoxShape.circle,
                            border: Border.all(color: Colors.white, width: 2),
                          ),
                          child: Center(
                            child: Text('${i + 1}',
                                textScaler: TextScaler.noScaling,
                                style: const TextStyle(
                                    fontSize: 13,
                                    fontWeight: FontWeight.w700,
                                    color: Colors.black)),
                          ),
                        ),
                      ),
                    ),
                ]),
              ],
            ),
          ),
          Padding(
            padding: const EdgeInsets.all(12),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              spacing: 6,
              children: [
                if (plan.destination.isNotEmpty)
                  Text(plan.destination,
                      style: const TextStyle(
                          fontSize: 16, fontWeight: FontWeight.w700)),
                if (plan.totalKm > 0)
                  Text(
                    '全程约 ${fmtDistance(plan.totalKm * 1000)}'
                    '${plan.walkingKm > 0 ? '，其中走路 ${fmtDistance(plan.walkingKm * 1000)}，'
                        '约 ${fmtDuration(walk.time)}、${fmtCount(walk.steps)} 步、'
                        '${walk.kcal} 千卡' : ''}',
                    style: const TextStyle(fontSize: 14),
                  ),
                Wrap(spacing: 12, runSpacing: 4, children: [
                  for (final type in {for (final stop in plan.stops) stop.type})
                    Row(mainAxisSize: MainAxisSize.min, children: [
                      Container(
                        width: 10,
                        height: 10,
                        decoration: BoxDecoration(
                            color: _colorOf(type), shape: BoxShape.circle),
                      ),
                      const SizedBox(width: 5),
                      Text(type,
                          style: TextStyle(
                              fontSize: 13, color: cs.onSurfaceVariant)),
                    ]),
                ]),
              ],
            ),
          ),
        ],
      ),
    );
  }
}
