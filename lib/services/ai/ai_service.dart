import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:dio/dio.dart';

import '../../core/prefs.dart';
import '../security/http_guard.dart';

/// AI 服务出的毛病。[message] 是能直接给用户看、照着做的一句话。
class AiException implements Exception {
  const AiException(this.message, {this.status, this.transient = false});

  final String message;

  /// 对方回的 HTTP 状态码；根本没连上时为空。
  final int? status;

  /// 网络一类的，过会儿再试多半就好。密钥错、没有这个模型，再试也一样。
  final bool transient;

  @override
  String toString() => message;
}

/// 里面有没有字。只有标点、表情的不算。
bool hasWords(String text) =>
    text.contains(RegExp(r'[\p{L}\p{N}]', unicode: true));

/// 整理用户填的密钥。密钥里从来没有空白和看不见的字符，可从网页、聊天记录里复制时
/// 常夹带进来（换行处的空格、零宽字符），一个就让整把作废；连着「Bearer 」一起贴的也认。
/// 不认前缀：各家不一样，同一家换代时也会变。
String cleanKey(String? key) => (key ?? '')
    .trim()
    .replaceFirst(RegExp(r'^bearer\s+', caseSensitive: false), '')
    .replaceAll(RegExp(r'[\s\u200B-\u200D\u2060\uFEFF]'), '');

/// 请求头里的那一串。密钥只会是看得见的英文字符；混进中文、全角符号时连请求都发不出去，
/// 看着像断网，所以先挡下来说清楚。
String bearer(String? key) {
  final clean = cleanKey(key);
  if (clean.contains(RegExp(r'[^\x21-\x7E]'))) {
    throw const AiException('密钥里混进了中文或别的字符，重新复制一次');
  }
  return 'Bearer $clean';
}

/// 拼出接口地址。结尾多个斜杠、把整条接口地址都贴进来，都认。
Uri aiEndpoint(String? base, String path) {
  var root = (base ?? '').trim();
  if (root.isEmpty) root = 'https://api.siliconflow.cn/v1';
  root = root.replaceFirst(
      RegExp(r'(/chat/completions|/audio/(speech|transcriptions))?/*$'), '');
  final uri = Uri.tryParse('$root$path');
  if (uri == null ||
      !(uri.isScheme('http') || uri.isScheme('https')) ||
      uri.host.isEmpty) {
    throw const AiException('地址不对，要写成 https://…/v1 的样子');
  }
  return uri;
}

/// 发一次请求，连不上时最多再试两次；报错翻成 [AiException]。
Future<T> aiRequest<T>(Future<T> Function() send,
    {Duration retryAfter = const Duration(seconds: 1)}) async {
  for (var tries = 1;; tries++) {
    try {
      return await send();
    } on DioException catch (e) {
      final why = await explainAiError(e);
      if (!why.transient || tries == 3) throw why;
      await Future<void>.delayed(retryAfter * tries);
    }
  }
}

/// 把网络报错翻成人话。对方回的错误正文也要读：是余额不足还是模型名写错，只有那里写着。
Future<AiException> explainAiError(DioException e) async {
  final status = e.response?.statusCode;
  if (status != null) {
    final sent = '${e.requestOptions.headers['Authorization'] ?? ''}'
        .replaceFirst(RegExp(r'^\s*Bearer[\s;]*'), '');
    return _refused(status, await _bodyOf(e.response?.data), key: sent);
  }
  if (CancelToken.isCancel(e)) return const AiException('已停止');
  final host = e.requestOptions.uri.host;
  final cause = e.error;
  if (cause is CleartextRefusedError) {
    return const AiException('外网地址要用 https:// 开头');
  }
  if (e.type == DioExceptionType.receiveTimeout) {
    return const AiException('等了太久没有动静，换个快一点的模型试试');
  }
  if (cause is TlsException) {
    return AiException('和 $host 建立不了安全连接，看看设备的日期时间对不对');
  }
  if (await _offline()) return const AiException('现在没有网络', transient: true);
  if (cause is SocketException) {
    return cause.message.contains('host lookup')
        ? AiException('找不到 $host：地址写错了，或者现在上不了外网', transient: true)
        : AiException('连不上 $host：地址或端口不对，或者对方没开', transient: true);
  }
  return e.type == DioExceptionType.connectionTimeout ||
          e.type == DioExceptionType.sendTimeout
      ? AiException('连 $host 太慢，超时了', transient: true)
      : const AiException('网络断了', transient: true);
}

