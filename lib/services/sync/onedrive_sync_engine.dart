import 'dart:async';
import 'dart:convert';
import 'dart:math' show max;

import 'package:archive/archive.dart';
import 'package:crypto/crypto.dart' show md5;
import 'package:dio/dio.dart' show CancelToken;
import 'package:flutter/foundation.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../app/providers.dart';
import '../../data/db/database.dart';
import '../../ui/common/failure.dart' show describeFailure;
import '../backup/backup_service.dart';
import '../backup/backup_zip.dart';
import '../fog/fog_migration.dart';
import 'fog_cloud.dart';
import 'sync_index.dart';
import 'sync_net.dart';
import 'sync_storage.dart';

class SyncUpResult {
  /// 云端的文件：传上去、删掉、没变各几个。
  final int uploaded, deleted, unchanged;

  /// 上传之前先从云端并进来的内容。
  final ImportSummary pulled;
  const SyncUpResult(this.uploaded, this.deleted, this.unchanged, this.pulled);
}

/// 进度回调。`done / total` 是贯穿全程的千分比，只增不减。
typedef SyncProgress = void Function(int done, int total, String label);

/// 同一时刻只跑一个同步。云同步和世界迷雾互通改的是同一份迷雾，叠在一起只会互相打断。
class SyncGate {
  bool _busy = false;
  bool get busy => _busy;

  Future<T> run<T>(Future<T> Function() body) async {
    if (_busy) throw StateError('上一次同步还没做完，请等它结束');
    _busy = true;
    try {
      return await body();
    } finally {
      _busy = false;
    }
  }
}

/// 同步中断的原因，换成写给用户看的话，并说明做到哪儿了。
StateError syncFailure(Object e,
    {required int done, required int left, CancelToken? cancelToken}) {
  if (cancelToken?.isCancelled ?? false) return StateError('已取消');
  if (e is FogMigrationException) return StateError('$e');
  if (e is SyncConflict) return StateError('另一台设备也在同步，过一会儿再点一次');
  final why = describeFailure(e) ?? '同步没有做完';
  if (done == 0) return StateError(why);
  return StateError('$why。已经同步好 $done 个文件'
      '${left > 0 ? '，还剩 $left 个' : ''}，再点一次会接着来');
}

/// 云同步：OneDrive / WebDAV / 本地文件夹共用，与具体传到哪儿无关。
///
/// 云端的样子：
///   * 迷雾是一个个世界迷雾瓦片文件，见 [FogCloud]；
///   * 其余内容每个模块一个压缩包；轨迹按周、聊天按人再分开，录一段路只牵动一小份；
///   * `.ej_index.json` 记着每个文件是什么内容，见 [SyncIndex]。
///
/// 规则：
///   * **先并后传**：云端变过的先并进本机，再把合并的结果传上去，两台设备轮流同步不会
///     互相盖掉。
///   * **没有证据不删**：云端的文件只有在本机确实并进来过、之后又没了的时候才删。新装的
///     App、只勾了几个模块、上次同步到一半，都不算。
///   * **断了接着来**：每个文件单独记进度，再点一次只做剩下的。
class SyncEngine {
  SyncEngine(this.ref);

  final Ref ref;

  /// 本机的键值表里，在这个位置上次同步完的时间记在哪一项。
  static String doneKeyOf(SyncStorage storage) => 'sync_done:${storage.id}';

  /// 与云端双向同步。[credentialsPassphrase] 是给登录凭据加密的口令，空着就不带凭据。
  ///
  /// 口令由调用方传进来：引擎自己不碰设置，就不依赖 SharedPreferences，没有平台通道的
  /// 环境里也能跑。
  Future<SyncUpResult> syncUp({
    required Set<String> modules,
    SyncStorage? storage,
    SyncProgress? onProgress,
    CancelToken? cancelToken,
    String? credentialsPassphrase,
  }) =>
      _run(storage, modules, credentialsPassphrase, onProgress, cancelToken,
          (sync) async {
        await sync.exchange(push: true);
        // 有一部分没成的不算。
        if (sync.pulled.errors.isEmpty) {
          await sync.db.writeMeta(doneKeyOf(sync.storage), '${DateTime.now()}');
        }
        return SyncUpResult(
            sync.uploaded, sync.deleted, sync.unchanged, sync.pulled);
      });

