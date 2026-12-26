import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;

import 'package:dio/dio.dart';
import 'package:drift/drift.dart' show Value;
import 'package:flutter/foundation.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../../core/journal_content.dart';
import '../../core/prefs.dart';
import '../../data/db/database.dart';
import '../../ui/common/failure.dart' show describeFailure;
import '../geo/country_lookup.dart';
import '../geo/geocoding_service.dart';
import '../media/journal_media_store.dart';
import '../media/photo_shrink.dart';
import 'imghost_service.dart';

/// 一张照片的上传进度，按本机路径登记。存在偏好里，传到一半被杀进程也接得上。
class UploadRecord {
  const UploadRecord({
    required this.localPath,
    required this.journalUuid,
    this.status = 'pending',
    this.remoteUrl,
    this.deleteToken,
    this.error,
    required this.updatedAt,
  });

  factory UploadRecord.fromJson(Map<String, dynamic> j) => UploadRecord(
        localPath: '${j['localPath']}',
        journalUuid: j['journalUuid']?.toString() ?? '',
        status: j['status']?.toString() ?? 'pending',
        remoteUrl: j['remoteUrl']?.toString(),
        deleteToken: j['deleteToken']?.toString(),
        error: j['error']?.toString(),
        updatedAt: DateTime.tryParse('${j['updatedAt']}') ?? DateTime.now(),
      );

  final String localPath;

  /// 为哪篇手账传的。早先按本机编号登记的旧记录没有，那种只看手账里实际用没用这张图。
  final String journalUuid;

  /// `pending` 等着传；`done` 传好了；`failed` 试过，换个时间再试也不会成。
  final String status;
  final String? remoteUrl;

  /// 图床给的删除凭据。
  final String? deleteToken;

  /// 没传上去的原因，直接给人看。
  final String? error;
  final DateTime updatedAt;

  bool get isDone => status == 'done' && remoteUrl != null;

  /// 换个状态重新登记。传过的那份地址带着：重新传好之后要把它删掉。
  UploadRecord to(String status, {String? journalUuid, String? error}) =>
      UploadRecord(
        localPath: localPath,
        journalUuid: journalUuid ?? this.journalUuid,
        status: status,
        remoteUrl: remoteUrl,
        deleteToken: deleteToken,
        error: error,
        updatedAt: DateTime.now(),
      );

  Map<String, dynamic> toJson() => {
        'localPath': localPath,
        'journalUuid': journalUuid,
        'status': status,
        'remoteUrl': remoteUrl,
        'deleteToken': deleteToken,
        'error': error,
        'updatedAt': updatedAt.toIso8601String(),
      };
}

/// 手账照片往图床上传、从图床删除，都排在这一个队列里。
///
/// * 连不上、超时、服务器忙：留在队里，隔一阵自己再试；回到前台也会再试。只有要人处理的
///   （没权限、仓库不存在、照片打不开）才记成失败。
/// * 传好一张就把手账里的本机路径换成网址。本机原图不删：再看时直接用它，不必下载。
/// * 删手账不等图床：要删的图先记下来，后台慢慢删。
class UploadQueue {
  UploadQueue(
    this._db,
    this._settings, {
    this.geocoding,
    this.onJournalChanged,
    this.backendFor = backendFromSettings,
    this.shrink = shrinkPhoto,
    this.retryAfter = const Duration(seconds: 30),
  });

  static const _recordsKey = 'img_host_uploads_v1';
  static const _deletesKey = 'img_host_deletes_v1';

  final AppDb _db;
  AppSettings _settings;
  final GeocodingService? geocoding;

  /// 手账里的本机路径换成了网址：界面手里的那一行已经旧了，要重新读。
  final VoidCallback? onJournalChanged;
  final ImgHostBackend Function(AppSettings, {String level}) backendFor;
  final Future<({Uint8List bytes, String ext})> Function(File) shrink;
  final Duration retryAfter;

  /// 登记表或「正在传」有变化就加一，界面靠它刷新。
  final revision = ValueNotifier<int>(0);

  /// 这会儿传不了的原因，过一阵会自己再试；没有这回事就是 null。
  String? get trouble => _trouble;
  String? _trouble;

