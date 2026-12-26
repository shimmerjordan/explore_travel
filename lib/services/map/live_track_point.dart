/// One freshly-recorded point, pushed by the recording pipeline. Consumers
/// (playback, future overlays) can APPEND instead of re-reading every
/// TrackPoint row per tick.
typedef LiveTrackPoint = ({
  double lat,
  double lng,
  DateTime time,
  int layerId,
  double? accuracy,
});
