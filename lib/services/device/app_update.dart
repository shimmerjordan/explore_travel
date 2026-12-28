import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:crypto/crypto.dart' show sha256;
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:path_provider/path_provider.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../../core/own_server.dart';

/// 应用内更新：看一份小清单，下载安装包，核对过再交给系统安装器。清单的格式和它放在哪里，
/// 写在 docs/car.md 的「更新清单」一节；发版时由 scripts/update-manifest.py 生成。
///
/// 只在用户点「检查更新」和 [AppUpdater.checkAuto] 时联网，请求里没有任何设备信息。

/// 清单在自己的服务器上的位置。
const kUpdatePath = 'app/latest.json';

/// GitHub 的 `/releases/latest` 不认预发布，走列表接口：pre 号升了、版本号没升也看得到。
final _github = Uri.parse('https://api.github.com/repos/shimmerjordan'
    '/explore_travel/releases?per_page=5');

class AppPackage {
  const AppPackage(this.abis, this.url, this.size, this.sha256);
  final List<String> abis;
  final Uri url;
  final int size;
  final String sha256;
}

class AppRelease {
  const AppRelease(this.version, this.build, this.minSdk, this.notes, this.packages);
  final String version;

  /// 只比这个数，它就是安卓的 versionCode：系统也是拿它判断新旧的。
  final int build;
  final int minSdk;
  final String notes;
  final List<AppPackage> packages;

  /// [from] 是清单自己的地址，安装包写的是相对它的位置。不是清单（很多服务器找不到文件时会
  /// 回一张网页）抛 [FormatException]。
  factory AppRelease.parse(String body, Uri from) {
    final m = jsonDecode(body);
    if (m is! Map || m['format'] is! int) throw const FormatException('no format');
    if (m['format'] != 1) throw StateError('新版本换了更新方式，这一次要手动下载安装');
    Never bad(String what) => throw FormatException('bad $what');
    final packages = <AppPackage>[];
    for (final p in m['packages'] is List ? m['packages'] as List : bad('packages')) {
      if (p is! Map) bad('package');
      final size = p['size'], sum = p['sha256'], abis = p['abis'], url = p['url'];
      if (size is! int || size <= 0 || size > 1 << 30) bad('size');
      if (sum is! String || !RegExp(r'^[0-9a-f]{64}$').hasMatch(sum)) bad('sha256');
      if (abis is! List || url is! String) bad('package');
      final at = from.resolve(url);
      if (at.scheme != 'http' && at.scheme != 'https') bad('url');
      packages.add(AppPackage([for (final a in abis) '$a'], at, size, sum));
    }
    final version = m['version'], build = m['build'];
    if (version is! String || build is! int) bad('version');
    return AppRelease(version, build, m['minSdk'] is int ? m['minSdk'] as int : 0,
        m['notes'] is String ? (m['notes'] as String).trim() : '', packages);
  }

  /// 给这台设备用的安装包：照它自己排的处理器顺序挑，同样能用的取小的。
  AppPackage? packageFor(List<String> abis) {
    for (final abi in abis) {
      final fit = [for (final p in packages) if (p.abis.contains(abi)) p]
        ..sort((a, b) => a.size.compareTo(b.size));
      if (fit.isNotEmpty) return fit.first;
    }
    return null;
  }
}

/// 手机上装着的那个版本，[app] 是它自己报的情况（字段见 AppUpdate.kt）。
AppRelease releaseFromPhone(Map<String, dynamic> app) => AppRelease(
        app['version'] as String, app['build'] as int, app['minSdk'] as int, '', [
      AppPackage([for (final a in app['abis'] as List) '$a'], Uri(),
          app['size'] as int, 'from-phone-${app['build']}'.padRight(64, '0')),
    ]);

/// 从用户填的服务器地址得到清单地址。没填返回 null。
///
/// 安装包的真假靠清单里的指纹，清单的真假只能靠 https（仓库里那把签名钥匙是公开的，签名对
/// 不能说明是我们发的）。不加密的 http 只有在自家局域网里才信得过。
Uri? updateUrlFor(String? server) {
  final base = serverUri(server ?? '');
  if (base == null) return null;
  if (_exposed(base)) throw StateError('地址$_inTheClear');
  return Uri.parse('$base/').resolve(kUpdatePath);
}

