import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:shared_preferences/shared_preferences.dart';
import '../services/device/device_bridge.dart';
import '../services/device/device_profile.dart';
import '../services/location/background_task.dart'
    if (dart.library.js_interop) '../services/location/background_task_stub.dart';
import 'providers.dart';

/// 这台设备的情况和只属于它的设置。初值由 main 从启动参数里解析出来。
final deviceProvider = StateNotifierProvider<DeviceNotifier, DeviceProfile>(
    (ref) => DeviceNotifier(ref, const DeviceProfile()));

/// 设置存在 SharedPreferences 里各自的键下，不进 `AppSettings`：那一份会随备份和同步到别的
/// 设备，车机的界面大小套到手机上就没法用了。原生一侧读的是同一批键（见 DevicePrefs.kt）。
class DeviceNotifier extends StateNotifier<DeviceProfile> {
  DeviceNotifier(this._ref, super.state);
  final Ref _ref;

  static const kCar = 'device.car',
      kType = 'device.type',
      kUiPercent = 'device.ui_percent',
      kAutoRecord = 'device.auto_record',
      kGcj02 = 'device.gcj02';

  Future<void> setUiSize(UiSize size) async {
    state = state.copyWith(uiSize: size);
    final p = await SharedPreferences.getInstance();
    await p.setInt(kUiPercent, size.percent);
    await _relaunch();
  }

  /// [car] 为空表示交给应用判断。
  Future<void> setCar(bool? car) async {
    state = state.copyWith(carChoice: () => car);
    final p = await SharedPreferences.getInstance();
    if (car == null) {
      await p.remove(kType);
    } else {
      await p.setString(kType, car ? 'car' : 'phone');
    }
    await saveCar(state.isCar);
    await BackgroundLocation.switchDevice(car: state.isCar);
    await _relaunch();
  }

  Future<void> setAutoRecord(bool on) async {
    state = state.copyWith(autoRecordChoice: on);
    final p = await SharedPreferences.getInstance();
    await p.setBool(kAutoRecord, on);
    await DeviceBridge.autoRecordChanged();
  }

  Future<void> setGpsIsGcj02(bool on) async {
    state = state.copyWith(gpsIsGcj02: on);
    final p = await SharedPreferences.getInstance();
    await p.setBool(kGcj02, on);
    BackgroundLocation.reload();
  }

  /// 把判断结论写给原生：它在界面还没起来时就要知道该用多大的密度、能不能自动记录。
  static Future<void> saveCar(bool car) async {
    final p = await SharedPreferences.getInstance();
    await p.setBool(kCar, car);
    await DeviceBridge.autoRecordChanged();
  }

  /// 原生会重建界面，这个 isolate 随即作废，而进程还活着（录制服务在里面）。写到一半的事务
  /// 没人收尾的话，库会一直锁到进程结束，所以先等写完、关好。
  Future<void> _relaunch() async {
    final db = _ref.read(dbProvider);
    await db.transaction(() async {});
    await db.close();
    await DeviceBridge.relaunch('/settings');
  }
}