  /// 只从云端拉取，绝不写云端。云端是空的返回 null。
  ///
  /// [clearBeforeImport] 用云端的内容整个换掉本机的；[restore] 把本机删过的也找回来。
  Future<ImportSummary?> syncDown({
    required Set<String> modules,
    required bool clearBeforeImport,
    bool restore = false,
    SyncStorage? storage,
    SyncProgress? onProgress,
    CancelToken? cancelToken,
    String? credentialsPassphrase,
  }) =>
      _run(storage, modules, credentialsPassphrase, onProgress, cancelToken,
          (sync) async {
        final any = clearBeforeImport || restore
            ? await sync.fetchAll(clear: clearBeforeImport, restore: restore)
            : await sync.exchange(push: false);
        return any ? sync.pulled : null;
      });

  /// 忘掉在这个位置（[SyncStorage.id]）的同步进度，下次当作头一次。
  Future<void> forget(String storage) async {
    final db = ref.read(dbProvider);
    await db.writeMeta(_Sync.seenKeyOf(storage), null);
    await SyncIndex.forget(db, storage);
    await FogCloud.forget(db, storage);
  }

  Future<T> _run<T>(
    SyncStorage? storage,
    Set<String> modules,
    String? passphrase,
    SyncProgress? onProgress,
    CancelToken? cancelToken,
    Future<T> Function(_Sync sync) body,
  ) =>
      ref.read(syncGateProvider).run(() async {
        final db = ref.read(dbProvider);
        final sync = _Sync(
          db: db,
          backup: ref.read(backupServiceProvider),
          storage: storage ?? ref.read(syncStorageProvider),
          modules: modules,
          passphrase: passphrase,
          onProgress: onProgress,
          cancelToken: cancelToken,
        );
        try {
          if (modules.contains('fog_tiles')) await FogMigration.ensureThin(db);
          await db.backfillMissingUuids();
          if (modules.contains('settings')) await sync.backup.recoverLost();
          return await body(sync);
        } catch (e, st) {
          debugPrint('[Sync] failed: $e\n$st');
          throw sync.explain(e);
        } finally {
          try {
            await sync.saveSeen();
          } catch (e) {
            // 进度没记下来，下次多核对一遍就是了，别顶掉真正的原因。
            debugPrint('[Sync] progress not saved: $e');
          }
        }
      });
}

/// 一个压缩包在这台设备上同步到哪儿了。
class _Seen {
  const _Seen(this.value, this.print, this.tag,
      {this.local = '', this.left = const {}});

  _Seen.parse(List<dynamic> j)
      : this(j[0] as String, j[1] as String, j[2] as String,
            local: j[3] as String,
            left: {for (final m in j[4] as List) '$m'});

  /// 并进来的那一份：总目录里的值、内容指纹、版本标签。
  final String value, print, tag;

  /// 上次同步完时，本机这部分内容的指纹。
  final String local;

  /// 里面还没并进来的模块（旧版的一个包里混着好几个）；`?` 是有几行没看懂，`locked` 是
  /// 密码还没解开。
  final Set<String> left;

  List<Object> toJson() => [value, print, tag, local, left.toList()];
}

/// 下载下来的一个压缩包。
class _Zip {
  const _Zip(this.tag, this.print, [this.entries = const {}]);
  final String tag;

  /// 内容指纹；null = 文件是坏的。
  final String? print;

  /// 空 = 与已知的版本相同，没有重新下载。
  final Map<String, List<int>> entries;
}

