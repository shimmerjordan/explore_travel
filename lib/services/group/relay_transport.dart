import 'dart:async';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:dio/dio.dart' show BaseOptions;

import '../../core/own_server.dart';
import '../security/http_guard.dart';
import 'group_session.dart';
import 'group_wire.dart';

/// 经自建服务器转发：只用一条出站的 443 连接，手机流量、车机、没有公网 IP 的地方
/// 都连得出去。
///
/// 这里只管「连着」：断了退避重连，带着游标回去，缺的由服务器补。内容和先后都是
/// [GroupSession] 的事。
class RelayTransport implements SessionTransport {
  RelayTransport(this.serverUrl, this.token,
      {this.patience = const Duration(seconds: 15)});

  final String serverUrl;
  final String? token;

  /// 消息发出去这么久没有一条回执，就换一条连接。路上连着丢几个包，TCP 重发的间隔会
  /// 越拖越长，一等就是一分钟；新连接从头算，快得多，缺的有游标和重发补上。
  final Duration patience;

  /// 前台问得勤一点，网断了四十秒内就能发现。后台要省电，但也不能再长：Cloudflare
  /// 空闲 100 秒就断，中间还可能丢一个来回。
  Duration get _heartbeat => Duration(seconds: _background ? 45 : 20);

  final _random = Random();
  HttpClient? _client;
  WebSocket? _ws;
  Completer<void>? _nap;
  Timer? _probe;
  bool _stopped = false;
  bool _background = false;
  int _fails = 0;
  DateTime _heardAt = DateTime.now();

  @override
  void start(GroupSession session) => unawaited(_run(session));

  Future<void> _run(GroupSession s) async {
    String? note;
    var patience = this.patience;
    while (!_stopped) {
      final uri = relayUri(serverUrl, '/group/v2/ws', {
        'group': s.roomId,
        'peer': s.selfId,
        if (s.since != null) 'since': s.since!,
      });
      if (uri == null) {
        s.setStatus(GroupPhase.stopped, '服务器地址不对，请检查后重新连接');
        return;
      }
      s.setStatus(GroupPhase.connecting, note);
      // 先量拨号花了多久，连上之后改量连了多久。
      final clock = Stopwatch()..start();
      var connected = false;
      try {
        final ws = _ws = await openRelaySocket(uri, token, (c) => _client = c);
        if (_stopped) {
          unawaited(ws.close());
          return;
        }
        connected = true;
        clock.reset();
        ws.pingInterval = _heartbeat;
        final link = _WsLink(ws, patience);
        try {
          await for (final data in ws) {
            if (_stopped) return;
            _heardAt = DateTime.now();
            if (data is! List<int>) continue;
            final frame = data is Uint8List ? data : Uint8List.fromList(data);
            if (isAckFrame(frame)) link.acked();
            s.receive(link, frame);
          }
        } finally {
          link.close();
        }
        if (_stopped) return;
        // 整条连接上一条都没送成，可能是网真的这么慢，下回多等一会儿。
        patience = link.gaveUp && !link.progress ? patience * 2 : this.patience;
        s.linkClosed(link);
        if (ws.closeCode == 4001) {
          s.setStatus(GroupPhase.stopped, '这个身份已在另一台设备上线');
          return;
        }
        note = '网络断开了，正在自动重连';
      } catch (e) {
        if (_stopped) return;
        final trouble = await relayTrouble(e, serverUrl);
        if (_stopped) return;
        if (trouble.fatal) {
          s.setStatus(GroupPhase.stopped, trouble.text);
          return;
        }
        // 写出地址：换过服务器的话，一眼就看得出填的还是旧的。
        final at = uri.replace(userInfo: '').authority;
        note = '${trouble.text}（$at），正在自动重试';
      }
      if (connected && clock.elapsed > const Duration(seconds: 30)) _fails = 0;
      s.setStatus(GroupPhase.connecting, note);
      // 1、2、4……60 秒，前台有人等着，封顶 15 秒；各自随机错开，服务器重启时大家不会
      // 一起涌上来。没信号时拨一次号就要白等 15 秒，算在里面，不再另外歇。
      final base = min(_background ? 60 : 15, 1 << min(_fails++, 6)) * 1000;
      var wait = base ~/ 2 + _random.nextInt(base ~/ 2 + 1);
      if (!connected) wait = max(500, wait - clock.elapsedMilliseconds);
      final nap = _nap = Completer<void>();
      final timer = Timer(Duration(milliseconds: wait),
          () => nap.isCompleted ? null : nap.complete());
      await nap.future;
      timer.cancel();
    }
  }

