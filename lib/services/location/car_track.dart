import 'dart:math' as math;
import '../../core/geo_math.dart' as geo;
import '../geo/coord_converter.dart';
import 'gps_fix.dart';
import 'track_link.dart';

/// 给定位点定时间：真实时间 = 开机计时 + 开机时刻。
///
/// 车机刚通电时系统钟可能还停在旧日期，有的车机干脆拿系统钟充当定位时间。开机计时只会往前
/// 走，拿它推算出来的时间就不会倒流；要弄清的只有「哪一刻开的机」。
class FixClock {
  /// 比这更早的时间一定是钟还没校。
  static final int _earliestMs = DateTime.utc(2026).millisecondsSinceEpoch;
  static const _jitterMs = 2000;
  static const _agreeMs = 2 * 60 * 1000;

  /// 校时往回拨在这个范围内就不跟：跟了时间会倒退，轨迹要来回折。
  static const _smallStepMs = 60 * 60 * 1000;

  int? _source;
  int _boot = 0;
  int? _next;
  int _seen = 0;

  /// 上一次 [bootTime] 是不是把时间改到了另一个日子，前后的点不能再连。
  bool jumped = false;

  void reset() {
    _source = _next = null;
    _seen = 0;
  }

  /// 开机时刻；还定不下来时返回空，调用方先把点留着。
  int? bootTime(GpsFix f) {
    jumped = false;
    final byFix = f.timeMs - f.elapsedMs;
    final source = _source;
    if (source != null && (byFix - source).abs() <= _jitterMs) {
      _seen = 0;
      return _boot;
    }
    final same = _seen > 0 && (byFix - _next!).abs() <= _jitterMs;
    _next = byFix;
    _seen = same ? _seen + 1 : 1;

    bool sane(int boot) => boot + f.elapsedMs >= _earliestMs;
    if (source != null) {
      // 单个乱跳的时间戳不算数，连着几个点都这么说才信。
      if (_seen < 5) return null;
      final back = _boot - byFix;
      if (!sane(byFix) || (back > 0 && back < _smallStepMs)) {
        return _follow(byFix, _boot);
      }
      // 两边的钟走久了会差出几秒，跟上就行，不必断开。
      jumped = (byFix - _boot).abs() > _agreeMs;
      return _follow(byFix, byFix);
    }
    if (sane(byFix)) {
      // 卫星时间和系统钟对得上就不用等；对不上时给系统钟半分钟校时，再不行听卫星的。
      final agree = (byFix - f.systemBootMs).abs() <= _agreeMs;
      return agree || _seen >= 30 ? _follow(byFix, byFix) : null;
    }
    if (_seen >= 30 && sane(f.systemBootMs)) {
      return _follow(byFix, f.systemBootMs);
    }
    // 两边都是旧日期。等满五分钟还没人校时，日期错着也比把路丢了强。
    return _seen >= 300 ? _follow(byFix, byFix) : null;
  }

  int _follow(int source, int boot) {
    _source = source;
    _seen = 0;
    return _boot = boot;
  }
}

class _Point {
  final GpsFix fix;
  final double lat, lng;
  final int timeMs;
  final double? accuracy;

  /// 米/秒；空表示还不知道。设备报零也先当不知道，见 [CarTrack._motion]。
  double? speed;
  double? heading;
  _Point(this.fix, this.lat, this.lng, this.timeMs, this.accuracy)
      : speed = (fix.speed ?? 0) > 0 ? fix.speed : null,
        heading = fix.heading;

  double distanceTo(_Point o) => geo.haversineMeters(lat, lng, o.lat, o.lng);
  double secondsTo(_Point o) => (o.timeMs - timeMs) / 1000;
}

/// 把车机一秒一个的原始定位整理成该记下来的轨迹点。纯逻辑，不碰平台。
///
/// 依次做五件事：识别睡眠、定时间、挡跳点、停车时不让抖动变成里程、按需抽稀。
class CarTrack {
  CarTrack({this.gcj02 = false});

  /// 设备给的就是火星坐标，换算回 WGS-84 再存。
  final bool gcj02;

  /// 汽车到不了的速度（252 km/h）。
  static const _maxSpeed = 70.0;

  /// 停着的时候也隔一会儿报一次原地：一是能看出在这儿待了多久，二是超过
  /// `TrackLink.maxPauseSec` 没有点就会断开，堵车不该断。
  static const _parkedEvery = 60.0;

  static const _maxRecent = 12;

  final _clock = FixClock();
  final _untimed = <GpsFix>[];
  final _pending = <_Point>[];
  final _recent = <_Point>[];
  _Point? _last, _written, _parked;
  int? _slept;
  int _still = 0, _moving = 0, _zeros = 0;
  bool _break = false, _givesSpeed = false;
  double? _prevAccuracy;
  int _sameAccuracy = 0;

