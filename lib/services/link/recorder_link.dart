import 'dart:async';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../../app/device_controller.dart' show DeviceNotifier;
import '../../app/providers.dart';
import '../../data/db/database.dart';
import '../debug/error_log.dart';
import '../device/device_bridge.dart';
import '../device/device_profile.dart';
import 'link_auth.dart' show LinkName;
import 'link_book.dart';
import 'link_car.dart';
import 'link_desk.dart';
import 'link_host.dart';
import 'link_line.dart';
import 'link_net.dart';

/// 界面没开着、录制服务在跑的时候，由它替界面等手机。车机一上电就自己开始记录，多半没人打开过
/// 应用，手机照样要连得上。
///
/// 配对要看屏幕上的数字，装应用要人点，这两样得把应用打开；别的和界面那头用的是同一张桌子
/// （[LinkDesk]）。这里出什么错都不能连累录制。
class RecorderLink {
  RecorderLink(this._place,
      {@visibleForTesting this.port = kLinkPort,
      @visibleForTesting AppDb Function() db = AppDb.existing,
      @visibleForTesting
      Future<DeviceProfile> Function() device = DeviceBridge.profile})
      : _openDb = db,
        _device = device;

  final LinkPlace _place;
  final int port;
  final AppDb Function() _openDb;
  final Future<DeviceProfile> Function() _device;

  LinkHost? _host;

  /// 手机真要做什么时才搭起来，它走了就拆掉：大多数时候这里只有一个空等着的端口。
  ({ProviderContainer box, AppDb db})? _desk;

  final _clock = Stopwatch()..start();
  Duration _until = Duration.zero;
  bool _looking = false, _closed = false;

  @visibleForTesting
  bool get listening => _host?.listening ?? false;
  @visibleForTesting
  bool get clear => _desk == null;

  /// 开门、让路、收拾，一件做完再做下一件。
  Future<void> _turn = Future.value();
  Future<void> _next(Future<void> Function() step) =>
      _turn = _turn.then((_) => step()).catchError((Object e, StackTrace st) {
        ErrorLog.add(e, st);
        _rest(const Duration(minutes: 10));
      });

  void _rest(Duration time) => _until = _clock.elapsed + time;

  /// 服务的心跳每跳一下叫一次。
  Future<void> beat() async {
    if (_looking || _closed) return;
    _looking = true;
    await _next(_look);
    _looking = false;
  }

  Future<void> _look() async {
    if (_host case final host?) {
      if (host.idle) await _clear();
      return;
    }
    if (_closed || _clock.elapsed < _until || !await _free()) return;
    final prefs = await SharedPreferences.getInstance();
    await prefs.reload(); // 界面在另一个 isolate 里改的
    final device = await _device();
    final book = await LinkBook.open(await linkName(device));
    if (!(prefs.getBool(LinkCar.kOn) ?? true) || book.guests.isEmpty) {
      // 只有打开界面才改得了，到时候它会来叫，见 [away]。
      return _rest(const Duration(minutes: 10));
    }
    final host = LinkHost(book,
        port: port,
        canPair: false,
        serve: (ask, phone) =>
            _serve(device, ask, phone, book.guests.length == 1));
    if (await host.start()) {
      _host = host;
    } else {
      host.dispose();
    }
  }

  /// 端口空着没有。界面开着的话由它占着，这边就什么都不用读。
  Future<bool> _free() async {
    try {
      await (await ServerSocket.bind(InternetAddress.anyIPv4, port)).close();
      return true;
    } on SocketException catch (_) {
      return false;
    }
  }

  Future<LinkReply> _serve(DeviceProfile device, LinkAsk ask, LinkName phone,
      bool onlyPhone) async {
    final (:box, :db) = _desk ??= _open(device);
    // 没读完就开工，会把出厂设置当成这台车机的递给手机。
    await box.read(settingsProvider.notifier).ready;
    try {
      return await box
          .read(linkDeskProvider)
          .serve(ask, phone, onlyPhone: onlyPhone);
    } catch (_) {
      if (db.refused) throw StateError(AppDb.openFirst);
      rethrow;
    }
  }

  ({ProviderContainer box, AppDb db}) _open(DeviceProfile device) {
    final db = _openDb();
    return (
      db: db,
      box: ProviderContainer(overrides: [
        deviceProvider.overrideWith((ref) => DeviceNotifier(ref, device)),
        dbProvider.overrideWithValue(db),
        linkPlaceProvider.overrideWithValue(_place),
      ]),
    );
  }

  Future<void> _clear() async {
    final desk = _desk;
    _desk = null;
    desk?.box.dispose();
    await desk?.db.close();
  }

  /// 界面来了，端口让给它。它没多久又关了的话，过一会儿再接着等。
  Future<void> away() {
    _rest(const Duration(seconds: 20));
    return _next(() async {
      final host = _host;
      _host = null;
      await host?.stop();
      host?.dispose();
      await _clear();
    });
  }

  /// 服务要停了。
  Future<void> close() {
    _closed = true;
    return away();
  }
}
