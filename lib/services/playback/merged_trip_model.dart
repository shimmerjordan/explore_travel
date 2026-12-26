import 'dart:convert';

import '../stats/record_spans.dart';

/// The referential half of a 合并记录 (see `MergedTrips` in database.dart):
/// which time windows of which layers belong to the bundle, and how those
/// windows are matched back to live [RecordSpan]s.
///
/// Layers are referenced by **uuid**, not local id — ids differ per device
/// and get remapped on sync/restore; uuids are the stable identity.
class TripSegment {
  final String layerUuid;
  final int startMs;
  final int endMs;
  const TripSegment(this.layerUuid, this.startMs, this.endMs);

  Map<String, Object> toJson() =>
      {'layer': layerUuid, 'startMs': startMs, 'endMs': endMs};

  static TripSegment? fromJson(Object? j) {
    if (j is! Map) return null;
    final layer = j['layer']?.toString() ?? '';
    final s = (j['startMs'] as num?)?.toInt();
    final e = (j['endMs'] as num?)?.toInt();
    if (layer.isEmpty || s == null || e == null || e < s) return null;
    return TripSegment(layer, s, e);
  }
}

String encodeTripSegments(Iterable<TripSegment> segs) =>
    jsonEncode([for (final s in segs) s.toJson()]);

List<TripSegment> decodeTripSegments(String raw) {
  try {
    final j = jsonDecode(raw);
    if (j is! List) return const [];
    return [
      for (final e in j)
        if (TripSegment.fromJson(e) case final s?) s,
    ];
  } catch (_) {
    return const [];
  }
}

/// 选中的几次记录各占的时间窗。首尾放宽一分钟：以后同步进来几个点，头尾挪了几秒也还
/// 对得上。
List<TripSegment> segmentsForSpans(
    Iterable<RecordSpan> spans, Map<int, String> layerUuidById) {
  const pad = 60 * 1000;
  return [
    for (final s in spans)
      if ((layerUuidById[s.layerId] ?? '').isNotEmpty)
        TripSegment(
          layerUuidById[s.layerId]!,
          s.start.millisecondsSinceEpoch - pad,
          s.end.millisecondsSinceEpoch + pad,
        ),
  ];
}

/// 合并记录里包着的那几次记录：同一个图层、时间上有重叠。两次记录之间至少隔十分钟，放宽
/// 的那一分钟碰不到旁边的。
List<RecordSpan> resolveTripSpans(
  List<TripSegment> segments,
  List<RecordSpan> all,
  Map<int, String> layerUuidById,
) =>
    [
      for (final s in all)
        if (segments.any((seg) =>
            seg.layerUuid == layerUuidById[s.layerId] &&
            s.start.millisecondsSinceEpoch < seg.endMs &&
            s.end.millisecondsSinceEpoch > seg.startMs))
          s
    ];