  /// 睡过几次、挡掉多少跳点，给设备信息页看。
  int sleeps = 0, rejected = 0;

  /// 车没在动。
  bool get parked => _parked != null;

  /// [f] 被采纳了的话，车此刻在哪儿。直路上五秒才记一个点，停着时一分钟才记一个，中间这些
  /// 也要给地图，位置才跟得上车、也不会显示成没有定位。误差照设备报的给，只用来显示信号。
  ({double lat, double lng, double? accuracy, int timeMs})? placed(GpsFix f) {
    final p = _last;
    if (p == null || !identical(p.fix, f)) return null;
    final at = _parked ?? p;
    return (lat: at.lat, lng: at.lng, accuracy: f.accuracy, timeMs: p.timeMs);
  }

  /// 交进一个原始定位，返回这时该记下来的点（多数时候没有）。字段与录制缓冲一致；
  /// `brk` 表示不能和上一个点连起来。
  List<Map<String, dynamic>> add(GpsFix f) {
    final slept = _slept;
    final prev =
        _untimed.lastOrNull ?? _pending.lastOrNull?.fix ?? _last?.fix;
    final since = prev == null ? null : f.elapsedMs - prev.elapsedMs;
    final nap = slept == null ? 0 : f.sleptMs - slept;
    // 离上一个还没有睡的那么久：是睡前最后那个，睡醒才送到，或者又送了一遍。它还算睡前的，
    // 断开留给下一个。
    final early = since != null && since >= 0 && since < nap;
    if (!early) _slept = f.sleptMs;
    // 刚开机就开始记：熄火断电前停在哪儿、到现在挪了多远都不知道，不能连成一条直线。开机
    // 久了的不用管，时间隔得远本来就连不上。
    if (slept == null && f.elapsedMs < TrackLink.maxPauseSec * 1000) {
      _break = true;
    }
    if (nap > 5000 && !early) {
      sleeps++;
      _clock.reset();
      _untimed.clear();
      _cut();
    } else if (since != null && since <= 0) {
      return const [];
    }

    final boot = _clock.bootTime(f);
    _untimed.add(f);
    if (boot == null) return const [];
    if (_clock.jumped) _cut();
    final out = <Map<String, dynamic>>[];
    for (final g in _untimed) {
      _place(_point(g, boot + g.elapsedMs), out);
    }
    _untimed.clear();
    return out;
  }

  /// 从这里重新开始，不和前面的路连起来。
  void _cut() {
    _pending.clear();
    _recent.clear();
    _last = _written = _parked = null;
    _still = _moving = 0;
    _break = true;
  }

  _Point _point(GpsFix f, int timeMs) {
    final at = gcj02
        ? CoordConverter.gcj02ToWgs84(f.lat, f.lng)
        : (lat: f.lat, lng: f.lng);
    return _Point(f, at.lat, at.lng, timeMs, _credible(f.accuracy));
  }

  /// 有的车机不管信号好坏一律报同一个精度（同平台见过 7 颗星也报 1 米）。连着十个点
  /// 一字不差就当它没说：既不能凭它放行，也不能凭它把点全扔了。
  double? _credible(double? accuracy) {
    if (accuracy == null || !accuracy.isFinite || accuracy <= 0) return null;
    _sameAccuracy = accuracy == _prevAccuracy ? _sameAccuracy + 1 : 0;
    _prevAccuracy = accuracy;
    return _sameAccuracy >= 10 ? null : accuracy;
  }

  void _place(_Point p, List<Map<String, dynamic>> out) {
    final last = _last;
    if (last != null && last.secondsTo(p) <= 10 && _plausible(last, p)) {
      rejected += _pending.length;
      _pending.clear();
      _accept(p, out);
      return;
    }
    // 刚开始、出隧道，或者和刚才的位置对不上：先看后面几个点认不认它。
    if (_pending.isNotEmpty && !_plausible(_pending.last, p)) {
      rejected += _pending.length;
      _pending.clear();
    }
    _pending.add(p);
    final reachable = last == null || _reachable(last, _pending.first);
    if (_pending.length < (reachable ? 3 : 10)) return;
    if (!reachable) {
      _break = true;
      _parked = null;
    }
    final accepted = [..._pending];
    _pending.clear();
    _recent.clear();
    for (final q in accepted) {
      _accept(q, out);
    }
  }

  static bool _reachable(_Point a, _Point b) =>
      a.distanceTo(b) <= _maxSpeed * a.secondsTo(b) + 30;

