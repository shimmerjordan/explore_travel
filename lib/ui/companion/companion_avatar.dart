import 'dart:math' as math;

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../app/providers.dart';

const _kFaceTeal = Color(0xFF4DB6AC);
const _kFaceDark = Color(0xFF12303A);
const _kFaceAmber = Color(0xFFF2B457);

/// 8×8 的像素脸。0 透明 · 1 青绿 · 2 深色 · 3 白 · 4 琥珀
const _kFaceSprite = <List<int>>[
  [0, 0, 0, 4, 4, 0, 0, 0],
  [0, 1, 1, 1, 1, 1, 1, 0],
  [1, 1, 1, 1, 1, 1, 1, 1],
  [1, 3, 3, 1, 1, 3, 3, 1],
  [1, 3, 2, 1, 1, 3, 2, 1],
  [1, 1, 1, 1, 1, 1, 1, 1],
  [0, 1, 2, 2, 2, 2, 1, 0],
  [0, 0, 1, 1, 1, 1, 0, 0],
];

class PixelFacePainter extends CustomPainter {
  /// 0..1，通话呼吸相位：脸微微变亮、天线闪烁。
  final double pulse;
  PixelFacePainter({this.pulse = 0});

  @override
  void paint(Canvas canvas, Size size) {
    final cell = size.width / 8;
    final paint = Paint();
    for (var r = 0; r < 8; r++) {
      for (var c = 0; c < 8; c++) {
        final v = _kFaceSprite[r][c];
        if (v == 0) continue;
        switch (v) {
          case 1:
            paint.color = Color.lerp(_kFaceTeal,
                const Color(0xFF80E8DC), pulse * 0.55)!;
            break;
          case 2:
            paint.color = _kFaceDark;
            break;
          case 3:
            paint.color = Colors.white;
            break;
          case 4:
            paint.color = Color.lerp(
                _kFaceAmber, const Color(0xFFFFE1A6), pulse)!;
            break;
        }
        // +0.6 让相邻格子咬合，避免亚像素缝。
        canvas.drawRect(
          Rect.fromLTWH(c * cell, r * cell, cell + 0.6, cell + 0.6),
          paint,
        );
      }
    }
  }

  @override
  bool shouldRepaint(PixelFacePainter old) => old.pulse != pulse;
}

/// 地图左下角的旅伴头像。通话中呼吸发光；卡片收着时有新动静就亮一颗琥珀点。
class CompanionAvatarButton extends ConsumerStatefulWidget {
  final VoidCallback onTap;
  const CompanionAvatarButton({super.key, required this.onTap});

  @override
  ConsumerState<CompanionAvatarButton> createState() =>
      _CompanionAvatarButtonState();
}

class _CompanionAvatarButtonState extends ConsumerState<CompanionAvatarButton>
    with SingleTickerProviderStateMixin {
  late final AnimationController _breath = AnimationController(
      vsync: this, duration: const Duration(milliseconds: 2400));

  @override
  void dispose() {
    _breath.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final c = ref.watch(companionProvider);
    final reduceMotion = MediaQuery.of(context).disableAnimations;
    if (c.inCall && !_breath.isAnimating && !reduceMotion) {
      _breath.repeat();
    } else if ((!c.inCall || reduceMotion) && _breath.isAnimating) {
      _breath.stop();
      _breath.value = 0;
    }
    return AnimatedBuilder(
      animation: _breath,
      builder: (context, _) {
        // 正弦呼吸 0..1（reduce motion 时定格半亮）。
        final t = c.inCall
            ? (reduceMotion
                ? 0.5
                : 0.5 - 0.5 * math.cos(_breath.value * 2 * math.pi))
            : 0.0;
        return Container(
          decoration: c.inCall
              ? BoxDecoration(
                  borderRadius: BorderRadius.circular(6),
                  boxShadow: [
                    BoxShadow(
                      color: _kFaceTeal.withValues(alpha: 0.25 + 0.4 * t),
                      blurRadius: 6 + 12 * t,
                      spreadRadius: 1 + 2.5 * t,
                    ),
                  ],
                )
              : null,
          child: Material(
            elevation: 3,
            shape:
                RoundedRectangleBorder(borderRadius: BorderRadius.circular(6)),
            color: const Color(0xFF1A2733),
            child: InkWell(
              borderRadius: BorderRadius.circular(6),
              onTap: widget.onTap,
              child: SizedBox(
                width: 48,
                height: 48,
                child: Stack(
                  children: [
                    Center(
                      child: CustomPaint(
                        size: const Size(28, 28),
                        painter: PixelFacePainter(pulse: t),
                      ),
                    ),
                    if (c.unread)
                      Positioned(
                        top: 5,
                        right: 5,
                        child: Container(
                          width: 8,
                          height: 8,
                          color: _kFaceAmber, // 像素点，不圆角
                        ),
                      ),
                  ],
                ),
              ),
            ),
          ),
        );
      },
    );
  }
}
