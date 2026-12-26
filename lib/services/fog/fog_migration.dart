import 'dart:io';
import 'dart:math' as math;

import 'package:drift/drift.dart';
import 'package:drift/isolate.dart';
import 'package:flutter/foundation.dart'
    show compute, debugPrint, kIsWeb, visibleForTesting;
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';

import '../../core/geo_math.dart' as geo;
import '../../data/db/database.dart';
import '../location/track_link.dart';
import 'fog_cells.dart';
import 'fog_engine.dart';
import 'fog_thinner.dart';
import 'fow_compat.dart';

/// 迁移没做成，数据原样未动。[message] 可以直接给用户看。
class FogMigrationException extends StateError {
  FogMigrationException(super.message);
  @override
  String toString() => message;
}

/// 一次性迁移：把旧版本落库的粗迷雾改写成与世界迷雾相同的一格宽细线。
///
/// 只看外形还原（[FogThinner]）分不清挨得很近的几条路，所以先拿轨迹点把真正走过的线
/// 重画一遍，没有轨迹点可依据的部分（导入的世界迷雾）才按外形还原。
///
/// 一个图层一个事务，改写后的迷雾与「这个图层做完了」的标记一起提交：随时被杀掉，下次
/// 接着做没做完的图层，做完的不再碰。读和算都在事务外面，照常可以录制和擦除，写回时把
/// 这段时间的改动并进来。
abstract final class FogMigration {
  static const _doneKey = LocalMeta.fogThinKey;

  /// 不超过这么多块时算一遍只要几毫秒，不值得另起一个 isolate。
  static const _fewBlocks = 512;

  static final _running = Expando<Future<bool>>();

  /// 幂等：做过了立即返回 false；真的改写了数据返回 true。同时多次调用共用同一次执行。
  /// 失败会抛出（要让用户知道原因的是 [FogMigrationException]），数据保持原样，再调用
  /// 一次就是重试。不要在数据库事务里调用。
  ///
  /// 云同步、备份、导出在读写迷雾之前必须先 `await` 它，否则会把粗数据传出去，或者
  /// 把粗的和细的并到一起。
  static Future<bool> ensureThin(AppDb db) => _running[db] ??=
      _ensureThin(db).whenComplete(() => _running[db] = null);

  /// 等正在做的迁移收尾（成败都算），没在做就立即返回。只读的统计用它，免得算出一个
  /// 马上作废的数。
  static Future<void> settled(AppDb db) async {
    try {
      await _running[db];
    } catch (_) {}
  }

  /// 改写前的迷雾存在这个目录下。
  @visibleForTesting
  static Future<Directory> Function() backupRoot = _defaultBackupRoot;

  static Future<Directory> _defaultBackupRoot() async =>
      (Platform.isAndroid ? await getExternalStorageDirectory() : null) ??
      await getApplicationSupportDirectory();

  static Future<bool> _ensureThin(AppDb db) async {
    if (await db.readMeta(_doneKey) != null) return false;
    final blocks = (await db
            .customSelect('SELECT COUNT(*) AS n FROM fog_tiles '
                'WHERE zoom = ${FogEngine.tileZoom}')
            .getSingle())
        .read<int>('n');
    var changed = false;
    if (blocks > 0) {
      try {
        final dir = await _backupDir();
        changed = kIsWeb || blocks <= _fewBlocks
            ? await _thinLayers(db, dir)
            : await _inBackground(db, dir);
      } catch (e) {
        if ('$e'.contains('disk is full')) throw _outOfSpace;
        rethrow;
      } finally {
        // 后台那条连接写了什么，界面这边的数据流并不知道；中途失败时，前面的图层也已经
        // 改写完了。
        db.markTablesUpdated({db.fogTiles});
      }
    }
    await db.transaction(() async {
      await db.writeMeta(_doneKey, '1');
      await (db.delete(db.localMeta)
            ..where((t) => t.key.like('$_doneKey:%')))
          .go();
    });
    return changed;
  }

