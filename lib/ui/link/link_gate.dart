import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../app/providers.dart';
import '../../services/link/link_auth.dart';
import '../../services/link/link_car.dart';
import '../../services/link/link_phone.dart';
import 'export_logs.dart';
import 'pairing_dialog.dart';

/// 互联里不属于哪一页的那部分，应用一打开就接上：车机等手机连进来，手机悄悄找配对过的车机，
/// 同步来了新东西说一声。哪台设备要连进来配对，都在这里弹出数字。
class LinkGate {
  LinkGate(this._ref, this._navigator, this._messenger) {
    _ref.listenManual(linkCarProvider, (_, car) => _look(car));
    _ref.read(deviceProvider).isCar ? _asCar() : _asPhone();
  }

  final WidgetRef _ref;
  final GlobalKey<NavigatorState> _navigator;
  final GlobalKey<ScaffoldMessengerState> _messenger;

  AppLifecycleListener? _life;
  DialogRoute<void>? _asking;
  LinkCode? _code;

  /// 刚收起数字的那台手机，等着看它连没连上。
  LinkName? _expecting;

  void dispose() => _life?.dispose();

  void _say(String text) =>
      _messenger.currentState?.showSnackBar(SnackBar(content: Text(text)));

  void _asCar() {
    final car = _ref.read(linkCarProvider);
    _life = AppLifecycleListener(onDetach: car.leave);
    unawaited(car.open());
  }

  void _look(LinkCar car) {
    final code = car.code, navigator = _navigator.currentState;
    if (code != _code && navigator != null) {
      _code = code;
      if (_asking case final old?) {
        if (old.isCurrent) {
          navigator.pop();
        } else if (old.isActive) {
          navigator.removeRoute(old);
        }
        _asking = null;
      }
      if (code != null) {
        _expecting = code.phone;
        navigator.push(_asking = DialogRoute<void>(
          context: navigator.context,
          barrierDismissible: false,
          builder: (_) => PairingDialog(code, car.kind, onDeny: () {
            _expecting = null;
            car.deny();
          }),
        ));
      }
    }
    if (_expecting case final phone?
        when code == null && car.guests.any((g) => g.phone.id == phone.id)) {
      _expecting = null;
      _say('和「${phone.name}」配好了，'
          '${car.kind == LinkKind.car ? '以后在附近会自己连上' : '同步哪些在它上面选'}');
    }
  }

  void _asPhone() {
    final phone = _ref.read(linkPhoneProvider);
    phone
      ..onNews = (car, result) {
        _say('和「${car.name}」同步好了：${result.lines.join('；')}');
      }
      ..onWantLogs = () {
        final context = _navigator.currentContext;
        if (context != null) unawaited(exportLogs(context, phone));
      };
    _life = AppLifecycleListener(
        onHide: () => phone.setFront(false),
        onShow: () => phone.setFront(true),
        onDetach: () {
          phone.disconnect();
          _ref.read(linkCarProvider).leave();
        });
    unawaited(phone.open());
  }
}