  bool get isEnabled => _settings.imgHostKind != 'none';
  bool get isUploading => _uploading;

  void updateSettings(AppSettings s) => _settings = s;

  void dispose() => _retry?.cancel();

  // ─── 登记表 ───

  Map<String, UploadRecord> _records = {};
  String? _raw;

  /// 备份导入会直接改写偏好，所以每次都对一下原文；没变就用解析好的那份。
  Future<Map<String, UploadRecord>> _load() async {
    final raw = (await SharedPreferences.getInstance()).getString(_recordsKey);
    if (raw != _raw) {
      _raw = raw;
      try {
        _records = {
          for (final MapEntry(:key, :value)
              in (jsonDecode(raw ?? '{}') as Map<String, dynamic>).entries)
            if (value is Map<String, dynamic>) key: UploadRecord.fromJson(value),
        };
      } catch (e) {
        debugPrint('[UploadQueue] 登记表读不出来，从头记：$e');
        _records = {};
      }
    }
    return _records;
  }

  Future<void> _save() async {
    final raw = jsonEncode(_records.map((k, r) => MapEntry(k, r.toJson())));
    _raw = raw;
    await (await SharedPreferences.getInstance()).setString(_recordsKey, raw);
    revision.value++;
  }

  Future<void> _put(UploadRecord r) async {
    (await _load())[r.localPath] = r;
    await _save();
  }

  /// 全部记录，新的在前。
  Future<List<UploadRecord>> records() async => (await _load()).values.toList()
    ..sort((a, b) => b.updatedAt.compareTo(a.updatedAt));

  /// 手账里还没传上去的照片，[record] 为空表示没排过队（比如写的时候还没开图床）。原图不在
  /// 这台设备上的不算，这里也传不了。[entry] 给了就只看那一篇。
  Future<List<({JournalEntry entry, String src, UploadRecord? record})>> unsent(
      [JournalEntry? entry]) async {
    final records = await _load();
    return [
      for (final e
          in entry == null ? await _db.journalWithLocalImages() : [entry])
        for (final src in journalImages(e.mediaPaths, e.richContent))
          if (!isRemoteImage(src) && await JournalMediaStore.find(src) != null)
            (entry: e, src: src, record: records[src]),
    ];
  }

  /// 图床上的 [url] 在本机还留着的原图。
  Future<String?> localCopyOf(String url) async {
    for (final r in (await _load()).values) {
      if (r.remoteUrl == url) return JournalMediaStore.find(r.localPath);
    }
    return null;
  }

  // ─── 对外的动作 ───

  /// 保存手账之后调用：里面还在本机的照片排队。[now] 表示用户点了「上传」，不管自动上传
  /// 开没开都立刻传，失败过的也重来。
  Future<void> enqueue(JournalEntry entry, {bool now = false}) async {
    if (!isEnabled) return;
    await _enlist([entry], again: now);
    unawaited(_drain(upload: now || _settings.autoUploadImages));
  }

  /// 本机的照片全部立刻传：失败过的重来，开图床之前写的手账也算上。
  Future<void> uploadAll() async {
    if (!isEnabled) return;
    await _enlist(await _db.journalWithLocalImages(), again: true);
    await _drain();
  }

  Future<void> _enlist(List<JournalEntry> entries, {required bool again}) async {
    final records = await _load();
    var added = false;
    for (final e in entries) {
      for (final src in journalImages(e.mediaPaths, e.richContent)) {
        if (isRemoteImage(src)) continue;
        final r = records[src];
        if (r != null &&
            (r.status == 'pending' ||
                r.status == 'failed' && !again ||
                r.isDone && await _stillUp(r))) {
          continue;
        }
        if (await JournalMediaStore.find(src) == null) continue;
        records[src] = r != null && !r.isDone
            ? r.to('pending', journalUuid: e.uuid)
            : UploadRecord(
                localPath: src, journalUuid: e.uuid, updatedAt: DateTime.now());
        added = true;
      }
    }
    if (added) await _save();
  }

  /// 打开应用或回到前台：接着做上次没做完的。
  Future<void> resume() => _drain(upload: _settings.autoUploadImages);