/// 一个能用的网络接口都没有。查不了时当作有，不冤枉网络。
Future<bool> _offline() async {
  try {
    return (await NetworkInterface.list()).isEmpty;
  } catch (_) {
    return false;
  }
}

/// 被拒时告诉用户发出去的是哪一把：头三位、末四位、长度，够和网站上那把对一下。
/// 贴错了、接在旧的后面、还是旧的那把，一眼看得出来。太短的只报长度。
String _masked(String key) => key.length < 12
    ? '${key.length} 位'
    : '${key.substring(0, 3)}…${key.substring(key.length - 4)}，共 ${key.length} 位';

/// [key]：发出去的密钥。空串是请求里根本没带；null 是不知道。
AiException _refused(int status, String said, {String? key}) {
  final low = said.toLowerCase();
  bool has(String pattern) => RegExp(pattern).hasMatch(low);
  AiException say(String message) => AiException(message, status: status);

  if (has(r'image_url|image input|\bvlm\b|vision|multi-?modal')) {
    return say('这个模型看不了照片。去 设置 → AI 服务，在「看照片的模型」里填一个能看图的');
  }
  if (status == 402 || has('insufficient|balance|quota|余额|欠费')) {
    return say('账户余额不足，或者免费额度用完了');
  }
  if (status == 401 || status == 403) {
    if (key == '') return say('密钥还没填，去 设置 → AI 服务 填上');
    final quote = said.length > 60 ? '${said.substring(0, 60)}…' : said;
    if (status == 403 && said.isNotEmpty && !has(r'token|api.?key|密钥|令牌')) {
      // 密钥本身认了，只是这把没有权限（实名、模型范围之类），原话最能说清。
      return say('对方拒绝了（403）：$quote');
    }
    final about = [
      if (key != null) '发出去的是 ${_masked(key)}',
      if (quote.isNotEmpty) '对方说：$quote',
    ].join('；');
    return say(about.isEmpty ? '密钥不对，或者已经作废' : '密钥不对或已作废（$about）');
  }
  if (has('model.{0,80}(not exist|not found)|(invalid|unknown|no such|not a valid) model')) {
    return say('没有这个模型，看看名字有没有写错');
  }
  if (status < 400 || status == 404 || status == 405) {
    return say('地址不对：那里没有 AI 接口，地址一般以 /v1 结尾');
  }
  if (status == 429) return say('问得太频繁，过一会儿再试');
  if (status >= 500) {
    return AiException('对方的服务器出错了（$status），过一会儿再试',
        status: status, transient: true);
  }
  final quote = said.length > 80 ? '${said.substring(0, 80)}…' : said;
  return say('对方没有接受（$status）${quote.isEmpty ? '' : '：$quote'}');
}

/// 错误正文里写给人看的那句。各家的格式不一样，网页则一律不要。
Future<String> _bodyOf(Object? body) async {
  var data = body;
  try {
    if (data is ResponseBody) {
      data = await utf8.decodeStream(data.stream).timeout(
          const Duration(seconds: 5));
    }
    if (data is List<int>) data = utf8.decode(data, allowMalformed: true);
    if (data is String) data = jsonDecode(data);
  } catch (_) {
    // 不是 JSON，就用原文。
  }
  if (data is Map) {
    final error = data['error'];
    data = (error is Map ? error['message'] : error) ??
        data['message'] ??
        data['detail'];
  }
  final text = data is String ? data.trim() : '';
  return text.startsWith('<') ? '' : text.replaceAll(RegExp(r'\s+'), ' ');
}

/// 任何说 OpenAI `/chat/completions` 这套话的模型服务（硅基流动、DeepSeek、
/// OpenRouter、自建的都行）。
class AiService {
  AiService({
    this.idle = const Duration(seconds: 60),
    this.retryAfter = const Duration(seconds: 1),
  });

  /// 多久没有新内容就算断了。
  final Duration idle;
  final Duration retryAfter;
  final Dio _dio = guardedDio();

