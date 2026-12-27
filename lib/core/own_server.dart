import 'package:dio/dio.dart';

/// 自己架的服务器有两个，各有各的地址：网页版（`web-front/`），和组队、排行榜用的那个
/// （`backends/`）。
enum OwnServer { web, group }

/// 在自己家里的地址：本机、局域网和 Tailscale 的网段，还有 `nas`、`nas.lan` 这种只有自家
/// 路由器才认得的名字。只有这些地方可以不加密：那里一般没有证书，路上也没有外人。
bool isHomeHost(String host) {
  if (host.contains(RegExp(r'^[^.:]+$|\.(local|lan|home|internal)$'))) {
    // 一整个数也是 IP 的写法，说不好是哪里的。
    return int.tryParse(host) == null;
  }
  final ip = [for (final part in host.split('.')) int.tryParse(part) ?? -1];
  if (ip.length != 4 || ip.any((n) => n < 0 || n > 255)) return false;
  return switch (ip) {
    [10 || 127, ...] || [192, 168, ...] || [169, 254, ...] => true,
    [172, final n, ...] => n >= 16 && n < 32,
    [100, final n, ...] => n >= 64 && n < 128,
    _ => false,
  };
}

/// 把用户填的服务器地址整理成 http(s) 开头、末尾没有斜杠的网址；认不出来返回 null。
///
/// 没写 http(s) 时按 https 处理，隧道和反向代理都是；[isHomeHost] 的按 http。
Uri? serverUri(String input) {
  final typed = input.trim().replaceAll('：', ':');
  final whole = typed.contains('://');
  final uri = Uri.tryParse(whole ? typed : 'https://$typed');
  if (uri == null || uri.host.isEmpty || uri.host.contains(RegExp(r'[\s%]'))) {
    return null;
  }
  final scheme = switch (uri.scheme) {
    'https' when !whole && isHomeHost(uri.host) => 'http',
    'http' || 'ws' => 'http',
    'https' || 'wss' => 'https',
    _ => null,
  };
  if (scheme == null) return null;
  return Uri(
    scheme: scheme,
    userInfo: uri.userInfo,
    host: uri.host,
    port: uri.hasPort ? uri.port : null,
    // 有人会把完整的接口地址粘进来。
    path: uri.path.replaceFirst(RegExp(r'(/group/v\d+(/\w+)?)?/*$'), ''),
  );
}

/// [base] 那头是哪一个服务器；连不上，或者哪个都不是，返回 null。
///
/// 两个地址很容易填反，填反了只会得到一个 404，所以出错时问一声再说话。两边从第一版起就
/// 都有 `/healthz`，一个回 JSON，一个只回「ok」，不用升级服务器也认得出来。
Future<OwnServer?> whichServer(Dio dio, String base) async {
  try {
    final r = await dio
        .get<String>('$base/healthz',
            options: Options(responseType: ResponseType.plain))
        .timeout(const Duration(seconds: 6));
    final said = '${r.data}'.trim();
    if (said == 'ok') return OwnServer.group;
    if (said.startsWith(RegExp(r'\{\s*"status"'))) return OwnServer.web;
  } catch (_) {
    // 问不出来就当不认识。
  }
  return null;
}
