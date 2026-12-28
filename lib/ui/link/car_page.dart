import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../services/link/link_car.dart';
import '../backup/backup_task.dart' show MainAction;
import '../common/section_header.dart';
import '../widgets/two_columns.dart';
import 'link_widgets.dart';

/// 车机上的样子：左边是哪台手机连着、请它来同步，右边管让不让连、写着自己的地址。
class CarPage extends ConsumerStatefulWidget {
  const CarPage({super.key});

  @override
  ConsumerState<CarPage> createState() => _CarPageState();
}

class _CarPageState extends ConsumerState<CarPage> {
  late final Timer _tick;

  /// 还没看过是空的。
  List<String>? _addresses;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      ref.read(linkCarProvider).open();
      _look();
    });
    _tick = Timer.periodic(const Duration(seconds: 3), (_) => _look());
  }

  @override
  void dispose() {
    _tick.cancel();
    super.dispose();
  }

  Future<void> _look() async {
    final now = await ref.read(linkCarProvider).addresses();
    if (mounted && !listEquals(now, _addresses)) {
      setState(() => _addresses = now);
    }
  }

  @override
  Widget build(BuildContext context) {
    final car = ref.watch(linkCarProvider);
    return TwoColumns(
      [
        const SectionHeader('手机'),
        for (final k in car.known) LinkVisitor(car, k),
        if (!car.on && car.ready)
          const LinkNote('「允许手机连接」关着，手机连不上来。')
        else if (car.guests.isNotEmpty)
          ..._work(car)
        else if (car.known.isEmpty)
          LinkSteps([
            '让两台设备连在一起。车机连手机开的热点最省事；手机连车机的热点，或者连同一个 Wi-Fi，也行。',
            '在手机上打开「同步与备份 → 和车机或手机同步」，点一下「${car.name ?? '车机'}」。',
            '这里会弹出 6 位数字，在手机上输进去。',
          ])
        else
          const LinkNote('手机在附近、打开着 Explore Journal，就会自己连上。'),
      ],
      [
        const SectionHeader('连接'),
        SwitchListTile(
          secondary: const Icon(Icons.phonelink_ring_rounded),
          title: const Text('允许手机连接'),
          subtitle: const Text('没配对过的手机，要先输入这里弹出的数字'),
          value: car.on,
          onChanged: car.ready ? car.setOn : null,
        ),
        ListTile(
          leading: const Icon(Icons.wifi_rounded),
          title: Text(switch (_addresses) {
            null => '正在看车机的地址…',
            [] => '现在没有连 Wi-Fi，也没有开热点',
            final all => all.join('\n'),
          }),
          subtitle: Text(_addresses?.isEmpty ?? false
              ? '先让两台设备连在一起，手机才找得到这里'
              : '这台车机的地址，手机一直找不到时照着填'),
        ),
        const LinkNote('不用一直停在这一页。应用开着，或者正在记录，手机就连得上。'),
      ],
    );
  }

  List<Widget> _work(LinkCar car) {
    final step = car.step;
    return [
      if (step != null)
        LinkProgress(step)
      else
        MainAction(
          icon: const Icon(Icons.sync_rounded),
          label: '现在同步',
          note: '同步哪些，在手机上选',
          onPressed: () => car.want('sync'),
        ),
      MainAction(
        quiet: true,
        icon: const Icon(Icons.receipt_long_outlined),
        label: '把日志发到手机',
        note: '连同手机的打成一个压缩包，在手机上选保存还是分享',
        onPressed: step != null
            ? null
            : () {
                car.want('logs');
                ScaffoldMessenger.of(context).showSnackBar(
                    const SnackBar(content: Text('到手机上接着选保存还是分享')));
              },
      ),
    ];
  }
}
