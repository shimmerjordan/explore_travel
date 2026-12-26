import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:explore_journal/core/prefs.dart';
import 'package:explore_journal/services/ai/ai_service.dart';
import 'package:explore_journal/services/ai/chat_session.dart';

/// 本机假的 AI 服务，流式聊天、语音识别、语音合成都从这里过。
class FakeAiServer {
  late HttpServer _http;

  /// 每来一个请求用掉一个，最后一个反复用。
  List<Future<void> Function(HttpRequest request)> replies = [];
  final requests = <({String path, Uint8List body})>[];

  /// 收到、发出的正文字节数。
  int received = 0, sent = 0;

  String get base => 'http://127.0.0.1:${_http.port}/v1';
  AppSettings get settings => AppSettings(
      aiBaseUrl: base,
      aiApiKey: 'test',
      sttBaseUrl: base,
      ttsBaseUrl: base,
      ttsEngine: 'openai');

  Map<String, dynamic> json(int i) =>
      jsonDecode(utf8.decode(requests[i].body)) as Map<String, dynamic>;

  Future<void> start() async {
    _http = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    _http.listen((r) async {
      final body = (await r.fold<BytesBuilder>(
              BytesBuilder(copy: false), (b, d) => b..add(d)))
          .takeBytes();
      received += body.length;
      requests.add((path: r.uri.path, body: body));
      final reply = replies.length > 1 ? replies.removeAt(0) : replies.single;
      try {
        await reply(r);
      } catch (_) {
        // 对方先挂断了。
      }
    });
  }

  Future<void> stop() => _http.close(force: true);

  /// 流式回复。[size] 给了就按这么多字节一块地发，不管会不会切断汉字；[cut] 发完就断线。
  Future<void> Function(HttpRequest) stream(
    List<String> pieces, {
    int? size,
    String? finish = 'stop',
    bool cut = false,
    Duration pause = Duration.zero,
  }) =>
      (r) async {
        final text = [
          ': ping\n\n',
          for (final p in pieces)
            'data: ${jsonEncode({
                  'choices': [
                    {'delta': {'content': p}, 'finish_reason': null}
                  ]
                })}\n\n',
          if (finish != null)
            'data: ${jsonEncode({
                  'choices': [
                    {'delta': {}, 'finish_reason': finish}
                  ]
                })}\n\ndata: [DONE]\n\n',
        ];
        final res = r.response
          ..bufferOutput = false
          ..headers.contentType = ContentType('text', 'event-stream');
        for (final event in text) {
          final bytes = utf8.encode(event);
          sent += bytes.length;
          for (var i = 0; i < bytes.length; i += size ?? bytes.length) {
            final end = i + (size ?? bytes.length);
            res.add(bytes.sublist(i, end > bytes.length ? bytes.length : end));
            await res.flush();
            if (size != null) await Future<void>.delayed(Duration.zero);
          }
          await Future<void>.delayed(pause);
        }
        if (cut) {
          res.deadline = Duration.zero; // 到点没回完就掐线
        } else {
          await res.close();
        }
      };

  Future<void> Function(HttpRequest) answer(int status, Object body,
          {String type = 'application/json'}) =>
      (r) async {
        final bytes = body is List<int>
            ? body
            : utf8.encode(body is String ? body : jsonEncode(body));
        sent += bytes.length;
        r.response
          ..statusCode = status
          ..headers.set('content-type', type)
          ..add(bytes);
        await r.response.close();
      };

  /// 还没回话就断线。
  Future<void> drop(HttpRequest r) async =>
      (await r.response.detachSocket(writeHeaders: false)).destroy();
}

/// 由测试一个字一个字喂的模型。
class ScriptedAi extends AiService {
  final asked = <List<Map<String, dynamic>>>[];
  final models = <String?>[];
  StreamController<String>? _now;

  void say(String piece) => _now!.add(piece);
  Future<void> done([Object? error]) async {
    if (error != null) _now!.addError(error);
    await _now!.close();
  }

  @override
  Stream<String> chatStream({
    required AppSettings settings,
    required List<Map<String, dynamic>> messages,
    String? model,
    double temperature = 0.8,
    int maxTokens = 1024,
    dynamic cancelToken,
  }) {
    asked.add(messages);
    models.add(model);
    final now = _now = StreamController<String>();
    unawaited((cancelToken.whenCancel as Future).then((_) => now.close()));
    return now.stream;
  }
}

/// 存在内存里的聊天记录，[raw] 就是落盘的那份。
class MemoryHistory extends ChatHistory {
  MemoryHistory._(this.box, {super.maxAge, super.onDelete})
      : super(
            read: () async => box.first,
            write: (sessions) async => box.first = jsonEncode(sessions));

  factory MemoryHistory(
          {String? raw,
          Duration? maxAge,
          Future<void> Function(List<String>)? onDelete}) =>
      MemoryHistory._([raw], maxAge: maxAge, onDelete: onDelete);

  final List<String?> box;
  String? get raw => box.first;
  set raw(String? value) => box.first = value;
}
