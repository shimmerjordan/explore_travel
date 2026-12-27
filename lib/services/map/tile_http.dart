import 'dart:async';
import 'dart:io';
import 'dart:typed_data' show BytesBuilder;

import 'package:dio/dio.dart';
import 'package:dio/io.dart';
import 'package:flutter/foundation.dart';

import 'tile_providers.dart' show twinHosts;
import 'tile_store.dart' show isTileImage;

/// 从网上取一张图。
///
/// **连接自己建，因为域名查询最会卡。** 查询丢了包，安卓要等三到五秒才重发，这期间再查同一个
/// 域名，也只是并进去一起等。高德的地址一分钟就过期，停一会儿再动地图就得重新查，几个子域名
/// 都卡住的话，整屏一张也下不来。所以查一个没回音就换一个查，查到的几个子域名共用
/// （[twinHosts]）；以前查到过的，先拿旧地址去连。
///
/// **共用的只是地址，每张图先走它自己的子域名。** 高德的 CDN 各个域名分开缓存，大家又都按
/// 同一个公式分子域名；换一个去要，它多半得现找，全国那几级要慢好几倍。
///
/// **迟迟没有回音的那张，才换一个子域名再要一份，谁先到用谁。** 连到香港的节点时（开着代理、
/// 人在境外）量过：没什么人看过的地方它得去源站取，十张里有一张会卡住半分多钟，屏幕上总有
/// 几格一直糊着。用同一个域名再要没用，它会并进去一起等；换一个多半半秒就到，只是也有一成会
/// 卡住，所以四个都轮得到。
class TileHttp {
  TileHttp({
    this.connect = const Duration(seconds: kIsWeb ? 15 : 6),
    this.stall = const Duration(seconds: 8),
    this.patience = const Duration(milliseconds: 250),
    this.slow = const Duration(seconds: 1),
    this.fresh = const Duration(minutes: 1),
    Future<List<InternetAddress>> Function(String host,
            {InternetAddressType type})
        lookup = InternetAddress.lookup,
  }) : _lookup = lookup;

  /// 连上服务器（含加密握手）、以及中途两次来数据之间，最多各等这么久。没有上限的话，
  /// 隧道里一条挂死的连接会一直占着下载位，占满后整张图都不再加载。
  ///
  /// 网页版的“连上”是从发出算到响应头回来，还包括在浏览器里排队，给得宽些。
  final Duration connect, stall;

  /// 查域名、连服务器，等这么久没回音就再试下一个。和系统自己逐个试地址的间隔一样。
  final Duration patience;

  /// 一张图至少等这么久，才算迟迟没有回音。
  final Duration slow;

  /// 查到的地址用这么久，过后再重新查。
  final Duration fresh;

  final Future<List<InternetAddress>> Function(String host,
      {InternetAddressType type}) _lookup;

  /// 每组子域名的地址，和正在查的，都记在第一个的名下。
  final Map<String, ({List<InternetAddress> ips, DateTime at})> _known = {};
  final Map<String, Future<List<InternetAddress>>> _asking = {};

  Dio? _dio;

  /// 等多久没有回音，就是只卡在这一张上了：平常的三倍。网络本来就慢时它跟着变长，不然每张都
  /// 多要一份，更堵。头一屏还不知道平常多快，宁可多等一会儿。
  late Duration _overdue = slow * 2;

  Dio _open() {
    final dio = Dio(BaseOptions(
      connectTimeout: connect,
      receiveTimeout: stall,
      responseType: ResponseType.stream,
      receiveDataWhenStatusError: false,
      // 浏览器不让改 User-Agent。OSM 的服务器会拒绝没有名字的客户端。
      headers: {
        if (!kIsWeb) 'User-Agent': 'flutter_map (com.explorejournal.app)',
      },
    ));
    if (!kIsWeb) {
      // 看一会儿、拖一下、再看一会儿是常事。默认闲三秒就断开，高延迟的网络上重连一次要
      // 一秒多。
      dio.httpClientAdapter = IOHttpClientAdapter(
          createHttpClient: () => HttpClient()
            ..idleTimeout = const Duration(seconds: 15)
            ..connectionFactory = _dial);
    }
    return dio;
  }

  Future<Uint8List> get(String url) async {
    final uri = Uri.parse(url), hosts = twinHosts(uri.host);
    final own = hosts.indexOf(uri.host);
    var got = false;
    Future<Uint8List> ask(String url) async {
      try {
        return await _ask(url);
      } on Exception catch (e) {
        // 这张别处已经给了，就只是这一份卡住。不然多半是换了网络、刚出隧道：闲着的那些连接
        // 也都死了，别让后面的图挨个去撞。
        if (!got &&
            (e is TimeoutException ||
                e is DioException &&
                    e.type == DioExceptionType.receiveTimeout)) {
          _dio?.close();
          _dio = null;
        }
        rethrow;
      }
    }

    final bytes = await _race([
      () => ask(url),
      for (var i = 1; i < hosts.length; i++)
        () => ask('${uri.replace(host: hosts[(own + i) % hosts.length])}'),
    ], every: () => _overdue, relay: false);
    got = true;
    return bytes;
  }

