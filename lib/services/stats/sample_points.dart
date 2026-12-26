import 'package:drift/drift.dart' show QueryRow, Variable;

import '../../data/db/database.dart';
import '../location/point_filter.dart' show PointFlags;
import '../location/track_link.dart';

const _good = 'flags & ${PointFlags.anomaly} = 0 '
    'AND (accuracy IS NULL OR accuracy <= ${TrackLink.maxDrawableAccuracy})';

const _sql = '''
WITH RECURSIVE pick(t) AS (
  SELECT MIN(time) FROM track_points
  WHERE layer_id = ?1 AND time >= ?2 AND time <= ?3 AND $_good
  UNION ALL
  SELECT (SELECT MIN(time) FROM track_points
          WHERE layer_id = ?1 AND time >= t + ?4 AND time <= ?3 AND $_good)
  FROM pick WHERE t IS NOT NULL
  LIMIT 20000
)
SELECT id, time, lat, lng, flags FROM pick CROSS JOIN track_points
WHERE layer_id = ?1 AND time = t AND $_good ORDER BY time, id''';

/// 一个图层里每隔 [gapSec] 秒取一个画得出来的点（同一秒有几个就都要），按时间一批一批
/// 给。[from]、[to] 是起止的秒数。
///
/// 沿着（图层、时间）索引往前跳，跳过的点不用读出来，库里有几百万个点也不慢。跳过的点上记着
/// 「从这儿断开」的话也看不到了：断开前后隔得近才会漏，画出来差的是几秒里的一小截。
Stream<List<QueryRow>> samplePoints(AppDb db, int layer, int gapSec,
    {int from = -1 << 40, int to = 1 << 40}) async* {
  while (true) {
    final rows = await db.customSelect(_sql, variables: [
      for (final v in [layer, from, to, gapSec]) Variable(v)
    ]).get();
    if (rows.isEmpty) return;
    yield rows;
    from = (rows.last.data['time'] as int) + gapSec;
  }
}