const _inTheClear = '是不加密的 http，又不在局域网里，不从那里更新';

/// 不加密地走公网，路上谁都能改。
bool _exposed(Uri u) => u.scheme == 'http' && !isHomeHost(u.host);

/// 断了以后等多久再接着下。
const _waits = [
  Duration(seconds: 1),
  Duration(seconds: 3),
  Duration(seconds: 8),
  Duration(seconds: 15),
  Duration(seconds: 30),
];

/// 把 [p] 接着 [part] 里已有的往下拿，拿全为止。每次连接之前先过 [mayGo]，它抛什么就因为
/// 什么停下；正等着重试时 [stop] 完成了就不等了，马上再过一次。
///
/// 断了就等一会儿接着拿；连着 [waits] 那么多次一个字节都没拿到才放弃。服务器上的文件换过了
/// （ETag 对不上）它会从头发，这边也从头收。
Future<void> fetchPackage(
  AppPackage p,
  File part, {
  required HttpClient client,
  required void Function(int received) onBytes,
  required Future<void> Function() mayGo,
  required Future<void> stop,
  List<Duration> waits = _waits,
  Duration patience = const Duration(seconds: 30),
}) async {
  final tag = File('${part.path}.etag');
  var have = await part.exists() ? await part.length() : 0;
  if (have > p.size) have = 0;
  var stuck = 0;
  while (have < p.size) {
    await mayGo();
    final before = have;
    try {
      final req = await client.getUrl(p.url).timeout(patience);
      // 有的服务器会顺手压缩一遍，压过的内容没法从中间接着下。
      req.headers.set(HttpHeaders.acceptEncodingHeader, 'identity');
      if (have > 0) {
        req.headers.set(HttpHeaders.rangeHeader, 'bytes=$have-');
        if (await tag.exists()) {
          req.headers.set(HttpHeaders.ifRangeHeader, await tag.readAsString());
        }
      }
      final res = await req.close().timeout(patience);
      final resumed = res.statusCode == HttpStatus.partialContent &&
          (res.headers.value(HttpHeaders.contentRangeHeader) ?? '')
              .startsWith('bytes $have-');
      if (!resumed && res.statusCode != HttpStatus.ok) {
        if (res.statusCode == HttpStatus.notFound) {
          throw StateError('服务器上没有这个安装包了，重新检查一次更新');
        }
        // 说不清从哪儿接，下一次从头来。
        if (res.statusCode == HttpStatus.requestedRangeNotSatisfiable ||
            res.statusCode == HttpStatus.partialContent) {
          have = 0;
        }
        throw HttpException('HTTP ${res.statusCode}');
      }
      if (!resumed) have = 0;
      // 弱标签（W/ 开头）保证不了逐字节相同，不能用来接着下。
      final etag = res.headers.value(HttpHeaders.etagHeader);
      if (etag != null && !etag.startsWith('W/')) {
        await tag.writeAsString(etag);
      } else if (await tag.exists()) {
        await tag.delete();
      }
      final out =
          await part.open(mode: resumed ? FileMode.append : FileMode.write);
      try {
        await for (final chunk in res.timeout(patience)) {
          await out.writeFrom(chunk);
          have += chunk.length;
          if (have > p.size) throw StateError('服务器上的安装包和清单对不上');
          onBytes(have);
        }
      } finally {
        // 真写到盘上再说有了：车机说断电就断电。
        await out.flush();
        await out.close();
      }
      // 没拿全却好好地结束了，也算断了一次。
      if (have < p.size) throw const HttpException('short body');
    } on FileSystemException {
      rethrow;
    } catch (e) {
      if (e is! IOException && e is! TimeoutException) rethrow;
      stuck = have > before ? 0 : stuck + 1;
      if (stuck > waits.length) rethrow;
      await Future.any(
          [Future<void>.delayed(waits[max(0, stuck - 1)]), stop]);
    }
  }
}

Future<String> _digest(String path) async =>
    '${await sha256.bind(File(path).openRead()).first}';

