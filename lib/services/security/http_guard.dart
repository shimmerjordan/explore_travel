import 'package:dio/dio.dart';
import 'package:flutter/foundation.dart' show kIsWeb;

import '../../core/own_server.dart' show isHomeHost;

/// Why [HttpGuardInterceptor] rejected a request, as a TYPE rather than a bare
/// string.
///
/// The guard's diagnostic used to travel only as `DioException.error`'s
/// stringified form, which left callers with two bad options: show the English
/// sentence to the user, or pattern-match on its wording. Neither survived
/// contact with a Chinese UI, so the reason is a class now — callers switch on
/// the type and phrase it themselves, while [toString] keeps the original
/// developer-facing wording for logs.
class CleartextRefusedError {
  /// The public host the request was aimed at.
  final String host;
  const CleartextRefusedError(this.host);

  @override
  String toString() => 'Refused: cleartext HTTP to public host "$host". '
      'Use https:// or point at a private LAN address.';
}

/// Dio interceptor that **refuses cleartext HTTP to non-private hosts**.
///
/// Android's `network_security_config.xml` can't whitelist IP ranges,
/// so we keep cleartext globally permitted at the manifest level (the
/// user might plug in any LAN IP for WebDAV) and enforce the policy
/// here at request time:
///
///   ✓ `https://api.openai.com`        — fine
///   ✓ `http://192.168.1.50:5005`      — fine, RFC1918
///   ✓ `http://10.42.0.1`              — fine, RFC1918
///   ✓ `http://172.22.0.0/12`          — fine, RFC1918
///   ✓ `http://100.64.0.0/10`          — fine, Tailscale CGNAT
///   ✓ `http://localhost`              — fine
///   ✗ `http://api.example.com`        — REFUSED (would leak in plain text)
///
/// Why we don't just hard-fail on every cleartext request: WebDAV /
/// image hosts on a user's home LAN are legitimately HTTP-only and
/// asking everyone to provision TLS on their NAS is unrealistic.
///
/// Add this interceptor to every `Dio` instance the app uses for
/// outbound traffic. It's idempotent and side-effect-free.
class HttpGuardInterceptor extends Interceptor {
  /// Hosts explicitly allowed to speak cleartext despite being public.
  /// Reserved for servers the user typed in themselves that have no HTTPS
  /// endpoint (WebDAV on a NAS) — the caller opts in per client, visibly,
  /// instead of the policy silently not applying at all.
  final Set<String> allowCleartextHosts;

  const HttpGuardInterceptor({this.allowCleartextHosts = const {}});

  @override
  void onRequest(
      RequestOptions options, RequestInterceptorHandler handler) {
    final uri = options.uri;
    if (uri.scheme == 'http' &&
        !isHomeHost(uri.host) &&
        !allowCleartextHosts.contains(uri.host)) {
      handler.reject(
        DioException(
          requestOptions: options,
          type: DioExceptionType.badResponse,
          error: CleartextRefusedError(uri.host),
        ),
        true,
      );
      return;
    }
    handler.next(options);
  }
}

/// The one way this app constructs a [Dio]. Every outbound client goes
/// through here so [HttpGuardInterceptor] is actually installed — the guard
/// existed for months while all 16 call sites built bare `Dio()` instances,
/// which left the cleartext policy entirely unenforced.
///
/// 不带 [options] 的默认 15 秒连不上就放弃，否则断网时请求会永远挂着。网页端不能设：
/// 浏览器那边同一个数字管的是整个请求，慢一点的下载会被拦腰掐断。
Dio guardedDio([BaseOptions? options, Set<String>? allowCleartextHosts]) =>
    Dio(options ??
        (kIsWeb
            ? null
            : BaseOptions(connectTimeout: const Duration(seconds: 15))))
      ..interceptors.add(HttpGuardInterceptor(
          allowCleartextHosts: allowCleartextHosts ?? const {}));
