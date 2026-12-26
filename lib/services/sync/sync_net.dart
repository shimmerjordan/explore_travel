import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:dio/dio.dart';
import 'package:dio/io.dart';
import 'package:flutter/foundation.dart' show kIsWeb;

import '../security/http_guard.dart';

/// 各家云存储共用的网络规矩。弱网下的取舍是「慢可以，断了能接着来，死网要尽快说」：
///   * 连接长时间复用 —— 高延迟链路上重新握手比传一个迷雾文件还贵；
///   * 超时按体积放宽，不拿固定时间去掐一个正在慢慢传的文件；
///   * 断连、超时、限流、服务器抽风都重试，退避加抖动，尊重 Retry-After；
///   * 还一次都没连上过，就少试几次：多半是根本没网，别让人对着进度条干等。
class SyncNet {
  /// 同时在途的请求数。再多并不更快，反而容易被限流（坚果云按半小时的次数算）。
  static const parallel = 4;

  /// 第一次退避的时长，之后逐次翻倍。测试里调小。
  static Duration backoff = const Duration(milliseconds: 500);

  static const _attempts = 6;
  static const _firstContactAttempts = 2;

  /// 让我们等得比这还久，就不等了，直接告诉用户。
  static const _maxWait = Duration(seconds: 60);

  static const _transient = {408, 423, 425, 429, 500, 502, 503, 504, 509};

  final Dio dio;
  bool _reached = false;
  final _random = math.Random();

  SyncNet({Set<String> allowCleartextHosts = const {}})
      : dio = guardedDio(
          BaseOptions(
            // 包括加密握手。丢两成包的链路上也够用，再长就是让人对着死网干等。
            connectTimeout: const Duration(seconds: 12),
            sendTimeout: const Duration(seconds: 30),
            receiveTimeout: const Duration(seconds: 30),
            // 状态码一律由调用方判断：404、412 在同步里都是正常结果。
            validateStatus: (_) => true,
          ),
          allowCleartextHosts,
        ) {
    if (!kIsWeb) {
      dio.httpClientAdapter = IOHttpClientAdapter(
          createHttpClient: () =>
              HttpClient()..idleTimeout = const Duration(seconds: 60));
    }
  }

  /// 传 [bytes] 字节最多等多久：按 4 KB/s 的烂网估，另加 30 秒等服务器落盘。
  static Duration transferTimeout(int bytes) =>
      Duration(seconds: 30 + bytes ~/ 4096);

  /// 发一个请求，暂时性的失败自动重来。返回的可能是任何非暂时性的状态码。
  /// [bytes] 是这次要传（或要收）的大致体积，用来定超时。
  Future<NetReply> send(
    String method,
    String url, {
    Object? data,
    int bytes = 0,
    Map<String, Object?>? headers,
    String? contentType,
    CancelToken? cancelToken,
  }) async {
    final timeout = transferTimeout(bytes);
    for (var attempt = 1;; attempt++) {
      throwIfCancelled(cancelToken);
      DioException failure;
      Duration? asked;
      try {
        final r = await dio.request<List<int>>(
          url,
          data: data,
          cancelToken: cancelToken,
          options: Options(
            method: method,
            headers: headers,
            // 一律按字节收：网关出错时回的常是一段网页，交给 dio 当 JSON 解析会
            // 直接抛类型错误，连状态码都看不到了。
            responseType: ResponseType.bytes,
            contentType: contentType,
            // 请求体可能整个躺在系统的发送缓冲里，这时算作「已发完、在等响应」，
            // 所以两个超时都要按体积放宽。
            sendTimeout: data == null ? null : timeout,
            receiveTimeout: timeout,
          ),
        );
        _reached = true;
        final reply = NetReply._(r);
        if (!_transient.contains(reply.status)) return reply;
        failure = reply.error;
        asked = _retryAfter(reply.header('retry-after'));
      } on DioException catch (e) {
        if (CancelToken.isCancel(e)) throw StateError('已取消');
        if (!_worthRetrying(e)) rethrow;
        failure = e;
      }
      if (attempt >= (_reached ? _attempts : _firstContactAttempts)) {
        throw failure;
      }
      if (asked != null && asked > _maxWait) {
        throw StateError('服务器嫌请求太频繁，要求 ${(asked.inSeconds / 60).ceil()} 分钟后再试');
      }
      final own = backoff * math.pow(2, attempt - 1).toDouble() *
          (0.5 + _random.nextDouble());
      await _pause(asked != null && asked > own ? asked : own, cancelToken);
    }
  }