/// 装之前先自己看一遍，免得系统只回一句「应用未安装」。能装返回 null。[me]、[apk] 是原生
/// 报的两边情况，字段见 AppUpdate.kt；[size] 是安装包的大小。
String? whyNotInstall(Map<String, dynamic> me, Map<String, dynamic>? apk,
    {required int sdk, required int size}) {
  if (apk == null) return '安装包打不开，重新下载一次';
  if (apk['package'] != me['package']) return '这不是 Explore Journal 的安装包';
  if (apk['signer'] != me['signer']) {
    return '这个安装包的签名和现在装着的不一样，系统不允许直接覆盖。'
        '要换只能先卸载，而卸载会清空这台设备上的全部记录，先同步一次再说';
  }
  if ((apk['build'] as int) < (me['build'] as int)) {
    return '安装包比现在装着的还旧，系统不允许装回去';
  }
  if ((apk['minSdk'] as int) > sdk) return '新版本要更高的安卓系统，这台设备装不了';
  return _noRoom(me, size * 2);
}

/// 系统装的时候要再存一份安装包，还要解出里面的库，差一点都装不上。
String? _noRoom(Map<String, dynamic> me, int bytes) {
  final short = bytes + (50 << 20) - (me['free'] as int);
  return short <= 0
      ? null
      : '空间不够，还差 ${(short / (1 << 20)).ceil()} MB。到「设置 → 存储空间」清一清再来';
}

/// 系统安装器交回来的失败代码（PackageManager.INSTALL_FAILED_*）。
String installFailure(int code) => switch (code) {
      -4 => '空间不够，系统没装上',
      -7 || -104 => '签名和现在装着的不一样，系统没装上',
      -12 => '新版本要更高的安卓系统，这台设备装不了',
      -25 => '安装包比现在装着的还旧，系统没装上',
      -111 => '系统设置里禁止安装应用，没装上',
      _ => '系统没有让装（代码 $code）。车机上可以照文档用电脑装',
    };

enum UpdateStep { none, checking, latest, available, downloading, verifying, ready }

class UpdateState {
  const UpdateState(this.step,
      {this.release, this.package, this.received = 0, this.error});
  final UpdateStep step;
  final AppRelease? release;
  final AppPackage? package;
  final int received;

  /// 上一次没做成的原因，交给 `describeFailure` 说成人话。
  final Object? error;

  bool get hasNew => package != null;
  bool get busy =>
      step == UpdateStep.checking ||
      step == UpdateStep.downloading ||
      step == UpdateStep.verifying;

  UpdateState to(UpdateStep step, {int? received, Object? error}) => UpdateState(
      step,
      release: release,
      package: package,
      received: received ?? this.received,
      error: error);
}

/// 停在这里等用户：自己点了暂停，或者网络换成了流量。
class _Paused implements Exception {
  const _Paused(this.why);
  final String? why;
}

class AppUpdater extends StateNotifier<UpdateState> {
  AppUpdater(
      {required this.server,
      required this.abis,
      required this.sdk,
      Future<Directory> Function()? dir,
      Uri? github,
      this.waits = _waits})
      : _dir = dir ??
            (() async => Directory('${(await getTemporaryDirectory()).path}/update')),
        _githubUrl = github ?? _github,
        super(const UpdateState(UpdateStep.none)) {
    ready = _restore();
  }

  static const kDaily = 'update.daily';
  static const kSkip = 'update.skip';
  static const _kCheckedAt = 'update.checked_at';

  /// 从后台回来时，离上次检查超过这么久才再查一次；冷启动每次都查。
  static const _againAfter = Duration(hours: 6);
  static const _native = MethodChannel('explorejournal/update');

  /// 用户自己的服务器地址，每次现读。
  final String? Function() server;
  final List<String> abis;
  final int sdk;
  final Uri _githubUrl;
  final Future<Directory> Function() _dir;
  final List<Duration> waits;

  /// 上次下到一半的、下好没装的都认出来了；已经装上的清掉了。
  late final Future<void> ready;

  /// 上一次装好更新到了哪一版，[ready] 完成后可读，开屏报一次。
  String? justUpdated;

