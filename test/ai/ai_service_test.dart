import 'dart:convert';

import 'package:dio/dio.dart';
import 'package:explore_journal/core/prefs.dart';
import 'package:explore_journal/services/ai/ai_service.dart';
import 'package:flutter_test/flutter_test.dart';

import 'fake_ai.dart';

void main() {
  late FakeAiServer server;
  late AiService ai;
  setUp(() async {
    server = FakeAiServer();
    await server.start();
    ai = AiService(
        idle: const Duration(milliseconds: 400),
        retryAfter: const Duration(milliseconds: 20));
  });
  tearDown(() => server.stop());

  /// 收到的文字，和没说完的原因。
  Future<({String text, AiException? why})> ask(
      {AppSettings? settings, CancelToken? cancel, int? cancelAfter}) async {
    final text = StringBuffer();
    try {
      await for (final piece in ai.chatStream(
          settings: settings ?? server.settings,
          messages: const [{'role': 'user', 'content': '你好'}],
          cancelToken: cancel)) {
        text.write(piece);
        if (cancelAfter != null && text.length >= cancelAfter) cancel!.cancel();
      }
    } on AiException catch (e) {
      return (text: '$text', why: e);
    }
    return (text: '$text', why: null);
  }

  test('汉字、表情、整行 JSON 被切成一个字节一块：一个字都不乱', () async {
    const said = ['你好，', '去西湖看断桥残雪吧🏔️', '\n## 第一天\n', '「慢慢走」'];
    server.replies = [server.stream(said, size: 1)];
    final got = await ask();
    expect(got.why, isNull);
    expect(got.text, said.join());
    expect(server.json(0)['stream'], isTrue);
  });

  test('连不上时自己再试两次，一次成功就当没事', () async {
    server.replies = [server.drop, server.drop, server.stream(['成了'])];
    final got = await ask();
    expect((got.text, got.why), ('成了', null));
    expect(server.requests, hasLength(3));
  });

  test('对方服务器抽风也再试；一直不行就说清楚', () async {
    server.replies = [server.answer(503, {'message': 'overloaded'})];
    final got = await ask();
    expect(got.why!.message, contains('服务器出错了（503）'));
    expect(server.requests, hasLength(3));
  });

  for (final cut in [true, false]) {
    test('说到一半断线（${cut ? '直接断' : '悄悄关'}）：已收到的留着，不重来', () async {
      server.replies = [
        server.stream(['第一天去西湖，', '第二天'], finish: null, cut: cut)
      ];
      final got = await ask();
      expect(got.text, '第一天去西湖，第二天');
      expect(got.why!.message, '网络断了，没收完');
      expect(server.requests, hasLength(1));
    });
  }

  test('慢慢说没关系，停太久才算断', () async {
    server.replies = [
      server.stream(['一', '二', '三'], pause: const Duration(milliseconds: 250))
    ];
    expect((await ask()).text, '一二三');
    server.replies = [
      server.stream(['一', '二'], pause: const Duration(milliseconds: 900))
    ];
    final got = await ask();
    expect(got.why!.message, contains('等了太久'));
  });

  test('写到长度上限：说明没写完', () async {
    server.replies = [server.stream(['很长很长'], finish: 'length')];
    final got = await ask();
    expect((got.text, got.why!.message), ('很长很长', '太长了，没写完'));
  });

  test('叫停：安静地结束，不算出错', () async {
    server.replies = [
      server.stream(List.filled(50, '字'), pause: const Duration(milliseconds: 20))
    ];
    final got = await ask(cancel: CancelToken(), cancelAfter: 3);
    expect(got.why, isNull);
    expect(got.text.length, lessThan(10));
  });

  test('等重试的时候叫停：马上返回，不再发请求', () async {
    ai = AiService(retryAfter: const Duration(minutes: 1));
    server.replies = [server.drop];
    final cancel = CancelToken();
    Future<void>.delayed(const Duration(milliseconds: 200), cancel.cancel);
    expect((await ask(cancel: cancel)).why, isNull);
    expect(server.requests, hasLength(1));
  });

  test('不理会「流式」、一次给一整篇的服务也能用', () async {
    server.replies = [
      server.answer(200, {
        'choices': [{'message': {'role': 'assistant', 'content': '整篇'}}]
      })
    ];
    expect((await ask()).text, '整篇');
  });

  group('报错翻成能照着做的话', () {
    for (final (status, body, says) in [
      (401, {'error': {'message': 'Incorrect API key'}}, '密钥不对'),
      (401, '"Invalid token"', '密钥不对'),
      (403, {'code': 30014, 'message': 'Token is invalid.'}, '密钥不对'),
      (403, {'message': 'Real-name verification required'}, '（403）：Real-name verification required'),
      (403, {'code': 30001, 'message': 'Sorry, your account balance is insufficient'}, '余额不足'),
      (429, {'error': {'message': 'You exceeded your current quota'}}, '余额不足'),
      (429, {'message': 'Request was rejected due to rate limiting'}, '太频繁'),
      (400, {'code': 20012, 'message': 'Model does not exist. Please check it carefully.'}, '没有这个模型'),
      (404, {'error': {'message': 'model "x" not found, try pulling it first'}}, '没有这个模型'),
      (404, '<html>404 Not Found</html>', '地址不对'),
      (200, '<html>欢迎光临</html>', '地址不对'),
      (400, {'code': 20041, 'message': 'The model is not a VLM (Vision Language Model).'}, '看照片的模型'),
      (422, {'detail': 'unknown variant `image_url`, expected `text`'}, '看照片的模型'),
      (400, {'message': 'max_tokens too large'}, '对方没有接受（400）：max_tokens too large'),
      (200, {'error': {'message': 'Invalid model'}}, '没有这个模型'),
    ]) {
      test('$status $body → $says', () async {
        server.replies = [
          server.answer(status, body is String ? body : jsonEncode(body))
        ];
        final got = await ask();
        expect(got.why!.message, contains(says));
        // 一句话说完，不带英文术语和堆栈。
        expect(got.why!.message.length, lessThan(60));
        expect(server.requests, hasLength(1));
      });
    }
  });

  group('密钥', () {
    test('复制时夹带的空白、零宽字符、Bearer 都去掉，前缀不管是什么', () {
      expect(cleanKey(null), '');
      expect(cleanKey(' pt-abc\u200Bdef \n'), 'pt-abcdef');
      expect(cleanKey('pt-abc def\u00A0ghi\uFEFF'), 'pt-abcdefghi');
      expect(cleanKey('Bearer sk-old'), 'sk-old');
      expect(cleanKey('xyz-123'), 'xyz-123');
    });

    test('不认前缀：清掉夹带的字符后原样发出去', () async {
      String? got;
      server.replies = [
        (r) async {
          got = r.headers.value('authorization');
          await server.stream(['ok'])(r);
        }
      ];
      await ai.ping(server.settings.copyWith(aiApiKey: ' pt-New\u200BKey '));
      expect(got, 'Bearer pt-NewKey');
    });

    Future<String> pingWith(String key) => ai
        .ping(server.settings.copyWith(aiApiKey: key))
        .then((_) => '', onError: (Object e) => '$e');

    test('没填密钥和填错了分开说', () async {
      server.replies = [server.answer(401, {'message': 'Token is invalid.'})];
      expect(await pingWith(''), contains('还没填'));
    });

    test('被拒时说清发出去的是哪一把、对方说了什么，但不整把亮出来', () async {
      server.replies = [server.answer(401, {'message': 'Token is invalid.'})];
      final said = await pingWith('abc-0123456789wxyz');
      expect(said, contains('abc…wxyz，共 18 位'));
      expect(said, contains('Token is invalid.'));
      expect(said, isNot(contains('0123456789')));
      expect(await pingWith('short-key'), allOf(contains('9 位'), isNot(contains('short'))));
    });

    test('混进中文：直接说，不发请求，也不当成断网', () async {
      expect(await pingWith('你需要深度查验文档'), contains('混进了中文'));
      expect(server.requests, isEmpty);
    });
  });

  group('测试连接分得清', () {
    test('通了返回用时，只想不说的模型也算通', () async {
      server.replies = [server.stream(['ok'])];
      expect(await ai.ping(server.settings), lessThan(const Duration(seconds: 5)));
      server.replies = [server.stream([], finish: 'length')];
      await ai.ping(server.settings);
    });

    Future<String> fails(AppSettings s) =>
        ai.ping(s).then((_) => '通了', onError: (Object e) => '$e');

    test('地址写错、对方没开、外网没用 https', () async {
      const s = AppSettings(aiApiKey: 'k');
      expect(await fails(s.copyWith(aiBaseUrl: '随便写的')), contains('地址不对'));
      expect(await fails(s.copyWith(aiBaseUrl: 'http://127.0.0.1:9/v1')),
          contains('连不上 127.0.0.1'));
      expect(await fails(s.copyWith(aiBaseUrl: 'http://api.example.com/v1')),
          contains('https://'));
    });
  });

  test('地址结尾多了斜杠、贴了整条接口地址都认', () {
    for (final base in [
      'https://a.cn/v1',
      ' https://a.cn/v1/ ',
      'https://a.cn/v1/chat/completions',
      'https://a.cn/v1/audio/speech/',
    ]) {
      expect('${aiEndpoint(base, '/chat/completions')}',
          'https://a.cn/v1/chat/completions');
    }
  });
}
