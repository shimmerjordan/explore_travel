import 'dart:io';

import 'package:cached_network_image/cached_network_image.dart';
import 'package:drift/native.dart';
import 'package:explore_journal/app/providers.dart';
import 'package:explore_journal/data/db/database.dart';
import 'package:explore_journal/services/media/jpeg_encoder.dart';
import 'package:explore_journal/ui/common/journal_image.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

void main() {
  late Directory docs;
  late AppDb db;

  setUp(() {
    SharedPreferences.setMockInitialValues({});
    docs = Directory.systemTemp.createTempSync('ej_image');
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(
            const MethodChannel('plugins.flutter.io/path_provider'),
            (_) async => docs.path);
    db = AppDb.forTesting(NativeDatabase.memory());
  });
  tearDown(() async {
    await db.close();
    docs.deleteSync(recursive: true);
  });

  Future<void> show(WidgetTester tester, String src,
      {double width = 200, double zoom = 1}) async {
    tester.view.devicePixelRatio = 2;
    addTearDown(tester.view.reset);
    await tester.pumpWidget(ProviderScope(
      overrides: [dbProvider.overrideWithValue(db)],
      child: MaterialApp(
        home: Center(
            child: JournalImage(src, width: width, height: 100, zoom: zoom)),
      ),
    ));
    // 找原图要读磁盘，放真时间过去。
    for (var i = 0; i < 8; i++) {
      await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 10)));
      await tester.pump();
    }
    expect(tester.takeException(), isNull);
  }

  ImageProvider shown(WidgetTester tester) =>
      (tester.widget<Image>(find.byType(Image)).image as ResizeImage)
          .imageProvider;

  String photo() {
    final rgba = Uint8List(64 * 48 * 4)..fillRange(0, 64 * 48 * 4, 200);
    return (File('${docs.path}/a.jpg')..writeAsBytesSync(encodeJpeg(rgba, 64, 48)))
        .path;
  }

  testWidgets('本机的图按显示宽度解码，不整张展开', (tester) async {
    await show(tester, photo(), width: 90);
    expect(shown(tester), isA<FileImage>());
    final resize =
        tester.widget<Image>(find.byType(Image)).image as ResizeImage;
    // 90 × 两倍屏 × 裁切余量 4/3。
    expect(resize.width, 240);
  });

  testWidgets('图床上的图走磁盘缓存', (tester) async {
    await show(tester, 'https://cdn.example/a.jpg');
    expect(shown(tester), isA<CachedNetworkImageProvider>());
    // 缓存库排着十来秒后的清理，等它跑完再收场。
    await tester.pumpWidget(const SizedBox());
    await tester.pump(const Duration(minutes: 1));
  });

  testWidgets('看不了的写明原因，不抛错', (tester) async {
    await show(tester, '/data/user/0/别的设备/a.jpg');
    expect(find.text('原图在另一台设备'), findsOneWidget);
    await show(tester, 'gh-private://me/repo@main/a.jpg');
    expect(find.text('这台设备还没设置私有图床'), findsOneWidget);
    final broken = File('${docs.path}/坏的.jpg')..writeAsStringSync('不是图');
    await show(tester, broken.path);
    expect(find.text('这张照片打不开'), findsOneWidget);
  });
}