  HttpClient? _client;
  var _stop = Completer<void>();
  bool _onMetered = false;

  Future<Map<String, dynamic>> self() async =>
      (await _native.invokeMapMethod<String, dynamic>('self'))!;

  Future<File> _file(String ext) async =>
      File('${(await _dir()).path}/${state.package!.sha256.substring(0, 16)}.$ext');

  Future<void> _restore() async {
    try {
      final dir = await _dir();
      final note = File('${dir.path}/release.json');
      // 从手机拿来的安装包没有清单，认不出装没装过，不留。
      if (!await note.exists()) return await _clear();
      final m = jsonDecode(await note.readAsString()) as Map<String, dynamic>;
      final release =
          AppRelease.parse(m['body'] as String, Uri.parse(m['from'] as String));
      if (release.build <= ((await self())['build'] as int)) {
        // 下载过的那一版现在正跑着：上次装上了。
        justUpdated = release.version;
        return await _clear();
      }
      await _offer(release);
    } catch (e) {
      // 缓存目录被系统清过、清单写到一半断电：当作没查过。
      debugPrint('[Update] restore: $e');
    }
  }

  /// 有新版本可装。之前下了多少接着算。
  Future<void> _offer(AppRelease release) async {
    final p = release.packageFor(abis);
    if (p == null) throw StateError('新版本 ${release.version} 没有给这台设备用的安装包');
    if (release.minSdk > sdk) {
      throw StateError('新版本 ${release.version} 要更高的安卓系统，这台设备装不了');
    }
    state = UpdateState(UpdateStep.available, release: release, package: p);
    final part = await _file('part');
    if (await (await _file('apk')).exists()) {
      state = state.to(UpdateStep.ready, received: p.size);
    } else if (await part.exists()) {
      state = state.to(UpdateStep.available, received: await part.length());
    }
  }

  Future<void> check() => _check(quiet: false);

  /// 打开应用时自动检查：冷启动（[resumed] 为 false）每次都查一次；从后台回来时
  /// 离上次查过至少 [_againAfter] 才再查。只看不下载，没查成也不声张。
  Future<void> checkAuto({bool resumed = false}) async {
    try {
      final p = await SharedPreferences.getInstance();
      if (!(p.getBool(kDaily) ?? true)) return;
      final now = DateTime.now().millisecondsSinceEpoch;
      if (resumed &&
          now - (p.getInt(_kCheckedAt) ?? 0) < _againAfter.inMilliseconds) {
        return;
      }
      if ((await self())['online'] != true) return;
      await p.setInt(_kCheckedAt, now);
      await _check(quiet: true);
    } catch (e) {
      debugPrint('[Update] auto: $e');
    }
  }

  /// 「忽略此版本」：这一版不再在开屏时提示。按版本号加 build 号记，
  /// 哪一个变了都重新提示；更新页上仍然可以手动更新。
  Future<void> skipVersion() async {
    final r = state.release;
    if (r == null) return;
    final p = await SharedPreferences.getInstance();
    await p.setString(kSkip, '${r.version}(${r.build})');
  }

  /// 现在这个新版本是不是被点过「忽略此版本」。
  Future<bool> isSkipped() async {
    final r = state.release;
    if (r == null) return false;
    final p = await SharedPreferences.getInstance();
    return p.getString(kSkip) == '${r.version}(${r.build})';
  }

  Future<void> _check({required bool quiet}) async {
    await ready;
    if (state.busy) return;
    final before = state;
    state = before.to(UpdateStep.checking);
    try {
      final (release, body, from) = await _find();
      if (release.build <= ((await self())['build'] as int)) {
        await _clear();
        state = const UpdateState(UpdateStep.latest);
        return;
      }
      await _offer(release);
      final dir = await _dir()
        ..createSync(recursive: true);
      // 换了一版，旧的那份下到哪儿都没用了。
      final keep = state.package!.sha256.substring(0, 16);
      for (final f in dir.listSync()) {
        if (!f.path.split('/').last.startsWith(keep)) f.deleteSync(recursive: true);
      }
      await File('${dir.path}/release.json')
          .writeAsString(jsonEncode({'from': '$from', 'body': body}), flush: true);
    } catch (e) {
      debugPrint('[Update] check: $e');
      state = quiet ? before : before.to(before.step, error: e);
    }
  }

