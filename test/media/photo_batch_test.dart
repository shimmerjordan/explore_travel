import 'dart:io';

import 'package:drift/drift.dart' show Value;
import 'package:drift/native.dart';
import 'package:explore_journal/core/prefs.dart';
import 'package:explore_journal/data/db/database.dart';
import 'package:explore_journal/services/imghost/upload_queue.dart';
import 'package:explore_journal/services/media/jpeg_encoder.dart';
import 'package:explore_journal/ui/journal/photo_batch.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../support/exif_jpeg.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test('一张照片一篇：位置先看照片，再看当时的轨迹，最后用此刻所在；都没有就不建', () async {
    SharedPreferences.setMockInitialValues({});
    final docs = Directory.systemTemp.createTempSync('ej_batch');
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(
            const MethodChannel('plugins.flutter.io/path_provider'),
            (_) async => docs.path);
    final db = AppDb.forTesting(NativeDatabase.memory());
    addTearDown(() async {
      await db.close();
      docs.deleteSync(recursive: true);
    });
    final taken = DateTime(2026, 5, 1, 12);
    await db.insertPoint(TrackPointsCompanion.insert(
        lat: 30.5, lng: 120.5, time: taken, layerId: 1, flags: const Value(0)));

    final plain =
        encodeJpeg(Uint8List(16 * 16 * 4)..fillRange(0, 1024, 90), 16, 16);
    var n = 0;
    String photo(Uint8List bytes) =>
        (File('${docs.path}/${n++}.jpg')..writeAsBytesSync(bytes)).path;
    final withPlace = photo(withExif(plain,
        taken: '2026:05:02 08:30:00',
        lat: [(31, 1), (30, 1), (0, 1)],
        lng: [(121, 1), (30, 1), (0, 1)]));
    final onTrail = photo(withExif(plain, taken: '2026:05:01 12:05:00'));
    final bare = photo(plain);
    final uploads = UploadQueue(db, const AppSettings());
    var asked = 0;

    final told = await createJournals([withPlace, onTrail, bare, bare],
        db: db, uploads: uploads, layer: 1, here: () async {
      asked++;
      return (lat: 1.0, lng: 2.0);
    });
    expect(asked, 1, reason: '整批只定位一次');
    expect(told, '新建了 4 篇手账。1 张的位置由当时的轨迹推算。2 张没记位置，用了你现在的位置');
    final made = {for (final j in await db.journalPage()) j.title: j};
    final a = made['2026-05-02 08:30']!, b = made['2026-05-01 12:05']!;
    expect((a.lat, a.lng, a.time), (31.5, 121.5, DateTime(2026, 5, 2, 8, 30)));
    expect((b.lat, b.lng), (30.5, 120.5));
    expect(File(a.mediaPaths).parent.path, endsWith('journal_media'));

    final kept = docs.listSync(recursive: true).length;
    expect(
        await createJournals([photo(plain)],
            db: db, uploads: uploads, layer: 1, here: () async => null),
        '新建了 0 篇手账。1 张不知道在哪拍的，没有建');
    expect(docs.listSync(recursive: true).length, kept + 1,
        reason: '没建成的不留照片副本，多出来的只有测试自己写的那张');
  });
}