  static bool _worthRetrying(DioException e) {
    switch (e.type) {
      case DioExceptionType.connectionTimeout:
      case DioExceptionType.sendTimeout:
      case DioExceptionType.receiveTimeout:
      case DioExceptionType.connectionError:
        return true;
      case DioExceptionType.unknown:
        final cause = e.error;
        return cause is SocketException ||
            cause is HttpException ||
            // 握手中途断开值得再试；证书不对再试多少次都一样。
            (cause is TlsException && !'$cause'.contains('CERTIFICATE'));
      default:
        return false;
    }
  }

  static Duration? _retryAfter(String? value) {
    if (value == null) return null;
    final seconds = int.tryParse(value.trim());
    if (seconds != null) return Duration(seconds: seconds);
    try {
      final wait = HttpDate.parse(value).difference(DateTime.now());
      return wait.isNegative ? Duration.zero : wait;
    } catch (_) {
      return null;
    }
  }

  static Future<void> _pause(Duration d, CancelToken? cancelToken) async {
    if (cancelToken == null) return Future<void>.delayed(d);
    await Future.any<void>([Future<void>.delayed(d), cancelToken.whenCancel]);
    throwIfCancelled(cancelToken);
  }
}

/// 一次请求的结果。
class NetReply {
  final Response<List<int>> _raw;
  NetReply._(this._raw);

  int get status => _raw.statusCode ?? 0;
  bool get ok => status >= 200 && status < 300;

  String? header(String name) => _raw.headers.value(name);
  List<String>? headers(String name) => _raw.headers[name];

  Uint8List get body {
    final data = _raw.data;
    return data is Uint8List ? data : Uint8List.fromList(data ?? const []);
  }

  /// 正文按 JSON 解析；不是 JSON 就返回 null。
  Object? get json {
    try {
      return jsonDecode(utf8.decode(body));
    } on FormatException {
      return null;
    }
  }

  /// 正文是 JSON 对象时的内容，否则是空表。
  Map<String, dynamic> get map {
    final j = json;
    return j is Map<String, dynamic> ? j : const {};
  }

  DioException get error => DioException.badResponse(
      statusCode: status, requestOptions: _raw.requestOptions, response: _raw);

  /// 状态码不是成功就抛出去。
  void expectOk() {
    if (!ok) throw error;
  }
}

void throwIfCancelled(CancelToken? t) {
  if (t != null && t.isCancelled) throw StateError('已取消');
}

/// [width] 路并行地处理 [items]。第一个失败会让各路不再领新活，等手头的做完再抛出。
Future<void> forEachParallel<T>(
  Iterable<T> items,
  Future<void> Function(T) fn, {
  int width = SyncNet.parallel,
  CancelToken? cancelToken,
}) async {
  final queue = items.iterator;
  Object? failure;
  StackTrace? trace;
  Future<void> worker() async {
    while (failure == null && !(cancelToken?.isCancelled ?? false)) {
      if (!queue.moveNext()) return;
      try {
        await fn(queue.current);
      } catch (e, st) {
        failure ??= e;
        trace ??= st;
      }
    }
  }

  await Future.wait([for (var i = 0; i < width; i++) worker()]);
  throwIfCancelled(cancelToken);
  if (failure != null) Error.throwWithStackTrace(failure!, trace!);
}
