import 'dart:convert';
import 'dart:io';

import 'package:archive/archive.dart';
import 'package:drift/drift.dart' show Value, driftRuntimeOptions;
import 'package:drift/native.dart';
import 'package:explore_journal/app/device_controller.dart';
import 'package:explore_journal/app/providers.dart';
import 'package:explore_journal/data/db/database.dart';
import 'package:explore_journal/services/backup/backup_service.dart';
import 'package:explore_journal/services/device/device_profile.dart';
import 'package:explore_journal/services/fog/fog_cells.dart';
import 'package:explore_journal/services/fog/fog_merge.dart';
import 'package:explore_journal/services/fog/fow_compat.dart';
import 'package:explore_journal/services/sync/local_folder_storage.dart';
import 'package:explore_journal/services/sync/sync_storage.dart';
import 'package:explore_journal/ui/backup/backup_screen.dart';
import 'package:file_picker/file_picker.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../support/screens.dart';

/// 系统的文件选择：给它什么就选中什么，没给就是这台设备上没有。
class _Picker extends FilePicker {
  List<File>? files;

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
  }) async {
    expect(withData, isFalse, reason: '大备份不能整个读进内存');
    final picked = files ?? (throw PlatformException(code: 'no_activity'));
    return FilePickerResult([
      for (final f in picked)
        PlatformFile(
            path: f.path, name: f.uri.pathSegments.last, size: f.lengthSync()),
    ]);
  }
}