  /// 手账不再用这些图了。本机的文件先不删，从现在起再留几天（见存储清理）：删错了重新导入
  /// 备份，照片还在。
  Future<void> letGo(Iterable<String> images) async {
    for (final src in images) {
      final file = isRemoteImage(src)
          ? await localCopyOf(src)
          : await JournalMediaStore.find(src);
      if (file != null) await File(file).setLastModified(DateTime.now());
    }
  }

  /// 手账删掉之后调用，[gone] 是删之前的内容。只有它在用的图从图床上删掉；别的手账也用着
  /// 的留下。这里只记账，断网也不耽误删手账。
  Future<void> forget(Iterable<JournalEntry> gone) async {
    final records = await _load();
    final doomed = <UploadRecord>[];
    for (final e in gone) {
      final used = journalImages(e.mediaPaths, e.richContent).toSet();
      for (final r in records.values.toList()) {
        final mine = used.contains(r.localPath) ||
            used.contains(r.remoteUrl) ||
            r.journalUuid.isNotEmpty && r.journalUuid == e.uuid;
        if (!mine || await _inUse(r)) continue;
        records.remove(r.localPath);
        doomed.add(r);
      }
    }
    if (doomed.isEmpty) return;
    await _save();
    await _deleteLater(doomed);
    unawaited(_drain(upload: _settings.autoUploadImages));
  }

  // ─── 队列 ───

  bool _draining = false, _again = false;
  bool _uploading = false;
  bool _wantUpload = false;
  Timer? _retry;
  int _failures = 0;

  /// 同一时刻只跑一份；正跑着的时候又有人要求上传，记下来，这一轮接着传。
  Future<void> _drain({bool upload = true}) async {
    _wantUpload |= upload;
    _again = true;
    if (_draining) return;
    _draining = true;
    _retry?.cancel();
    var online = true;
    try {
      while (_again && online) {
        _again = false;
        await _swapInUrls();
        await _makePrivate();
        while (online && _wantUpload && isEnabled) {
          final waiting = (await _load())
              .values
              .where((r) => r.status == 'pending')
              .toList()
            ..sort((a, b) => a.updatedAt.compareTo(b.updatedAt));
          if (waiting.isEmpty) break;
          if (!_uploading) {
            _uploading = true;
            revision.value++;
          }
          online = await _uploadOne(waiting.first);
          if (online) {
            _failures = 0;
            _trouble = null;
          }
        }
        online = online && await _deleteRemotes();
      }
    } catch (e, st) {
      debugPrint('[UploadQueue] $e\n$st');
    } finally {
      _draining = false;
      if (_uploading) {
        _uploading = false;
        revision.value++;
      }
      if (online) {
        _wantUpload = false;
      } else {
        // 半分钟、一分钟、两分钟……最多隔一刻钟。
        final wait = retryAfter * (1 << math.min(_failures++, 5));
        _retry = Timer(wait, () => _drain(upload: false));
      }
    }
  }

  /// 传一张。返回 false 表示这会儿网络不行，后面的也先别试了。
  Future<bool> _uploadOne(UploadRecord r) async {
    final users = await _db.journalUsing(r.localPath);
    final file = await JournalMediaStore.find(r.localPath);
    if (users.isEmpty || file == null) {
      // 已经从手账里拿掉了，或者原图不在这台设备上。
      (await _load()).remove(r.localPath);
      await _save();
      if (users.isEmpty) await _deleteLater([r]);
      return true;
    }
    final entry = users.firstWhere((e) => e.uuid == r.journalUuid,
        orElse: () => users.first);
    Future<bool> fail(String why) async {
      await _put(r.to('failed', error: why));
      return true;
    }

    final backend = backendFor(_settings, level: entry.level);
    if (backend is NoopBackend) {
      return fail(entry.level == 'private' ? '还没设置私有图床' : '图床还没设置好');
    }
    final ({Uint8List bytes, String ext}) photo;
    try {
      photo = await shrink(File(file));
    } catch (e) {
      debugPrint('[UploadQueue] 照片解不开：$e');
      return fail('这张照片的格式打不开');
    }
    final UploadResult sent;
    try {
      sent = await backend.upload(photo.bytes, photo.ext,
          ctx: await _contextFor(entry));
    } catch (e) {
      debugPrint('[UploadQueue] 上传失败：$e');
      if (!_temporary(e)) return fail(whyNotUploaded(e));
      _trouble = describeFailure(e) ?? '图床没有回应';
      return false;
    }
    if (!isRemoteImage(sent.displayUrl)) {
      // 换进手账里，照片就再也找不回来了。
      return fail('图床给的地址不能用，检查图床设置里的地址模板');
    }
    final done = UploadRecord(
        localPath: r.localPath,
        journalUuid: entry.uuid,
        status: 'done',
        remoteUrl: sent.displayUrl,
        deleteToken: sent.deleteToken,
        updatedAt: DateTime.now());
    // 从公开图床搬来的，那边的不要了。
    await _deleteLater([r]);
    final stillWanted = await _db.journalUsing(r.localPath);
    if (stillWanted.isEmpty) {
      // 传的工夫里手账删了，或者照片被拿掉了。
      (await _load()).remove(r.localPath);
      await _save();
      await _deleteLater([done]);
      return true;
    }
    await _put(done);
    for (final e in stillWanted) {
      await _swap(e.id, {r.localPath: sent.displayUrl});
    }
    onJournalChanged?.call();
    return true;
  }