/// 一次同步。
class _Sync {
  _Sync({
    required this.db,
    required this.backup,
    required this.storage,
    required Set<String> modules,
    this.passphrase,
    this.onProgress,
    this.cancelToken,
  })  : index = SyncIndex(db, storage),
        modules = {
          for (final m in {...modules, ...BackupService.requiredModules})
            // 导不出排行榜的环境里就当没有这个模块，否则云端那份会像是被本机删了。
            if (BackupService.allModules.contains(m) &&
                (m != 'leaderboard' || backup.leaderboard != null))
              m,
        };

  final AppDb db;
  final BackupService backup;
  final SyncStorage storage;
  final Set<String> modules;
  final String? passphrase;
  final SyncProgress? onProgress;
  final CancelToken? cancelToken;
  final SyncIndex index;

  final pulled = ImportSummary();
  int uploaded = 0, deleted = 0;
  int get unchanged => _settled.length + _fogUnchanged;

  int _fogUnchanged = 0, _brokenTiles = 0;
  Map<String, _Seen> _seen = {};
  bool _loaded = false;

  /// 本机现在导得出来的，和其中不用传的。
  final _produced = <String>{}, _settled = <String>{};

  /// 总目录里有、文件却不在的，和怎么读都是坏的。
  final _missing = <String>{}, _damaged = <String>{};

  /// 两台设备先后改同一个文件时重来几轮。[_firstFiles] 的两份一个一个传，也就一个一个撞上，
  /// 所以比别的多留两轮。
  static const _maxRounds = 6;

  /// 一批导入多少个文件。攒得越多内存占得越多，断了要重来的也越多。
  static const _batch = 12;

  /// 比这大的内容放到后台 isolate 里压缩、解压、算指纹。
  static const _isolateBytes = 256 << 10;

  // ─── 双向 ───────────────────────────────────────────────────────────────

  /// 云端什么都没有时返回 false。
  Future<bool> exchange({required bool push}) async {
    await _open();
    if (!push && index.isEmpty) return false;
    var again = <String>{}, which = modules;
    for (var round = 1;; round++) {
      await _pull(again);
      if (!push) break;
      again = await _push(which);
      if (again.isEmpty) break;
      if (round == _maxRounds) throw SyncConflict(again.first);
      // 卡在最先传的那两份上的话，别的都还没传。
      if (!again.any(_firstFiles.contains)) {
        which = {for (final f in again) moduleOf(f)!};
      }
    }
    // 图层没并进来就不知道迷雾该放哪一层，留到下次。
    if (modules.contains('fog_tiles') && !pulled.failed.contains('layers')) {
      await _fog(push);
    }
    if (push) {
      await _deleteGone();
      _report(990, '收尾…');
      await index.flush(cancelToken: cancelToken);
    }
    _finish();
    return true;
  }

  Future<void> _open() async {
    _report(0, '查看云端有哪些变化…');
    _seen = (await _readJson(seenKeyOf(storage.id)))
        .map((k, v) => MapEntry(k, _Seen.parse(v as List)));
    _loaded = true;
    await index.load(cancelToken: cancelToken);
  }

  void _finish() {
    final broken = _missing.length + _damaged.length + _brokenTiles;
    if (broken > 0) {
      pulled.warnings.add('云端有 $broken 个文件不完整，已跳过。'
          '在有完整数据的设备上同步一次就会补好');
    }
    _report(1000, '完成');
  }

  /// 本机记的一份进度；读不出来就当没有，最多是多核对一遍。
  Future<Map<String, dynamic>> _readJson(String key) async {
    try {
      final raw = await db.readMeta(key);
      if (raw != null) return jsonDecode(raw) as Map<String, dynamic>;
    } catch (e) {
      debugPrint('[Sync] $key unreadable, starting over: $e');
    }
    return const {};
  }

  // ─── 拉取 ───────────────────────────────────────────────────────────────

  Iterable<String> get _wanted => index.files.where((f) {
        if (f.startsWith('fow/') || f == FogCloud.erasesFile) return false;
        final module = moduleOf(f);
        // 旧版的 meta.zip 里什么都有；新版写的、名字又不认识的，是更新的版本才有的东西。
        return module == null
            ? !SyncIndex.isCurrent(index[f]!)
            : modules.contains(module);
      });

