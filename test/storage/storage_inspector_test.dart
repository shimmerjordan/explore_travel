import 'dart:convert';
import 'dart:io';

import 'package:drift/drift.dart' show Value;
import 'package:drift/native.dart';
import 'package:explore_journal/app/startup_maintenance.dart';
import 'package:explore_journal/core/prefs.dart';
import 'package:explore_journal/data/db/database.dart';
import 'package:explore_journal/services/imghost/upload_queue.dart';
import 'package:explore_journal/services/media/journal_draft.dart';
import 'package:explore_journal/services/storage/storage_inspector.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late Directory root;
  late AppDb db;
  late StorageInspector inspector;

  setUp(() {
    SharedPreferences.setMockInitialValues({});
    root = Directory.systemTemp.createTempSync('ej_storage');
    for (final d in ['docs/journal_media', 'support', 'cache']) {
      Directory('${root.path}/$d').createSync(recursive: true);
    }
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(
            const MethodChannel('plugins.flutter.io/path_provider'),
            (call) async => switch (call.method) {
                  'getApplicationDocumentsDirectory' => '${root.path}/docs',
                  'getApplicationSupportDirectory' => '${root.path}/support',
                  _ => '${root.path}/cache',
                });
    db = AppDb.forTesting(NativeDatabase.memory());
    inspector =
        StorageInspector(db, UploadQueue(db, const AppSettings()));
  });
  tearDown(() async {
    await db.close();
    root.deleteSync(recursive: true);
  });

  /// 放一个 [days] 天前的文件。
  String put(String path, {int days = 30, String content = '0123456789'}) =>
      (File('${root.path}/$path')
            ..writeAsStringSync(content)
            ..setLastModifiedSync(DateTime.now().subtract(Duration(days: days))))
          .path;
  Future<int> journal({String media = '', String? image}) =>
      db.insertJournal(JournalEntriesCompanion.insert(
        time: DateTime(2026, 8),
        lat: 0,
        lng: 0,
        title: 't',
        layerId: 1,
        mediaPaths: Value(media),
        richContent: Value(jsonEncode([
          {'insert': '字'},
          if (image != null) {'insert': {'image': image}},
        ])),
      ));

  test('正文里插的图在缓存目录里，也不会被当成临时文件清掉', () async {
    final body = put('cache/in_body.jpg');
    final strip = put('cache/in_strip.jpg');
    final junk = put('cache/junk.tmp');
    await journal(media: strip, image: body);

    final before = await inspector.scan();
    expect((before.temp.count, before.photos.count), (1, 2));
    expect(await inspector.cleanTemp(), 10);
    expect(File(body).existsSync() && File(strip).existsSync(), isTrue);
    expect(File(junk).existsSync(), isFalse);
  });

  test('旧版留在文档目录里的导出视频，能跟临时文件一起清掉', () async {
    Directory('${root.path}/docs/exports').createSync();
    final video = put('docs/exports/replay_1.mp4');
    final before = await inspector.scan();
    expect((before.temp.count, before.other.count), (1, 0));
    expect(await inspector.cleanTemp(), 10);
    expect(File(video).existsSync(), isFalse);
  });

  test('只清没有手账在用、放够一周的照片', () async {
    final used = put('docs/journal_media/used.jpg');
    final inBody = put('docs/journal_media/body.jpg');
    final moved = put('docs/journal_media/moved.jpg');
    final drafted = put('docs/journal_media/draft.jpg');
    final editing = put('docs/journal_media/editing.jpg');
    final original = put('docs/journal_media/original.jpg');
    final chat = put('docs/journal_media/chat.jpg');
    final fresh = put('docs/journal_media/fresh.jpg', days: 3);
    final gone = put('docs/journal_media/gone.jpg');
    await journal(
        media: '$used\n/old/container/journal_media/moved.jpg\n'
            'https://cdn/1.jpg\n/phone/only.jpg',
        image: inBody);
    // 新写的、改到一半的，草稿里的都留着。
    for (final (photo, of) in [(drafted, null), (editing, 'uuid-1')]) {
      await JournalDraft(
              title: '',
              body: '',
              photos: [photo],
              level: 'public',
              time: DateTime.now())
          .save(of: of);
    }
    await (await SharedPreferences.getInstance()).setString(
        'img_host_uploads_v1',
        jsonEncode({
          original: UploadRecord(
                  localPath: original,
                  journalUuid: 'u',
                  status: 'done',
                  remoteUrl: 'https://cdn/1.jpg',
                  updatedAt: DateTime.now())
              .toJson(),
        }));
    File('${root.path}/docs/ai_companion_history.json')
        .writeAsStringSync(jsonEncode({
      'v': 2,
      'sessions': [
        {
          'messages': [
            {'text': 'hi', 'image': chat},
            {'text': 'yo'}
          ]
        }
      ],
    }));

    final report = await inspector.scan();
    expect(report.unusedPhotos.count, 1);
    expect(report.photos.count, 9);
    expect(report.photosElsewhere, 1, reason: '只有 /phone/only.jpg 不在这台设备上');
    expect((report.aiSessions, report.aiMessages), (1, 2));
    expect(report.other.count, 0);

    expect(await inspector.cleanUnusedPhotos(), 10);
    expect(File(gone).existsSync(), isFalse);
    for (final path in [
      used, inBody, moved, drafted, editing, original, chat, fresh, //
    ]) {
      expect(File(path).existsSync(), isTrue, reason: path);
    }
  });

  test('聊天记录读不出来时宁可不清理', () async {
    put('docs/journal_media/a.jpg');
    put('cache/b.jpg');
    File('${root.path}/docs/ai_companion_history.json').writeAsStringSync('{坏');
    expect((await inspector.scan()).aiSessions, 0, reason: '统计照样能看');
    await expectLater(inspector.cleanTemp(), throwsStateError);
    await expectLater(inspector.cleanUnusedPhotos(), throwsStateError);
  });

  test('启动时把还在缓存里的照片搬进长期存放处，不动修改时间', () async {
    final body = put('cache/body.JPG', content: '正文图');
    final id = await journal(media: '/phone/other.jpg', image: body);
    expect(await rescueCachedPhotos(db), 1);
    final e = (await db.journalById(id))!;
    expect(e.richContent, isNot(contains('/cache/')));
    expect(e.richContent, contains('${root.path}/docs/journal_media/'));
    expect(e.mediaPaths, '/phone/other.jpg', reason: '别的设备上的照片原样留着');
    expect(e.updatedAt, isNull);
    expect(await rescueCachedPhotos(db), 0, reason: '第二次没有活可干');
  });
}
