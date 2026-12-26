import 'package:flutter/foundation.dart';

import '../../core/prefs.dart';
import '../../ui/common/failure.dart' show describeFailure;
import 'dav_client.dart';

/// 用户自己的 WebDAV 服务器：连接配置，以及取回旧版 App 传上去的整份备份。
/// 云同步走 `WebdavSyncStorage`，与这里共用同一个 [client]。
class WebDavService {
  static const _dir = '/explore_journal';

  static const notReady = 'WebDAV 还没有配置，或者地址写得不对';

  /// null = 还没填地址或账号，或者地址写得不对。
  DavClient? client;

  /// [through] 给网页版用：浏览器的跨域限制不让它直接连别家的 WebDAV，得由发网页的那台
  /// 服务器代读，账号口令也由它填。
  void configure(AppSettings s, {Uri? through}) {
    // 清空的输入框存成空串，也算没填。
    final user = s.webdavUser ?? '', password = s.webdavPass ?? '';
    final url = Uri.tryParse(_normalizeUrl(s.webdavUrl ?? ''));
    client = url == null || url.host.isEmpty || user.isEmpty || password.isEmpty
        ? null
        : through != null
            ? DavClient.relayed(through)
            : DavClient('$url', user: user, password: password);
  }

  DavClient get _dav => client ?? (throw StateError(notReady));

  /// Tolerate the common "I typed dav.jianguoyun.com/dav/" mistake by
  /// inserting an `https://` prefix. Carefully preserves any port the user
  /// did type (e.g. `192.168.1.10:5005/webdav` becomes
  /// `https://192.168.1.10:5005/webdav`, port intact).
  ///
  /// Also handles the IP+port case where Dart's `Uri.parse` would otherwise
  /// interpret `192.168.1.10:5005` as scheme=`192.168.1.10`, port=5005
  /// (and throw because the scheme must start with a letter).
  static String _normalizeUrl(String raw) {
    var s = raw.trim();
    final lower = s.toLowerCase();
    if (lower.startsWith('http://') || lower.startsWith('https://')) {
      // Already has a scheme — pass through, but lowercase the scheme so a
      // typo like `HTTP://...` doesn't trip downstream parsers.
      final idx = s.indexOf('://');
      s = s.substring(0, idx).toLowerCase() + s.substring(idx);
      return s;
    }
    // No scheme. Default to https for public hosts, but http for raw IPs
    // and `localhost` since those are almost always plaintext WebDAV
    // (AList, dav.sh, debug servers).
    final hostPart = s.split('/').first.split(':').first;
    final isIp = RegExp(r'^\d{1,3}(\.\d{1,3}){3}$').hasMatch(hostPart);
    final isLocal = hostPart == 'localhost' || hostPart.startsWith('127.');
    final scheme = (isIp || isLocal) ? 'http' : 'https';
    return '$scheme://$s';
  }

  /// 建好目录再列一遍，证明地址、账号、读写权限都对。成败都附上拆开的地址：把 `/4918/`
  /// （文件夹）当成 `:4918/`（端口）是最常见的填错，在输入框里看不出来。
  Future<String> testConnection() async {
    final dav = _dav, u = dav.base;
    final where = '服务器 ${u.host}，端口 ${u.port}${u.hasPort ? '' : '（没填，用默认的）'}，'
        '文件夹 ${u.path.isEmpty ? '/' : u.path}';
    try {
      await dav.mkdirs(_dir);
      if (await dav.list(_dir) == null) throw StateError('这个账号没有写入权限');
    } catch (e) {
      debugPrint('[WebDav] test failed: $e');
      throw StateError('${describeFailure(e) ?? '服务器没有正常响应'}\n\n$where');
    }
    return '地址、账号、写入权限都没问题。\n\n$where';
  }

  Future<Uint8List> downloadArchive(String filename) async =>
      (await _dav.get('$_dir/$filename'))?.bytes ??
      (throw StateError('服务器上没有 $filename'));

  /// 旧版 App 传上去的整份备份，新的在前。
  Future<List<String>> listArchives() async => [
        for (final f in await _dav.list(_dir) ?? const [])
          if (f.name.startsWith('explore_journal_backup_') &&
              f.name.endsWith('.zip'))
            f.name,
      ]..sort((a, b) => b.compareTo(a));
}