  /// 旧备份、旧云端、旧版导出的 Sync.zip 里的粗迷雾 [fat] 改成细线，好放进图层 [layerId]；
  /// [known] 是已经知道的细线。
  ///
  /// 手动补亮的大圆点光看外形也是粗线，要靠旧版记在轨迹点上的画笔认出来、整块留着，所以
  /// 轨迹得先导入。
  static Future<FogCells> thinFor(
      AppDb db, int layerId, FogCells fat, FogCells known) async {
    final dabs = FogCells();
    for (final r in await db.customSelect(
      'SELECT ${_LayerJob._pointColumns} FROM track_points '
      'WHERE layer_id = ? AND width > ${_Fix.maxLineWidth} '
      'AND accuracy IS NULL AND speed IS NULL AND altitude IS NULL',
      variables: [Variable.withInt(layerId)],
    ).get()) {
      if (_Fix.of(r) case final fix?) dabs.addDab(fix);
    }
    final kept = dabs.minus(dabs.minus(fat));
    final lines = FogCells()
      ..addAll(known)
      ..addAll(kept);
    return (await compute(_thin, (fat: fat, known: lines)))..addAll(kept);
  }

  static FogCells _thin(({FogCells fat, FogCells known}) input) =>
      FogThinner.thin(input.fat, known: input.known);

  /// 网页版只展示云端的数据，不用备份。取不到目录时先不报错：可能根本没有要改的图层。
  static Future<String?> _backupDir() async {
    if (kIsWeb) return null;
    try {
      return p.join((await backupRoot()).path, '旧迷雾备份');
    } catch (_) {
      return null;
    }
  }

  static Future<bool> _inBackground(AppDb db, String? dir) =>
      db.computeWithDatabase(computation: _job(dir), connect: AppDb.attached);

  /// 单独成一个函数：闭包会把所在作用域一起带去后台 isolate，而 [AppDb] 带不过去。
  static Future<bool> Function(AppDb) _job(String? dir) =>
      (db) => _thinLayers(db, dir);

  static Future<bool> _thinLayers(AppDb db, String? dir) async {
    var changed = false;
    // 做完一轮再查一次：期间图层被合并、重置的话，迷雾会换到别的图层名下。
    for (;;) {
      final left = await db
          .customSelect('SELECT DISTINCT layer_id AS id FROM fog_tiles '
              'WHERE zoom = ${FogEngine.tileZoom} AND '
              "'$_doneKey:' || layer_id NOT IN (SELECT key FROM local_meta)")
          .get();
      if (left.isEmpty) return changed;
      for (final row in left) {
        final layerId = row.read<int>('id');
        changed |= await _LayerJob(db, layerId, dir, '$_doneKey:$layerId').run();
      }
    }
  }
}

final _outOfSpace =
    FogMigrationException('旧迷雾暂时没能改细（可能是存储空间不足），数据保持原样，下次打开会再试');

/// 一个图层：读旧迷雾 → 重画 + 还原 → 存一份旧的 → 写回。
class _LayerJob {
  _LayerJob(this.db, this.layerId, this.backupDir, this.doneKey);

  final AppDb db;
  final int layerId;
  final String? backupDir;
  final String doneKey;

  static const _rowPage = 4000;
  static const _pointPage = 20000;

  /// 开始时最后一个轨迹点的编号，之后新录的点写回时再处理。
  late final int _lastPoint;
  late final int _startedSec;
  late final FogCells _before;

  Future<bool> run() async {
    // 顺序不能反：先记下点的编号再读迷雾，期间录下的点才不会两头落空。
    _startedSec = DateTime.now().millisecondsSinceEpoch ~/ 1000;
    _lastPoint = (await db
            .customSelect('SELECT IFNULL(MAX(id), 0) AS id FROM track_points')
            .getSingle())
        .read<int>('id');
    _before = FogCells();
    await _eachRowPage((rows) async {
      for (final r in rows) {
        _before.addBlock(r.read<int>('tile_x'), r.read<int>('tile_y'),
            r.read<Uint8List>('bitmap'));
      }
    });

    final lines = await _retrace();
    if (lines == null) {
      await db.writeMeta(doneKey, '1');
      return false;
    }
    final rest = FogThinner.thin(_before, known: lines);
    for (final MapEntry(:key, value: bits) in rest.blocks.entries) {
      lines.addBlock(FogCells.blockXOf(key), FogCells.blockYOf(key), bits);
    }
    if (!kIsWeb) await _backup();
    return db.transaction(() => _writeBack(lines));
  }

