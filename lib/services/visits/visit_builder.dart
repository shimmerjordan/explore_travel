import 'dart:math' as math;

import 'package:drift/drift.dart';

import '../../core/geo_math.dart' show haversineMeters;
import '../../data/db/database.dart';
import 'confidence_scorer.dart';
import 'stay_detector.dart';

/// 还没查到名字的地点先叫这个。
const kUnnamedPlace = '未命名地点';

/// 到访识别里读写库的那一半：读轨迹、认出停留、归到地点、写进到访表。几十万个点读出来再算，
/// 不能占着界面，所以整个在后台 isolate 里跑，由 `VisitEngine` 一步步推着走。
///
/// 机器认出来的到访（没确认、没删）随时可以重算；用户处理过的不改也不重复提，只在确认之后
/// 还待在原地时接着拉长。
class VisitBuilder {
  VisitBuilder(this.db, this.params);
  final AppDb db;
  final StayParams params;

  /// 写在每条机器认出来的到访上，换算法时好分辨。
  static const detectionVersion = 1;

  /// 一步最多往前算多少个新点。
  static const batch = 100000;

  /// 一次重算最长多少秒：这段时间的点要一起放进内存。
  static const _maxSpan = 7 * 86400;

  static const _placeRadius = 50.0;

  // ─── 算到哪儿了 ───

  /// 算过的最后一个轨迹点和最后一条到访的编号。
  ///
  /// 记编号不记时间：编号只增不减，几年前的行程今天才导入，编号也排在后面，自然轮得到它。
  /// 到访被清空、两个图层的轨迹混到一起时，这条记录会被删掉，从头再来。
  Future<(int, int)> _mark() async {
    final raw = await db.readMeta(LocalMeta.visitsKey);
    if (raw == null) return (0, 0);
    final parts = raw.split(',');
    return (int.parse(parts[0]), int.parse(parts[1]));
  }

  /// 没算过的多得一步走不完。
  Future<bool> farBehind() async {
    final last = await db
        .customSelect('SELECT MAX(id) AS id FROM track_points')
        .getSingle();
    return (last.readNullable<int>('id') ?? 0) - (await _mark()).$1 > batch;
  }

  /// 往前算一步：到访变没变，后面还有没有。中途断电，下次从这一步重来，结果一样。
  Future<({bool changed, bool more})> step() async {
    final (points, visits) = await _mark();
    final days = await db.customSelect(
      'SELECT layer_id, MIN(t) AS lo, MAX(t) AS hi, MAX(id) AS id, '
      'COUNT(*) AS n FROM ('
      'SELECT id, layer_id, time / 86400 AS day, '
      'CASE WHEN flags & 1 = 0 THEN time END AS t '
      'FROM track_points WHERE id > ? ORDER BY id LIMIT $batch) '
      'GROUP BY layer_id, day',
      variables: [Variable.withInt(points)],
    ).get();
    // 别的设备上处理过的到访刚同步过来，那一段也要重看：这边自己认出来的得让给它。
    final fresh = await db.customSelect(
      'SELECT id, layer_id, started_at AS lo, ended_at AS hi, '
      'status <> 0 OR deleted_at IS NOT NULL AS handled '
      'FROM visits WHERE id > ?',
      variables: [Variable.withInt(visits)],
    ).get();

    final dirty = [
      for (final r in [...days, ...fresh.where((r) => r.read<bool>('handled'))])
        // 整天都是漂移点的没有起止
        if (r.readNullable<int>('lo') case final lo?)
          (layer: r.read<int>('layer_id'), lo: lo, hi: r.read<int>('hi')),
    ]..sort((a, b) => a.layer != b.layer ? a.layer - b.layer : a.lo - b.lo);
    // 挨着的并成一段：每段都要连前后文一起读，分得太碎就重复读得多。
    final spans = <({int layer, int lo, int hi})>[];
    for (final d in dirty) {
      final last = spans.lastOrNull;
      final hi = math.max(last?.hi ?? 0, d.hi);
      if (last != null &&
          last.layer == d.layer &&
          d.lo - last.hi < 86400 &&
          hi - last.lo < _maxSpan) {
        spans.last = (layer: last.layer, lo: last.lo, hi: hi);
      } else {
        spans.add(d);
      }
    }
    var changed = false;
    for (final s in spans) {
      changed |= await _redo(s.layer, s.lo, s.hi);
    }

    if (days.isNotEmpty || fresh.isNotEmpty) {
      int last(List<QueryRow> rows, int mark) =>
          rows.fold(mark, (m, r) => math.max(m, r.read<int>('id')));
      await db.writeMeta(
          LocalMeta.visitsKey, '${last(days, points)},${last(fresh, visits)}');
    }
    final more = days.fold(0, (n, r) => n + r.read<int>('n')) == batch;
    if (!more) changed |= await _dropBaseless();
    return (changed: changed, more: more);
  }

