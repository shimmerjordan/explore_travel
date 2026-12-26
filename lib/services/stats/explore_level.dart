import 'dart:math' as math;

/// 探索等级，按点亮的面积算：升到第 L 级一共要 `基数 × L(L−1)/2` km²。头几级走一两趟
/// 就有，越往后越要真的出远门。
class ExploreLevel {
  const ExploreLevel._(this.level, this.progress, this.remaining);

  factory ExploreLevel.forArea(double km2) {
    final area = math.max(0.0, km2);
    double reach(int level) => _baseKm2 * level * (level - 1) / 2;
    final level =
        math.max(1, ((1 + math.sqrt(1 + 8 * area / _baseKm2)) / 2).floor());
    final from = reach(level), to = reach(level + 1);
    return ExploreLevel._(level, ((area - from) / (to - from)).clamp(0.0, 1.0),
        math.max(0.0, to - area));
  }

  /// 升第一级要的面积，走两三公里新路就够。
  ///
  /// 老用户的等级是拿 50 米画笔画出来的粗迷雾攒的，同一条路的面积最多是细线的 25 倍，
  /// 所以这个数不能大过当时的 0.5 的二十五分之一，不然迷雾改细以后他们会掉级。
  static const _baseKm2 = 0.02;

  final int level;

  /// 这一级走了多少，0..1。
  final double progress;

  /// 离下一级还差多少 km²。
  final double remaining;
}
