import 'dart:async';

import 'package:flutter/material.dart';

import '../../services/link/link_auth.dart' show LinkKind;
import '../../services/link/link_book.dart';
import '../../services/link/link_car.dart';
import '../../services/link/link_desk.dart' show LinkStep;
import '../common/confirm.dart';
import '../common/format.dart';

/// 名单里一台设备的图标，连着的点亮。
class LinkIcon extends StatelessWidget {
  const LinkIcon(this.kind, {super.key, this.lit = false});

  final LinkKind kind;
  final bool lit;

  @override
  Widget build(BuildContext context) => Icon(
        switch (kind) {
          LinkKind.phone => Icons.smartphone_rounded,
          LinkKind.car when lit => Icons.directions_car_rounded,
          LinkKind.car => Icons.directions_car_outlined,
        },
        color: lit ? Theme.of(context).colorScheme.primary : null,
      );
}

/// 来连这台设备的一台手机。
class LinkVisitor extends StatelessWidget {
  const LinkVisitor(this.car, this.peer, {super.key});

  final LinkCar car;
  final LinkPeer peer;

  @override
  Widget build(BuildContext context) {
    final here = car.guests.any((g) => g.phone.id == peer.id);
    return ListTile(
      leading: LinkIcon(LinkKind.phone, lit: here),
      title: Text(peer.name),
      subtitle:
          Text('${here ? '连着' : '没连着'} · ${lastSynced(peer.synced)}'),
      trailing: LinkForget(peer, what: '不再让它连', onYes: car.forget),
    );
  }
}

/// 「忘掉」，先问一句。
class LinkForget extends StatelessWidget {
  const LinkForget(this.peer,
      {super.key, required this.what, required this.onYes});

  final LinkPeer peer;

  /// 忘掉以后会怎样。
  final String what;
  final Future<void> Function(String id) onYes;

  @override
  Widget build(BuildContext context) => IconButton(
        tooltip: peer.kind == LinkKind.car ? '忘掉这台车机' : '忘掉这台手机',
        icon: const Icon(Icons.link_off_rounded),
        onPressed: () async {
          if (await confirmAction(context,
              title: '忘掉「${peer.name}」？',
              message: '两台设备上的内容都不动，只是$what。想再连，要重新配对。',
              action: '忘掉')) {
            await onYes(peer.id);
          }
        },
      );
}

/// 列表之间的一段话。
class LinkNote extends StatelessWidget {
  const LinkNote(this.text, {super.key, this.wrong = false});

  final String text;

  /// 哪儿不对，要用户动手。
  final bool wrong;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return Padding(
      padding: const EdgeInsets.fromLTRB(16, 4, 16, 8),
      child: Text(text,
          style: theme.textTheme.bodyMedium?.copyWith(
              color: wrong
                  ? theme.colorScheme.error
                  : theme.colorScheme.onSurfaceVariant)),
    );
  }
}

/// 照着做的几步。
class LinkSteps extends StatelessWidget {
  const LinkSteps(this.steps, {super.key});

  final List<String> steps;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final style = theme.textTheme.bodyMedium;
    return Padding(
      padding: const EdgeInsets.fromLTRB(16, 4, 16, 8),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          for (final (i, step) in steps.indexed)
            Padding(
              padding: const EdgeInsets.only(bottom: 8),
              child: Row(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  SizedBox(
                    width: MediaQuery.textScalerOf(context).scale(24),
                    child: Text('${i + 1}.',
                        style: style?.copyWith(
                            color: theme.colorScheme.primary)),
                  ),
                  Expanded(child: Text(step, style: style)),
                ],
              ),
            ),
        ],
      ),
    );
  }
}

/// 正在做的事：一句话说做到哪了，一根条说做完几成。
class LinkProgress extends StatelessWidget {
  const LinkProgress(this.step, {super.key, this.onStop});

  final LinkStep step;
  final VoidCallback? onStop;

  @override
  Widget build(BuildContext context) => Padding(
        padding: const EdgeInsets.fromLTRB(16, 8, 8, 8),
        child: Row(
          children: [
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  Text(step.text),
                  const SizedBox(height: 8),
                  LinearProgressIndicator(
                    value: step.at > 0 ? step.at : null,
                    semanticsLabel: '进度',
                  ),
                ],
              ),
            ),
            const SizedBox(width: 8),
            if (onStop != null)
              TextButton(
                style: TextButton.styleFrom(minimumSize: const Size(64, 48)),
                onPressed: onStop,
                child: const Text('停下'),
              ),
          ],
        ),
      );
}

/// 每秒重画一次，给倒计时用。
class EverySecond extends StatefulWidget {
  const EverySecond(this.builder, {super.key});

  final WidgetBuilder builder;

  @override
  State<EverySecond> createState() => _EverySecondState();
}

class _EverySecondState extends State<EverySecond> {
  late final Timer _tick;

  @override
  void initState() {
    super.initState();
    _tick = Timer.periodic(const Duration(seconds: 1), (_) => setState(() {}));
  }

  @override
  void dispose() {
    _tick.cancel();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => widget.builder(context);
}

/// 配对的数字还管多久。
String expiresIn(Duration left) {
  final s = left.inSeconds.clamp(0, 5999);
  return '${s ~/ 60}:${'${s % 60}'.padLeft(2, '0')} 后作废';
}

/// 「上次同步：5 分钟前」。
String lastSynced(DateTime? at) =>
    at == null ? '还没同步过' : '上次同步：${fmtRelativeTime(at)}';
