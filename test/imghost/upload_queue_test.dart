import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:dio/dio.dart';
import 'package:drift/drift.dart' show Value;
import 'package:drift/native.dart';
import 'package:explore_journal/core/journal_content.dart';
import 'package:explore_journal/core/prefs.dart';
import 'package:explore_journal/data/db/database.dart';
import 'package:explore_journal/services/imghost/imghost_service.dart';
import 'package:explore_journal/services/imghost/upload_queue.dart';
import 'package:explore_journal/services/media/journal_media_store.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

/// 一台听话的图床：传上来的图有编号，删掉的记在 [deleted] 里，[fail] 非空就照抛。
class FakeHost implements ImgHostBackend {
  FakeHost(this.name);
  final String name;
  final sent = <UploadContext>[];
  final deleted = <String>[];
  Object? Function()? fail;
  Completer<void>? hold;
  String? address;

  @override
  Future<UploadResult> upload(Uint8List bytes, String ext,
      {required UploadContext ctx}) async {
    if (fail?.call() case final e?) throw e;
    await hold?.future;
    sent.add(ctx);
    final path = '${sent.length}$ext';
    return UploadResult(
        displayUrl: address ??
            (name == '私有'
                ? 'gh-private://me/private@main/$path'
                : 'https://cdn/$path'),
        deleteToken: jsonEncode({'path': path, 'sha': 's'}));
  }

  @override
  Future<void> delete(String displayUrl, String deleteToken) async {
    if (fail?.call() case final e?) throw e;
    deleted.add(displayUrl);
  }
}

DioException offline() => DioException(
    requestOptions: RequestOptions(), type: DioExceptionType.connectionError);
