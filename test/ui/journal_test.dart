import 'dart:convert';
import 'dart:io';

import 'package:dio/dio.dart';
import 'package:drift/drift.dart' show Value;
import 'package:drift/native.dart';
import 'package:explore_journal/app/providers.dart';
import 'package:explore_journal/core/prefs.dart';
import 'package:explore_journal/data/db/database.dart';
import 'package:explore_journal/services/imghost/imghost_service.dart';
import 'package:explore_journal/services/imghost/upload_queue.dart';
import 'package:explore_journal/services/location/location_service.dart';
import 'package:explore_journal/services/media/journal_media_store.dart';
import 'package:explore_journal/ui/common/app_theme.dart';
import 'package:explore_journal/ui/journal/journal_page.dart';
import 'package:explore_journal/ui/journal/journal_screen.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_localizations/flutter_localizations.dart';
import 'package:flutter_quill/flutter_quill.dart' as quill;
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:geolocator/geolocator.dart';
import 'package:shared_preferences/shared_preferences.dart';

class NoFix extends Fake implements LocationService {
  @override
  Future<Position?> currentOnce({bool ask = true}) async => null;
}

class FakeHost extends Fake implements ImgHostBackend {
  Object? error;

  @override
  Future<UploadResult> upload(Uint8List bytes, String ext,
      {required UploadContext ctx}) async {
    if (error case final e?) throw e;
    return UploadResult(displayUrl: 'https://cdn/x$ext', deleteToken: '{}');
  }
}

const phone = Size(393, 852), car = Size(1368, 540), split = Size(950, 540);

