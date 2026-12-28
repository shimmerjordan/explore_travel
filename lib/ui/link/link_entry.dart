import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../app/providers.dart';
import '../../services/link/link_car.dart';
import '../../services/link/link_phone.dart';
import 'link_screen.dart';
import 'link_widgets.dart';

/// 「同步与备份」里通向 [LinkScreen] 的那一行，写着现在连着没有。
class LinkEntry extends ConsumerWidget {
  const LinkEntry({super.key});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final car = ref.watch(deviceProvider).isCar;
    return ListTile(
      leading: Icon(car ? Icons.phonelink_ring_rounded : Icons.devices_rounded),
      title: Text(LinkScreen.title(car: car)),
      subtitle: Text(car
          ? _car(ref.watch(linkCarProvider))
          : _phone(ref.watch(linkPhoneProvider))),
      trailing: const Icon(Icons.chevron_right_rounded),
      onTap: () => Navigator.of(context).push(
          MaterialPageRoute<void>(builder: (_) => const LinkScreen())),
    );
  }

  static String _phone(LinkPhone p) {
    final step = p.step;
    final last = p.known.firstOrNull ?? p.visitors.firstOrNull;
    if (step != null) return '${step.text} ${(step.at * 100).round()}%';
    if (p.phase == LinkPhase.linked) {
      return '「${p.car!.name}」连着 · ${lastSynced(p.peer?.synced)}';
    }
    if (last != null) return '「${last.name}」没连着 · ${lastSynced(last.synced)}';
    return '足迹、手账、照片和设置互相补齐，日志一起导出。直接传，不用流量，也不经过云端';
  }

  static String _car(LinkCar c) {
    final step = c.step, guest = c.guests.firstOrNull, last = c.known.firstOrNull;
    if (step != null) return '${step.text} ${(step.at * 100).round()}%';
    if (c.ready && !c.on) return '关着，手机连不上来';
    if (guest != null) return '「${guest.phone.name}」连着';
    if (last != null) return '「${last.name}」没连着 · ${lastSynced(last.synced)}';
    return '足迹、设置和密码从手机搬过来，云同步、组队、图床和 AI 都不用在这里打字';
  }
}
