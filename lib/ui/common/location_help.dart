import 'package:flutter/material.dart';

import '../../services/location/location_service.dart';
import 'confirm.dart';

/// 要用位置却卡在系统那边（没给权限、只给了大概位置、定位开关关着）：说清楚，问要不要去
/// 系统设置里改。不是这几种情况就返回 false，由页面自己说。
Future<bool> offerLocationSettings(
    BuildContext context, LocationService location) async {
  final open = location.openSettings;
  if (open == null) return false;
  final messenger = ScaffoldMessenger.of(context);
  final go = await confirmAction(context,
      title: '定位还差一步',
      message: '${location.lastError}。',
      action: '去设置',
      danger: false);
  if (go && !await open()) {
    messenger.showSnackBar(
        const SnackBar(content: Text('打不开系统设置，要自己去找一下')));
  }
  return true;
}

/// 按了定位却没定到。
Future<void> explainNoFix(
    BuildContext context, LocationService location) async {
  final messenger = ScaffoldMessenger.of(context);
  if (await offerLocationSettings(context, location)) return;
  messenger.showSnackBar(const SnackBar(content: Text('没定到位，等一会儿再试')));
}