  /// 云端这一份已经并进本机了。
  bool _merged(String file) {
    final seen = _seen[file], value = index[file];
    return seen != null &&
        !seen.left.any(modules.contains) &&
        !(passphrase != null && seen.left.contains(_locked)) &&
        (seen.value == value || seen.print == SyncIndex.printOf(value));
  }

  /// 把云端变过的并进本机。[again] 是刚发现又被别的设备改了的，不管总目录怎么说都重下。
  Future<void> _pull(Set<String> again) async {
    final wanted = _wanted.toList();
    // 旧版 App 写的文件里图层只有编号，要对着它自己的图层表才知道是哪个，所以放在一起
    // 导入。
    final old = [
      for (final f in wanted)
        if (!SyncIndex.isCurrent(index[f]!)) f,
    ];
    final changed = {
      ...again,
      for (final f in wanted)
        if (SyncIndex.isCurrent(index[f]!) && !_merged(f)) f,
    };
    final oldChanged = old.any((f) => !_merged(f));
    final total = changed.length + (oldChanged ? old.length : 0);
    if (total == 0) return;
    var done = 0;
    Future<void> take(List<String> files, {bool afresh = false}) => _take(files,
        afresh: afresh,
        onFile: () => _step(++done, total, 20, 300, '下载'));

    if (oldChanged) {
      await take(afresh: true, [
        ...old,
        // 更早的迷雾布局，每块的时间记在这里面。
        if (old.any((f) => f.startsWith('fog/')) &&
            index[FogCloud.erasesFile] != null)
          FogCloud.erasesFile,
      ]);
    }
    await take([
      for (final f in _firstFiles)
        if (changed.remove(f)) f,
    ]);
    final rest = changed.toList()..sort();
    for (var i = 0; i < rest.length; i += _batch) {
      await take(rest.skip(i).take(_batch).toList());
    }
  }

  /// 里面的密码还没解开，等有了口令再拿一次。
  static const _locked = 'locked';

  /// 图层和删除记录先来：后面的内容要靠它们才知道该放进哪个图层、哪些已经删了。图层在前，
  /// 删除记录里说并去了哪儿的时候，那个图层得已经在了。
  static const _firstFiles = ['layers.zip', 'tombstones.zip'];

  /// 下载 [files] 并一次导入，记下进度。[afresh] = 不管本机记着什么，都要拿到内容。
  Future<void> _take(
    List<String> files, {
    bool afresh = false,
    bool clear = false,
    bool restore = false,
    Map<String, List<int>> extra = const {},
    void Function()? onFile,
  }) async {
    if (files.isEmpty && extra.isEmpty) return;
    final got = <String, _Zip>{};
    Future<void> fetch(String f) async {
      final seen = _seen[f];
      // 上次没并进来的，光知道「文件没变」不够，得把内容再拿一遍。
      final whole = afresh ||
          (seen?.left.any((m) => m == _locked || modules.contains(m)) ?? false);
      final zip = await _download(f, whole ? null : seen);
      if (zip == null) {
        _missing.add(f);
      } else if (zip.print == null) {
        _damaged.add(f);
      } else {
        got[f] = zip;
      }
    }

    await forEachParallel(files, cancelToken: cancelToken, (f) async {
      await fetch(f);
      onFile?.call();
    });
    // 拿到的比总目录里写的新：那台设备正传到一半，或者没传完就断了。
    bool ahead(String f) {
      final value = index[f];
      return value == null ||
          SyncIndex.isCurrent(value) &&
              SyncIndex.printOf(value) != got[f]!.print;
    }

    if (got.keys.any((f) => ahead(f) || !SyncIndex.isCurrent(index[f]!))) {
      // 它新建、并走的图层也得知道，不然里面的东西没处放。刚拿过的也可能已经旧了，再拿一
      // 次；和上传的先后反着来，图层表总不会比别的旧。总目录丢了、靠列文件重建出来的，看
      // 不出新旧，也当成这样。
      for (final f in _firstFiles.reversed) {
        if (_wanted.contains(f)) await fetch(f);
      }
    }
    if (clear && _missing.length + _damaged.length > 0) {
      throw StateError('云端有 ${_missing.length + _damaged.length} 个文件不完整，'
          '本机的内容没有动。这次先别勾「先清空」');
    }

    final entries =
        JoinedEntries([for (final zip in got.values) zip.entries, extra]);
    var summary = ImportSummary();
    if (entries.isNotEmpty) {
      _report(0, '合并到本机…');
      summary = await backup.importFromFiles(
        entries,
        modules: modules,
        clearBeforeImport: clear,
        restore: restore,
        forSync: true,
        credentialsPassword: passphrase,
      );
    }
    pulled.add(summary);
    for (final MapEntry(key: f, value: zip) in got.entries) {
      if (f == FogCloud.erasesFile) continue;
      final before = _seen[f];
      if (ahead(f)) index[f] = SyncIndex.valueOf(zip.print!);
      _seen[f] = _Seen(index[f]!, zip.print!, zip.tag,
          local: before?.local ?? '',
          left: before != null && zip.entries.isEmpty
              ? before.left
              : {
                  for (final path in zip.entries.keys)
                    if (_moduleOfEntry(path) case final m?)
                      if (!modules.contains(m) || summary.failed.contains(m))
                        m
                      else if (summary.errors.containsKey(m))
                        '?'
                      else if (m == 'settings' && summary.locked)
                        _locked,
                });
    }
    await saveSeen();
    if (!clear &&
        !restore &&
        summary.failed.any(const {'tombstones', 'layers'}.contains)) {
      throw StateError('没能写进这台设备，可能是存储空间不足。云端的没有动');
    }
  }