  /// 先问自己的服务器，国内连它比连 GitHub 稳；它没有再问 GitHub。
  Future<(AppRelease, String, Uri)> _find() async {
    final client = HttpClient()..connectionTimeout = const Duration(seconds: 10);
    Object? mine;
    try {
      Uri? own;
      try {
        own = updateUrlFor(server());
        if (own != null) return await _read(client, own);
      } catch (e) {
        debugPrint('[Update] $own: $e');
        mine = e;
      }
      try {
        return await _readGithub(client, _githubUrl);
      } catch (e) {
        debugPrint('[Update] github: $e');
        if (e is StateError) rethrow;
        throw StateError(switch (mine) {
          null => 'GitHub 连不上。在国内建议用自己的服务器：到「同步与备份 → 网页版服务器」里登录，'
              '或者和手机同步一次设置',
          StateError(:final message) => '自己的服务器：$message；GitHub 也连不上',
          FormatException() => '自己的服务器上还没有放安装包，GitHub 也连不上',
          _ => '自己的服务器和 GitHub 都连不上，看看网络',
        });
      }
    } finally {
      client.close(force: true);
    }
  }

  Future<String> _get(HttpClient client, Uri url) async {
    final res = await (await client.getUrl(url)).close();
    if (res.redirects.any((r) => _exposed(r.location))) {
      throw StateError('清单转去的地址$_inTheClear');
    }
    if (res.statusCode == HttpStatus.notFound) {
      throw const FormatException('not found');
    }
    if (res.statusCode != HttpStatus.ok) {
      throw HttpException('HTTP ${res.statusCode}');
    }
    final body = BytesBuilder();
    await for (final chunk in res) {
      body.add(chunk);
      if (body.length > 256 << 10) throw const FormatException('too long');
    }
    return utf8.decode(body.takeBytes());
  }

  Future<(AppRelease, String, Uri)> _read(HttpClient client, Uri url) async {
    final body =
        await _get(client, url).timeout(const Duration(seconds: 20));
    return (AppRelease.parse(body, url), body, url);
  }

  /// GitHub 那头回的是发布列表（含预发布），取最新一条不是草稿的挂着的 latest.json；
  /// 比 build 号，所以版本号没变、只是重新打包过也认得出来。
  /// 地址上也可以直接放一份清单（自建镜像），那就照用。
  Future<(AppRelease, String, Uri)> _readGithub(
      HttpClient client, Uri url) async {
    final list =
        await _get(client, url).timeout(const Duration(seconds: 20));
    final m = jsonDecode(list);
    if (m is! List) return (AppRelease.parse(list, url), list, url);
    for (final r in m) {
      if (r is! Map || r['draft'] == true || r['assets'] is! List) continue;
      for (final a in r['assets'] as List) {
        if (a is! Map ||
            a['name'] != 'latest.json' ||
            a['browser_download_url'] is! String) {
          continue;
        }
        final at = Uri.parse(a['browser_download_url'] as String);
        if ((at.scheme != 'http' && at.scheme != 'https') || _exposed(at)) {
          continue;
        }
        return await _read(client, at);
      }
    }
    throw const FormatException('no latest.json in recent releases');
  }

