import 'dart:io';

import 'package:archive/archive.dart';
import 'package:drift/drift.dart' show Value;
import 'package:drift/native.dart';
import 'package:file_picker/file_picker.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:explore_journal/app/providers.dart';
import 'package:explore_journal/data/db/database.dart';
import 'package:explore_journal/services/fog/fog_cells.dart';
import 'package:explore_journal/services/fog/fog_merge.dart';
import 'package:explore_journal/services/fog/fow_compat.dart';
import 'package:explore_journal/ui/layers/layers_screen.dart';

const _screens = {
  '车机全屏': Size(1368, 540),
  '车机分屏': Size(950, 540),
  '手机竖屏': Size(360, 740),
};

/// 收尾时拆掉页面，等数据库的监听停下来。
void screenTest(String name, Future<void> Function(WidgetTester) body) =>
    testWidgets(name, (tester) async {
      await body(tester);
      await tester.pumpWidget(const SizedBox());
      await tester.pump(const Duration(seconds: 1));
    });

/// 系统的文件选择，总是选中同样几个文件。
class _Picker extends FilePicker {
  _Picker(this.files);
  final List<File> files;

  @override
  Future<FilePickerResult?> pickFiles({
    String? dialogTitle,
    String? initialDirectory,
    FileType type = FileType.any,
    List<String>? allowedExtensions,
    Function(FilePickerStatus)? onFileLoading,
    bool allowCompression = true,
    int compressionQuality = 30,
    bool allowMultiple = false,
    bool withData = false,
    bool withReadStream = false,
    bool lockParentWindow = false,
    bool readSequential = false,
  }) async =>
      FilePickerResult([
        for (final f in files)
          PlatformFile(
              path: f.path,
              name: f.uri.pathSegments.last,
              size: f.lengthSync()),
      ]);
}