  /// 图床里按地点、日期分文件夹，方便人去翻。查不到地名不影响上传。
  Future<UploadContext> _contextFor(JournalEntry entry) async {
    String? known(String? s) => s == null || s.isEmpty ? null : s;
    String? continent, country, province, city;
    try {
      final place = await geocoding?.resolve(entry.lat, entry.lng);
      country = known(place?.country);
      province = known(place?.province);
      city = known(place?.city);
      if (country != null) {
        continent = await CountryLookupExt.continentFor(country);
      }
    } catch (e) {
      debugPrint('[UploadQueue] 没查到地名：$e');
    }
    return UploadContext(
      journalId: entry.id,
      level: entry.level,
      continent: continent,
      country: country,
      province: province,
      city: city,
      titleSlug: entry.title,
    );
  }

  // ─── 手账里的地址 ───

  /// 手账里还写着本机路径、图却已经传好的，换成网址。平时传完当场就换；这里补漏：编辑页
  /// 存回了旧路径，或者别的设备改过的那一份同步了回来。
  Future<void> _swapInUrls() async {
    final records = await _load();
    if (!records.values.any((r) => r.isDone)) return;
    var changed = false;
    for (final e in await _db.journalWithLocalImages()) {
      final urls = <String, String>{};
      for (final src in journalImages(e.mediaPaths, e.richContent)) {
        final r = records[src];
        if (r != null && r.isDone && await _stillUp(r)) {
          urls[src] = r.remoteUrl!;
        }
      }
      if (urls.isEmpty) continue;
      await _swap(e.id, urls);
      changed = true;
    }
    if (changed) onJournalChanged?.call();
  }

  /// 传到公开图床以后才改成「仅自己可见」的：手账先换回本机那份，重新排队传到私有图床，传好了
  /// 再把公开的删掉。原图在别的设备上的这里搬不了，由那台设备来搬。
  Future<void> _makePrivate() async {
    if (_settings.imgHostKind != 'github' ||
        backendFor(_settings, level: 'private') is NoopBackend) {
      return;
    }
    final records = await _load();
    final public = {
      for (final r in records.values)
        // 自建图床不分公开私有；它的删除凭据不是 JSON。
        if (r.isDone &&
            (r.deleteToken ?? '').startsWith('{') &&
            !r.remoteUrl!.startsWith('gh-private://'))
          r.remoteUrl!: r,
    };
    if (public.isEmpty) return;
    var changed = false;
    for (final e in await (_db.select(_db.journalEntries)
          ..where((j) => j.level.equals('private')))
        .get()) {
      final back = <String, UploadRecord>{};
      for (final src in journalImages(e.mediaPaths, e.richContent)) {
        final r = public[src];
        if (r != null && await JournalMediaStore.find(r.localPath) != null) {
          back[src] = r;
        }
      }
      if (back.isEmpty) continue;
      // 先换手账再改登记：断在中间，登记着「传好了」的会被换回网址，下次重来。
      await _swap(e.id, back.map((src, r) => MapEntry(src, r.localPath)));
      for (final r in back.values) {
        records[r.localPath] = r.to('pending', journalUuid: e.uuid);
      }
      await _save();
      changed = true;
    }
    if (changed) onJournalChanged?.call();
  }

