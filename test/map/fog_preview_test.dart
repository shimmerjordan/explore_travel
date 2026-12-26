import 'dart:io';
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:drift/native.dart';
import 'package:explore_journal/data/db/database.dart';
import 'package:explore_journal/models/models.dart';
import 'package:explore_journal/services/fog/fog_cells.dart';
import 'package:explore_journal/services/fog/fog_engine.dart';
import 'package:explore_journal/services/fog/fow_compat.dart';
import 'package:explore_journal/services/map/fog_tile_layer.dart';
import 'package:explore_journal/services/map/fog_tile_worker.dart';
import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter_map/flutter_map.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:latlong2/latlong.dart' show LatLng;

/// 不是断言，是给人看的：拿一份真实的世界迷雾同步数据，用 App 里的迷雾图层在各级
/// 缩放下画成 iPhone 截图大小（402×874 @3x）的 PNG，好和世界迷雾的官方截图并排比。
///
///     FOW_SYNC_ZIP=~/Downloads/Sync.zip FOG_PREVIEW_DIR=/tmp/fog \
///       flutter test test/map/fog_preview_test.dart
///
/// 默认对准走得最密的地方，也可以用 FOG_PREVIEW_AT=纬度,经度 指定。
void main() {
  final zip = Platform.environment['FOW_SYNC_ZIP'];
  final out = Platform.environment['FOG_PREVIEW_DIR'];

  testWidgets('真实数据出图', (t) async {
    final db = AppDb.forTesting(NativeDatabase.memory());
    addTearDown(db.close);
    final fog = FogEngine(db);
    late LatLng home;
    await t.runAsync(() async {
      final parsed = parseFowInputs(
          [(name: 'Sync.zip', bytes: await File(zip!).readAsBytes())]);
      await fog.mergeCells(parsed.cells, 1);
      final at = Platform.environment['FOG_PREVIEW_AT']?.split(',');
      if (at != null) {
        home = LatLng(double.parse(at[0]), double.parse(at[1]));
        return;
      }
      final rows = await db.fogTilesForLayers([1], FogEngine.tileZoom);
      final near = <int, int>{}; // 8×8 块一堆，数哪堆亮得最多
      for (final r in rows) {
        near.update(FogCells.keyOf(r.tileX >> 3, r.tileY >> 3),
            (n) => n + FogCells.popcount(r.bitmap),
            ifAbsent: () => 0);
      }
      final best =
          near.entries.reduce((a, b) => a.value >= b.value ? a : b).key;
      home = LatLng(
          FogEngine.globalYToLat(((FogCells.blockYOf(best) << 3) + 4) << 6),
          FogEngine.globalXToLng(((FogCells.blockXOf(best) << 3) + 4) << 6));
    });

    t.view.devicePixelRatio = 3;
    t.view.physicalSize = const Size(1206, 2622);
    addTearDown(t.view.reset);
    var jobs = 0;
    FogTileWorker.onBake = (_) => jobs++;
    addTearDown(() => FogTileWorker.onBake = null);

    Future<void> shoot(String name, double zoom,
        {FogStyle style = FogStyle.black, int level = 2, Color? tint}) async {
      final screen = GlobalKey();
      await t.pumpWidget(MaterialApp(
        home: RepaintBoundary(
          key: screen,
          child: FlutterMap(
            options: MapOptions(initialCenter: home, initialZoom: zoom),
            children: [
              CustomPaint(size: Size.infinite, painter: _FakeMap()),
              FogTileLayer(
                db: db,
                layerIds: const [1],
                veil: Color(style.color).withValues(alpha: style.opacity),
                tints: {if (tint != null) 1: tint},
                trailLevel: level,
                mapProvider: MapProvider.osm,
              ),
            ],
          ),
        ),
      ));
      for (var quiet = 0, seen = jobs; quiet < 40; quiet++) {
        await t.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 5)));
        await t.pump(const Duration(milliseconds: 20));
        if (jobs != seen) quiet = 0;
        seen = jobs;
      }
      final b =
          screen.currentContext!.findRenderObject() as RenderRepaintBoundary;
      await t.runAsync(() async {
        final img = await b.toImage(pixelRatio: 3);
        final png = await img.toByteData(format: ui.ImageByteFormat.png);
        final f = File('$out/$name.png');
        await f.parent.create(recursive: true);
        await f.writeAsBytes(Uint8List.sublistView(png!));
      });
    }

    for (var z = 9.0; z <= 18; z++) {
      await shoot('z${z.toInt().toString().padLeft(2, '0')}', z);
    }
    for (final s in FogStyle.values) {
      await shoot('style_${s.name}', 13.6, style: s);
      await shoot('street_${s.name}', 16.5, style: s);
    }
    for (var level = 0; level < 5; level++) {
      await shoot('level_$level', 15, level: level);
    }
    await shoot('tint', 14.5, tint: const Color(0xB3FF7043));
  },
      skip: zip == null || out == null,
      timeout: const Timeout(Duration(minutes: 5)));
}

/// 一张浅色的假底图：米色地面、白色路网、一条河、一片绿地，好看出雾有多透。
class _FakeMap extends CustomPainter {
  @override
  void paint(Canvas canvas, Size size) {
    final w = size.width, h = size.height;
    canvas.drawRect(Offset.zero & size, Paint()..color = const Color(0xFFF4F1EA));
    final road = Paint()..color = const Color(0xFFFFFFFF);
    for (var x = -h; x < w + h; x += 52) {
      canvas.drawLine(Offset(x, 0), Offset(x + h * .25, h), road..strokeWidth = 3);
    }
    for (var y = 0.0; y < h + 52; y += 52) {
      canvas.drawLine(Offset(0, y), Offset(w, y - w * .12),
          road..strokeWidth = y % 208 == 0 ? 5 : 2);
    }
    canvas.drawPath(
        Path()
          ..addPolygon([
            Offset(w * .62, 0), Offset(w * .75, 0), Offset(w * .55, h * .5), //
            Offset(w * .7, h), Offset(w * .55, h), Offset(w * .42, h * .5),
          ], true),
        Paint()..color = const Color(0xFFAAD3DF));
    canvas.drawOval(Rect.fromLTRB(w * .08, h * .12, w * .36, h * .26),
        Paint()..color = const Color(0xFFC8E6BE));
  }

  @override
  bool shouldRepaint(_FakeMap old) => false;
}