void main() {
  late AppDb db;
  late int drive, walk;

  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    db = AppDb.forTesting(NativeDatabase.memory());
    Future<int> add(String name) => db.insertLayer(
        TrackLayersCompanion.insert(
            name: name, colorValue: 0xFFFF0000, createdAt: DateTime(2026)));
    drive = await add('自驾');
    walk = await add('徒步');
  });
  tearDown(() => db.close());

  Future<ProviderContainer> pump(WidgetTester tester,
      {Size size = const Size(360, 740), bool readOnly = false}) async {
    tester.view
      ..physicalSize = size
      ..devicePixelRatio = 1;
    tester.platformDispatcher.textScaleFactorTestValue = 1.25;
    addTearDown(tester.view.reset);
    addTearDown(tester.platformDispatcher.clearAllTestValues);
    await tester.pumpWidget(ProviderScope(overrides: [
      dbProvider.overrideWithValue(db),
      viewOnlyProvider.overrideWith((_) => readOnly),
    ], child: const MaterialApp(home: LayersScreen())));
    await tester.pumpAndSettle();
    return ProviderScope.containerOf(tester.element(find.byType(LayersScreen)));
  }

  Finder row(String name) =>
      find.ancestor(of: find.text(name), matching: find.byType(ListTile));
  Finder inRow(String name, Finder f) =>
      find.descendant(of: row(name), matching: f);

  Future<void> tap(WidgetTester tester, Finder f) async {
    await tester.ensureVisible(f);
    await tester.tap(f);
    await tester.pumpAndSettle();
  }

  Future<void> check(WidgetTester tester, List<String> names) async {
    for (final n in names) {
      await tap(tester, inRow(n, find.byType(Checkbox)));
    }
  }

  Future<void> addJournal(int layer) => db.insertJournal(
      JournalEntriesCompanion.insert(
          time: DateTime(2026),
          lat: 30,
          lng: 104,
          title: '一篇',
          richContent: const Value(''),
          layerId: layer));

  screenTest('点眼睛藏起图层，勾选还在', (tester) async {
    await pump(tester);
    await check(tester, ['自驾', '徒步']);
    await tap(tester, inRow('自驾', find.byTooltip('隐藏图层')));
    expect(find.text('已选 2 个图层'), findsOneWidget);
    expect(inRow('自驾', find.byTooltip('显示图层')), findsOneWidget);
  });

  screenTest('合并前问清楚并进哪一层，默认是当前图层；取消就什么都不动', (tester) async {
    await addJournal(drive);
    final box = await pump(tester);
    await tap(tester, find.text('徒步'));
    await check(tester, ['自驾', '徒步']);

    await tap(tester, find.text('合并'));
    expect(find.textContaining('都归到「徒步」'), findsOneWidget);
    await tap(tester, find.text('取消'));
    expect((await db.allLayers()).length, 3);

    // 当前图层被并走，跟着到新的那层去
    await tap(tester, find.text('合并'));
    await tap(tester, find.byType(RadioListTile<TrackLayer>).first);
    expect(find.textContaining('都归到「自驾」'), findsOneWidget);
    await tap(tester, find.widgetWithText(FilledButton, '合并').last);
    expect((await db.allLayers()).map((l) => l.name), ['默认图层', '自驾']);
    expect(box.read(effectiveActiveLayerIdProvider), drive);
    expect(find.textContaining('已选'), findsNothing);
  });

  screenTest('默认图层并不走，勾了它就只能并进它', (tester) async {
    await pump(tester);
    await check(tester, ['默认图层', '徒步']);
    await tap(tester, find.text('合并'));
    await tap(tester, find.byType(RadioListTile<TrackLayer>).last);
    expect(find.textContaining('都归到「默认图层」'), findsOneWidget);
    await tap(tester, find.widgetWithText(FilledButton, '合并').last);
    expect((await db.allLayers()).map((l) => l.name), ['默认图层', '自驾']);
  });

  screenTest('并进一个藏着的图层，它会显示出来', (tester) async {
    await db.updateLayer((await db.allLayers()).last.copyWith(visible: false));
    await pump(tester);
    await check(tester, ['自驾', '徒步']);
    await tap(tester, find.text('合并'));
    await tap(tester, find.byType(RadioListTile<TrackLayer>).last);
    await tap(tester, find.widgetWithText(FilledButton, '合并').last);
    final left = (await db.allLayers()).last;
    expect((left.id, left.visible), (walk, true));
  });

  screenTest('删图层说清楚删什么留什么；手账归到默认图层，默认图层不删', (tester) async {
    await addJournal(drive);
    await pump(tester);
    await check(tester, ['默认图层', '自驾']);
    await tap(tester, find.text('删除'));
    expect(find.text('删除「自驾」？'), findsOneWidget);
    expect(find.textContaining('轨迹和点亮的地方会一起删掉，手账会留下'), findsOneWidget);
    expect(find.textContaining('默认图层不能删'), findsOneWidget);
    await tap(tester, find.widgetWithText(FilledButton, '删除'));
    final layers = await db.allLayers();
    expect(layers.map((l) => l.name), ['默认图层', '徒步']);
    expect((await db.select(db.journalEntries).getSingle()).layerId,
        layers.first.id);
  });

  screenTest('点一下设为当前图层，藏着的会显示出来', (tester) async {
    await db.updateLayer((await db.allLayers()).last.copyWith(visible: false));
    final box = await pump(tester);
    await tap(tester, find.text('徒步'));
    expect(box.read(effectiveActiveLayerIdProvider), walk);
    expect(inRow('徒步', find.text('当前图层')), findsOneWidget);
  });

  screenTest('新建、编辑都不许没名字', (tester) async {
    await pump(tester);
    await tap(tester, find.text('新建'));
    await tap(tester, find.widgetWithText(FilledButton, '新建').last);
    expect(find.text('给图层起个名字'), findsOneWidget);
    await tester.enterText(find.byType(TextField).first, ' 骑行 ');
    await tap(tester, find.bySemanticsLabel('颜色 3'));
    await tap(tester, find.widgetWithText(FilledButton, '新建').last);
    final made = (await db.allLayers()).last;
    expect((made.name, made.pathColor),
        ('骑行', Colors.primaries[2].toARGB32()));

    await tester.longPress(row('骑行'));
    await tester.pumpAndSettle();
    await tester.enterText(find.byType(TextField).first, '');
    await tap(tester, find.text('保存'));
    expect(find.text('给图层起个名字'), findsOneWidget);
    await tester.enterText(find.byType(TextField).first, '骑车');
    await tap(tester, find.bySemanticsLabel('不涂色，直接透出地图'));
    await tap(tester, find.text('保存'));
    final edited = (await db.allLayers()).last;
    expect((edited.name, edited.pathColor, edited.colorValue),
        ('骑车', null, made.colorValue));
  });

  group('导入', () {
    late Directory dir;
    setUp(() => dir = Directory.systemTemp.createTempSync('layers_ui'));
    tearDown(() => dir.deleteSync(recursive: true));

    File gpx(String name, double lat) => File('${dir.path}/$name')
      ..writeAsStringSync('<gpx><trk><trkseg>'
          '<trkpt lat="$lat" lon="104"/><trkpt lat="${lat + 0.01}" lon="104"/>'
          '</trkseg></trk></gpx>');

    /// 读文件、后台解析是真的，要让真时钟也走一走。
    Future<void> until(WidgetTester tester, Finder f) async {
      for (var i = 0; i < 200 && f.evaluate().isEmpty; i++) {
        await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 10)));
        await tester.pump(const Duration(milliseconds: 100));
      }
      expect(f, findsOneWidget);
    }

    screenTest('轨迹文件导入到新图层：地图上不另涂颜色，和自己录的一个样', (tester) async {
      FilePicker.platform = _Picker([gpx('trip.gpx', 30)]);
      final box = await pump(tester);
      await tester.tap(find.text('导入轨迹文件'));
      await until(tester, find.text('导入'));
      await tester.tap(find.text('导入'));
      await until(tester, find.textContaining('导入了 2 个轨迹点'));
      final made = (await db.allLayers()).last;
      expect((made.name, made.pathColor), ('trip', null));
      expect(box.read(mapFocusProvider)?.lat, closeTo(30, 0.1),
          reason: '常常离现在的位置很远，地图要跟过去');
    });

    screenTest('一次选几个：都进同一个图层，认不出的跳过；藏着的图层显示出来', (tester) async {
      final before = (await db.allLayers()).last;
      await db.setLayerVisible(before.id, true);
      expect((await db.allLayers()).last, before,
          reason: '本来就显示着，改了修改时间会盖掉别的设备上刚改的名字');
      await db.setLayerVisible(drive, false);
      FilePicker.platform = _Picker([
        gpx('a.gpx', 30),
        File('${dir.path}/说明.txt')..writeAsStringSync('只是一段文字'),
        gpx('b.gpx', 31),
      ]);
      await pump(tester);
      await tester.tap(find.text('导入轨迹文件'));
      await until(tester, find.text('里面有 4 个轨迹点'));
      await tap(tester, find.text('导入到已有图层'));
      await tap(tester, find.text('默认图层').last);
      await tap(tester, find.text('自驾').last);
      await tester.tap(find.text('导入'));
      await until(
          tester, find.textContaining('导入了 4 个轨迹点（1 个文件认不出，已跳过）'));
      expect(await db.pointsForLayer(drive), hasLength(4));
      final layer =
          (await db.allLayers()).singleWhere((l) => l.id == drive);
      expect(layer.visible, isTrue, reason: '不然就像没导入');
    });

    screenTest('选的是世界迷雾的 Sync.zip，也认得', (tester) async {
      const id = 210 * 512 + 400;
      final tile = encodeFogTile(
          id, FogCells()..add(400 * 8192 + 5, 210 * 8192 + 1));
      FilePicker.platform = _Picker([
        File('${dir.path}/Sync.zip')
          ..writeAsBytesSync(ZipEncoder().encode(Archive()
            ..addFile(ArchiveFile(
                'Sync/${tileIdToFilename(id)}', tile.length, tile)))!),
      ]);
      await pump(tester);
      await tester.tap(find.text('导入轨迹文件'));
      await until(tester, find.text('放进哪个图层'));
      await tester.pump(const Duration(milliseconds: 500)); // 等它滑上来
      await tester.tap(find.text('导入'));
      await until(tester, find.text('导入好了'));
      expect(await db.select(db.fogTiles).get(), hasLength(1));
      await tap(tester, find.text('知道了'));
    });
  });

  screenTest('网页版只能看：没有新建、导入、勾选和编辑', (tester) async {
    final box = await pump(tester, readOnly: true);
    expect(find.text('新建'), findsNothing);
    expect(find.text('导入轨迹文件'), findsNothing);
    expect(find.byType(Checkbox), findsNothing);
    await tester.longPress(row('自驾'));
    await tap(tester, find.text('自驾'));
    expect(find.text('编辑图层'), findsNothing);
    expect(box.read(activeLayerProvider), isNull);
    await tap(tester, inRow('自驾', find.byTooltip('更多')));
    expect(find.text('导出 GPX'), findsOneWidget);
    expect(find.textContaining('编辑'), findsNothing);
  });

  for (final MapEntry(key: name, value: size) in _screens.entries) {
    screenTest('$name：列表、三个弹窗都放得下，按钮够得着', (tester) async {
      for (var i = 0; i < 8; i++) {
        await db.insertLayer(TrackLayersCompanion.insert(
            name: '一个名字特别特别长的图层 $i',
            tag: const Value('标签'),
            colorValue: 0xFF00FF00,
            createdAt: DateTime(2026)));
      }
      await pump(tester, size: size);
      await tap(tester, find.text('新建'));
      expect(tester.getSize(find.bySemanticsLabel('颜色 1')).shortestSide,
          greaterThanOrEqualTo(48));
      await tap(tester, find.byType(Slider));
      // 键盘占掉一多半屏，正在填的那一格还得看得见
      final left = size.height * 0.43;
      tester.view.viewInsets = FakeViewPadding(bottom: size.height - left);
      for (final field in ['名称', '标签（可选）']) {
        final box = find.widgetWithText(TextField, field);
        await tester.showKeyboard(box);
        await tester.pumpAndSettle();
        final at = tester.getRect(box);
        expect((at.top >= 0, at.bottom <= left), (true, true), reason: '$at');
      }
      tester.view.viewInsets = FakeViewPadding.zero;
      await tester.pumpAndSettle();
      await tap(tester, find.text('取消'));

      for (final box in find.byType(Checkbox).evaluate().toList()) {
        await tap(tester, find.byWidget(box.widget));
      }
      await tap(tester, find.text('合并'));
      await tap(tester, find.text('取消'));
      await tap(tester, find.text('删除'));
      await tap(tester, find.text('取消'));
      expect(tester.takeException(), isNull);
    });
  }
}