  /// 整个搬回来：[clear] 换掉本机的内容，[restore] 把本机删过的也找回来。全部下载完才动
  /// 本机，断在半路等于什么都没发生。
  Future<bool> fetchAll({required bool clear, required bool restore}) async {
    _resumable = false;
    await _open();
    if (index.isEmpty) return false;
    _seen = {};
    final fog = modules.contains('fog_tiles') ? _cloud(push: false) : null;
    final tiles = await fog?.download() ?? const <String, SyncFile>{};
    _brokenTiles = fog?.broken ?? 0;
    if (clear && _brokenTiles > 0) {
      throw StateError('云端有 $_brokenTiles 个迷雾文件不完整，'
          '本机的内容没有动。这次先别勾「先清空」');
    }
    final files = [
      ..._wanted,
      if (fog != null && index[FogCloud.erasesFile] != null) FogCloud.erasesFile,
    ];
    var done = 0;
    await _take(files,
        afresh: true,
        clear: clear,
        restore: restore,
        extra: {
          for (final MapEntry(:key, :value) in tiles.entries) key: value.bytes!,
        },
        onFile: () => _step(++done, files.length, 700, 900, '下载'));
    if (!pulled.failed.contains('fog_tiles')) await fog?.remember(tiles);
    _finish();
    return true;
  }

  // ─── 上传 ───────────────────────────────────────────────────────────────

  /// 把 [which] 这些模块传上去，返回期间又被别的设备改过、要重新合并的文件。
  Future<Set<String>> _push(Set<String> which) async {
    final conflicts = <String>{};
    // 没并进来的模块不传，免得盖掉云端那份。
    final ready = which.difference(pulled.failed);
    final plain = ready.difference(const {'fog_tiles', 'track_points'});
    final files = await backup.exportToFiles(plain,
        forSync: true,
        credentialsPassword: passphrase,
        onProgress: (_, __, label) => _report(300, label));
    final shards = <String, Map<String, List<int>>>{};
    for (final MapEntry(key: path, value: bytes) in files.entries) {
      if (_isBlank(bytes)) continue;
      (shards[_fileOf(path)] ??= {})[path] = bytes;
    }
    _produced
      ..removeWhere((f) => plain.contains(moduleOf(f)))
      ..addAll(shards.keys);
    final prints = {
      for (final MapEntry(key: f, value: entries) in shards.entries)
        f: await _printOf(entries),
    };
    final changed = [
      for (final f in shards.keys)
        if (!_isSettled(f, prints[f]!)) f,
    ];
    // 这两份最先传，没传上去就先不传别的：别的设备看到东西少了、挪了的时候，手里得已经有
    // 证据；里面的图层它不认识，就只能放进默认图层，再也分不回来。
    final total = changed.length;
    var done = 0;
    Future<void> put(String f) async {
      if (!await _put(f, shards[f]!, prints[f]!)) conflicts.add(f);
      _step(++done, total, 400, 500, '上传');
    }

    for (final f in _firstFiles) {
      if (!changed.remove(f)) continue;
      await put(f);
      if (conflicts.isEmpty) continue;
      await saveSeen();
      return conflicts;
    }
    await forEachParallel(changed, put, cancelToken: cancelToken);
    if (ready.contains('track_points')) await _pushTracks(conflicts);
    await saveSeen();
    return conflicts;
  }

