import 'dart:math' as math;

import 'package:flutter/material.dart';

import '../../services/ai/voice_call.dart';

/// 通话条：现在是它在听、在想还是在说，以及打断和挂断。
class CallStrip extends StatelessWidget {
  const CallStrip(this.call, {super.key});

  final VoiceCall call;

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final (label, icon, color) = switch (call.phase) {
      CallPhase.dialing => ('正在接通', Icons.call_rounded, cs.primary),
      CallPhase.waiting => (
          '先等等',
          Icons.pause_rounded,
          cs.onSurfaceVariant
        ),
      CallPhase.listening => ('在听你说', Icons.mic_rounded, cs.primary),
      CallPhase.thinking => ('在想', Icons.more_horiz_rounded, cs.tertiary),
      CallPhase.speaking => ('在说', Icons.graphic_eq_rounded, cs.secondary),
      CallPhase.trouble => ('没成功', Icons.error_outline_rounded, cs.error),
      CallPhase.off => ('', Icons.mic_off_rounded, cs.onSurfaceVariant),
    };
    return ColoredBox(
      color: cs.surfaceContainerHigh,
      child: Padding(
        padding: const EdgeInsets.fromLTRB(14, 8, 8, 8),
        child: Row(children: [
          _Beacon(phase: call.phase, color: color, icon: icon),
          const SizedBox(width: 12),
          Expanded(
            child: Semantics(
              liveRegion: true,
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(label,
                      style: TextStyle(
                          fontSize: 15,
                          fontWeight: FontWeight.w600,
                          color: color)),
                  if (call.hint.isNotEmpty)
                    Text(call.hint,
                        maxLines: 3,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(
                            fontSize: 13, color: cs.onSurfaceVariant)),
                ],
              ),
            ),
          ),
          if (call.phase == CallPhase.speaking ||
              call.phase == CallPhase.thinking)
            IconButton(
              tooltip: '打断，听我说',
              onPressed: call.interrupt,
              icon: const Icon(Icons.front_hand_rounded),
            ),
          const SizedBox(width: 4),
          IconButton.filled(
            tooltip: '挂断',
            style: IconButton.styleFrom(
                backgroundColor: cs.error, foregroundColor: cs.onError),
            onPressed: call.hangUp,
            icon: const Icon(Icons.call_end_rounded),
          ),
        ]),
      ),
    );
  }
}

/// 上一通自己断了，说一声为什么。
class CallEndedNote extends StatelessWidget {
  const CallEndedNote(this.call, {super.key});

  final VoiceCall call;

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    return ColoredBox(
      color: cs.surfaceContainerHigh,
      child: Row(children: [
        const SizedBox(width: 14),
        Icon(Icons.phone_disabled_rounded, size: 20, color: cs.onSurfaceVariant),
        const SizedBox(width: 10),
        Expanded(
          child: Text(call.ended ?? '', style: const TextStyle(fontSize: 14)),
        ),
        IconButton(
          tooltip: '知道了',
          onPressed: call.dismissEnded,
          icon: const Icon(Icons.close_rounded),
        ),
      ]),
    );
  }
}

/// 听 = 呼吸圆点；想 = 三点跳动；说 = 四柱均衡器。像素感：全部方块。
class _Beacon extends StatefulWidget {
  final CallPhase phase;
  final Color color;
  final IconData icon;
  const _Beacon(
      {required this.phase, required this.color, required this.icon});

  @override
  State<_Beacon> createState() => _BeaconState();
}

class _BeaconState extends State<_Beacon>
    with SingleTickerProviderStateMixin {
  late final AnimationController _ctrl = AnimationController(
      vsync: this, duration: const Duration(milliseconds: 1100));

  @override
  void dispose() {
    _ctrl.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    if (MediaQuery.of(context).disableAnimations) {
      // Stop the ticker too — the early return alone left it running.
      if (_ctrl.isAnimating) _ctrl.stop();
      return Icon(widget.icon, size: 22, color: widget.color);
    }
    if (!_ctrl.isAnimating) _ctrl.repeat();
    return AnimatedBuilder(
      animation: _ctrl,
      builder: (context, _) => CustomPaint(
        size: const Size(26, 26),
        painter: _BeaconPainter(
            phase: widget.phase, color: widget.color, t: _ctrl.value),
      ),
    );
  }
}

class _BeaconPainter extends CustomPainter {
  final CallPhase phase;
  final Color color;
  final double t;
  _BeaconPainter({required this.phase, required this.color, required this.t});

  @override
  void paint(Canvas canvas, Size size) {
    final p = Paint()..color = color;
    final w = size.width;
    switch (phase) {
      case CallPhase.listening:
        // 呼吸方点：中心方块 + 外圈随呼吸展开的 4 个角标。
        final s = 8 + 3 * math.sin(t * 2 * math.pi);
        canvas.drawRect(
            Rect.fromCenter(
                center: Offset(w / 2, w / 2), width: s, height: s),
            p);
        final a = p.color.withValues(alpha: .45);
        final q = Paint()..color = a;
        final off = 8 + 2.5 * math.sin(t * 2 * math.pi);
        for (final d in const [(-1, -1), (1, -1), (-1, 1), (1, 1)]) {
          canvas.drawRect(
              Rect.fromCenter(
                  center: Offset(w / 2 + d.$1 * off, w / 2 + d.$2 * off),
                  width: 3,
                  height: 3),
              q);
        }
        break;
      case CallPhase.thinking:
        for (var i = 0; i < 3; i++) {
          final ph = (t * 2 * math.pi) - i * 0.9;
          final y = w / 2 - 3.5 * math.max(0, math.sin(ph));
          canvas.drawRect(
              Rect.fromCenter(
                  center: Offset(6.0 + i * 7, y + 3), width: 4, height: 4),
              p);
        }
        break;
      case CallPhase.speaking:
        for (var i = 0; i < 4; i++) {
          final ph = t * 2 * math.pi + i * 1.7;
          final h = 6 + 12 * (0.5 + 0.5 * math.sin(ph)).abs();
          canvas.drawRect(
              Rect.fromCenter(
                  center: Offset(4.5 + i * 6, w / 2), width: 3.6, height: h),
              p);
        }
        break;
      case CallPhase.off ||
            CallPhase.dialing ||
            CallPhase.waiting ||
            CallPhase.trouble:
        canvas.drawRect(
            Rect.fromCenter(
                center: Offset(w / 2, w / 2), width: 10, height: 10),
            p);
        break;
    }
  }

  @override
  bool shouldRepaint(_BeaconPainter old) =>
      old.t != t || old.phase != phase || old.color != color;
}
