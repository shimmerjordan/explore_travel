import 'package:flutter/material.dart';

import '../../services/link/link_auth.dart' show LinkCode, LinkKind;
import 'link_widgets.dart';

/// 等着被连的那一头弹出来的：哪台手机想连，和要在它上面输的 6 位数字。收起来由叫它的那头管。
class PairingDialog extends StatelessWidget {
  const PairingDialog(this.code, this.kind, {super.key, required this.onDeny});

  final LinkCode code;

  /// 这一头是车机还是手机。
  final LinkKind kind;
  final VoidCallback onDeny;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final digits = code.digits;
    final muted = theme.textTheme.bodyMedium
        ?.copyWith(color: theme.colorScheme.onSurfaceVariant);
    return PopScope(
      // 按返回和点按钮一样：不理它的话，手机那头还在等。
      canPop: false,
      onPopInvokedWithResult: (popped, _) {
        if (!popped) onDeny();
      },
      child: AlertDialog(
        title: Text('「${code.phone.name}」想连接这台'
            '${kind == LinkKind.car ? '车机' : '手机'}'),
        content: SingleChildScrollView(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              const Text('让它连，就在它上面输入这 6 位数字：'),
              const SizedBox(height: 16),
              Semantics(
                label: '配对的数字 ${digits.split('').join(' ')}',
                excludeSemantics: true,
                child: FittedBox(
                  child: Text(
                    '${digits.substring(0, 3)} ${digits.substring(3)}',
                    style: theme.textTheme.displayLarge
                        ?.copyWith(fontFamily: 'PixelZh', letterSpacing: 4),
                  ),
                ),
              ),
              const SizedBox(height: 16),
              Text('配好以后，它看得到这里的足迹、手账和设置，包括里面的密码。', style: muted),
            ],
          ),
        ),
        actionsAlignment: MainAxisAlignment.spaceBetween,
        actions: [
          EverySecond((_) => code.wrong == 0
              ? Text(expiresIn(code.left), style: muted)
              : Text(
                  '${expiresIn(code.left)}，还能再试 '
                  '${LinkCode.maxWrong - code.wrong} 次',
                  style: muted?.copyWith(color: theme.colorScheme.error))),
          TextButton(
            style: TextButton.styleFrom(minimumSize: const Size(72, 48)),
            onPressed: onDeny,
            child: const Text('不让它连'),
          ),
        ],
      ),
    );
  }
}