  /// 轨迹有几十万个点，每次全导出来比一遍太慢：每周留一个记号，记号没变就沿用上次算好的
  /// 指纹，要传的那几周才真的导出来。
  Future<void> _pushTracks(Set<String> conflicts) async {
    const cacheKey = 'sync_tracks:${BackupService.archiveVersion}';
    final signatures = await backup.trackWeekSignatures();
    final prints = {
      for (final MapEntry(key: week, value: v)
          in (await _readJson(cacheKey)).entries)
        if (v[0] == signatures[week]) week: v[1] as String,
    };
    _produced
      ..removeWhere((f) => f.startsWith('tracks/'))
      ..addAll(signatures.keys.map((week) => 'tracks/$week.zip'));
    final need = [
      for (final week in signatures.keys)
        if (prints[week] == null ||
            !_isSettled('tracks/$week.zip', prints[week]!))
          week,
    ]..sort();
    for (var i = 0; i < need.length; i += _batch) {
      throwIfCancelled(cancelToken);
      // 一周一周地导：库里读出来的行比写成的文件大十几倍，几周的摊在一起要占好几百兆。
      final files = {
        for (final week in need.skip(i).take(_batch))
          ...await backup.exportToFiles(const {'track_points'},
              forSync: true, trackWeeks: {week}),
      };
      var done = i;
      await forEachParallel(files.entries, cancelToken: cancelToken, (e) async {
        final week = e.key.split('/').last.split('.').first;
        final file = _fileOf(e.key);
        final print = prints[week] = await _printOf({e.key: e.value});
        if (!_isSettled(file, print) &&
            !await _put(file, {e.key: e.value}, print)) {
          conflicts.add(file);
        }
        _step(++done, need.length, 500, 700, '上传轨迹');
      });
    }
    await db.writeMeta(
        cacheKey,
        jsonEncode({
          for (final MapEntry(key: week, value: s) in signatures.entries)
            week: [s, prints[week]],
        }));
  }

  /// 云端那份不用动。
  bool _isSettled(String file, String print) {
    final value = index[file], seen = _seen[file];
    final there = SyncIndex.printOf(value);
    final settled = seen != null &&
        there != null &&
        !_missing.contains(file) &&
        !_damaged.contains(file) &&
        (there == print ||
            // 那份是别的设备在我们上次那份的基础上改的，也已经并进来了，之后本机没再动
            // 过。两台设备导出来就是差一点（比如各自隐藏了不同的图层），再传只会没完
            // 没了地互相覆盖。
            (seen.print == there &&
                seen.local == print &&
                SyncIndex.parentOf(value) == print));
    if (settled) {
      _settled.add(file);
      _seen[file] = _Seen(seen.value, seen.print, seen.tag,
          local: print, left: seen.left);
    } else {
      _settled.remove(file);
    }
    return settled;
  }

  /// 条件写没通过时用的标签。重新合并之后还是它，说明这个服务器根本不会比。
  final _refused = <String, String>{};