  Future<Uint8List> _ask(String url) async {
    try {
      return await _once(url);
    } on DioException catch (e) {
      if (e.type != DioExceptionType.connectionError &&
          e.type != DioExceptionType.unknown) {
        rethrow;
      }
      // 断得很干脆，常常只是服务器先一步关掉了闲着的连接，换一条马上再试。
      return _once(url);
    }
  }

  Future<Uint8List> _once(String url) async {
    final watch = Stopwatch()..start();
    final reply = await (_dio ??= _open()).get<ResponseBody>(url);
    // 每来一张往中位数挪一小步，偶尔一张特别慢的带不偏它。
    _overdue *= watch.elapsed * 3 > _overdue ? 1.1 : 1 / 1.1;
    if (_overdue < slow) _overdue = slow;
    final body = BytesBuilder(copy: false);
    // 这里要自己计时：dio 只管两次来数据之间隔多久，回了头、正文一直不来的，它会永远等。
    await for (final part in reply.data!.stream.timeout(stall)) {
      body.add(part);
    }
    final bytes = body.takeBytes();
    if (!isTileImage(bytes)) throw const FormatException('回来的不是图片');
    return bytes;
  }

  Future<ConnectionTask<Socket>> _dial(
      Uri uri, String? proxy, int? port) async {
    if (proxy != null) return Socket.startConnect(proxy, port!);
    final reaching = _reach(uri), cancelled = Completer<Socket>();
    return ConnectionTask.fromSocket(Future.any([reaching, cancelled.future]),
        () {
      reaching.then((late) => late.destroy()).ignore();
      if (!cancelled.isCompleted) {
        cancelled.completeError(const SocketException('不等了'));
      }
    });
  }

  Future<Socket> _reach(Uri uri) async {
    final host = uri.host;
    Future<Socket> open(Object to) =>
        Socket.connect(to, uri.port, timeout: connect);
    final raw = await _race([
      for (final ip in (await _whereIs(host)).take(3)) () => open(ip),
      // 都连不上，或者没查到（只有 IPv6 的）：让系统按它自己的办法连。
      () => open(host),
    ], drop: (late) => late.destroy());
    // 不管地址是查哪个域名得来的，证书都得是 [host] 的。
    return uri.isScheme('https') ? SecureSocket.secure(raw, host: host) : raw;
  }

  /// [host] 的地址，查不到就是空的。
  Future<List<InternetAddress>> _whereIs(String host) {
    final twins = twinHosts(host), known = _known[twins.first];
    if (known != null && DateTime.now().difference(known.at) < fresh) {
      return Future.value(known.ips);
    }
    // 旧地址又能用一阵子；迟到的答案回来了，照样换成新的。
    List<InternetAddress> keep(List<InternetAddress> ips) {
      _known[twins.first] = (ips: ips, at: DateTime.now());
      return ips;
    }

    // 只查 IPv4：两种都查，丢包的机会翻倍。
    Future<List<InternetAddress>> ask(String name) =>
        _lookup(name, type: InternetAddressType.IPv4).then(keep);
    // 一屏的图是一起来的，只查一次：每查一次都占着一条后台线程，占满了连磁盘也读不了。
    return _asking[twins.first] ??= _race([
      () => ask(twins.first),
      if (known != null) () async => keep(known.ips),
      for (final twin in twins.skip(1)) () => ask(twin),
    ]).onError((_, __) => const []).whenComplete(() {
      _asking.remove(twins.first);
    });
  }

  /// 依次出发：等 [every]（不写就是 [patience]）没成，下一个就出发。先成的算数，晚到的交给
  /// [drop]。
  ///
  /// 有一个失败了，[relay] 时下一个马上接上，不然后面的就不出发了。出发了的都失败才算失败。
  Future<T> _race<T>(List<Future<T> Function()> runners,
      {Duration Function()? every,
      bool relay = true,
      void Function(T late)? drop}) {
    final first = Completer<T>();
    var started = 0, failed = 0;
    Timer? next;
    void start() {
      next?.cancel();
      if (first.isCompleted || started == runners.length) return;
      runners[started++]().then((value) {
        if (first.isCompleted) return drop?.call(value);
        next?.cancel();
        first.complete(value);
      }, onError: (Object e, StackTrace st) {
        failed++;
        next?.cancel();
        if (relay && started < runners.length) return start();
        if (failed == started) first.completeError(e, st);
      });
      final waited = Stopwatch()..start();
      void look() {
        final left = (every?.call() ?? patience) - waited.elapsed;
        if (left <= Duration.zero) return start();
        // 等着的时候别的图陆续到了，该等多久会变，中途再看一眼。
        next = Timer(left < slow ? left : slow, look);
      }

      look();
    }

    start();
    return first.future;
  }
}
