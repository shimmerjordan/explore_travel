import 'point_filter.dart';
import 'track_link.dart';

/// 一个点接一个点地判噪点，记着上一个好点。录制、收缓冲、导入都用它，结论才一致。
///
/// 只拿上一个好点比的话，那个「好点」自己要是错的（刚开始记录时系统给的第一个位置偏到了
/// 别的城市），后面真正的路就全成了瞬移，要等上一小时才重新算数。所以连着几个点互相对得上、
/// 而且比支持原来那处的点还多时，改信它们。
class NoiseGate {
  PointSample? _last, _odd;
  int _support = 0, _odds = 0;
  bool _cut = false;

  /// 上一个好点。
  PointSample? get last => _last;

  /// 断开了，还没等到能用的点来记它。
  bool get cut => _cut;

  /// 从这里断开。接下来的点自己不能用的话，断开记在下一个能用的点上。
  void interrupt() {
    _cut = true;
    _last = _odd = null;
    _support = _odds = 0;
  }

  /// [p] 入库时该带的 [PointFlags]，根本不该进库的返回空。
  int? next(PointSample p) {
    final verdict = PointFilter.judge(p, prev: _last);
    if (verdict == PointVerdict.drop) return null;
    var support = _supportFor(p);
    if (verdict == PointVerdict.anomaly) {
      _doubt(p);
      if (!_outvoted) return PointFlags.anomaly;
      support = _odds;
      _cut = true;
    }
    final flags = _cut ? PointFlags.segmentStart : 0;
    _trust(p, support);
    return flags;
  }

  /// 库里已经有的点，当时判成 [flags]：不重判，只把状态接上。
  void resume(PointSample p, int flags) {
    if (flags & PointFlags.anomaly != 0) return _doubt(p);
    final support = _supportFor(p);
    if (flags & PointFlags.segmentStart == 0) return _trust(p, support);
    _doubt(p);
    // 是前面几个跳点和它对得上、改信了它们，那几个也算支持；不然就是断开后的头一个。
    _trust(p, _outvoted ? _odds : 1);
  }

  /// 算上 [p] 有几个点支持它这一处。隔了很久或者一下子到了远处的，前面走过的路说明不了它
  /// 对不对，从头数。
  int _supportFor(PointSample p) {
    final a = _last;
    return a != null &&
            TrackLink.connects(a.lat, a.lng, a.timeMs, p.lat, p.lng, p.timeMs)
        ? _support + 1
        : 1;
  }

  /// 对得上的跳点已经比支持原来那处的还多，该改信它们了。
  bool get _outvoted => _odds >= 3 && _odds > _support;

  void _doubt(PointSample p) {
    final odd = _odd;
    final agrees =
        odd != null && PointFilter.judge(p, prev: odd) == PointVerdict.keep;
    _odds = agrees ? _odds + 1 : 1;
    _odd = p;
  }

  void _trust(PointSample p, int support) {
    _last = p;
    _support = support;
    _cut = false;
    _odd = null;
    _odds = 0;
  }
}

/// 本机正在录的这条路在一个图层里走到哪儿了：噪点判到哪个点、线画到哪个点。
///
/// 实时一个个来的、从缓冲整批收进来的，都接在同一条后头，画出来才会一样。
class Trail {
  final _gate = NoiseGate();
  PointSample? _drawn;

  /// 上一个好点。
  PointSample? get last => _gate.last;

  /// 见 [NoiseGate.cut]。
  bool get cut => _gate.cut;

  /// 从这里断开，下一个点不和前面的连。
  void interrupt() => _gate.interrupt();

  /// 接上一个新点；根本不该进库的返回空。
  TrailStep? add(PointSample p) {
    final flags = _gate.next(p);
    return flags == null ? null : _draw(p, flags);
  }

  /// 接上一个库里已经有的点：当时判成什么就是什么。重判一遍的话，这次少看了前面的点，结论
  /// 可能不同，线就和库里的点对不上了。
  TrailStep resume(PointSample p, int flags) {
    _gate.resume(p, flags);
    return _draw(p, flags);
  }

  TrailStep _draw(PointSample p, int flags) {
    if (flags & PointFlags.segmentStart != 0) _drawn = null;
    if (!TrackLink.drawable(flags: flags, accuracy: p.accuracy)) {
      return (flags: flags, line: const []);
    }
    final a = _drawn;
    _drawn = p;
    final joined = a != null &&
        TrackLink.connects(a.lat, a.lng, a.timeMs, p.lat, p.lng, p.timeMs);
    return (
      flags: flags,
      line: [if (joined) (a.lat, a.lng), (p.lat, p.lng)],
    );
  }
}

/// [line] 是这一步该画的：从上一个点连过来的一截，或者只有它自己；画不了的点是空的。
typedef TrailStep = ({int flags, List<(double lat, double lng)> line});