  /// 传一个文件。云端那份不是我们合并过的那一份时不传，返回 false。
  Future<bool> _put(
      String file, Map<String, List<int>> entries, String print) async {
    final seen = _seen[file];
    _Zip? there;
    if (index[file] != null || seen != null) {
      // 不少服务器不认条件写，动手之前自己再看一眼。
      there = await _download(file, seen);
      if (there != null && there.print != null && there.print != seen?.print) {
        return false;
      }
    }
    var tag = there?.tag ?? '';
    if (there == null || there.print != print) {
      try {
        tag = await storage.putSyncFile(
            file,
            _bytesOf(entries) > _isolateBytes
                ? await compute(_zipEntries, entries)
                : _zipEntries(entries),
            ifMatch: tag.isEmpty || tag == _refused[file] ? null : tag,
            ifAbsent: there == null && _refused[file] == null,
            cancelToken: cancelToken);
      } on SyncConflict {
        _refused[file] = tag;
        return false;
      }
      uploaded++;
    }
    _missing.remove(file);
    _damaged.remove(file);
    index[file] = SyncIndex.valueOf(print, parent: there?.print);
    _seen[file] = _Seen(index[file]!, print, tag, local: print);
    return true;
  }

  /// 本机并进来过、现在又没有了的，从云端删掉。旧布局的文件换成新的之后也走这里。
  Future<void> _deleteGone() => forEachParallel(
          cancelToken: cancelToken,
          _wanted.where((f) => !_produced.contains(f)).toList(), (f) async {
        final module = moduleOf(f);
        if (pulled.failed.contains(module)) return;
        final seen = _seen[f];
        if (_missing.contains(f) || _damaged.contains(f)) {
          // 本机补不上。从总目录里去掉，手里有完整内容的设备下次同步就会重新传一份。
          index[f] = null;
          _seen.remove(f);
          return;
        }
        if (seen == null || seen.left.isNotEmpty || !_merged(f)) return;
        if (BackupService.outsideDb.contains(module)) return;
        final now = await _download(f, seen);
        if (now != null) {
          if (now.print != seen.print) return;
          await storage.deleteSyncFile(f, cancelToken: cancelToken);
        }
        index[f] = null;
        _seen.remove(f);
        deleted++;
      });

  // ─── 迷雾 ───────────────────────────────────────────────────────────────

  FogCloud _cloud({required bool push}) => FogCloud(
        db: db,
        storage: storage,
        index: index,
        push: push,
        cancelToken: cancelToken,
        onProgress: (done, total) {
          _left = total - done;
          _step(done, total, 700, 980, '同步迷雾');
        },
      );

  Future<void> _fog(bool push) async {
    final fog = _cloud(push: push);
    try {
      await fog.run();
    } finally {
      uploaded += fog.uploaded;
    }
    deleted += fog.deleted;
    _fogUnchanged = fog.unchanged;
    _brokenTiles = fog.broken;
    if (fog.changedBlocks > 0) {
      pulled.imported['fog_tiles'] =
          (pulled.imported['fog_tiles'] ?? 0) + fog.changedBlocks;
    }
  }

  // ─── 进度与失败 ─────────────────────────────────────────────────────────

  static String seenKeyOf(String storage) => 'sync_seen:$storage';

  Future<void> saveSeen() async {
    if (_loaded) await db.writeMeta(seenKeyOf(storage.id), jsonEncode(_seen));
  }

  int _permille = 0, _finished = 0;

  /// 还剩几个文件。前面几步不知道后面还有多少，所以只在最后的迷雾那一步才有数。
  int _left = 0;

  /// 断了再点一次能接着来。
  bool _resumable = true;

  void _report(int permille, String label) {
    _permille = max(_permille, permille);
    onProgress?.call(_permille, 1000, label);
  }

  /// 这个阶段的 [total] 个文件做完了 [done] 个，进度条走在 [from] 到 [to] 之间。
  void _step(int done, int total, int from, int to, String label) {
    if (done > 0) _finished++;
    if (total > 0) {
      _report(from + (to - from) * done ~/ total, '$label $done/$total');
    }
  }

