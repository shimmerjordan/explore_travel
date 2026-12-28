import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../../app/providers.dart';
import '../../app/recording_controller.dart';
import '../device/device_profile.dart';
import '../location/background_task.dart'
    if (dart.library.js_interop) '../location/background_task_stub.dart';
import 'link_auth.dart';
import 'link_book.dart';
import 'link_desk.dart';
import 'link_host.dart';
import 'link_logs.dart';
import 'link_net.dart';

/// 替手机做事的那张桌子。界面这一侧的 [LinkPlace] 就在这里；录制服务里另给一个，见
/// recorder_link.dart。
final linkPlaceProvider = Provider<LinkPlace>((ref) => LinkPlace(
      window: () => LinkLogs.window(ref.read(deviceProvider)),
      recorder: BackgroundLocation.status,
      record: (on) async {
        final c = ref.read(recordingControllerProvider);
        if (on) return c.start();
        await c.stop();
        return null;
      },
    ));

final linkDeskProvider =
    Provider<LinkDesk>((ref) => LinkDesk(ref, ref.read(linkPlaceProvider)));

/// 这台设备在对方那里显示成什么。
Future<String> linkName(DeviceProfile device,
    [LinkNet net = const LinkNet()]) async {
  final name = (await net.deviceName() ?? device.facts.model).trim();
  if (device.isCar) return name.isEmpty || _codename.hasMatch(name) ? '车机' : name;
  return name.isEmpty ? '手机' : name;
}

/// 很多车机没改过出厂的型号，留着的是芯片平台的代号，谁也认不出来。
final _codename = RegExp(
    r'_|\b(?:android|generic|qcom|gvmq|(?:msm|sdm|sa|sm|mt|rk|imx|px)\d+)',
    caseSensitive: false);

/// 车机一方，界面开着的时候：等手机连进来。录制服务也会替它等，界面一开就让给界面。
///
/// 手机上也有它：打开互联那一页，这台手机就也当一回「车机」，等另一台手机连进来。
class LinkCar extends ChangeNotifier {
  LinkCar(this._ref, {int port = kLinkPort, LinkNet net = const LinkNet()})
      : _port = port,
        _net = net;

  final Ref _ref;
  final int _port;
  final LinkNet _net;

  /// 实际占到的端口。
  int get port => _host?.port ?? _port;

  /// 允许手机连接。只管这台设备，录制服务也读它。
  static const kOn = 'link.host';

  LinkHost? _host;
  SharedPreferences? _prefs;
  Future<void>? _opening;
  Timer? _retry;
  bool _wanted = false, _disposed = false;

  /// 见 [LinkHost.calling]。
  bool Function(String id)? calling;

  LinkKind get kind => LinkKind.of(car: _ref.read(deviceProvider).isCar);
  bool get ready => _host != null;

  /// 在对方那里显示成什么。
  String? get name => _host?.book.me.name;

  /// 手机找不到时照着填的地址。一个都没有，就是没连 Wi-Fi 也没开热点。
  Future<List<String>> addresses() async =>
      [for (final l in await _net.lans()) l.ip];

  bool get on =>
      kind == LinkKind.phone || (_prefs?.getBool(kOn) ?? true);
  bool get listening => _host?.listening ?? false;

  /// 该亮给手机看的数字。
  LinkCode? get code => _host?.code;
  List<LinkGuest> get guests => _host?.guests ?? const [];

  /// 连到这里来过的手机，最近连过的在前。
  List<LinkPeer> get known => _host?.book.guests ?? const [];

  /// 手机正在做的事做到哪儿了。
  LinkStep? get step => _ref.read(linkDeskProvider).step.value;

  /// 开始等：车机上是打开应用的时候，手机上是打开那一页的时候。
  Future<void> open() async {
    _wanted = true;
    await (_opening ??= _prepare());
    await _start();
  }

  Future<void> _prepare() async {
    final book =
        await LinkBook.open(await linkName(_ref.read(deviceProvider), _net));
    _prefs = await SharedPreferences.getInstance();
    if (_disposed) return;
    final desk = _ref.read(linkDeskProvider)..step.addListener(_changed);
    _host = LinkHost(
      book,
      kind: kind,
      port: _port,
      calling: (id) => calling?.call(id) ?? false,
      serve: (ask, phone) =>
          desk.serve(ask, phone, onlyPhone: book.guests.length == 1),
      onTell: desk.hear,
    )..addListener(_changed);
  }

  /// 手机离开了那一页，不等了。对方正做着的事，做完再关门。
  void close() {
    _wanted = false;
    _changed();
  }

  void _changed() {
    if (_disposed) return;
    if (!_wanted && step == null) {
      _retry?.cancel();
      unawaited(_host?.stop());
    }
    notifyListeners();
  }

  /// 录制服务可能正占着端口，请它让开，占到为止。
  Future<void> _start({bool again = false}) async {
    _retry?.cancel();
    final host = _host;
    if (_disposed || host == null || !_wanted || !on) return;
    // 占得到也说一声：它要是因为没配过手机、开关关着而歇着，界面关掉以后就该重新看一眼。
    BackgroundLocation.linkAway();
    if (!await host.start()) {
      _retry = Timer(
          const Duration(milliseconds: 700), () => _start(again: true));
      return;
    }
    if (again) {
      // 在这之前是录制服务在接待，名单、设置、足迹它都可能刚改过。
      await host.book.reload();
      await _ref.read(settingsProvider.notifier).reload();
      contentChanged(_ref);
    }
    _changed();
  }

  Future<void> setOn(bool on) async {
    await _prefs?.setBool(kOn, on);
    _changed();
    if (on) return _start();
    _retry?.cancel();
    await _host?.stop();
  }

  /// 界面马上要没了（从最近任务里划掉、换手机和车机的样子要重开），端口当场让出来，录制服务
  /// 接着等。
  void leave() {
    _wanted = false;
    _retry?.cancel();
    unawaited(_host?.stop(now: true));
  }

  void deny() => _host?.deny();
  Future<void> forget(String id) async => _host?.forget(id);

  /// 请连着的手机来同步一次，或者来拿日志：这些事都由手机那头做。
  void want(String what) {
    for (final g in guests) {
      g.line.tell('want', {'what': what});
    }
  }

  @override
  void dispose() {
    _disposed = true;
    _retry?.cancel();
    _host?.dispose();
    super.dispose();
  }
}

final linkCarProvider = ChangeNotifierProvider<LinkCar>((ref) => LinkCar(ref));
