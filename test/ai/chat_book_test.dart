import 'dart:convert';
import 'dart:io';
import 'dart:ui' as ui;

import 'package:explore_journal/core/prefs.dart';
import 'package:explore_journal/services/ai/ai_service.dart';
import 'package:explore_journal/services/ai/chat_book.dart';
import 'package:explore_journal/services/ai/chat_session.dart';
import 'package:explore_journal/services/ai/trip_plan.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

import 'fake_ai.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late ScriptedAi ai;
  late MemoryHistory history;
  late ChatBook book;
  var settings = const AppSettings(aiApiKey: 'k');

  ChatBook newBook() =>
      TripBook(ai: ai, settingsOf: () => settings, history: history);
  setUp(() async {
    settings = const AppSettings(aiApiKey: 'k');
    ai = ScriptedAi();
    history = MemoryHistory();
    book = newBook();
    await pumpEventQueue();
  });
  tearDown(() => book.dispose());

  List<dynamic> stored() => jsonDecode(history.raw!) as List;
  List<String> texts(dynamic session) =>
      [for (final m in session['messages'] as List) '${m['content']}'];

  group('发照片', () {
    AiMessage user(String text, [String? image]) =>
        AiMessage(role: 'user', text: text, imagePath: image);
    AiMessage bot(String text, [String? problem]) =>
        AiMessage(role: 'assistant', text: text, problem: problem);
    Future<List<Map<String, dynamic>>> prompt(List<AiMessage> m) =>
        buildPrompt('人设', m, photo: (path) async => 'data:$path');

    test('正在问的这张真的发出去，后面跟着空的占位回复也一样', () async {
      final sent = await prompt([user('这是哪', 'a.jpg'), bot('')]);
      expect(sent, hasLength(2));
      expect(sent.last['content'], [
        {'type': 'image_url', 'image_url': {'url': 'data:a.jpg'}},
        {'type': 'text', 'text': '这是哪'},
      ]);
    });

    test('更早的照片只留个记号；这一问没带图就一张都不发', () async {
      final sent = await prompt([
        user('这是哪', 'a.jpg'),
        bot('断桥'),
        user('', 'b.jpg'),
        bot(''),
      ]);
      expect(sent[1]['content'], '[照片] 这是哪');
      expect(jsonEncode(sent), isNot(contains('data:a.jpg')));
      expect((sent.last['content'] as List).last['text'], '看看这张照片');
      expect(
          jsonEncode(await prompt(
              [user('这是哪', 'a.jpg'), bot('断桥'), user('远吗'), bot('')])),
          isNot(contains('data:')));
    });

    test('只带最近 24 条；没收到内容的回复不带', () async {
      final sent = await prompt([
        for (var i = 0; i < 40; i++) user('$i'),
        bot('', '网络断了'),
      ]);
      expect(sent, hasLength(24));
      expect(sent[1]['content'], '17');
    });

    test('真的缩小：4000×3000 的照片发出去不到 400 KB，用看图的模型', () async {
      final dir = Directory.systemTemp.createTempSync('chat_photo');
      addTearDown(() => dir.deleteSync(recursive: true));
      final photo = File('${dir.path}/big.png')
        ..writeAsBytesSync(await _bigPhoto());
      settings = settings.copyWith(aiVisionModel: 'eye');
      final done = book.send('这是哪', imagePath: photo.path);
      while (ai.asked.isEmpty) {
        await Future<void>.delayed(const Duration(milliseconds: 20));
      }
      final url = '${(ai.asked.single.last['content'] as List)[0]['image_url']['url']}';
      final jpeg = base64Decode(url.split(',').last);
      final codec = await ui.instantiateImageCodec(jpeg);
      final image = (await codec.getNextFrame()).image;
      expect((image.width, image.height), (1280, 960));
      expect(url.length, lessThan(400 * 1024));
      expect(ai.models.single, 'eye');
      // ignore: avoid_print
      print('[PHOTO] 原图 ${photo.lengthSync()} → 请求里 ${url.length} 字节');
      await ai.done();
      await done;
    });

    test('照片打不开：说清楚，不悄悄变成只发文字', () async {
      final reply = await book.send('这是哪', imagePath: '/没有.jpg');
      expect(reply!.problem, contains('照片打不开'));
      expect(ai.asked, isEmpty);
    });
  });

  group('生成中', () {
    late Future<AiMessage?> done;
    late ChatSession first;
    setUp(() async {
      done = book.send('杭州三天', title: '杭州');
      first = book.active;
      await pumpEventQueue();
      ai.say('第一天去西湖');
      await pumpEventQueue();
      expect(book.busy, isTrue);
    });

    test('一开始问题就存下了；这时被杀掉，下次打开还能接着说', () {
      expect(texts(stored().single).first, '杭州三天');
      final again = ChatSession.fromJson(
          (stored().single as Map).cast<String, dynamic>());
      expect(again.messages.last.problem, isNotNull);
    });

    test('新建：先停下，写了多少存多少，新的那段是干净的', () async {
      book.open();
      expect(book.messages, isEmpty);
      expect(book.busy, isFalse);
      await done;
      expect(texts(stored().single), ['杭州三天', '第一天去西湖']);
      expect(first.messages.last.problem, '已停止');
      expect(book.messages, isEmpty);
      // 新的马上能用。
      final next = book.send('成都两天');
      await pumpEventQueue();
      ai.say('好');
      await ai.done();
      await next;
      expect([for (final s in stored()) s['title']], ['成都两天', '杭州']);
    });

    test('在历史里点的就是正在写的这段：接着写，不打断', () async {
      book.open(book.sessions.first);
      expect(book.busy, isTrue);
      ai.say('。');
      await ai.done();
      expect((await done)!.problem, isNull);
    });

    test('切到旧方案：新内容不会写进旧的', () async {
      ai.say('。');
      await ai.done();
      await done;
      book.open();
      final second = book.send('成都两天');
      await pumpEventQueue();
      ai.say('锦里');
      await pumpEventQueue();
      book.open(first);
      await second;
      expect(first.messages, hasLength(2));
      expect(texts(stored().firstWhere((s) => s['title'] == '杭州')),
          ['杭州三天', '第一天去西湖。']);
      expect(texts(stored().firstWhere((s) => s['title'] == '成都两天')),
          ['成都两天', '锦里']);
    });

    test('退到后台：当时写到哪就存到哪', () async {
      final binding = TestWidgetsFlutterBinding.instance;
      for (final state in [
        ui.AppLifecycleState.inactive,
        ui.AppLifecycleState.hidden,
      ]) {
        binding.handleAppLifecycleStateChanged(state);
      }
      await pumpEventQueue();
      expect(texts(stored().single), ['杭州三天', '第一天去西湖']);
      binding.handleAppLifecycleStateChanged(ui.AppLifecycleState.inactive);
      binding.handleAppLifecycleStateChanged(ui.AppLifecycleState.resumed);
    });

    test('删掉正在写的这段：不会收尾时又冒回来', () async {
      final gone = book.active;
      await book.remove(gone);
      await done;
      await pumpEventQueue();
      expect(stored(), isEmpty);
      expect(book.sessions, isEmpty);
    });

    test('断了之后接着说：接在原来那条后面，并告诉模型从哪接', () async {
      await ai.done(const AiException('网络断了，没收完'));
      await done;
      expect(first.messages.last.problem, '网络断了，没收完');
      final again = book.resume();
      await pumpEventQueue();
      expect(ai.asked.last.last['content'], contains('接着写'));
      expect(ai.asked.last[2]['content'], '第一天去西湖');
      ai.say('，第二天灵隐寺');
      await ai.done();
      await again;
      expect(first.messages, hasLength(2));
      expect(first.messages.last.text, '第一天去西湖，第二天灵隐寺');
      expect(first.messages.last.problem, isNull);
      // 收完了就没有「接着说」了。
      await book.resume();
      expect(ai.asked, hasLength(2));
    });
  });

  test('一秒冒五十个字：气泡一秒最多重画十来次，列表一次都不重画', () async {
    final done = book.send('讲个故事');
    await pumpEventQueue();
    var bubble = 0, list = 0;
    book.messages.last.addListener(() => bubble++);
    book.addListener(() => list++);
    for (var i = 0; i < 50; i++) {
      ai.say('字');
      await Future<void>.delayed(const Duration(milliseconds: 20));
    }
    expect(bubble, inInclusiveRange(5, 13));
    expect(list, 0);
    await ai.done();
    await done;
    expect(book.messages.last.text, '字' * 50);
  });

  group('聊天记录', () {
    test('同步在背后加进来的不会被盖掉；没动过的原样留着', () async {
      final now = DateTime.now().toIso8601String();
      final theirs = {
        'id': 'x', 'title': '别的设备的', 'updatedAt': now, 'later': 1,
        'messages': [{'role': 'system', 'content': '…'}],
      };
      history.raw = jsonEncode([theirs]);
      final done = book.send('问');
      await pumpEventQueue();
      ai.say('答');
      await ai.done();
      await done;
      expect(stored(), hasLength(2));
      expect(stored().last, theirs);
      await book.reload();
      expect([for (final s in book.sessions) s.title], ['问', '别的设备的']);
      expect(book.sessions.last.messages, isEmpty, reason: '格式要求不是对话');
    });

    test('三种旧格式都读得出来', () async {
      const at = '2026-12-01T10:00:00.000';
      const old = {'role': 'assistant', 'text': '出错了：x', 'at': at, 'error': true};
      const ask = {'role': 'user', 'text': '你好', 'at': at, 'image': '/a.jpg'};
      for (final raw in [
        [ask, old],
        {'v': 2, 'activeId': 's', 'sessions': [{'id': 's', 'title': '你好', 'at': at, 'messages': [ask, old]}]},
      ]) {
        final s = (await MemoryHistory(raw: jsonEncode(raw)).load()).single;
        expect(s.updatedAt, DateTime.parse(at));
        expect((s.messages[0].text, s.messages[0].imagePath), ('你好', '/a.jpg'));
        expect((s.messages[1].text, s.messages[1].problem), ('', '出错了：x'));
      }
      expect(await MemoryHistory(raw: '{坏').load(), isEmpty);
      expect(await MemoryHistory().load(), isEmpty);
    });

    test('删除会留记号；过期的不再出现', () async {
      final gone = <String>[];
      history = MemoryHistory(
          maxAge: const Duration(days: 30),
          onDelete: (ids) async => gone.addAll(ids));
      for (final days in [1, 2, 40]) {
        await history.put(ChatSession(
            id: '$days',
            updatedAt: DateTime.now().subtract(Duration(days: days))));
      }
      expect([for (final s in await history.load()) s.id], ['1', '2']);
      await history.delete(['1']);
      expect([for (final s in await history.load()) s.id], ['2']);
      expect(gone, ['1']);
    });

    test('断电把文件截在半个汉字上：读成空的，往后照常存', () async {
      final dir = Directory.systemTemp.createTempSync('ej_chat');
      addTearDown(() => dir.deleteSync(recursive: true));
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(
              const MethodChannel('plugins.flutter.io/path_provider'),
              (_) async => dir.path);
      final file = File('${dir.path}/chat.json');
      final whole = utf8.encode('{"v":2,"sessions":[{"id":"a","title":"旅');
      file.writeAsBytesSync(whole.sublist(0, whole.length - 1));
      final kept = ChatHistory.file('chat.json');
      expect(await kept.load(), isEmpty);
      await kept.put(ChatSession(id: 'b', title: '新的'));
      expect([for (final s in await kept.load()) s.title], ['新的']);
      expect(jsonDecode(file.readAsStringSync())['sessions'], hasLength(1));
      expect(dir.listSync(), hasLength(1), reason: '旁边不留半成品');
    });

    test('存不下（磁盘满）也不影响聊天', () async {
      final full = ChatHistory(
          read: () async => null,
          write: (_) async => throw const FileSystemException('满了'));
      book = TripBook(ai: ai, settingsOf: () => settings, history: full);
      final done = book.send('问');
      await pumpEventQueue();
      ai.say('答');
      await ai.done();
      expect((await done)!.text, '答');
    });
  });
}

/// 一张有内容的大图：斜条加色块，比纯色更像照片。
Future<Uint8List> _bigPhoto() async {
  final recorder = ui.PictureRecorder();
  final canvas = ui.Canvas(recorder);
  for (var i = 0; i < 400; i++) {
    canvas.drawRect(
        ui.Rect.fromLTWH(i * 37 % 4000, i * 53 % 3000, 300, 200),
        ui.Paint()..color = ui.Color(0xFF000000 | i * 7919 * 263 & 0xFFFFFF));
  }
  final image = await recorder.endRecording().toImage(4000, 3000);
  final png = await image.toByteData(format: ui.ImageByteFormat.png);
  return png!.buffer.asUint8List();
}