  StateError explain(Object e) => syncFailure(e,
      done: _resumable ? _finished : 0, left: _left, cancelToken: cancelToken);

  // ─── 压缩包 ─────────────────────────────────────────────────────────────

  /// 下载并打开。不存在返回 null。
  Future<_Zip?> _download(String file, _Seen? known) async {
    for (var attempt = 1;; attempt++) {
      final got = await storage.getSyncFile(file,
          knownTag: known?.tag, cancelToken: cancelToken);
      if (got == null) return null;
      final bytes = got.bytes;
      if (bytes == null) return _Zip(got.tag, known!.print);
      try {
        // 这里只算指纹，内容用到时再解：几年的轨迹全摊开，要占好几百兆。压缩包大约是
        // 内容的八分之一。
        final print = bytes.length > _isolateBytes ~/ 8
            ? await compute(_zipPrint, bytes)
            : _zipPrint(bytes);
        return _Zip(got.tag, print, ZipEntries.bytes(bytes));
      } catch (e) {
        debugPrint('[Sync] $file unreadable: $e');
        if (attempt == 2) return _Zip(got.tag, null);
        // 多半是另一台设备正传到一半，隔一会儿再读一遍。
        await Future<void>.delayed(SyncNet.backoff);
      }
    }
  }

  static int _bytesOf(Map<String, List<int>> entries) =>
      entries.values.fold(0, (sum, b) => sum + b.length);

  Future<String> _printOf(Map<String, List<int>> entries) async =>
      _bytesOf(entries) > _isolateBytes
          ? await compute(shardFingerprint, entries)
          : shardFingerprint(entries);

  /// 没有内容的条目：空表、空清单、空对象。
  static bool _isBlank(List<int> bytes) =>
      bytes.isEmpty ||
      bytes.length == 2 && const {'[]', '{}'}.contains(utf8.decode(bytes));

  /// 归档里的一条属于哪个模块。
  static String? _moduleOfEntry(String path) => switch (path.split('/')) {
        ['geocode', 'cell_cache.json'] => 'geocode_cache',
        ['geocode', 'learned_regions.json'] => 'learned_regions',
        ['fog' || 'fow', ...] => 'fog_tiles',
        [final top, _, ...] => top,
        _ => null,
      };

  /// 归档里的一条放进云端的哪个文件。
  static String _fileOf(String path) {
    final module = _moduleOfEntry(path)!;
    final name = path.split('/').last.replaceAll('.jsonl', '');
    return switch (module) {
      'track_points' => 'tracks/$name.zip',
      'chat_messages' => 'chat/$name.zip',
      _ => '$module.zip',
    };
  }

  /// 云端的一个文件装的是哪个模块；null = 说不准。
  static String? moduleOf(String file) {
    final top = file.split('/').first.split('.').first;
    return switch (top) {
      'tracks' => 'track_points',
      'chat' => 'chat_messages',
      'fog' || 'fow' || 'fogindex' => 'fog_tiles',
      _ => BackupService.allModules.contains(top) ? top : null,
    };
  }
}

/// 一组归档条目的内容指纹，与顺序、压缩方式都无关。
@visibleForTesting
String shardFingerprint(Map<String, List<int>> entries) => md5
    .convert(utf8.encode([
      for (final path in entries.keys.toList()..sort())
        '$path ${md5.convert(entries[path]!)}',
    ].join('\n')))
    .toString()
    .substring(0, 16);

Uint8List _zipEntries(Map<String, List<int>> entries) {
  final archive = Archive();
  for (final MapEntry(key: path, value: bytes) in entries.entries) {
    archive.addFile(ArchiveFile(path, bytes.length, bytes));
  }
  return Uint8List.fromList(ZipEncoder().encode(archive)!);
}

/// 每一份都解开过一遍，有坏的就抛。
String _zipPrint(Uint8List zip) => shardFingerprint(ZipEntries.bytes(zip));

final syncGateProvider = Provider<SyncGate>((_) => SyncGate());

final syncEngineProvider = Provider<SyncEngine>((ref) => SyncEngine(ref));