  /// 用轨迹点重画走过的线；整层本来就是细线时返回 null。
  Future<_Retracer?> _retrace() async {
    var pen = FogThinner.widestPen(_before);
    if (pen == null) {
      // 高速上定位点隔得太远，旧版本画出来是一串互不相连的圆，光看外形与手动补的圆
      // 分不开，要拿走过的点作证。
      final stops = FogCells();
      await _eachPoint((fix) => stops.add(fix.x, fix.y));
      pen = FogThinner.widestPen(_before, known: stops);
      if (pen == null) return null;
    }
    final erased = FogCells(), erasedAt = <int, int>{};
    for (final e in await _erases(since: 0)) {
      final x = e.read<int>('tile_x'), y = e.read<int>('tile_y');
      erased.addBlock(x, y, e.read<Uint8List>('mask'));
      erasedAt[FogCells.keyOf(x, y)] = e.read<int>('erased_at');
    }
    final lines = _Retracer(_before, pen, erased, erasedAt, _startedSec);
    await _eachPoint(lines.visit);
    return lines..finish();
  }

  /// 存一份世界迷雾格式的旧迷雾。存不下就不改写。
  Future<void> _backup() async {
    final layer = await (db.select(db.trackLayers)
          ..where((l) => l.id.equals(layerId)))
        .getSingleOrNull();
    // 图层名是用户起的，可能有不能当文件名的字符，也可能很长。
    final name = String.fromCharCodes((layer?.name ?? '图层').runes.take(40))
        .replaceAll(RegExp(r'[\\/:*?"<>|\x00-\x1f]'), '_');
    try {
      final file = File(p.join(backupDir!, '$name-$layerId.zip'));
      file.parent.createSync(recursive: true);
      final part = File('${file.path}.part');
      try {
        part.writeAsBytesSync(zipFowFiles(_before), flush: true);
        part.renameSync(file.path);
      } catch (_) {
        if (part.existsSync()) part.deleteSync();
        rethrow;
      }
    } catch (e) {
      debugPrint('[FogMigration] 备份写不下：$e');
      throw _outOfSpace;
    }
  }

  /// 把 [lines] 写回去。读迷雾之后新录的留下，擦掉的不再点亮，每行的更新时间不变。
  Future<bool> _writeBack(_Retracer lines) async {
    final recent = await _recentLines(lines.last);
    final swept = FogCells();
    for (final e in await _erases(since: _startedSec)) {
      swept.addBlock(e.read<int>('tile_x'), e.read<int>('tile_y'),
          e.read<Uint8List>('mask'));
    }
    final none = Uint8List(FogCells.blockBytes);
    var changed = false, rowsLeft = false;
    await _eachRowPage((rows) => db.batch((batch) {
          for (final r in rows) {
            rowsLeft = true;
            final x = r.read<int>('tile_x'), y = r.read<int>('tile_y');
            final key = FogCells.keyOf(x, y), now = r.read<Uint8List>('bitmap');
            final was = _before.blocks[key] ?? none;
            final line = lines.blocks.remove(key) ?? none;
            final drawn = recent.blocks[key] ?? none;
            final cut = swept.blocks[key] ?? none;
            final bits = Uint8List(FogCells.blockBytes);
            var lit = 0, diff = 0;
            for (var i = 0; i < bits.length; i++) {
              final gone = (was[i] | cut[i]) & ~now[i];
              bits[i] = (line[i] & ~gone) | (now[i] & (drawn[i] | ~was[i]));
              lit |= bits[i];
              diff |= bits[i] ^ now[i];
            }
            if (diff == 0) continue;
            changed = true;
            if (lit != 0) {
              _put(batch, x, y, bits, r.read<int>('updated_at'));
            } else {
              batch.customStatement(
                  'DELETE FROM fog_tiles WHERE tile_x = ? AND tile_y = ? '
                  'AND zoom = ${FogEngine.tileZoom} AND layer_id = ?',
                  [x, y, layerId]);
            }
          }
        }));
    // 一行都不剩是用户在这期间把图层清空了，别再写回去。
    if (rowsLeft) {
      await db.batch((batch) {
        for (final MapEntry(:key, value: line) in lines.blocks.entries) {
          final sec = lines.bornAt[key], cut = swept.blocks[key] ?? none;
          if (sec == null) continue;
          var lit = 0;
          for (var i = 0; i < line.length; i++) {
            lit |= line[i] &= ~cut[i];
          }
          if (lit == 0) continue;
          changed = true;
          _put(batch, FogCells.blockXOf(key), FogCells.blockYOf(key), line, sec);
        }
      });
    }
    // 云同步拿「上次同步时的样子」比对两边各改了什么，那一份还是粗的，作废重来。
    if (changed) await db.delete(db.fogSyncBases).go();
    await db.writeMeta(doneKey, '1');
    return changed;
  }