DioException refused(int code) => DioException(
    requestOptions: RequestOptions(),
    type: DioExceptionType.badResponse,
    response: Response(requestOptions: RequestOptions(), statusCode: code));

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late Directory docs;
  late AppDb db;
  late FakeHost open, private;
  late UploadQueue queue;
  late int refreshed;

  UploadQueue newQueue({bool auto = true}) => UploadQueue(
        db,
        AppSettings(imgHostKind: 'github', autoUploadImages: auto),
        onJournalChanged: () => refreshed++,
        backendFor: (s, {level = 'public'}) =>
            level == 'private' ? private : open,
        shrink: (f) async => (bytes: await f.readAsBytes(), ext: '.jpg'),
        retryAfter: const Duration(milliseconds: 20),
      );

  setUp(() {
    SharedPreferences.setMockInitialValues({});
    docs = Directory.systemTemp.createTempSync('ej_queue');
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(
            const MethodChannel('plugins.flutter.io/path_provider'),
            (_) async => docs.path);
    db = AppDb.forTesting(NativeDatabase.memory());
    open = FakeHost('公开');
    private = FakeHost('私有');
    refreshed = 0;
    queue = newQueue();
  });
  tearDown(() async {
    queue.dispose();
    await db.close();
    docs.deleteSync(recursive: true);
  });

  Future<String> photo(String content) {
    final f = File('${docs.path}/picked_$content.JPG')
      ..writeAsStringSync(content);
    return JournalMediaStore.persist(f.path);
  }

  final t0 = DateTime(2026, 8, 1, 9);
  Future<JournalEntry> journal(List<String> photos,
      {String? body, String level = 'public'}) async {
    final id = await db.insertJournal(JournalEntriesCompanion.insert(
      time: t0,
      lat: 31.2,
      lng: 121.4,
      title: '外滩',
      layerId: 1,
      level: Value(level),
      mediaPaths: Value(photos.join('\n')),
      richContent: Value(jsonEncode([
        {'insert': '正文'},
        if (body != null) {'insert': {'image': body}},
      ])),
    ));
    return (await db.journalById(id))!;
  }

  Future<void> settle(FutureOr<bool> Function() done) async {
    for (var i = 0; i < 200 && !await done(); i++) {
      await Future<void>.delayed(const Duration(milliseconds: 5));
    }
    await Future<void>.delayed(const Duration(milliseconds: 10));
    expect(await done(), isTrue, reason: '一秒内应当做完');
  }

  Future<List<String>> statuses() async =>
      [for (final r in await queue.records()) r.status]..sort();

  test('同一张照片选两次只存一份', () async {
    final a = await photo('海'), b = await photo('海');
    expect(a, b);
    expect(File(a).parent.path, '${docs.path}/journal_media');
    expect(a, endsWith('.jpg'));
    expect(await photo('山'), isNot(a));
  });

  test('存照片时断过电，留下一个空文件：再选一次就补好', () async {
    final kept = await photo('海');
    File(kept).writeAsBytesSync(const []);
    expect(await photo('海'), kept);
    expect(File(kept).readAsStringSync(), '海');
  });

  test('传好之后照片栏和正文都换成网址，时间只挪一秒，并通知界面', () async {
    final a = await photo('海'), b = await photo('山');
    final e = await journal([a, 'https://old/x.jpg'], body: b);
    await queue.enqueue(e);
    await settle(() => refreshed == 2);

    final now = (await db.journalById(e.id))!;
    expect(now.mediaPaths, 'https://cdn/1.jpg\nhttps://old/x.jpg');
    expect(now.richContent, contains('https://cdn/2.jpg'));
    expect(now.updatedAt, t0.add(const Duration(seconds: 2)),
        reason: '不能盖过别的设备上真正的修改');
    expect(File(a).existsSync(), isTrue, reason: '本机原图留着');
    expect(await queue.localCopyOf('https://cdn/1.jpg'), a);
  });

  test('编辑页拿着旧内容又存了一次：直接换回网址，不重传', () async {
    final a = await photo('海');
    final e = await journal([a]);
    await queue.enqueue(e);
    await settle(() => refreshed == 1);

    await (db.update(db.journalEntries)..where((t) => t.id.equals(e.id)))
        .write(JournalEntriesCompanion(mediaPaths: Value(a)));
    await queue.enqueue((await db.journalById(e.id))!);
    await settle(() => refreshed == 2);
    expect((await db.journalById(e.id))!.mediaPaths, 'https://cdn/1.jpg');
    expect(open.sent, hasLength(1));
  });

  test('私有手账传到私有仓；换成的地址不会再被当成没传的照片', () async {
    final e = await journal([await photo('海')], level: 'private');
    await queue.enqueue(e);
    await settle(() => refreshed == 1);
    expect((open.sent.length, private.sent.length), (0, 1));

    final now = (await db.journalById(e.id))!;
    expect(now.mediaPaths, startsWith('gh-private://'));
    await queue.enqueue(now, now: true);
    expect(await statuses(), ['done']);
    expect(await queue.unsent(now), isEmpty);
  });

  test('断网：都留在队里，过一会儿自己接着传', () async {
    final e = await journal([await photo('海'), await photo('山')]);
    var tries = 0;
    open.fail = () => ++tries <= 2 ? offline() : null;
    await queue.enqueue(e);
    await settle(() => tries >= 1);
    expect(await statuses(), ['pending', 'pending']);
    expect(queue.trouble, '网络连不上');
    await settle(() => refreshed == 2);
    expect(queue.trouble, isNull);
    expect(tries, 4, reason: '一张不通就先停，不把队里每张都撞一遍');
    expect(await statuses(), ['done', 'done']);
  });

  test('图床出错了、证书有问题：也是过会儿再试，原因照实说', () async {
    final e = await journal([await photo('海')]);
    Object? why = refused(502);
    open.fail = () => why;
    await queue.enqueue(e);
    await settle(() => queue.trouble == '服务器出错了');
    why = DioException(
        requestOptions: RequestOptions(),
        error: const HandshakeException('CERTIFICATE_VERIFY_FAILED'));
    await settle(() => queue.trouble!.contains('安全证书'));
    expect(await statuses(), ['pending']);
    why = null;
    await settle(() => refreshed == 1);
    expect(queue.trouble, isNull);
  });

  test('没权限：记下原因，后面的照传；点「上传」再来一次', () async {
    final e = await journal([await photo('海'), await photo('山')]);
    var first = true;
    open.fail = () {
      if (!first) return null;
      first = false;
      return refused(403);
    };
    await queue.enqueue(e);
    await settle(() => refreshed == 1 && !queue.isUploading);
    expect(await statuses(), ['done', 'failed']);
    expect((await queue.records()).firstWhere((r) => !r.isDone).error,
        '图床拒绝了，检查访问令牌');
    final now = (await db.journalById(e.id))!;
    expect((await queue.unsent(now)).single.record!.status, 'failed');

    await queue.uploadAll();
    expect(await statuses(), ['done', 'done']);
  });

  test('关着自动上传：只排队，点了才传；杀掉进程后还在', () async {
    queue = newQueue(auto: false);
    final e = await journal([await photo('海')]);
    await queue.enqueue(e);
    await queue.resume();
    expect(open.sent, isEmpty);
    expect((await queue.unsent(e)).single.record!.status, 'pending');

    queue = newQueue(auto: false);
    expect(await statuses(), ['pending']);
    await queue.enqueue(e, now: true);
    await settle(() => refreshed == 1);
  });

  test('「全部上传」连开图床之前写的也传；图床给的地址不能用就留着本机路径', () async {
    final e = await journal([await photo('海')]);
    expect((await queue.unsent()).single.record, isNull);

    open.address = '';
    await queue.uploadAll();
    expect((await queue.unsent()).single.record!.error, contains('地址'));
    expect((await db.journalById(e.id))!.mediaPaths, e.mediaPaths);

    open.address = null;
    await queue.uploadAll();
    expect(await queue.unsent(), isEmpty);
  });

  test('原图在别的设备上的，不排队也不算没传', () async {
    final e = await journal(['/data/user/0/app/journal_media/other.jpg']);
    await queue.enqueue(e, now: true);
    expect(await queue.records(), isEmpty);
    expect(await queue.unsent(e), isEmpty);
  });

  test('两篇用同一张图：删一篇图还在，都删了才从图床删', () async {
    final a = await photo('海');
    final one = await journal([a]), two = await journal([a]);
    await queue.enqueue(one);
    await settle(() => refreshed == 1);
    Future<void> remove(int id) async {
      final row = (await db.journalById(id))!;
      await db.deleteJournalById(id);
      await queue.forget([row]);
      await Future<void>.delayed(const Duration(milliseconds: 20));
    }

    await remove(one.id);
    expect(open.deleted, isEmpty);
    expect((await db.journalById(two.id))!.mediaPaths, 'https://cdn/1.jpg');
    await remove(two.id);
    expect(open.deleted, ['https://cdn/1.jpg']);
    expect(await queue.records(), isEmpty);
  });

  test('别的设备同步来的旧记录恰好同号，不会连累它的图', () async {
    final e = await journal(['https://cdn/mine.jpg']);
    SharedPreferences.setMockInitialValues({
      'img_host_uploads_v1': jsonEncode({
        for (final name in ['mine', 'theirs'])
          '/phone/$name.jpg': {
            'localPath': '/phone/$name.jpg',
            'journalId': e.id,
            'status': 'done',
            'remoteUrl': 'https://cdn/$name.jpg',
            'deleteToken': '{"path":"$name.jpg","sha":"s"}',
            'updatedAt': '2026-08-01T09:00:00',
          },
      }),
    });
    await db.deleteJournalById(e.id);
    await queue.forget([e]);
    await settle(() => open.deleted.isNotEmpty);
    expect(open.deleted, ['https://cdn/mine.jpg']);
    expect((await queue.records()).single.remoteUrl, 'https://cdn/theirs.jpg');
  });

  test('公开传过以后改成「仅自己可见」：搬到私有仓，传好了才把公开的那张删掉', () async {
    final photos = [await photo('海'), await photo('山')];
    var e = await journal(photos, body: photos.last);
    await queue.enqueue(e);
    await settle(() => refreshed == 2);
    // 第一张别的公开手账也用着，不能删。
    await journal(['https://cdn/1.jpg']);

    await db.updateJournal(
        e.id, const JournalEntriesCompanion(level: Value('private')));
    e = (await db.journalById(e.id))!;
    var refuse = true;
    private.fail = () => refuse ? refused(403) : null;
    await queue.enqueue(e);
    await settle(() async => '${await statuses()}' == '[failed, failed]');
    expect(open.deleted, isEmpty, reason: '私有仓还没收下，公开的先留着');
    expect(await queue.unsent((await db.journalById(e.id))!), hasLength(2));

    refuse = false;
    await queue.enqueue((await db.journalById(e.id))!, now: true);
    await settle(() => open.deleted.isNotEmpty);
    final now = (await db.journalById(e.id))!;
    expect(journalImages(now.mediaPaths, now.richContent),
        everyElement(startsWith('gh-private://')));
    expect(open.deleted, ['https://cdn/2.jpg']);
    expect(await statuses(), ['done', 'done']);
  });

  test('改成「仅自己可见」，可原图在别的设备上：搬不了就不动', () async {
    final e = await journal(['https://cdn/9.jpg'], level: 'private');
    await queue.enqueue(e);
    await queue.resume();
    expect((await db.journalById(e.id))!.mediaPaths, 'https://cdn/9.jpg');
    expect([...private.sent, ...open.deleted], isEmpty);
  });

  test('离线删手账：图先记着，联网后从当初那个仓删，改过公开/私有也不认错', () async {
    final e = await journal([await photo('海')], level: 'private');
    await queue.enqueue(e);
    await settle(() => refreshed == 1);
    await (db.update(db.journalEntries)..where((t) => t.id.equals(e.id)))
        .write(const JournalEntriesCompanion(level: Value('public')));

    var online = false;
    private.fail = () => online ? null : offline();
    final row = (await db.journalById(e.id))!;
    await db.deleteJournalById(e.id);
    await queue.forget([row]);
    await Future<void>.delayed(const Duration(milliseconds: 20));
    expect(private.deleted, isEmpty);

    // 进程重开，图床也关了，欠着的照样删。
    online = true;
    queue.dispose();
    queue = newQueue()..updateSettings(const AppSettings());
    await queue.resume();
    expect(private.deleted, ['gh-private://me/private@main/1.jpg']);
    expect(open.deleted, isEmpty);
  });

  test('传到一半手账删了：传上去的那张随即删掉', () async {
    final e = await journal([await photo('海')]);
    open.hold = Completer();
    await queue.enqueue(e);
    await settle(() => queue.isUploading);
    await db.deleteJournalById(e.id);
    await queue.forget([e]);
    open.hold!.complete();
    await settle(() => !queue.isUploading);
    await queue.resume();
    expect(open.deleted, ['https://cdn/1.jpg']);
    expect(await queue.records(), isEmpty);
  });

  test('手账在别的设备上删过，图可能已经没了：再用同一张照片要重新传', () async {
    final a = await photo('海');
    final e = await journal([a]);
    await queue.enqueue(e);
    await settle(() => refreshed == 1);
    await db.deleteJournalById(e.id); // 同步来的删除，不经过 forget

    final again = await journal([a]);
    await queue.enqueue(again);
    await settle(() => refreshed == 2);
    expect((await db.journalById(again.id))!.mediaPaths, 'https://cdn/2.jpg');
  });
}
