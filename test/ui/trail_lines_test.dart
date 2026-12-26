import 'package:explore_journal/services/map/fog_raster.dart' show TrailWidth;
import 'package:explore_journal/ui/common/trail_lines.dart';
import 'package:flutter/material.dart';
import 'package:flutter_map/flutter_map.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:latlong2/latlong.dart';

/// 回放和队友的轨迹线：和走过的路一样粗，拖动地图时不重算。
void main() {
  const home = LatLng(30.0, 104.0);
  const line = (points: [home, LatLng(30.01, 104.01)], color: Color(0xFFFF7043));
  late MapController map;
  setUp(() => map = MapController());

  Future<void> show(WidgetTester t, {int level = 2, int lines = 1}) =>
      t.pumpWidget(MaterialApp(
        home: FlutterMap(
          mapController: map,
          options: const MapOptions(initialCenter: home, initialZoom: 14),
          children: [
            TrailOpacity(
              level: level,
              child: TrailLines(
                  lines: [for (var i = 0; i < lines; i++) line], level: level),
            ),
          ],
        ),
      ));

  PolylineLayer layer(WidgetTester t) => t.widget(find.byType(PolylineLayer));
  double width(WidgetTester t) => layer(t).polylines.first.strokeWidth;

  testWidgets('粗细跟着缩放和粗细档走，与走过的路一致', (t) async {
    await show(t);
    for (final zoom in [5.0, 14.0, 16.4, 18.0]) {
      map.move(home, zoom);
      await t.pump();
      expect(width(t), 2 * TrailWidth.radiusAt(zoom), reason: '$zoom 级');
    }
    await show(t, level: 4);
    expect(width(t), 2 * TrailWidth.radiusAt(18, level: 4));
  });

  testWidgets('细线不透明，粗线透出底下的路名；叠在一起的地方不会更深', (t) async {
    await show(t, lines: 2);
    double opacity() => t.widget<Opacity>(find.byType(Opacity)).opacity;
    map.move(home, 5);
    await t.pump();
    expect(opacity(), 1);
    map.move(home, 17);
    await t.pump();
    expect(opacity(), lessThan(0.7));
    expect(layer(t).polylines.every((l) => l.color.a == 1), isTrue);
  });

  testWidgets('拖动地图用的还是同一层，数据变了才换', (t) async {
    await show(t);
    final before = layer(t);
    map.move(const LatLng(30.002, 104.003), 14);
    await t.pump();
    expect(identical(layer(t), before), isTrue);
    await show(t, lines: 2);
    expect(layer(t).polylines.length, 2);
  });
}