  /// 轨迹被擦掉了，凭它认出来的到访也不能留着。
  Future<bool> _dropBaseless() async =>
      await db.customUpdate(
        'DELETE FROM visits WHERE status = 0 AND deleted_at IS NULL '
        'AND NOT EXISTS (SELECT 1 FROM track_points p '
        'WHERE p.layer_id = visits.layer_id '
        'AND p.time BETWEEN visits.started_at AND visits.ended_at)',
        updates: {db.visits},
        updateKind: UpdateKind.delete,
      ) >
      0;

  // ─── 重算一段 ───

  /// 每个图层都重算 [from] 到 [to]（秒），返回到访变没变。
  Future<bool> redo(int from, int to) async {
    var changed = false;
    for (final l in await db.allLayers()) {
      changed |= await _redo(l.id, from, to);
    }
    return changed;
  }

  Future<bool> _redo(int layer, int from, int to) async {
    final (lo, hi) = await _context(layer, from, to);
    final stays = detectStays(await _points(layer, lo, hi), params: params);
    return db.transaction(() => _store(layer, from, to, lo, hi, stays));
  }

  /// 要看清 [from] 到 [to]，得连着前后哪一段一起看。
  Future<(int, int)> _context(int layer, int from, int to) async {
    // 停在原地、隔了几天才又有记录的要接成一段，所以离得最近的那次记录也得看：往外多看一段
    // 时间，记录稀稀拉拉的至少多看几十个点。
    Future<List<int>> beyond(String op, String order, int at) async {
      final rows = await db.customSelect(
        'SELECT time FROM track_points WHERE layer_id = ? AND time $op ? '
        'AND flags & 1 = 0 ORDER BY time $order LIMIT 50',
        variables: [Variable.withInt(layer), Variable.withInt(at)],
      ).get();
      final times = [for (final r in rows) r.read<int>('time')];
      return times.isEmpty || (times.first - at).abs() > params.bridgeCapS
          ? [at]
          : times;
    }

    final before = await beyond('<', 'DESC', from);
    final after = await beyond('>', 'ASC', to);
    var lo = math.min(before.last, before.first - params.sweepGapS);
    var hi = math.max(after.last, after.first + params.sweepGapS);
    // 已经记下的到访要整段重看，只看一半会把它截短。
    for (;;) {
      var (a, b) = (lo, hi);
      for (final v in await _visits(layer, lo, hi)) {
        a = math.min(a, _sec(v.startedAt));
        b = math.max(b, _sec(v.endedAt));
      }
      if (a == lo && b == hi) return (lo, hi);
      (lo, hi) = (a, b);
    }
  }

  Future<List<Visit>> _visits(int layer, int lo, int hi) => db.visitsBetween(
      DateTime.fromMillisecondsSinceEpoch(lo * 1000),
      DateTime.fromMillisecondsSinceEpoch(hi * 1000),
      includeDeleted: true,
      layerIds: [layer]);

  static int _sec(DateTime t) => t.millisecondsSinceEpoch ~/ 1000;