  @override
  void setBackground(bool background) {
    _background = background;
    _ws?.pingInterval = _heartbeat;
    if (background) return;
    _fails = 0;
    final nap = _nap;
    if (nap != null && !nap.isCompleted) nap.complete();
    // 睡过一觉的连接多半早就断了，只是没人告诉我们。先用短心跳验一下，死的几秒内
    // 就能发现，不用等满一整个心跳周期。
    final ws = _ws;
    if (ws == null || DateTime.now().difference(_heardAt) < const Duration(seconds: 10)) return;
    ws.pingInterval = const Duration(seconds: 5);
    _probe?.cancel();
    _probe = Timer(const Duration(seconds: 12), () => ws.pingInterval = _heartbeat);
  }

  @override
  Future<void> stop() async {
    _stopped = true;
    _probe?.cancel();
    final nap = _nap;
    if (nap != null && !nap.isCompleted) nap.complete();
    _client?.close(force: true);
    // 网络不通时关闭握手要等好几秒，没必要让用户陪着等。
    await _ws?.close(WebSocketStatus.goingAway).timeout(const Duration(seconds: 1), onTimeout: () {});
  }
}

class _WsLink implements GroupLink {
  _WsLink(this._ws, this._patience);
  final WebSocket _ws;
  final Duration _patience;
  int _unacked = 0;
  Timer? _late;

  /// 收到过回执；等不到回执，自己断开的。
  bool progress = false, gaveUp = false;

  @override
  void send(Uint8List frame) {
    if (_ws.readyState != WebSocket.open) return;
    _ws.add(frame);
    if (isMsgFrame(frame) && _unacked++ == 0) _wait();
  }

  void acked() {
    progress = true;
    _late?.cancel();
    if (--_unacked > 0) _wait();
  }

  void _wait() => _late = Timer(_patience, () {
        gaveUp = true;
        // 借心跳超时那条路立刻断开。正常关闭要等对面答应，它多半也听不见。
        _ws.pingInterval = Duration.zero;
      });

  void close() => _late?.cancel();
}

/// 打开一条到中继的 WebSocket。[onClient] 拿到的 client 可以强行关掉，中止还在
/// 进行的握手。「测试连接」也走这里，测到的就是真正连接时的路。
Future<WebSocket> openRelaySocket(Uri uri, String? token,
    [void Function(HttpClient)? onClient]) async {
  final client = HttpClient()..connectionTimeout = const Duration(seconds: 15);
  onClient?.call(client);
  try {
    return await WebSocket.connect(
      uri.toString(),
      headers: {
        // 请求头里放不下中文，所以编码一下；纯字母数字的口令编码前后一样。
        if (token != null && token.isNotEmpty)
          HttpHeaders.authorizationHeader: 'Bearer ${Uri.encodeComponent(token)}',
      },
      // 载荷是密文，压不动。
      compression: CompressionOptions.compressionOff,
      customClient: client,
    ).timeout(const Duration(seconds: 20));
  } finally {
    // 连上之后 socket 已经不归它管，关掉只影响没连成的。
    client.close(force: true);
  }
}

/// 连不上中继的原因，说给用户听。[fatal]：重试也没用，得改了设置再连。
Future<({String text, bool fatal})> relayTrouble(
    Object error, String serverUrl) async {
  if (error is WebSocketException) {
    // 请求到了服务器，但路上的「升级」被中间那层去掉了。
    const stripped =
        (text: '服务器在，但它前面的反向代理没有转发 WebSocket', fatal: false);
    switch (error.httpStatusCode) {
      case 401:
        return (text: '访问口令不对，请和服务器上的保持一致', fatal: true);
      case 409:
        return (text: '房间已经满了', fatal: false);
      case 426:
        return stripped;
      case 429 || 503:
        return (text: '服务器正忙', fatal: false);
      case final code && (200 || 404):
        final base = serverUri(serverUrl)!;
        final dio = guardedDio(
            BaseOptions(connectTimeout: const Duration(seconds: 5)),
            {base.host});
        final which = await whichServer(dio, '$base');
        dio.close(force: true);
        return switch (which) {
          OwnServer.web => (
              text: '这是网页版的地址，组队用的是另一个，和排行榜是同一台',
              fatal: true
            ),
          OwnServer.group when code == 200 => stripped,
          OwnServer.group => (text: '服务器版本太旧，请更新服务端镜像', fatal: false),
          null => (text: '这个地址上没有组队用的服务器', fatal: false),
        };
    }
  }
  if (error is TlsException) {
    return (text: '服务器的安全证书有问题', fatal: false);
  }
  return (text: '连不上服务器', fatal: false);
}

/// 「测试连接」：走一遍真正连接时的整条路——域名、证书、反向代理、口令。
Future<({bool ok, String text})> testRelay(String serverUrl, String? token) async {
  final uri = relayUri(serverUrl, '/group/v2/info');
  if (uri == null) {
    return (ok: false, text: '服务器地址不对，应该像 https://ej-backend.example.com');
  }
  try {
    final ws = await openRelaySocket(uri, token);
    unawaited(ws.close());
    return (ok: true, text: '服务器连得上，口令也对，可以连接了');
  } catch (e) {
    return (ok: false, text: (await relayTrouble(e, serverUrl)).text);
  }
}
