import 'dart:math' as math;

import '../../core/geo_math.dart' show haversineMeters;
import '../../data/db/database.dart' show AppDb, Visit;

/// 一次停留：留下来的那条到访，和别的图层里认出来的同一次。
typedef Stayed = ({Visit visit, List<Visit> twins});

/// 到访是一个图层一个图层认的。同一趟进了两个图层（手机和车机各记各的，或者导进来又留了一份），
/// 同一次停留就有好几条，只算一次：确认过的优先，其次待得久的。按开始时间排好。
List<Stayed> distinctVisits(Iterable<Visit> visits) {
  final all = visits.toList()..sort(_byStart);
  final out = <Stayed>[];
  // 时间上连成一片的才可能是同一次。几年的到访放在一起两两比太慢，一片一片来。
  for (var i = 0; i < all.length;) {
    var end = all[i].endedAt, next = i + 1;
    while (next < all.length && all[next].startedAt.isBefore(end)) {
      if (all[next].endedAt.isAfter(end)) end = all[next].endedAt;
      next++;
    }
    out.addAll(_once(all.sublist(i, next)));
    i = next;
  }
  return out..sort((a, b) => _byStart(a.visit, b.visit));
}

/// [from] 到 [to] 之间待过的每一次，用户说不是的不算。
Future<List<Visit>> staysBetween(AppDb db, DateTime from, DateTime to) async =>
    [
      for (final s in distinctVisits([
        for (final v in await db.visitsBetween(from, to))
          if (v.status != 2) v
      ]))
        s.visit
    ];

int _byStart(Visit a, Visit b) => a.startedAt.compareTo(b.startedAt);

int _lengthMs(Visit v) => v.endedAt.difference(v.startedAt).inMilliseconds;

List<Stayed> _once(List<Visit> group) {
  bool confirmed(Visit v) => v.status == 1;
  group.sort((a, b) => confirmed(a) != confirmed(b)
      ? (confirmed(a) ? -1 : 1)
      : _lengthMs(b).compareTo(_lengthMs(a)));
  final kept = <Stayed>[];
  for (final v in group) {
    final same = kept.where((k) => _same(k.visit, v)).firstOrNull;
    same == null ? kept.add((visit: v, twins: [])) : same.twins.add(v);
  }
  return kept;
}

/// 两个图层、差不多同一个地方，短的那段有一半以上和另一段重着。
bool _same(Visit a, Visit b) {
  if (a.layerId == b.layerId) return false;
  final both = math.min(a.endedAt.millisecondsSinceEpoch,
          b.endedAt.millisecondsSinceEpoch) -
      math.max(a.startedAt.millisecondsSinceEpoch,
          b.startedAt.millisecondsSinceEpoch);
  return both * 2 > math.min(_lengthMs(a), _lengthMs(b)) &&
      haversineMeters(a.lat, a.lng, b.lat, b.lng) <= 100;
}
