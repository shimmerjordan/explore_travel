import 'dart:convert';

/// 界面大小。没有单独的「自动」：标准就是自动 —— 手机照系统的来，车机按屏幕算
/// （见 MainActivity.uiContext）。
enum UiSize {
  small('小', 85),
  standard('标准', 100),
  large('大', 115),
  extraLarge('特大', 130);

  const UiSize(this.label, this.percent);
  final String label;
  final int percent;

  static UiSize ofPercent(int percent) =>
      values.firstWhere((s) => s.percent == percent, orElse: () => standard);
}

/// 原生一侧报上来的设备情况，只有事实，没有判断。
class DeviceFacts {
  /// 屏幕自然方向（没转过的时候）的像素宽高。
  final int widthPx, heightPx;

  /// 系统自己的密度，不是我们改过的。
  final int systemDpi;
  final int sdk;
  final String release;
  final String maker, brand, model;
  final List<String> abis;

  /// 系统自称车载版 / 电视版。
  final bool automotive, tv;

  const DeviceFacts({
    this.widthPx = 0,
    this.heightPx = 0,
    this.systemDpi = 0,
    this.sdk = 0,
    this.release = '',
    this.maker = '',
    this.brand = '',
    this.model = '',
    this.abis = const [],
    this.automotive = false,
    this.tv = false,
  });

  factory DeviceFacts.fromMap(Map<String, dynamic> m) => DeviceFacts(
        widthPx: (m['widthPx'] as num?)?.toInt() ?? 0,
        heightPx: (m['heightPx'] as num?)?.toInt() ?? 0,
        systemDpi: (m['systemDpi'] as num?)?.toInt() ?? 0,
        sdk: (m['sdk'] as num?)?.toInt() ?? 0,
        release: m['release'] as String? ?? '',
        maker: m['maker'] as String? ?? '',
        brand: m['brand'] as String? ?? '',
        model: m['model'] as String? ?? '',
        abis: [for (final a in m['abis'] as List? ?? const []) '$a'],
        automotive: m['automotive'] == true,
        tv: m['tv'] == true,
      );
}

/// 车机供应商与车厂在系统属性里会留下的名字（小写）。
const _carMakers = [
  'autolink', 'nobo', 'gwm', 'haval', 'tank', 'ecarx', //
  'desay', 'neusoft', 'pateo', 'foryou', 'hsae',
];

/// 这台设备像不像车机。
///
/// 手机的自然方向是竖屏，横过来拿也不算；平板有横屏的，但长宽比到不了 2。天生横着、又长
/// 又扁的屏只有车上有。16:9 的中控屏单看形状和平板分不开，才去看厂商名。
bool looksLikeCar(DeviceFacts f) {
  if (f.automotive) return true;
  if (f.tv || f.widthPx <= f.heightPx || f.heightPx <= 0) return false;
  if (f.widthPx >= f.heightPx * 2) return true;
  final name = '${f.maker} ${f.brand} ${f.model}'.toLowerCase();
  return _carMakers.any(name.contains);
}

/// 这台设备该怎么用：界面多大、要不要按车机的习惯来。只存本机，不进备份和同步。
class DeviceProfile {
  final DeviceFacts facts;

  /// 用户自己指定的设备类型；没指定时看 [looksLikeCar]。
  final bool? carChoice;
  final UiSize uiSize;
  final bool? autoRecordChoice;

  /// 这台设备给的位置已经是火星坐标，存之前要换算回来。
  final bool gpsIsGcj02;

  /// 界面是刚被 `DeviceBridge.relaunch` 重建出来的，该停在这一页；正常启动时为空。
  final String? relaunchedTo;

  const DeviceProfile({
    this.facts = const DeviceFacts(),
    this.carChoice,
    this.uiSize = UiSize.standard,
    this.autoRecordChoice,
    this.gpsIsGcj02 = false,
    this.relaunchedTo,
  });

  bool get isCar => carChoice ?? looksLikeCar(facts);

  /// 车机默认开：上车忘了点「开始」是最常见的漏录。手机上不提供。
  bool get autoRecord => isCar && (autoRecordChoice ?? true);

  /// 车机离眼睛六七十厘米，行车时只能扫一眼，字要比同样布局的手机再大一些。
  double get textScale => isCar ? 1.25 : 1;

  /// 原生把设备情况和本机设置打成一条 JSON，作为启动参数交进来（见
  /// MainActivity.getDartEntrypointArgs）。这样第一帧之前就知道界面该多大，不必等一次
  /// 通道往返。别的平台没有这个参数，得到的就是普通手机。
  static ({DeviceProfile profile, bool nativeCar}) parse(List<String> args) {
    try {
      final m = jsonDecode(args.single) as Map<String, dynamic>;
      return (
        profile: DeviceProfile(
          facts: DeviceFacts.fromMap(m),
          carChoice: switch (m['type']) { 'car' => true, 'phone' => false, _ => null },
          uiSize: UiSize.ofPercent((m['uiPercent'] as num?)?.toInt() ?? 100),
          autoRecordChoice: m['autoRecord'] as bool?,
          gpsIsGcj02: m['gcj02'] == true,
          relaunchedTo: m['relaunchedTo'] as String?,
        ),
        nativeCar: m['car'] == true,
      );
    } catch (_) {
      return (profile: const DeviceProfile(), nativeCar: false);
    }
  }

  DeviceProfile copyWith({
    bool? Function()? carChoice,
    UiSize? uiSize,
    bool? autoRecordChoice,
    bool? gpsIsGcj02,
  }) =>
      DeviceProfile(
        facts: facts,
        carChoice: carChoice == null ? this.carChoice : carChoice(),
        uiSize: uiSize ?? this.uiSize,
        autoRecordChoice: autoRecordChoice ?? this.autoRecordChoice,
        gpsIsGcj02: gpsIsGcj02 ?? this.gpsIsGcj02,
        relaunchedTo: relaunchedTo,
      );
}