  /// 开始或接着下。正在用流量时先问过用户，再带着 [onMetered] 进来。
  Future<void> download({bool onMetered = false}) async {
    if (state.busy || state.step != UpdateStep.available) return;
    final p = state.package!;
    _stop = Completer();
    _onMetered = onMetered;
    state = state.to(UpdateStep.downloading);
    final client = _client = HttpClient()
      ..connectionTimeout = const Duration(seconds: 15);
    try {
      final me = await self();
      if (_noRoom(me, p.size * 3 - state.received) case final why?) {
        throw StateError(why);
      }
      (await _dir()).createSync(recursive: true);
      final part = await _file('part');
      var shown = state.received;
      await fetchPackage(p, part,
          client: client,
          waits: waits,
          mayGo: _mayGo,
          stop: _stop.future,
          onBytes: (n) {
            // 一秒能来上百块，界面用不着每块都动。
            if ((n - shown).abs() < 256 << 10 && n < p.size) return;
            shown = n;
            if (mounted) state = state.to(UpdateStep.downloading, received: n);
          });
      if (!mounted) return;
      state = state.to(UpdateStep.verifying, received: p.size);
      if (await compute(_digest, part.path) != p.sha256) {
        await part.delete();
        state = state.to(UpdateStep.available, received: 0);
        throw StateError('下载的内容和清单对不上，已经删掉，再下一次');
      }
      await part.rename((await _file('apk')).path);
      state = state.to(UpdateStep.ready);
    } catch (e) {
      debugPrint('[Update] download: $e');
      if (!mounted) return;
      final part = await _file('part');
      final have = await part.exists() ? await part.length() : 0;
      state = state.to(UpdateStep.available,
          received: have,
          error: switch (e) {
            _Paused(why: null) => null,
            _Paused(:final why?) => StateError(why),
            _ => e,
          });
    } finally {
      client.close(force: true);
      _client = null;
    }
  }

  Future<void> _mayGo() async {
    if (_stop.isCompleted) throw const _Paused(null);
    if (!_onMetered && (await self())['metered'] == true) {
      throw const _Paused('网络换成流量了，先停下。点「继续下载」接着用流量下');
    }
  }

  void pause() {
    if (!_stop.isCompleted) _stop.complete();
    _client?.close(force: true);
  }

  /// 从手机直接拿来的安装包（见 [releaseFromPhone]），省得再下载。[fill] 负责把内容写进
  /// 给它的文件，空间不够时一开始就抛。真假不用再核对：一路上每一块都验过，装之前还要比签名。
  Future<void> adopt(AppRelease release, Future<void> Function(File) fill) async {
    await ready;
    if (state.busy) return;
    final size = release.packages.single.size;
    if (_noRoom(await self(), size * 3) case final why?) throw StateError(why);
    await _clear();
    state = UpdateState(UpdateStep.downloading,
        release: release, package: release.packages.single);
    try {
      (await _dir()).createSync(recursive: true);
      final part = await _file('part');
      await fill(part);
      await part.rename((await _file('apk')).path);
      state = state.to(UpdateStep.ready, received: size);
    } catch (e) {
      debugPrint('[Update] adopt: $e');
      await _clear();
      state = UpdateState(UpdateStep.none,
          error: StateError('安装包没有收完，在发它来的手机上再发一次'));
    }
  }

  void received(int bytes) =>
      state = state.to(UpdateStep.downloading, received: bytes);

  /// 打开系统的「允许安装未知应用」。返回现在让不让装；这台设备没有那一页时当作让，
  /// 由安装器自己去问。
  Future<bool> askPermission() async =>
      await _native.invokeMethod<Object?>('allow') != false;

  /// 交给系统安装器。装上了这个进程就没了，所以能走到返回的都是没装成。
  Future<void> install() async {
    if (state.step != UpdateStep.ready) return;
    final apk = await _file('apk');
    try {
      final why = whyNotInstall(await self(),
          await _native.invokeMapMethod<String, dynamic>('inspect', apk.path),
          sdk: sdk,
          size: await apk.length());
      if (why != null) throw StateError(why);
      final code = await _native.invokeMethod<Object?>('install', apk.path);
      if (!mounted) return;
      state = state.to(UpdateStep.ready,
          error: switch (code) {
            final int c => StateError(installFailure(c)),
            'missing' => StateError('这台设备没有系统安装器，照文档用电脑装'),
            _ => null,
          });
    } catch (e) {
      if (mounted) state = state.to(UpdateStep.ready, error: e);
    }
  }

  /// 不要了：删掉下载的东西，回到没查过的样子。
  Future<void> discard() async {
    if (state.busy) return;
    await _clear();
    state = const UpdateState(UpdateStep.none);
  }

  Future<void> _clear() async {
    final dir = await _dir();
    if (await dir.exists()) await dir.delete(recursive: true);
  }

  @override
  void dispose() {
    pause();
    super.dispose();
  }
}