  /// 一段一段地收回复；空串表示模型在想、还没开口。
  ///
  /// 正常结束就是说完了。没说完一律抛 [AiException]：连不上（还没收到内容时会先自己
  /// 再试两次）、中途断了、到了长度上限；已经给出去的那些仍然有效。
  /// [cancelToken] 叫停时安静地结束。
  ///
  /// [messages] 的 content 可以是文字，也可以是带图的内容数组。
  Stream<String> chatStream({
    required AppSettings settings,
    required List<Map<String, dynamic>> messages,
    String? model,
    double temperature = 0.8,
    int maxTokens = 1024,
    CancelToken? cancelToken,
  }) async* {
    final cancel = cancelToken ?? CancelToken();
    for (var tries = 1;; tries++) {
      var got = false;
      try {
        await for (final piece in _once(
            settings, messages, model, temperature, maxTokens, cancel)) {
          got = got || piece.isNotEmpty;
          yield piece;
        }
        return;
      } on AiException catch (e) {
        if (cancel.isCancelled) return;
        if (got || !e.transient || tries == 3) rethrow;
      }
      await Future.any(
          [Future<void>.delayed(retryAfter * tries), cancel.whenCancel]);
      if (cancel.isCancelled) return;
    }
  }

  /// 「测试连接」：走和聊天一样的路，返回等了多久才有回应；不通就抛 [AiException]。
  Future<Duration> ping(AppSettings settings) async {
    final clock = Stopwatch()..start();
    await _once(settings, const [{'role': 'user', 'content': '回答 ok'}],
        null, 0, 16, CancelToken()).isEmpty;
    return clock.elapsed;
  }

  Stream<String> _once(
    AppSettings settings,
    List<Map<String, dynamic>> messages,
    String? model,
    double temperature,
    int maxTokens,
    CancelToken cancel,
  ) async* {
    final name = model ?? settings.aiModel;
    if (name.isEmpty) {
      throw const AiException('模型还没填，去 设置 → AI 服务 填上');
    }
    final Response<ResponseBody> resp;
    try {
      resp = await _dio.postUri<ResponseBody>(
        aiEndpoint(settings.aiBaseUrl, '/chat/completions'),
        options: Options(
          headers: {
            'Authorization': bearer(settings.aiApiKey),
            'Accept': 'text/event-stream',
          },
          responseType: ResponseType.stream,
          // 弱网上传一张照片要好一阵。
          sendTimeout: const Duration(minutes: 2),
          receiveTimeout: idle,
        ),
        data: {
          'model': name,
          'messages': messages,
          'temperature': temperature,
          'max_tokens': maxTokens,
          'stream': true,
        },
        cancelToken: cancel,
      );
    } on DioException catch (e) {
      throw await explainAiError(e);
    }

    var finished = false;
    final plain = StringBuffer(); // 不是事件的行；整篇都是的话，这不是流式接口
    var events = false;
    try {
      // 一个汉字、一行 JSON 都可能被网络切成两半，先拼成整行再解析。
      final lines = resp.data!.stream
          .cast<List<int>>()
          .transform(const Utf8Decoder(allowMalformed: true))
          .transform(const LineSplitter());
      await for (final line in lines) {
        if (!line.startsWith('data:')) {
          if (!events && plain.length < 100000) plain.writeln(line);
          continue;
        }
        events = true;
        final payload = line.substring(5).trim();
        if (payload == '[DONE]') return;
        final Object? event;
        try {
          event = jsonDecode(payload);
        } on FormatException {
          continue;
        }
        if (event is! Map) continue;
        if (event['error'] != null) throw _refused(400, await _bodyOf(event));
        final choice = (event['choices'] as List?)?.firstOrNull;
        if (choice is! Map) continue;
        final delta = choice['delta'];
        final text = delta is Map ? delta['content'] : null;
        yield text is String ? text : '';
        final reason = choice['finish_reason'];
        if (reason == 'length') throw const AiException('太长了，没写完');
        finished = finished || reason != null;
      }
    } on AiException {
      rethrow;
    } on DioException catch (e) {
      if (finished) return;
      throw await explainAiError(e);
    } catch (_) {
      // 收到一半时断线，dio 把底层的异常原样抛上来。
      if (finished) return;
      throw const AiException('网络断了，没收完', transient: true);
    }
    if (events) {
      if (!finished) throw const AiException('网络断了，没收完', transient: true);
      return;
    }
    // 有的自建服务不理会「流式」，一次给一整篇。
    Object? whole;
    try {
      whole = jsonDecode(plain.toString());
    } on FormatException {
      throw const AiException('地址不对：对方回的不是 AI 的内容，地址一般以 /v1 结尾');
    }
    if (whole case {'choices': [{'message': {'content': final String text}}, ...]}) {
      yield text;
    } else {
      throw _refused(400, await _bodyOf(whole));
    }
  }
}