  /// 一页一页地读，免得一条查询占着库太久，录制那边等着写。
  Future<List<StayPoint>> _points(int layer, int lo, int hi) async {
    const page = 20000;
    final out = <StayPoint>[];
    var (time, id) = (lo, 0);
    for (;;) {
      final rows = await db.customSelect(
        'SELECT id, lat, lng, time, accuracy FROM track_points '
        'WHERE layer_id = ? AND (time, id) > (?, ?) AND time <= ? '
        'AND flags & 1 = 0 ORDER BY time, id LIMIT $page',
        variables: [
          for (final v in [layer, time, id, hi]) Variable.withInt(v),
        ],
      ).get();
      for (final r in rows) {
        out.add(StayPoint(r.read<double>('lat'), r.read<double>('lng'),
            r.read<int>('time') * 1000,
            accuracy: r.readNullable<double>('accuracy')));
      }
      if (rows.length < page) return out;
      time = rows.last.read<int>('time');
      id = rows.last.read<int>('id');
    }
  }

  // ─── 写进库 ───

  /// [stays] 是 [lo] 到 [hi] 里认出来的停留；只有碰到 [from] 到 [to] 的才动，两头是拿来
  /// 看前因后果的，那里原来的结果留着。
  Future<bool> _store(
      int layer, int from, int to, int lo, int hi, List<Stay> stays) async {
    final rows = await _visits(layer, lo, hi);
    bool machine(Visit v) => v.status == 0 && v.deletedAt == null;
    final old = rows.where(machine).toList();
    final handled = [for (final v in rows) if (!machine(v)) v];

    // 新的停留可能把前后几条旧的接到一起，旧的也可能被拆开，牵连到哪儿就动到哪儿。
    final all = [
      for (final v in old) (_sec(v.startedAt), _sec(v.endedAt)),
      for (final s in stays) (s.startMs ~/ 1000, s.endMs ~/ 1000),
    ];
    var (a, b) = (from, to);
    bool touched(int start, int end) => start <= b && end >= a;
    for (var grew = true; grew;) {
      grew = false;
      for (final (start, end) in all) {
        if (touched(start, end) && (start < a || end > b)) {
          a = math.min(a, start);
          b = math.max(b, end);
          grew = true;
        }
      }
    }
    old.removeWhere((v) => !touched(_sec(v.startedAt), _sec(v.endedAt)));

    var changed = false;
    for (final s in stays) {
      if (!touched(s.startMs ~/ 1000, s.endMs ~/ 1000)) continue;
      final settled = await _settle(s, handled);
      if (settled != null) {
        changed |= settled;
        continue;
      }
      final place = await _placeFor(s);
      // 同一次停留变长了就改原来那条，界面上正开着的菜单还认得它。
      final i = old.indexWhere((v) => _sec(v.startedAt) == s.startMs ~/ 1000);
      final was = i < 0 ? null : old.removeAt(i);
      if (was != null &&
          _sec(was.endedAt) == s.endMs ~/ 1000 &&
          was.pointCount == s.count &&
          was.placeId == place.id) {
        continue;
      }
      final confidence = ConfidenceScorer.score(
        durationS: s.durationS,
        count: s.count,
        radiusM: s.radiusM,
        stayRadiusM: params.radiusM,
        medianAccM: s.medianAccM,
        bridgedFraction: s.bridgedFraction,
        placeMatch: place.source == 1 ? PlaceMatch.manual : PlaceMatch.auto,
        minPoints: params.minPoints,
      );
      final row = VisitsCompanion.insert(
        placeId: Value(place.id),
        layerId: layer,
        startedAt: DateTime.fromMillisecondsSinceEpoch(s.startMs),
        endedAt: DateTime.fromMillisecondsSinceEpoch(s.endMs),
        lat: s.lat,
        lng: s.lng,
        radius: s.radiusM,
        pointCount: s.count,
        bridgedSec: Value(s.bridgedS),
        confidence: Value(confidence.score),
        confidenceJson: Value(confidence.toJson()),
        detectionVersion: const Value(detectionVersion),
        createdAt: was?.createdAt ?? DateTime.now(),
      );
      await (was == null
          ? db.insertVisits([row])
          : db.updateVisit(was.id, row));
      changed = true;
    }
    await db.deleteMachineVisits([for (final v in old) v.id]);
    return changed || old.isNotEmpty;
  }

