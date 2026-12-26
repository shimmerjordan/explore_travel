import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:drift/drift.dart'
    show ApplyInterceptor, Value, driftRuntimeOptions;
import 'package:drift/native.dart';
import 'package:explore_journal/core/journal_content.dart';
import 'package:explore_journal/core/prefs.dart';
import 'package:explore_journal/data/db/database.dart';
import 'package:explore_journal/services/backup/backup_service.dart';
import 'package:explore_journal/services/backup/backup_zip.dart';
import 'package:explore_journal/services/media/journal_media_store.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../support/roundtrip_harness.dart' show seedRealisticData;
import '../support/sync_world.dart' show FullDisk;

/// 备份文件本身：写出来的读得回来，坏的认得出来，坏一份只丢一份。
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  driftRuntimeOptions.dontWarnAboutMultipleDatabases = true;
  late Directory dir;
  File file(String name) => File('${dir.path}/$name');

  setUp(() {
    SharedPreferences.setMockInitialValues({});
    FlutterSecureStorage.setMockInitialValues({});
    dir = Directory.systemTemp.createTempSync('backup_zip');
  });
  tearDown(() => dir.deleteSync(recursive: true));

  AppDb open() {
    final db = AppDb.forTesting(NativeDatabase.memory());
    addTearDown(db.close);
    return db;
  }

  /// [weeks] 周的轨迹，每周三个点。
  Future<AppDb> seeded(int weeks) async {
    final db = open();
    await db.insertPoints([
      for (var i = 0; i < weeks * 3; i++)
        TrackPointsCompanion.insert(
          uuid: Value('p$i'),
          lat: 30 + i / 1000,
          lng: 104,
          time: DateTime(2025, 1, 6).add(Duration(days: 7 * (i ~/ 3), hours: i % 3)),
          layerId: 1,
        ),
    ]);
    return db;
  }

  Future<int> points(AppDb db) async =>
      (await db.select(db.trackPoints).get()).length;

  test('导出的文件导得回来，一份内容取几次都一样', () async {
    final a = await seeded(5), zip = file('a.zip');
    await BackupService(a).exportToFile(zip, {'track_points', 'layers'});
    expect(zipIntact(zip.path), isTrue);

    final read = ZipEntries.file(zip.path);
    expect(BackupService.isBackup(read.keys), isTrue);
    expect(BackupService.modulesIn(read.keys),
        containsAll(['layers', 'track_points']));
    final weeks = read.keys.where((k) => k.startsWith('track_points/'));
    expect(weeks, hasLength(5));
    for (final path in weeks) {
      expect(const LineSplitter().convert(utf8.decode(read[path]!)),
          hasLength(3));
      expect(read[path], read[path]);
    }
    final bytes = ZipEntries.bytes(zip.readAsBytesSync());
    for (final path in read.keys) {
      expect(bytes[path], read[path]);
    }

    final b = open();
    await BackupService(b).importFromFiles(read, modules: {'track_points'});
    read.close();
    expect(await points(b), 15);
  });

  test('没传到图床的手账照片跟着备份走：换了设备还看得到，已经有的不动', () async {
    var device = 'a';
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(
            const MethodChannel('plugins.flutter.io/path_provider'),
            (_) async => (Directory('${dir.path}/$device')..createSync()).path);
    File photo(String name) => file('$device/journal_media/$name');
    final jpg = Uint8List.fromList(
        List.generate(300000, (i) => Random(i).nextInt(256)));
    photo('strip.jpg')
      ..createSync(recursive: true)
      ..writeAsBytesSync(jpg);
    photo('body.png').writeAsBytesSync([1, 2, 3]);
    photo('没人用.jpg').writeAsBytesSync([4]);
    final a = open();
    // 两篇用着同一张；一张只剩名字，原图早就不在了；一张在图床上。
    for (final media in [
      '${photo('strip.jpg').path}\nhttps://cdn/b.jpg',
      '${photo('strip.jpg').path}\n/data/other/gone.jpg',
    ]) {
      await a.insertJournal(JournalEntriesCompanion.insert(
          time: DateTime(2026),
          lat: 1,
          lng: 2,
          title: 't',
          layerId: 1,
          mediaPaths: Value(media),
          richContent: Value(jsonEncode([
            {'insert': {'image': photo('body.png').path}},
          ]))));
    }
    final zip = file('a.zip');
    await BackupService(a).exportToFile(zip, {'journal', 'layers'});
    expect(zipIntact(zip.path), isTrue);
    expect((await BackupService(a).exportToFiles({'journal'}, forSync: true)).keys,
        everyElement(isNot(contains('journal_media'))),
        reason: '云同步不带照片');

    device = 'b';
    photo('body.png')
      ..createSync(recursive: true)
      ..writeAsBytesSync([9]);
    final b = open(), read = ZipEntries.file(zip.path);
    expect(read.keys.where((k) => k.contains('journal_media')),
        unorderedEquals(['journal_media/strip.jpg', 'journal_media/body.png']));
    final sum = await BackupService(b).importFromFiles(
        JoinedEntries([
          read,
          {'journal_media/../../evil': [1], 'journal_media/': [1]},
        ]),
        modules: {'journal'});
    read.close();
    expect(photo('strip.jpg').readAsBytesSync(), jpg);
    expect(photo('body.png').readAsBytesSync(), [9]);
    expect(file('evil').existsSync(), isFalse);
    expect(sum.warnings.single, contains('2 张'));
    for (final e in await b.select(b.journalEntries).get()) {
      for (final src in journalImages(e.mediaPaths, e.richContent)) {
        expect(await JournalMediaStore.find(src) != null || isRemoteImage(src),
            !src.endsWith('gone.jpg'), reason: src);
      }
    }
  });

  test('没传完的文件当场说清，不去一个字节一个字节地找', () async {
    final a = await seeded(3), zip = file('a.zip');
    await BackupService(a).exportToFile(zip, {'track_points'});
    final whole = zip.readAsBytesSync();
    final cut = file('cut.zip');
    // 前面补上一大段，真去从头找的话这条用例跑不完。
    final raf = cut.openSync(mode: FileMode.write)
      ..writeFromSync(Uint8List.sublistView(whole, 0, whole.length - 200))
      ..truncateSync(64 << 20)
      ..closeSync();
    expect(raf, isNotNull);
    for (final open in [
      () => ZipEntries.file(cut.path),
      () => ZipEntries.bytes(cut.readAsBytesSync()),
    ]) {
      expect(
          open,
          throwsA(isA<StateError>()
              .having((e) => e.message, 'message', contains('不完整'))));
    }
    expect(zipIntact(cut.path), isFalse);
  });

  test('坏了一周：认得出坏了，不清空时别的几周照样导入', () async {
    final a = await seeded(4), zip = file('a.zip');
    await BackupService(a).exportToFile(zip, {'track_points'});
    _spoil(
        zip,
        ZipEntries.bytes(zip.readAsBytesSync())
            .keys
            .where((k) => k.startsWith('track_points/'))
            .elementAt(1));
    expect(zipIntact(zip.path), isFalse);

    final b = open(), read = ZipEntries.file(zip.path);
    final sum =
        await BackupService(b).importFromFiles(read, modules: {'track_points'});
    read.close();
    expect(await points(b), 9);
    expect(sum.errors['track_points'], contains('1 周'));
  });

  // 清掉和写入各自落盘的话，写到一半存储满了、断电了，本机的就没了，备份的也没进来。
  test('「先清空」写到一半存储满了：每一类要么整个换掉，要么原样不动', () async {
    final a = AppDb.forTesting(NativeDatabase.memory());
    addTearDown(a.close);
    await seedRealisticData(a);
    final zip = file('a.zip');
    const modules = {
      'journal', 'layers', 'track_points', 'fog_tiles', //
      'chat_messages', 'song_favorites',
    };
    await BackupService(a).exportToFile(zip, modules);

    for (final table in [
      'journal_entries', 'track_layers', 'track_points', 'fog_tiles', //
      'chat_messages', 'song_favorites',
    ]) {
      final disk = FullDisk();
      final b = AppDb.forTesting(NativeDatabase.memory().interceptWith(disk));
      addTearDown(b.close);
      await seedRealisticData(b);
      // 图层先换掉了的话，内容会挂到同一个图层的新编号上。
      Future<Object> rows() async => [
            for (final r
                in await b.customSelect('SELECT * FROM $table').get())
              {...r.data}..remove('layer_id'),
          ].toString();
      final before = await rows();
      disk.table = table;
      final read = ZipEntries.file(zip.path);
      final sum = await BackupService(b)
          .importFromFiles(read, modules: modules, clearBeforeImport: true);
      read.close();
      disk.table = null;
      expect(sum.errors, isNotEmpty, reason: table);
      expect(await rows(), before, reason: table);
    }
  });

  test('清单、加密的密码坏了，设置照样导入，也说出来', () async {
    await PrefsStore()
        .save(const AppSettings(displayName: '小明', webdavPass: 'x'));
    final zip = file('a.zip');
    await BackupService(open())
        .exportToFile(zip, {'settings'}, credentialsPassword: '口令');
    _spoil(zip, 'manifest.json');
    _spoil(zip, 'settings/credentials.enc');

    SharedPreferences.setMockInitialValues({});
    FlutterSecureStorage.setMockInitialValues({});
    final read = ZipEntries.file(zip.path);
    final sum = await BackupService(open()).importFromFiles(read,
        modules: {'settings'}, credentialsPassword: '口令');
    read.close();
    final s = await PrefsStore().load();
    expect((s.displayName, s.webdavPass ?? ''), ('小明', ''));
    expect(sum.errors, isEmpty);
    expect(sum.describe(), contains('密码坏了'));
  });

  test('结果只说有变化的和本来就有的，两样都没有的不占一行', () {
    final sum = ImportSummary()
      ..imported.addAll({'journal': 2, 'visits': 0, 'settings': 0})
      ..skipped.addAll({'journal': 1, 'settings': 3});
    expect(sum.describe(), '旅行手账：更新 2 条，1 条已是最新\n设置：3 条已是最新');
    expect((ImportSummary()..imported['journal'] = 0).describe(), '没有新内容');
  });
}

/// 把 [zip] 里 [path] 压好的那一段涂掉。
void _spoil(File zip, String path) {
  final bytes = zip.readAsBytesSync();
  final at = _indexOf(bytes, ascii.encode(path)) + path.length;
  final random = Random(1);
  for (var i = 0; i < 40; i++) {
    bytes[at + i] = random.nextInt(256);
  }
  zip.writeAsBytesSync(bytes);
}

int _indexOf(Uint8List bytes, List<int> part) {
  for (var i = 0; i < bytes.length - part.length; i++) {
    if (listEquals(Uint8List.sublistView(bytes, i, i + part.length), part)) {
      return i;
    }
  }
  return -1;
}