  /// 从 [a] 按当时的车速车向推算过去，[b] 落得合不合理。允许的误差是定位本身的飘动，加上
  /// 这段时间里猛加速、急刹或拐弯能差出来的距离。
  static bool _plausible(_Point a, _Point b) {
    if (!_reachable(a, b)) return false;
    final speed = a.speed, heading = a.heading;
    if (speed == null) return true;
    final dt = a.secondsTo(b);
    final slack = 30 + math.min(6 * dt * dt, 30 + 20 * dt);
    if (heading == null || speed < 3) {
      return a.distanceTo(b) <= speed * dt + slack;
    }
    final run = speed * dt / 111320;
    final rad = heading * math.pi / 180;
    final lat = a.lat + run * math.cos(rad);
    final lng = a.lng + run * math.sin(rad) / math.cos(a.lat * math.pi / 180);
    return geo.haversineMeters(lat, lng, b.lat, b.lng) <= slack;
  }

  void _accept(_Point p, List<Map<String, dynamic>> out) {
    _recent.add(p);
    if (_recent.length > _maxRecent) _recent.removeAt(0);
    _motion(p);
    _last = p;

    final speed = p.speed ?? 0;
    final parked = _parked;
    if (parked != null) {
      _moving = speed >= 1.5 ? _moving + 1 : 0;
      final away = parked.distanceTo(p);
      // 推算出来的车速不那么可信，还要看是不是真的离开了原地。
      if (away <= 50 && (_moving < 2 || !_givesSpeed && away <= 25)) {
        if (_written!.secondsTo(p) >= _parkedEvery) {
          _write(_Point(p.fix, parked.lat, parked.lng, p.timeMs, parked.accuracy),
              out);
        }
        return;
      }
      _parked = null;
      _still = 0;
    }
    _still = speed < 1 ? _still + 1 : 0;
    if (_still >= 5) {
      _parked = p;
      _moving = 0;
      p.speed = 0;
      _write(p, out);
      return;
    }
    if (_worthWriting(p)) _write(p, out);
  }

  /// 设备没给速度、方向，就用前后几个点推算。报零有两种：真停着，和压根不会报。报过不是零
  /// 的就先信它是停着；可要是连着十来个零、位置却一直在往前挪，那是只在刚定上位时给过一次。
  void _motion(_Point p) {
    final given = p.fix.speed ?? 0;
    final derived = _derivedSpeed();
    _zeros = given > 0 ? 0 : _zeros + 1;
    if (given > 0) {
      _givesSpeed = true;
    } else if (_zeros >= _maxRecent && (derived ?? 0) > 5) {
      _givesSpeed = false;
    }
    p.speed = _givesSpeed ? given : derived;
    // 静止时芯片给的方向是乱的，推算的也是，都沿用开着的时候那个。
    final heading = p.fix.heading;
    if ((p.speed ?? 0) < 1.5) {
      p.heading = _last?.heading;
    } else if (heading != null && heading != 0) {
      p.heading = heading;
    } else {
      // 隔开十五米再连线看朝向，近了全是飘动。
      final from =
          _recent.reversed.where((q) => q.distanceTo(p) >= 15).firstOrNull;
      p.heading = from == null ? _last?.heading : _bearing(from, p);
    }
  }

  /// 最近十来秒前后两半的平均位置差出来的速度。单个点自己就会飘几米，直接拿两个点相减，
  /// 停着也像在走；平均之后飘动才抵得掉。点太少时说不准，为空。
  double? _derivedSpeed() {
    final half = _recent.length ~/ 2;
    if (half < 2) return null;
    var lat = 0.0, lng = 0.0, ms = 0;
    for (var i = 0; i < half; i++) {
      final a = _recent[i], b = _recent[_recent.length - 1 - i];
      lat += b.lat - a.lat;
      lng += b.lng - a.lng;
      ms += b.timeMs - a.timeMs;
    }
    final at = _recent.last;
    return geo.haversineMeters(
            at.lat, at.lng, at.lat + lat / half, at.lng + lng / half) /
        (ms / half / 1000);
  }

  /// 一秒一个点全存，一年就是几百万行。直路上五秒一个、拐弯时加密，画出来是同一条线。
  bool _worthWriting(_Point p) {
    final w = _written;
    if (w == null || _break) return true;
    final moved = w.distanceTo(p);
    if (w.secondsTo(p) >= 5 || moved >= 60) return true;
    final a = w.heading, b = p.heading;
    if (a == null || b == null || moved < 8) return false;
    return ((b - a + 540) % 360 - 180).abs() >= 12;
  }

  void _write(_Point p, List<Map<String, dynamic>> out) {
    out.add({
      'lat': p.lat,
      'lng': p.lng,
      'timeMs': p.timeMs,
      'accuracy': p.accuracy,
      'altitude': p.fix.altitude,
      'speed': p.speed ?? 0.0,
      'heading': p.heading ?? 0.0,
      if (_break) 'brk': true,
    });
    _break = false;
    _written = p;
  }

  static double _bearing(_Point a, _Point b) {
    final dLat = b.lat - a.lat;
    final dLng = (b.lng - a.lng) * math.cos(a.lat * math.pi / 180);
    return (math.atan2(dLng, dLat) * 180 / math.pi + 360) % 360;
  }
}