/// 「同步与备份」：几种屏都放得下；一个导入入口认得出各种文件，动手前说清会怎样。
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  driftRuntimeOptions.dontWarnAboutMultipleDatabases = true;
  late Directory dir;
  late AppDb db;
  late _Picker picker;
  File file(String name) => File('${dir.path}/$name');

  /// 备份里有一篇手账「在成都」和五周的轨迹。
  setUpAll(() async {
    dir = Directory.systemTemp.createTempSync('backup_ui');
    SharedPreferences.setMockInitialValues({});
    final other = AppDb.forTesting(NativeDatabase.memory());
    await other.insertJournal(JournalEntriesCompanion.insert(
        time: DateTime(2026, 5, 1),
        lat: 30,
        lng: 104,
        title: '在成都',
        layerId: 1));
    await other.insertPoints([
      for (var i = 0; i < 5; i++)
        TrackPointsCompanion.insert(
            uuid: Value('p$i'),
            lat: 30,
            lng: 104 + i / 1000,
            time: DateTime(2026, 5, 4).add(Duration(days: 7 * i)),
            layerId: 1),
    ]);
    await BackupService(other).exportToFile(
        file('backup.zip'), BackupService.allModules.toSet());
    await other.close();

    // 涂掉第一周轨迹压好的那一段。
    final broken = file('backup.zip').readAsBytesSync();
    final text = String.fromCharCodes(broken);
    final at = text.indexOf('.jsonl', text.indexOf('track_points/')) + 6;
    broken.fillRange(at, at + 20, 7);
    file('broken.zip').writeAsBytesSync(broken);

    const id = 210 * 512 + 400;
    final tile = encodeFogTile(
        id, FogCells()..add(400 * 8192 + 5, 210 * 8192 + 1));
    file('Sync.zip').writeAsBytesSync(ZipEncoder().encode(Archive()
      ..addFile(ArchiveFile(
          'Sync/${tileIdToFilename(id)}', tile.length, tile)))!);
    file('note.txt').writeAsStringSync('只是一段文字');
    file('photos.zip').writeAsBytesSync(ZipEncoder()
        .encode(Archive()..addFile(ArchiveFile('a.jpg', 3, [1, 2, 3])))!);
    file('empty.zip').writeAsBytesSync(ZipEncoder().encode(
        Archive()..addFile(ArchiveFile('manifest.json', 2, utf8.encode('{}'))))!);
  });
  tearDownAll(() => dir.deleteSync(recursive: true));

  setUp(() {
    SharedPreferences.setMockInitialValues({});
    FlutterSecureStorage.setMockInitialValues({});
    FilePicker.platform = picker = _Picker();
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(
            const MethodChannel('plugins.flutter.io/path_provider'),
            (call) async => (Directory('${dir.path}/${call.method}')
                  ..createSync(recursive: true))
                .path);
    db = AppDb.forTesting(NativeDatabase.memory());
  });

  /// 读写文件和后台计算是真的，要让真时钟也走一走。
  Future<void> tick(WidgetTester t) async {
    await t.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 10)));
    await t.pump(const Duration(milliseconds: 100));
  }

  Future<void> shows(WidgetTester t, String text) async {
    final f = find.textContaining(text);
    for (var i = 0; i < 200 && f.evaluate().isEmpty; i++) {
      await tick(t);
    }
    expect(f, findsOneWidget,
        reason: '${t.widgetList<Text>(find.byType(Text)).map((w) => w.data)}');
    await settle(t, 4);
  }

  Future<void> tap(WidgetTester t, String label) async {
    final f = find.text(label).last;
    await t.ensureVisible(f);
    await t.pump();
    await t.tap(f);
    await settle(t, 4);
  }

  /// 整行宽的那个主按钮。
  Finder mainButton(String label) => find.ancestor(
      of: find.text(label), matching: find.bySubtype<FilledButton>());

  Future<List<String>> titles() async =>
      [for (final j in await db.select(db.journalEntries).get()) j.title];

  Future<ProviderContainer> open(WidgetTester t,
          [Size size = const Size(1368, 540),
          List<Override> overrides = const []]) =>
      openPage(t, size, const BackupScreen(), db: db, overrides: overrides);

  void testPage(String what, Future<void> Function(WidgetTester t) body) =>
      testWidgets(what, (t) async {
        await body(t);
        // 页面拆掉以后，数据库的订阅还要走一拍才收得了尾。
        await t.pumpWidget(const SizedBox());
        await tick(t);
        await db.close();
      });

  screens.forEach((name, size) {
    testPage('$name：各种状态都放得下', (t) async {
      final app = await open(t, size);
      final settings = app.read(settingsProvider.notifier);
      // 没登录时主按钮就是登录，不摆一个点不动的「立即同步」。
      expect(mainButton('登录微软账号'), findsOneWidget);
      expect(find.text('立即同步'), findsNothing);
      await tap(t, '从云端恢复');
      expect(find.byType(AlertDialog), findsNothing, reason: '没登录，点不动');

      await settings.update((p) => p.copyWith(
          oneDriveRefreshToken: 'r', oneDriveAccount: '${'long' * 12}@x.com'));
      await t.pump();
      expect(find.text('已登录微软账号'), findsOneWidget);
      expect(mainButton('立即同步'), findsOneWidget);
      await tap(t, '从云端恢复');
      await tap(t, '先清空这台设备上的');
      expect(find.textContaining('撤不回来'), findsOneWidget);
      expect(find.text('清空再恢复'), findsOneWidget);
      await tap(t, '取消');

      // 网页版和车机的都直接摆着，不用先点开「高级」。
      expect(find.widgetWithText(TextField, '网页版地址'), findsOneWidget);
      expect(find.text('登录并推送当前配置'), findsOneWidget);
      expect(find.text('把设置发到车机'), findsOneWidget);
      await tap(t, 'WebDAV');
      expect(app.read(settingsProvider).syncBackend, SyncBackend.webdav);
      expect(find.text('先把上面三项填好'), findsOneWidget);
      await tap(t, '立即同步');
      expect(find.byType(AlertDialog), findsNothing, reason: '没填好，点不动');
      await settings.update((p) => p.copyWith(
          webdavUrl: 'http://127.0.0.1:1', webdavUser: 'u', webdavPass: 'p'));
      await t.pump();
      expect(find.text('先把上面三项填好'), findsNothing);
      await tap(t, '高级');
      await tap(t, '清除这台设备上的内容');
      expect(find.text('登录和密钥'), findsOneWidget);
      await tap(t, '登录和密钥');
      expect(find.textContaining('都要重新填'), findsOneWidget);
      await tap(t, '取消');
      await tap(t, '导出备份');
      expect(find.text('登录和密钥要一起带上吗'), findsOneWidget);
      await tap(t, '取消');
      picker.files = [file('Sync.zip')];
      await tap(t, '导入');
      await shows(t, '关着只添加');
    });
  });

  testPage('同步完记下时间，下次进来看得到；换个地方就是没同步过', (t) async {
    final storage = LocalFolderStorage('${dir.path}/cloud');
    final overrides = [
      syncStorageProvider.overrideWith((ref) =>
          ref.watch(settingsProvider.select((s) => s.syncBackend)) ==
                  SyncBackend.webdav
              ? LocalFolderStorage('${dir.path}/other')
              : storage),
    ];
    final app = await open(t, const Size(1368, 540), overrides);
    final settings = app.read(settingsProvider.notifier);
    await settings.update((p) => p.copyWith(
        oneDriveRefreshToken: 'r',
        webdavUrl: 'http://127.0.0.1:1', webdavUser: 'u', webdavPass: 'p'));
    await t.pump();
    expect(find.textContaining('只传有变化的'), findsOneWidget);
    await tap(t, '立即同步');
    await shows(t, '同步好了');
    await tap(t, '知道了');
    await shows(t, '上次同步：刚刚');
    await tap(t, 'WebDAV');
    await shows(t, '只传有变化的');
    expect(find.textContaining('上次同步'), findsNothing);
  });

  testPage('车机上，从手机搬过来排在最前面', (t) async {
    await open(t, const Size(1368, 540), [
      deviceProvider.overrideWith(
          (ref) => DeviceNotifier(ref, const DeviceProfile(carChoice: true))),
    ]);
    double top(String text) => t.getTopLeft(find.text(text)).dy;
    expect(top('从手机接收设置'), lessThan(top('登录微软账号')));
  });

  testPage('拖一下分屏，填到一半的还在', (t) async {
    await open(t);
    await t.enterText(
        find.widgetWithText(TextField, '网页版地址'), 'https://half');
    t.view.physicalSize = const Size(681, 540);
    await settle(t, 4);
    expect(find.text('https://half'), findsOneWidget);
  });

  testPage('打完地址直接点「测试连接」，用的是新打的', (t) async {
    final app = await open(t);
    await app.read(settingsProvider.notifier).update((p) => p.copyWith(
        syncBackend: SyncBackend.webdav, webdavUser: 'u', webdavPass: 'p'));
    await t.pump();
    await t.enterText(
        find.widgetWithText(TextField, '服务器地址'), 'http://127.0.0.1:1/new ');
    await settle(t, 4);
    await tap(t, '测试连接');
    await shows(t, '端口 1，文件夹 /new');
    expect(find.text('测试连接失败'), findsOneWidget);
    expect(app.read(settingsProvider).webdavUrl, 'http://127.0.0.1:1/new');
  });

  testPage('自己的备份：说清什么时候的、里面有什么，点了才导入', (t) async {
    await open(t);
    picker.files = [file('backup.zip')];
    await tap(t, '导入');
    await shows(t, '导出的，里面有');
    final body = t
        .widgetList<Text>(find.byType(Text))
        .map((w) => w.data ?? '')
        .firstWhere((s) => s.contains('导出的，里面有'));
    expect(body, contains('手账'));
    expect(body, contains('删掉的也会回来'));
    expect(body, isNot(contains('不导入')));
    expect(await titles(), isEmpty);
    await tap(t, '恢复');
    await shows(t, '导入好了');
    expect(await titles(), ['在成都']);
    expect(await db.select(db.trackPoints).get(), hasLength(5));
  });

  testPage('「高级」里没勾的不导入，动手前就说', (t) async {
    final app = await open(t);
    await tap(t, '高级');
    await settle(t);
    await tap(t, BackupService.moduleLabels['journal']!);
    expect(app.read(settingsProvider).backupSelectedModules,
        isNot(contains('journal')));
    picker.files = [file('backup.zip')];
    await tap(t, '导入');
    await shows(t, '「高级」里没有勾');
    await tap(t, '恢复');
    await shows(t, '导入好了');
    expect(await titles(), isEmpty);
    expect(await db.select(db.trackPoints).get(), hasLength(5));
    await tap(t, '知道了');
    await tap(t, BackupService.moduleLabels['journal']!);
    expect(app.read(settingsProvider).backupSelectedModules, isEmpty,
        reason: '全勾上就是「全部」，以后新加的内容也自动带上');
  });

  testPage('备份坏了还勾着先清空：什么都不动；不清空就导入没坏的', (t) async {
    await db.insertJournal(JournalEntriesCompanion.insert(
        time: DateTime(2026), lat: 1, lng: 2, title: '本机写的', layerId: 1));
    await open(t);
    picker.files = [file('broken.zip')];
    await tap(t, '导入');
    await shows(t, '和这台设备上的合并');
    await tap(t, '先清空这台设备上的');
    await tap(t, '清空再恢复');
    await shows(t, '什么都没动');
    expect(await titles(), ['本机写的']);
    await tap(t, '知道了');

    await tap(t, '导入');
    await shows(t, '和这台设备上的合并');
    await tap(t, '恢复');
    await shows(t, '导入完了，有一部分没成');
    expect(await titles(), unorderedEquals(['本机写的', '在成都']));
    expect(await db.select(db.trackPoints).get(), hasLength(4));
  });

  testPage('世界迷雾的 Sync.zip：先选图层，再点亮', (t) async {
    await open(t);
    picker.files = [file('Sync.zip')];
    await tap(t, '导入');
    await shows(t, '放进哪个图层');
    await tap(t, '以世界迷雾为准');
    expect(find.textContaining('撤不回来'), findsOneWidget);
    expect(find.text('清掉再导入'), findsOneWidget);
    await tap(t, '以世界迷雾为准');
    await tap(t, '导入');
    await shows(t, '导入好了');
    expect(await db.select(db.fogTiles).get(), isNotEmpty);
    await tap(t, '知道了');

    // 一次选好几个：里面有压缩包就当是世界迷雾的。
    picker.files = [file('note.txt'), file('Sync.zip')];
    await tap(t, '导入');
    await shows(t, '放进哪个图层');
  });

  testPage('别的应用导出的轨迹文件，在这里选也一样', (t) async {
    await open(t);
    picker.files = [
      file('trip.gpx')
        ..writeAsStringSync('<gpx><trk><trkseg>'
            '<trkpt lat="30" lon="104"/><trkpt lat="30.01" lon="104"/>'
            '</trkseg></trk></gpx>'),
    ];
    await tap(t, '导入');
    await shows(t, '里面有 2 个轨迹点');
    await t.tap(find.widgetWithText(FilledButton, '导入'));
    await shows(t, '导入了 2 个轨迹点');
    expect((await db.allLayers()).last.name, 'trip');
  });

  testPage('认不出的、没有文件管理器的，都给一句能照做的话', (t) async {
    await open(t);
    for (final name in ['note.txt', 'photos.zip']) {
      picker.files = [file(name)];
      await tap(t, '导入');
      await shows(t, '认不出选的文件');
      await tap(t, '知道了');
    }
    picker.files = [file('empty.zip')];
    await tap(t, '导入');
    await shows(t, '里面没有要导入的内容');
    expect(find.text('先清空这台设备上的'), findsNothing);
    await tap(t, '知道了');
    picker.files = null;
    await tap(t, '导入');
    await shows(t, '在手机上导入');
  });

  testPage('清掉登录和密钥：真的没了，别的设置留着', (t) async {
    final app = await open(t);
    await app.read(settingsProvider.notifier).update((p) => p.copyWith(
        syncBackend: SyncBackend.webdav, webdavUser: 'u', webdavPass: 'p'));
    await t.pump();
    await tap(t, '高级');
    await settle(t);
    await tap(t, '清除这台设备上的内容');
    await tap(t, '登录和密钥');
    await tap(t, '清除');
    await shows(t, '已清除登录和密钥');
    final s = app.read(settingsProvider);
    expect((s.webdavPass ?? '', s.webdavUser), ('', 'u'));
    expect(await const FlutterSecureStorage().readAll(), isEmpty);
  });
}
