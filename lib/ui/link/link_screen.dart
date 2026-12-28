import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../app/providers.dart';
import 'car_page.dart';
import 'phone_page.dart';

/// 两台设备直接互相补齐，不经过云端。手机上找车机或者另一台手机、同步、拿日志，车机上等着手机
/// 连进来，所以是两种样子。
class LinkScreen extends ConsumerWidget {
  const LinkScreen({super.key});

  /// 入口那一行也叫这个名字。
  static String title({required bool car}) => car ? '和手机同步' : '和车机或手机同步';

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final car = ref.watch(deviceProvider).isCar;
    return Scaffold(
      appBar: AppBar(title: Text(title(car: car))),
      body: car ? const CarPage() : const PhonePage(),
    );
  }
}