  void _put(Batch batch, int x, int y, Uint8List bits, int sec) =>
      batch.customStatement(
          'INSERT OR REPLACE INTO fog_tiles '
          '(tile_x, tile_y, zoom, layer_id, bitmap, updated_at) '
          'VALUES (?, ?, ${FogEngine.tileZoom}, ?, ?, ?)',
          [x, y, layerId, bits, sec]);

  /// 开始之后新录的线。落在旧走廊里的部分没有给迷雾添过格子，从库里看不出来，要按点
  /// 重画才留得住。
  Future<FogCells> _recentLines(_Fix? last) async {
    final rows = await db.customSelect(
      'SELECT $_pointColumns FROM track_points '
      'WHERE layer_id = ? AND id > ? ORDER BY time, id',
      variables: [Variable.withInt(layerId), Variable.withInt(_lastPoint)],
    ).get();
    // 画不了的点也交给 [TrackLink]：断开常常就标在它们身上。
    final fixes = <TrackFix>[
      if (last != null)
        (
          lat: last.lat,
          lng: last.lng,
          tMs: last.sec * 1000,
          flags: last.flags,
          accuracy: null
        ),
      for (final r in rows)
        if ((r.read<double>('lat'), r.read<double>('lng')) case (
          final lat,
          final lng
        ) when lat.isFinite && lng.isFinite)
          (
            lat: lat,
            lng: lng,
            tMs: r.read<int>('time') * 1000,
            flags: r.read<int>('flags'),
            accuracy: r.readNullable<double>('accuracy')
          ),
    ];
    final out = FogCells();
    for (final run in TrackLink.runs(fixes, (f) => f)) {
      FogEngine.tracePath(out, run.map((f) => (f.lat, f.lng)));
    }
    return out;
  }

  Future<List<QueryRow>> _erases({required int since}) => db.customSelect(
        'SELECT tile_x, tile_y, mask, erased_at FROM fog_erases '
        'WHERE layer_id = ? AND zoom = ${FogEngine.tileZoom} AND erased_at >= ?',
        variables: [Variable.withInt(layerId), Variable.withInt(since)],
      ).get();

  /// 分页走完这个图层的迷雾。按块坐标翻页，边读边改写也不会漏行、重行。
  Future<void> _eachRowPage(
      Future<void> Function(List<QueryRow> rows) visit) async {
    var x = -1, y = -1;
    for (;;) {
      final rows = await db.customSelect(
        'SELECT tile_x, tile_y, bitmap, updated_at FROM fog_tiles '
        'WHERE layer_id = ? AND zoom = ${FogEngine.tileZoom} '
        'AND (tile_x, tile_y) > (?, ?) ORDER BY tile_x, tile_y LIMIT $_rowPage',
        variables: [
          Variable.withInt(layerId),
          Variable.withInt(x),
          Variable.withInt(y),
        ],
      ).get();
      if (rows.isEmpty) return;
      x = rows.last.read<int>('tile_x');
      y = rows.last.read<int>('tile_y');
      await visit(rows);
      if (rows.length < _rowPage) return;
    }
  }