void main() {
  late AppDb db;
  late Directory docs;
  late FakeHost host;

  setUp(() {
    SharedPreferences.setMockInitialValues({});
    docs = Directory.systemTemp.createTempSync('ej_journal');
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(
            const MethodChannel('plugins.flutter.io/path_provider'),
            (_) async => docs.path);
    db = AppDb.forTesting(NativeDatabase.memory());
    host = FakeHost();
  });
  tearDown(() async {
    await db.close();
    docs.deleteSync(recursive: true);
  });

  Future<JournalEntry> write(String title,
      {String body = '', DateTime? time, List<String> photos = const []}) async {
    final id = await db.insertJournal(JournalEntriesCompanion.insert(
      time: time ?? DateTime(2026, 8, 1, 9),
      lat: 30.1,
      lng: 120.1,
      title: title,
      layerId: 1,
      mediaPaths: Value(photos.join('\n')),
      richContent: Value(body.isEmpty
          ? ''
          : jsonEncode([
              {'insert': '$body\n'}
            ])),
    ));
    return (await db.journalById(id))!;
  }

  late ProviderContainer container;
  Future<void> open(WidgetTester tester,
      {Size size = phone,
      double text = 1,
      bool readOnly = false,
      String imgHost = 'none'}) async {
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = size;
    tester.platformDispatcher.textScaleFactorTestValue = text;
    addTearDown(tester.view.reset);
    addTearDown(tester.platformDispatcher.clearTextScaleFactorTestValue);
    final settings = AppSettings(imgHostKind: imgHost);
    SharedPreferences.setMockInitialValues(
        {'app_settings_v1': jsonEncode(settings.toJson())});
    container = ProviderContainer(overrides: [
      dbProvider.overrideWithValue(db),
      viewOnlyProvider.overrideWithValue(readOnly),
      locationServiceProvider.overrideWithValue(NoFix()),
      uploadQueueProvider.overrideWith((ref) {
        final q = UploadQueue(db, settings,
            onJournalChanged: () =>
                ref.read(journalRefreshProvider.notifier).state++,
            backendFor: (_, {level = 'public'}) => host,
            shrink: (f) async => (bytes: await f.readAsBytes(), ext: '.jpg'));
        ref.onDispose(q.dispose);
        return q;
      }),
    ]);
    addTearDown(container.dispose);
    await tester.pumpWidget(UncontrolledProviderScope(
      container: container,
      child: MaterialApp(
        theme: buildAppTheme(Brightness.dark),
        locale: const Locale('zh'),
        supportedLocales: const [Locale('zh')],
        localizationsDelegates: const [
          quill.FlutterQuillLocalizations.delegate,
          GlobalMaterialLocalizations.delegate,
          GlobalWidgetsLocalizations.delegate,
          GlobalCupertinoLocalizations.delegate,
        ],
        home: const JournalScreen(),
      ),
    ));
    await tester.pumpAndSettle();
  }

  Future<void> tap(WidgetTester tester, Finder what) async {
    await tester.tap(what);
    await tester.pumpAndSettle();
  }

  /// 读写文件在测试的假时钟里不会自己走完：放真时间过去，再把结果画出来，来回几次。
  Future<void> settle(WidgetTester tester) async {
    for (var i = 0; i < 10; i++) {
      await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 10)));
      await tester.pumpAndSettle();
    }
  }

  final titleField = find.widgetWithText(TextField, '标题');

  group('列表', () {
    testWidgets('一篇都没有时教人写第一篇', (tester) async {
      await open(tester);
      expect(find.text('还没有手账'), findsOneWidget);
      await tap(tester, find.text('写第一篇'));
      expect(find.text('新建手账'), findsOneWidget);
    });

    testWidgets('搜「上海」搜得到「上海外滩夜景」；没搜到说清楚，一键清除', (tester) async {
      await write('上海外滩夜景');
      await write('火锅', body: '在成都吃的');
      await open(tester);
      expect(find.text('火锅'), findsOneWidget);

      Future<void> search(String q) async {
        await tester.enterText(find.byType(TextField), q);
        await tester.pump(const Duration(milliseconds: 300));
        await tester.pumpAndSettle();
      }

      await search('上海');
      expect(find.text('上海外滩夜景'), findsOneWidget);
      expect(find.text('火锅'), findsNothing);
      await search('成都');
      expect(find.text('火锅'), findsOneWidget);
      await search('北京');
      expect(find.text('没搜到「北京」'), findsOneWidget);
      await tap(tester, find.text('清除搜索'));
      expect(find.text('上海外滩夜景'), findsOneWidget);
      expect(find.text('火锅'), findsOneWidget);
    });

    testWidgets('标题就是正文第一行时，摘要从第二行起，同一句话不写两遍', (tester) async {
      await write('到海边了', body: '到海边了');
      await write('下雨了', body: '下雨了\n\n躲进一家面馆');
      await write('火锅', body: '在成都\n吃的');
      await open(tester);
      for (final once in ['到海边了', '下雨了', '躲进一家面馆', '在成都 吃的']) {
        expect(find.text(once), findsOneWidget, reason: once);
      }
    });

    testWidgets('滚到底接着取；别处改了手账，列表不弹回开头', (tester) async {
      for (var i = 0; i < 130; i++) {
        await write('第 $i 篇', time: DateTime(2026, 1, 1).add(Duration(hours: i)));
      }
      await open(tester);
      await tester.scrollUntilVisible(find.text('第 0 篇'), 500,
          scrollable: find.descendant(
              of: find.byType(ListView), matching: find.byType(Scrollable)),
          maxScrolls: 200);
      expect(find.text('第 0 篇'), findsOneWidget);

      container.read(journalRefreshProvider.notifier).state++;
      await tester.pumpAndSettle();
      expect(find.text('第 0 篇'), findsOneWidget);
    });

    testWidgets('多选删除：按返回先退出多选；确认后才删', (tester) async {
      await write('留下的');
      await write('不要的');
      await open(tester);
      await tester.longPress(find.text('不要的'));
      await tester.pumpAndSettle();
      expect(find.text('已选 1 篇'), findsOneWidget);
      await tester.binding.handlePopRoute();
      await tester.pumpAndSettle();
      expect(find.text('旅行手账'), findsOneWidget);

      await tester.longPress(find.text('不要的'));
      await tester.pumpAndSettle();
      await tap(tester, find.byTooltip('删除所选'));
      await tap(tester, find.text('删除'));
      expect(find.text('不要的'), findsNothing);
      expect(find.text('留下的'), findsOneWidget);
      expect(await db.journalPage(), hasLength(1));
    });

    testWidgets('读不出来时能重试', (tester) async {
      await db.customStatement('ALTER TABLE journal_entries RENAME TO away');
      await open(tester);
      expect(find.textContaining('读取手账失败'), findsOneWidget);
      await db.customStatement('ALTER TABLE away RENAME TO journal_entries');
      await write('回来了');
      await tap(tester, find.text('重试'));
      expect(find.text('回来了'), findsOneWidget);
    });

    testWidgets('照片没传上去写在那一行上，传好了自己消失', (tester) async {
      await tester.runAsync(() async {
        final picked = File('${docs.path}/a.jpg')..writeAsStringSync('照片');
        await write('外滩', photos: [await JournalMediaStore.persist(picked.path)]);
        host.error = DioException(
            requestOptions: RequestOptions(),
            type: DioExceptionType.badResponse,
            response:
                Response(requestOptions: RequestOptions(), statusCode: 401));
      });

      await open(tester, imgHost: 'github');
      await settle(tester);
      expect(find.text('1 张照片还没上传'), findsOneWidget);

      await tap(tester, find.text('1 张照片还没上传'));
      await settle(tester);
      await tap(tester, find.text('全部上传'));
      await settle(tester);
      expect(find.text('图床拒绝了，检查访问令牌'), findsOneWidget);
      // 网络是通的、图床自己出错：说的就是图床出错，不说「等网络通」。
      host.error = DioException(
          requestOptions: RequestOptions(),
          response:
              Response(requestOptions: RequestOptions(), statusCode: 502));
      await tap(tester, find.text('全部上传'));
      await settle(tester);
      expect(find.text('服务器出错了，过会儿再试'), findsOneWidget);
      expect(find.text('1 张照片过会儿再传 · 服务器出错了'), findsOneWidget);
      host.error = null;
      await tap(tester, find.text('全部上传'));
      await settle(tester);
      expect(find.textContaining('已经传好 1 张'), findsOneWidget);
      await tester.binding.handlePopRoute();
      await settle(tester);
      expect(find.textContaining('张照片'), findsNothing);
    });

    testWidgets('没开图床，照片在本机是正常的，列表里不提示；上传弹窗里给出开启入口', (tester) async {
      await tester.runAsync(() async {
        final picked = File('${docs.path}/a.jpg')..writeAsStringSync('照片');
        await write('外滩', photos: [await JournalMediaStore.persist(picked.path)]);
      });
      await open(tester);
      await settle(tester);
      expect(find.textContaining('张照片'), findsNothing);
      await tap(tester, find.byTooltip('更多'));
      await tap(tester, find.text('照片上传'));
      await settle(tester);
      expect(find.text('开启图床'), findsOneWidget);
      expect(find.text('全部上传'), findsNothing);
    });

    testWidgets('只读版：没有新建、多选、编辑、删除', (tester) async {
      await write('外滩', body: '夜景');
      await open(tester, readOnly: true);
      expect(find.text('新建'), findsNothing);
      expect(find.byTooltip('更多'), findsNothing);
      await tester.longPress(find.text('外滩'));
      await tester.pumpAndSettle();
      expect(find.textContaining('已选'), findsNothing);
      await tap(tester, find.text('外滩'));
      expect(find.byTooltip('编辑'), findsNothing);
      expect(find.byTooltip('删除'), findsNothing);
    });
  });

  group('新建和编辑', () {
    testWidgets('什么都没写、没位置都存不了；在地图上选好就能存', (tester) async {
      await open(tester);
      await tap(tester, find.text('新建'));
      expect(find.text('没有定到位置'), findsOneWidget);

      await tap(tester, find.text('保存'));
      expect(find.text('写点什么，或者放张照片'), findsOneWidget);
      await tester.enterText(titleField, '外滩');
      await tap(tester, find.text('保存'));
      expect(await db.journalPage(), isEmpty);
      expect(find.text('没有定到位置，自己选一个'), findsOneWidget);

      await tap(tester, find.widgetWithText(SnackBarAction, '在地图上选'));
      await tap(tester, find.text('就选这里'));
      expect(find.text('自己选的位置'), findsOneWidget);
      await tap(tester, find.text('保存'));

      final saved = (await db.journalPage()).single;
      expect(saved.title, '外滩');
      expect((saved.lat, saved.lng), isNot((0.0, 0.0)));
      expect(find.text('旅行手账'), findsOneWidget);
      expect(find.text('外滩'), findsOneWidget);
    });

    testWidgets('没写标题也能存：拿正文第一行，只有照片就用时间', (tester) async {
      final wordy = await write('外滩', body: '\n  从外白渡桥一路走到十六铺，江风很大，拍了好多照片\n第二行');
      final silent = await write('陆家嘴', photos: ['https://cdn/a.jpg']);
      await open(tester);
      for (final e in [wordy, silent]) {
        await tap(tester, find.text(e.title));
        await tap(tester, find.byTooltip('编辑'));
        await tester.enterText(titleField, ' ');
        await tap(tester, find.text('保存'));
        await tap(tester, find.byTooltip('返回'));
      }
      expect((await db.journalById(wordy.id))!.title,
          '从外白渡桥一路走到十六铺，江风很大，拍了');
      expect((await db.journalById(silent.id))!.title, '2026-08-01 09:00');
    });

    testWidgets('改了没存就返回要先问；放弃了库里一个字不变', (tester) async {
      final before = await write('外滩', body: '夜景');
      await open(tester);
      await tap(tester, find.text('外滩'));
      await tap(tester, find.byTooltip('编辑'));
      await tester.enterText(titleField, '外滩夜游');
      await tester.pump();

      await tester.binding.handlePopRoute();
      await tester.pumpAndSettle();
      expect(find.text('放弃这次修改？'), findsOneWidget);
      await tap(tester, find.text('取消'));
      expect(find.text('外滩夜游'), findsOneWidget);

      await tap(tester, find.byTooltip('关闭'));
      await tap(tester, find.text('放弃'));
      expect(find.text('外滩'), findsOneWidget);
      expect(await db.journalById(before.id), before);

      // 没动过就直接退出编辑，不多问。
      await tap(tester, find.byTooltip('编辑'));
      await tap(tester, find.byTooltip('关闭'));
      expect(find.text('放弃这次修改？'), findsNothing);
      expect(find.byTooltip('编辑'), findsOneWidget);
    });

    testWidgets('改成「仅自己可见」，搬不走的照片还在公开图床上：要说清楚', (tester) async {
      await write('外滩', photos: ['https://cdn/a.jpg', 'gh-private://o/r@m/b.jpg']);
      await open(tester, imgHost: 'github');
      await tap(tester, find.text('外滩'));
      await tap(tester, find.byTooltip('编辑'));
      await tester.ensureVisible(find.text('照片仅自己可见'));
      await tap(tester, find.text('照片仅自己可见'));
      await tap(tester, find.text('保存'));
      expect(find.textContaining('仅自己可见'), findsNothing);
      expect(find.textContaining('有 1 张在公开图床上'), findsOneWidget);
    });

    testWidgets('正文不是富文本的旧手账：照样看得到，改了标题正文也不丢', (tester) async {
      final id = await db.insertJournal(JournalEntriesCompanion.insert(
          time: DateTime(2026, 8, 1),
          lat: 30.1,
          lng: 120.1,
          title: '老手账',
          layerId: 1,
          richContent: const Value('只有一行纯文字')));
      await open(tester);
      await tap(tester, find.text('老手账'));
      await tap(tester, find.byTooltip('编辑'));
      await tester.enterText(titleField, '换个标题');
      await tap(tester, find.text('保存'));
      final now = (await db.journalById(id))!;
      expect(now.title, '换个标题');
      expect(now.richContent, contains('只有一行纯文字'));
    });

    testWidgets('改标题和位置写进库，修改时间往后走', (tester) async {
      final before = await write('外滩', body: '夜景');
      await open(tester);
      await tap(tester, find.text('外滩'));
      await tap(tester, find.byTooltip('编辑'));
      await tester.enterText(titleField, '陆家嘴');
      await tester.ensureVisible(find.text('在地图上选'));
      await tap(tester, find.text('在地图上选'));
      await tester.drag(find.byType(Scaffold).last, const Offset(-120, 0));
      await tester.pumpAndSettle();
      await tap(tester, find.text('就选这里'));
      await tap(tester, find.text('保存'));

      final now = (await db.journalById(before.id))!;
      expect(now.title, '陆家嘴');
      expect(now.lng, greaterThan(before.lng));
      expect(now.updatedAt!.isAfter(before.updatedAt ?? before.time), isTrue);
      expect(find.byTooltip('编辑'), findsOneWidget, reason: '回到查看');
    });

    testWidgets('列表里那份已经旧了：点编辑拿到的是库里最新的', (tester) async {
      final old = await write('外滩');
      await open(tester);
      // 同步合并直接写库，界面还没刷新。
      await (db.update(db.journalEntries)..where((t) => t.id.equals(old.id)))
          .write(const JournalEntriesCompanion(title: Value('别的设备改的')));
      await tap(tester, find.text('外滩'));
      await tap(tester, find.byTooltip('编辑'));
      expect(find.widgetWithText(TextField, '别的设备改的'), findsOneWidget);
    });

    testWidgets('编辑的工夫里被别的设备删了：保存成新的一篇，写的东西不丢', (tester) async {
      final gone = await write('外滩');
      await open(tester);
      await tap(tester, find.text('外滩'));
      await tap(tester, find.byTooltip('编辑'));
      await tester.enterText(titleField, '外滩夜游');
      await db.deleteJournalById(gone.id);
      await tap(tester, find.text('保存'));
      final kept = (await db.journalPage()).single;
      expect(kept.title, '外滩夜游');
      expect(kept.uuid, isNot(gone.uuid));
      expect((kept.lat, kept.time), (gone.lat, gone.time));
    });

    testWidgets('写到一半离开留作草稿，再点「新建」接着写；清空就重来', (tester) async {
      await open(tester);
      await tap(tester, find.text('新建'));
      await tester.enterText(titleField, '写到一半');
      await tester.binding.handlePopRoute();
      await tester.pumpAndSettle();
      await tap(tester, find.text('留作草稿'));
      expect(await db.journalPage(), isEmpty);

      await tap(tester, find.text('新建'));
      expect(find.text('写到一半'), findsOneWidget);
      expect(find.text('接着上次没写完的'), findsOneWidget);
      await tap(tester, find.text('清空重写'));
      await tap(tester, find.text('清空'));
      expect(find.text('写到一半'), findsNothing);
      await tap(tester, find.byTooltip('关闭'));
      expect(find.text('旅行手账'), findsOneWidget, reason: '空的不用问，直接走');
    });

    testWidgets('切到后台就存草稿（拍照时进程可能被系统杀掉）', (tester) async {
      await open(tester);
      await tap(tester, find.text('新建'));
      await tester.enterText(titleField, '拍照前写的');
      for (final s in [
        AppLifecycleState.inactive,
        AppLifecycleState.hidden,
        AppLifecycleState.paused,
      ]) {
        tester.binding.handleAppLifecycleStateChanged(s);
      }
      await tester.pump();
      final prefs = await SharedPreferences.getInstance();
      expect(prefs.getString('journal_draft_v1'), contains('拍照前写的'));
      for (final s in [
        AppLifecycleState.hidden,
        AppLifecycleState.inactive,
        AppLifecycleState.resumed,
      ]) {
        tester.binding.handleAppLifecycleStateChanged(s);
      }
      await tester.pumpAndSettle();
    });

    testWidgets('写着写着车断电：几秒前写的都在草稿里；存好的、不要了的不会又冒出来', (tester) async {
      await open(tester);
      final prefs = await SharedPreferences.getInstance();
      String? draft() => prefs.getString('journal_draft_v1');
      await tap(tester, find.text('新建'));
      await tester.enterText(titleField, '熄火前写的');
      await tester.pump(const Duration(seconds: 5));
      expect(draft(), contains('熄火前写的'));

      await tap(tester, find.byTooltip('关闭'));
      await tester.tap(find.text('不要了'));
      await tester.pump(const Duration(milliseconds: 50));
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.hidden);
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.paused);
      await tester.pump(const Duration(seconds: 5));
      expect(draft(), isNull);
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.hidden);
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
      await tester.pumpAndSettle();
    });

    testWidgets('改旧手账改到一半断电：再点编辑接着改；不要了就回到存着的样子', (tester) async {
      await write('外滩', body: '夜景');
      await write('别的一篇');
      await open(tester);
      await tap(tester, find.text('外滩'));
      await tap(tester, find.byTooltip('编辑'));
      await tester.enterText(titleField, '外滩夜游');
      await tester.pump(const Duration(seconds: 5));

      // 断电重开：页面都没了，存在本机偏好里的还在。
      final prefs = await SharedPreferences.getInstance();
      final kept = {
        for (final k in prefs.getKeys())
          if (k.startsWith('journal_draft')) k: prefs.getString(k)!,
      };
      await tester.pumpWidget(const SizedBox());
      await open(tester);
      for (final MapEntry(:key, :value) in kept.entries) {
        await (await SharedPreferences.getInstance()).setString(key, value);
      }
      await tap(tester, find.text('别的一篇'));
      await tap(tester, find.byTooltip('编辑'));
      expect(find.text('外滩夜游'), findsNothing, reason: '只还给原来那一篇');
      await tap(tester, find.byTooltip('关闭'));
      await tap(tester, find.byType(BackButton));

      await tap(tester, find.text('外滩'));
      await tap(tester, find.byTooltip('编辑'));
      expect(find.text('外滩夜游'), findsOneWidget);
      expect(find.text('接着上次没写完的'), findsOneWidget);
      await tap(tester, find.text('不要这些修改'));
      await tap(tester, find.text('不要了'));
      expect(find.text('外滩夜游'), findsNothing);
      expect(find.widgetWithText(TextField, '外滩'), findsOneWidget);

      // 存好以后也不再留着。
      await tester.enterText(titleField, '外滩日出');
      await tester.pump(const Duration(seconds: 5));
      await tap(tester, find.text('保存'));
      await tester.pump(const Duration(seconds: 5));
      await tap(tester, find.byTooltip('编辑'));
      expect(find.text('接着上次没写完的'), findsNothing);
      expect(find.widgetWithText(TextField, '外滩日出'), findsOneWidget);
    });

    testWidgets('写长文：光标一直看得见；页面别处刷新，正在打字的键盘不收', (tester) async {
      await write('外滩');
      await open(tester, size: car, text: 1.25);
      await tap(tester, find.text('外滩'));
      await tap(tester, find.byTooltip('编辑'));
      final editor = find.byType(quill.QuillEditor);
      await tester.tapAt(tester.getTopLeft(editor) + const Offset(30, 12));
      tester.view.viewInsets = const FakeViewPadding(bottom: 308);
      await tester.pumpAndSettle();
      final focus = FocusManager.instance.primaryFocus;
      expect(focus, tester.widget<quill.QuillEditor>(editor).focusNode);

      final text = [for (var i = 0; i < 40; i++) '第 $i 行'].join('\n');
      tester.widget<quill.QuillEditor>(editor).controller.replaceText(
          0, 0, text, TextSelection.collapsed(offset: text.length));
      await tester.pumpAndSettle();
      final last =
          tester.getRect(find.textContaining('第 39 行', findRichText: true));
      expect(last.top, greaterThan(56));
      expect(last.bottom, lessThan(540 - 308 - 48));

      container.read(journalRefreshProvider.notifier).state++;
      await tester.pumpAndSettle();
      expect(FocusManager.instance.primaryFocus, focus);

      // 分屏拖窄再拖宽，写的东西还在。
      tester.view.viewInsets = FakeViewPadding.zero;
      for (final size in [const Size(620, 540), car]) {
        tester.view.physicalSize = size;
        await tester.pumpAndSettle();
        expect(tester.takeException(), isNull);
      }
      expect(tester.widget<quill.QuillEditor>(editor).controller.document
          .toPlainText(), contains('第 39 行'));
    });

    testWidgets('详情里删除：问过才删，删完回到列表', (tester) async {
      await write('外滩');
      await open(tester);
      await tap(tester, find.text('外滩'));
      await tap(tester, find.byTooltip('删除'));
      await tap(tester, find.widgetWithText(FilledButton, '删除'));
      expect(find.byType(JournalPage), findsNothing);
      expect(find.text('还没有手账'), findsOneWidget);
      expect(await db.journalPage(), isEmpty);
    });
  });

  for (final (name, size) in [
    ('车机横屏', car),
    ('车机分屏', split),
    ('手机竖屏', phone),
    ('窄手机', const Size(360, 640)),
  ]) {
    testWidgets('$name、文字放大 1.25 倍：列表、详情、编辑都不溢出', (tester) async {
      const long = '从外滩一路走到陆家嘴再坐轮渡回来的那个下着小雨的晚上';
      await write(long, body: long * 20, photos: ['/别的设备/1.jpg', '/2.jpg']);
      await write('短');
      await open(tester, size: size, text: 1.25, imgHost: 'github');
      expect(tester.takeException(), isNull);
      expect(tester.getTopLeft(find.text('短')).dy,
          size.width >= 840 ? lessThan(120) : greaterThan(120),
          reason: '宽屏两篇并排');

      await tap(tester, find.text(long));
      expect(tester.takeException(), isNull);
      await tap(tester, find.byTooltip('编辑'));
      expect(tester.takeException(), isNull);
      if (size == car) {
        tester.view.viewInsets = const FakeViewPadding(bottom: 308);
        await tester.pumpAndSettle();
        expect(tester.takeException(), isNull);
        expect(titleField.hitTestable(), findsOneWidget,
            reason: '键盘占去一半多，标题还看得见');
      }
    });
  }
}
