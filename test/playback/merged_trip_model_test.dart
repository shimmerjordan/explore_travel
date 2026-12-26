import 'package:explore_journal/services/playback/merged_trip_model.dart';
import 'package:explore_journal/services/stats/record_spans.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  final t0 = DateTime(2026, 7, 8, 9, 0);
  RecordSpan span(int layer, DateTime from, int minutes) =>
      RecordSpan(layer, from, from.add(Duration(minutes: minutes)));

  const uuids = {1: 'layer-a', 2: 'layer-b', 3: ''};

  test('时间窗存得进、读得出，坏内容当没有', () {
    final segs = segmentsForSpans([span(1, t0, 30)], uuids);
    expect(segs.single.layerUuid, 'layer-a');
    final decoded = decodeTripSegments(encodeTripSegments(segs));
    expect(decoded.single.startMs, segs.single.startMs);
    expect(decodeTripSegments('not json'), isEmpty);
    expect(decodeTripSegments('[{"layer":"x"}]'), isEmpty);
    expect(decodeTripSegments('[1,2]'), isEmpty);
  });

  test('图层没有编号就存不了', () {
    expect(segmentsForSpans([span(3, t0, 5)], uuids), isEmpty);
  });

  test('存过之后记录两头又长了，照样认得；隔十分钟的另一次不会混进来', () {
    final a = span(1, t0, 30);
    final b = span(2, t0.add(const Duration(hours: 5)), 20);
    final segs = segmentsForSpans([a, b], uuids);

    final grown = span(1, t0.subtract(const Duration(minutes: 4)), 36);
    final next = span(1, t0.add(const Duration(minutes: 42)), 10);
    expect(resolveTripSpans(segs, [grown, next, b], uuids), [grown, b]);
  });

  test('同一段时间、别的图层的不算', () {
    final segs = segmentsForSpans([span(1, t0, 30)], uuids);
    expect(resolveTripSpans(segs, [span(2, t0, 30)], uuids), isEmpty);
  });
}