  /// 用户处理过这段停留的话就不再提，返回到访变没变；没处理过返回 null。
  Future<bool?> _settle(Stay s, List<Visit> handled) async {
    var dismissed = false;
    final confirmed = <Visit>[];
    for (final v in handled) {
      final both = math.min(s.endMs, v.endedAt.millisecondsSinceEpoch) -
          math.max(s.startMs, v.startedAt.millisecondsSinceEpoch);
      if (both <= 0) continue;
      if (v.status == 1 &&
          v.deletedAt == null &&
          haversineMeters(v.lat, v.lng, s.lat, s.lng) <= params.radiusM) {
        confirmed.add(v);
      } else if (both * 2 > s.endMs - s.startMs) {
        dismissed = true;
      }
    }
    if (confirmed.isEmpty) return dismissed ? false : null;
    // 分成几段确认过的照用户的来，不去合并。
    if (confirmed.length > 1) return false;
    final v = confirmed.single;
    final start = math.min(s.startMs, v.startedAt.millisecondsSinceEpoch);
    final end = math.max(s.endMs, v.endedAt.millisecondsSinceEpoch);
    if (end - start <= v.endedAt.difference(v.startedAt).inMilliseconds) {
      return false;
    }
    // 不盖修改时间：这是照轨迹推出来的，每台设备都会自己推，不能压过别的设备上刚改的。
    await (db.update(db.visits)..where((t) => t.id.equals(v.id)))
        .write(VisitsCompanion(
      startedAt: Value(DateTime.fromMillisecondsSinceEpoch(start)),
      endedAt: Value(DateTime.fromMillisecondsSinceEpoch(end)),
      pointCount: Value(s.count),
      bridgedSec: Value(s.bridgedS),
    ));
    return true;
  }

  /// 离得最近、圈得住这段停留的地点：用户起过名的优先，其次去得最多的。没有就新建一个，
  /// 名字回头再查。
  Future<Place> _placeFor(Stay s) async {
    const perDegree = 110000.0;
    // 先按方框粗筛，圆的边界下面再算准。
    final near = await db.customSelect(
      'SELECT p.*, (SELECT COUNT(*) FROM visits v WHERE v.place_id = p.id '
      'AND v.deleted_at IS NULL AND v.status <> 2) AS n FROM places p '
      'WHERE ABS(p.lat - ?1) * $perDegree <= MAX(p.radius, $_placeRadius) '
      'AND ABS(p.lng - ?2) * ?3 <= MAX(p.radius, $_placeRadius)',
      variables: [
        Variable.withReal(s.lat),
        Variable.withReal(s.lng),
        Variable.withReal(perDegree * math.cos(s.lat * math.pi / 180)),
      ],
    ).get();
    Place? best;
    var bestScore = -1.0;
    for (final r in near) {
      final p = db.places.map(r.data);
      final reach = math.max(p.radius, _placeRadius);
      final d = haversineMeters(s.lat, s.lng, p.lat, p.lng);
      if (d > reach) continue;
      final score =
          (p.source == 1 ? 1e6 : 0) + r.read<int>('n') * 1e3 + (reach - d);
      if (score > bestScore) (best, bestScore) = (p, score);
    }
    if (best != null) return best;
    // 不记修改时间：同步时谁新听谁的，机器起的名字不能盖掉别的设备上用户起的。
    final id = await db.insertPlace(PlacesCompanion.insert(
      name: kUnnamedPlace,
      lat: s.lat,
      lng: s.lng,
      radius: Value(math.max(s.radiusM, _placeRadius)),
      createdAt: DateTime.now(),
    ));
    return (db.select(db.places)..where((p) => p.id.equals(id))).getSingle();
  }
}