  /// 换地址要让别的设备也拿到，所以修改时间得往后挪；但只挪一秒，不用当前时间 —— 否则会
  /// 压过别的设备上真正改过、还没同步过来的标题和正文。
  Future<void> _swap(int id, Map<String, String> urls) =>
      _db.transaction(() async {
        final e = await _db.journalById(id);
        if (e == null) return;
        final next =
            swapImages(e.mediaPaths, e.richContent, (src) => urls[src]);
        if (next == null) return;
        await (_db.update(_db.journalEntries)..where((t) => t.id.equals(id)))
            .write(JournalEntriesCompanion(
          mediaPaths: Value(next.mediaPaths),
          richContent: Value(next.richContent),
          updatedAt:
              Value((e.updatedAt ?? e.time).add(const Duration(seconds: 1))),
        ));
      });

  Future<bool> _inUse(UploadRecord r) async =>
      (await _db.journalUsing(r.localPath)).isNotEmpty ||
      r.remoteUrl != null &&
          (await _db.journalUsing(r.remoteUrl!)).isNotEmpty;

  /// 传好的那份应该还在图床上。手账删了图也会跟着删，而别的设备删的这里并不知道，所以
  /// 只有手账还在、或者还有别的手账用着，才敢直接拿来用；否则重新传一份。
  Future<bool> _stillUp(UploadRecord r) async =>
      (await _db.journalUsing(r.remoteUrl!)).isNotEmpty ||
      r.journalUuid.isNotEmpty &&
          await (_db.select(_db.journalEntries)
                    ..where((j) => j.uuid.equals(r.journalUuid))
                    ..limit(1))
                  .getSingleOrNull() !=
              null;

  // ─── 从图床删除 ───

  Future<void> _deleteLater(Iterable<UploadRecord> records) async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setStringList(_deletesKey, [
      ...?prefs.getStringList(_deletesKey),
      for (final r in records)
        if (r.remoteUrl != null && r.deleteToken != null)
          jsonEncode([r.remoteUrl, r.deleteToken]),
    ]);
  }

  /// 返回 false 表示这会儿网络不行。没权限之类的留着，下次打开应用再试。
  Future<bool> _deleteRemotes() async {
    final prefs = await SharedPreferences.getInstance();
    for (final item in [...?prefs.getStringList(_deletesKey)]) {
      final [url as String, token as String] = jsonDecode(item) as List;
      // 删掉的手账可能又从备份里恢复了，图正用着就不能删。
      if ((await _db.journalUsing(url)).isEmpty) {
        final backend = _backendOf(url, token);
        if (backend is NoopBackend) continue;
        try {
          await backend.delete(url, token);
        } catch (e) {
          debugPrint('[UploadQueue] 图床上的图没删掉：$e');
          if (_temporary(e)) return false;
          continue;
        }
      }
      await prefs.setStringList(
          _deletesKey, [...?prefs.getStringList(_deletesKey)]..remove(item));
    }
    return true;
  }

  /// 当初传去了哪里，看地址和凭据就知道，与现在设置里选的是哪种图床无关：私有仓的地址有
  /// 专门的开头，GitHub 的删除凭据是一段 JSON，剩下的是自建图床。
  ImgHostBackend _backendOf(String url, String token) => backendFor(
        _settings.copyWith(
            imgHostKind: token.startsWith('{') ? 'github' : 'custom'),
        level: url.startsWith('gh-private://') ? 'private' : 'public',
      );
}

/// 换个时间再试可能就成了：连不上、超时、服务器忙、另一台设备正好也在往同一个仓库写。
bool _temporary(Object e) {
  if (e is! DioException) return e is IOException || e is TimeoutException;
  final code = e.response?.statusCode;
  if (code != null) return code >= 500 || const {408, 409, 429}.contains(code);
  return e.type != DioExceptionType.badResponse &&
      e.type != DioExceptionType.badCertificate;
}
