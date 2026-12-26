import 'dart:async';

import 'package:flutter/widgets.dart';

/// 「缩到最小后再缩三次，进 3D 地球」的计数。
///
/// 双指捏合、网页滚轮、「−」按钮三条路都汇到 [attempt]。值是已经缩了几次，0 表示
/// 没在尝试；提示条和「−」按钮只听这个值，地图本身不用跟着重建。
class GlobeGesture extends ValueNotifier<int> {
  GlobeGesture({required this.onEnter}) : super(0);

  static const int needed = 3;
  final VoidCallback onEnter;

  bool _atFloor = false;
  Timer? _forget;
  final Map<int, Offset> _fingers = {};
  double? _pinchFrom;

  /// 地图是不是已经缩到最小。放大一点就重新算。
  set atFloor(bool v) {
    _atFloor = v;
    if (!v) _reset();
  }

  int get left => needed - value;

  void attempt() {
    _forget?.cancel();
    if (value + 1 >= needed) {
      _reset();
      onEnter();
      return;
    }
    value++;
    // 停下来就不算了，免得隔了很久的两次误触凑成一次。
    _forget = Timer(const Duration(seconds: 4), _reset);
  }

  void _reset() {
    _forget?.cancel();
    _forget = null;
    value = 0;
  }

  bool get touching => _fingers.isNotEmpty;

  void pointerDown(PointerDownEvent e) {
    _fingers[e.pointer] = e.position;
    _pinchFrom = _spread();
  }

  void pointerMove(PointerMoveEvent e) {
    if (!_fingers.containsKey(e.pointer)) return;
    _fingers[e.pointer] = e.position;
    final from = _pinchFrom;
    final now = _spread();
    if (!_atFloor || from == null || now == null || now >= from * 0.72) return;
    _pinchFrom = null; // 一次捏合只算一次
    attempt();
  }

  void pointerUp(PointerEvent e) {
    _fingers.remove(e.pointer);
    _pinchFrom = null;
  }

  double? _spread() {
    if (_fingers.length != 2) return null;
    final p = _fingers.values.toList();
    return (p[0] - p[1]).distance;
  }

  @override
  void dispose() {
    _forget?.cancel();
    super.dispose();
  }
}