  static const _pointColumns =
      'id, time, lat, lng, accuracy, altitude, speed, width, flags';

  /// 按时间先后走完这个图层开始时已有的点。分页读：几年的记录有几十万个点。
  Future<void> _eachPoint(void Function(_Fix fix) visit) async {
    var sec = -0x10000000000, id = 0;
    for (;;) {
      final rows = await db.customSelect(
        'SELECT $_pointColumns FROM track_points '
        'WHERE layer_id = ? AND id <= ? AND (time, id) > (?, ?) '
        'ORDER BY time, id LIMIT $_pointPage',
        variables: [
          Variable.withInt(layerId),
          Variable.withInt(_lastPoint),
          Variable.withInt(sec),
          Variable.withInt(id),
        ],
      ).get();
      if (rows.isEmpty) return;
      sec = rows.last.read<int>('time');
      id = rows.last.read<int>('id');
      for (final r in rows) {
        if (_Fix.of(r) case final fix?) visit(fix);
      }
      if (rows.length < _pointPage) return;
    }
  }
}

/// 迁移用得到的那部分轨迹点。
class _Fix {
  _Fix(this.lat, this.lng, this.sec, this.flags,
      {required this.imported, this.disc})
      : x = FogEngine.lngToGlobalX(lng),
        y = FogEngine.latToGlobalY(lat);

  /// 不该画的点（异常、精度太差）返回 null。
  static _Fix? of(QueryRow r) {
    final lat = r.read<double>('lat'), lng = r.read<double>('lng');
    final accuracy = r.readNullable<double>('accuracy');
    final flags = r.read<int>('flags');
    if (!lat.isFinite ||
        !lng.isFinite ||
        !TrackLink.drawable(flags: flags, accuracy: accuracy)) {
      return null;
    }
    // 录制的点都带精度。没有的来自轨迹文件，或者是旧版手动「添加」顺手造的：后者海拔也
    // 空着，画笔直径记在 width 上，比轨迹线宽的上限大。
    final imported = accuracy == null && r.readNullable<double>('speed') == null;
    final width = r.readNullable<double>('width') ?? 0;
    final manual = imported &&
        width > maxLineWidth &&
        r.readNullable<double>('altitude') == null;
    return _Fix(lat, lng, r.read<int>('time'), flags,
        imported: imported, disc: manual ? width / 2 : null);
  }

  /// 旧版轨迹线宽的上限（米）。
  static const maxLineWidth = 60;

  final double lat, lng;
  final int sec, flags;
  final int x, y;
  final bool imported;

  /// 手动补的实心圆的半径（米）；走过的点是 null。
  final double? disc;
}

extension on FogCells {
  /// 手动补的实心圆；走过的点不画。
  void addDab(_Fix fix) {
    if (fix.disc case final meters?) {
      addDisc(fix.x, fix.y,
          (meters / FogEngine.metersPerPixelAt(fix.lat)).ceil());
    }
  }
}

/// 一条正在往前走的线：最后三个点。要不要补空档得看前后的间隔，所以晚一个点才画。
class _Trail {
  _Trail(this.last);

  _Fix? _a, _b;
  _Fix last;

  void go(_Fix to) {
    _a = _b;
    _b = last;
    last = to;
  }
}

/// 用轨迹点重画走过的线：[visit] 按时间依次喂点，最后 [finish]。
///
/// 用户擦过的不能复活。旧版本当时一定画过的路段，只画旧迷雾里还亮着的格子；旧版本没连、
/// 现在的规则（[TrackLink]）会连的空档，两头都还亮着才补，并避开之后擦掉的格子。
class _Retracer extends FogCells {
  _Retracer(
      this._before, this._pen, this._erased, this._erasedAt, this._nowSec);

  final FogCells _before;
  final double _pen;
  final FogCells _erased;
  final Map<int, int> _erasedAt;
  final int _nowSec;

  /// 旧迷雾里没有、因为补空档才有的块 → 走过那里的时间。拿它当更新时间，别的设备上在
  /// 那之后的擦除才仍然算数。
  final bornAt = <int, int>{};

  /// 正在走的线，最近动过的排在最后。通常只有一条；两台设备同时在录，或者连着导入几份
  /// 没有时间的文件（旧版本补的时间会重叠），点就在时间上交错着来，挨个连会串线。
  final _trails = <_Trail>[];

  bool _bridging = false;
  int _sec = 0;

  /// 最后走过的点。
  _Fix? get last => _trails.isEmpty ? null : _trails.last.last;

  void visit(_Fix fix) {
    if (fix.disc != null) return addDab(fix);
    while (_trails.length > 1 &&
        fix.sec - _trails.first.last.sec > TrackLink.maxPauseSec) {
      _draw(_trails.removeAt(0), null);
    }
    // 接到旧版本一定连过的那条线上，没有就接现在的规则会连的；够得着好几条时接最近的。
    var at = -1, sure = false, near = double.infinity;
    for (var i = 0; i < _trails.length; i++) {
      final from = _trails[i].last;
      final gap = geo.haversineMeters(from.lat, from.lng, fix.lat, fix.lng);
      final drawn = _drawnBefore(from, fix, gap);
      if (!drawn && (sure || !_connects(from, fix))) continue;
      if (drawn == sure && gap >= near) continue;
      (at, sure, near) = (i, drawn, gap);
    }
    if (at < 0) {
      _trails.add(_Trail(fix));
      return;
    }
    final trail = _trails.removeAt(at);
    _draw(trail, fix);
    _trails.add(trail..go(fix));
  }

  void finish() {
    for (final trail in _trails) {
      _draw(trail, null);
    }
  }

  /// 画 [trail] 的最后一段，[next] 是接下来的点。
  void _draw(_Trail trail, _Fix? next) {
    final from = trail._b, to = trail.last;
    if (from == null) {
      add(to.x, to.y);
      return;
    }
    _sec = to.sec;
    _bridging = _bridgeable(trail._a, from, to, next);
    addLine(from.x, from.y, to.x, to.y);
    _bridging = false;
  }

  static bool _connects(_Fix a, _Fix b) => TrackLink.connects(
      a.lat, a.lng, a.sec * 1000, b.lat, b.lng, b.sec * 1000);

  /// 旧版本会不会把这两点连起来：导入文件时只看距离，录制时还要在 30 秒以内。
  bool _drawnBefore(_Fix a, _Fix b, double gap) => a.imported && b.imported
      ? gap <= math.max(_pen * 5, 50)
      : gap <= math.max(_pen * 5, 30) && b.sec - a.sec <= 30;

  bool _bridgeable(_Fix? prev, _Fix from, _Fix to, _Fix? next) {
    final gap = geo.haversineMeters(from.lat, from.lng, to.lat, to.lng);
    final sec = to.sec - from.sec;
    if (_drawnBefore(from, to, gap) ||
        !_before.contains(from.x, from.y) ||
        !_before.contains(to.x, to.y)) {
      return false;
    }
    // 小画笔手动点出来的点混在里面认不出来：连着点几下，算出来的速度快得离谱。
    if (from.imported && to.imported && gap > 100 * sec) return false;
    // 擦除记录只留半年，更早擦掉的无据可查。不过擦除会把范围里的点一起删掉，点的间隔
    // 会突然变长；本来就稀疏的记录（高速、省电档）前后间隔都差不多。
    return _nowSec - to.sec < const Duration(days: 180).inSeconds ||
        sec <= 3 * math.max(_step(prev, from), _step(to, next));
  }

  static int _step(_Fix? a, _Fix? b) {
    final sec = a == null || b == null ? 0 : b.sec - a.sec;
    return sec <= TrackLink.maxPauseSec ? sec : 0;
  }

  @override
  void add(int gx, int gy) {
    if (_before.contains(gx, gy)) {
      super.add(gx, gy);
    } else if (_bridging) {
      final key =
          FogCells.keyOf((gx & (FogCells.perAxis - 1)) >> 6, gy >> 6);
      if (_erased.contains(gx, gy) && _erasedAt[key]! >= _sec) return;
      super.add(gx, gy);
      if (!_before.blocks.containsKey(key)) bornAt[key] = _sec;
    }
  }
}
