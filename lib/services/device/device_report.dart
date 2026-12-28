import 'device_profile.dart';

/// 设备信息页要显示、也要能一键复制给开发者的内容。
typedef ReportSection = ({String title, List<(String, String)> rows});

/// 界面此刻的尺寸，来自 MediaQuery。
typedef WindowFacts = ({
  double width,
  double height,
  double pixelRatio,
  double textScale,
  double top,
  double bottom,
  double left,
  double right,
});

/// 把各处拿到的情况整理成能读的几段。缺的不写，不拿「未知」凑数；不含任何位置坐标。
/// [window] 在界面没开着时为空。
List<ReportSection> deviceReport({
  required DeviceProfile profile,
  required WindowFacts? window,
  required Map<String, dynamic> info,
  required Map<String, dynamic>? recorder,
  required DateTime now,
}) {
  final f = profile.facts;
  String has(Object? v) => v == true ? '有' : '没有';
  String n(num v) => v == v.roundToDouble() ? '${v.round()}' : v.toStringAsFixed(1);
  final providers = info['providers'] as List? ?? const [];
  final enabled = info['enabledProviders'] as List? ?? const [];
  final elapsed = (info['elapsedMs'] as num?)?.toInt();

  final device = <(String, String)>[
    if (f.model.isNotEmpty) ('型号', '${f.maker} ${f.brand} ${f.model}'),
    if (f.sdk > 0) ('系统', 'Android ${f.release}（API ${f.sdk}）'),
    if (f.abis.isNotEmpty) ('处理器', f.abis.join('、')),
    if (f.widthPx > 0)
      ('屏幕', '${f.widthPx} × ${f.heightPx} 像素，系统密度 ${f.systemDpi}'),
    if (window != null)
      (
        '界面',
        '${n(window.width)} × ${n(window.height)}，像素比 ${n(window.pixelRatio)}，'
            '文字 ×${window.textScale.toStringAsFixed(2)}，'
            '边距 上 ${n(window.top)} 下 ${n(window.bottom)} '
            '左 ${n(window.left)} 右 ${n(window.right)}'
      ),
    (
      '当作',
      '${profile.isCar ? '车机' : '手机'}'
          '（${profile.carChoice == null ? '自动判断' : '手动指定'}）'
    ),
    if (info.isNotEmpty) ...[
      ('谷歌服务', has(info['gms'])),
      (
        '系统自带',
        '浏览器${has(info['browser'])}、文件选择${has(info['filePicker'])}、'
            '相机${has(info['camera'])}'
      ),
    ],
    if (elapsed != null)
      (
        '开机',
        '${_span(elapsed)}，其中睡眠 '
            '${_span((info['sleptMs'] as num?)?.toInt() ?? 0)}，'
            '第 ${info['bootCount']} 次开机'
      ),
  ];

  final location = <(String, String)>[
    if (providers.isNotEmpty)
      (
        '定位来源',
        '${providers.join('、')}'
            '（已打开：${enabled.isEmpty ? '无' : enabled.join('、')}）'
      ),
  ];
  final r = recorder;
  if (r == null) {
    location.add(('记录', '没有在记录'));
  } else {
    int? ms(String k) => (r[k] as num?)?.toInt();
    final last = ms('lastFixMs'), skew = ms('clockSkewMs');
    final accuracy = r['accuracy'] as num?;
    location.addAll([
      (
        '记录',
        '进行中，已 ${_span(ms('runningMs')!)}'
            '${r['parked'] == true ? '，停车中' : ''}'
      ),
      ('方式', '${r['source']}'),
      (
        '最近定位',
        last == null
            ? '还没有'
            : '${_span(now.millisecondsSinceEpoch - last)}前'
                '${r['satellites'] == null ? '' : '，${r['satellites']} 颗星'}'
                '${accuracy == null ? '' : '，误差 ${n(accuracy)} 米'}'
      ),
      if (r['hasSpeed'] != null)
        ('芯片给出', '速度${has(r['hasSpeed'])}、方向${has(r['hasHeading'])}'),
      if (skew != null)
        (
          '系统钟',
          skew.abs() < 2000
              ? '和卫星时间一致'
              : '比卫星时间${skew > 0 ? '快' : '慢'} ${_span(skew.abs())}'
        ),
      ('点数', '收到 ${r['fixes']}，记下 ${r['written']}'),
      if (r['sleeps'] != null)
        ('异常', '睡醒 ${r['sleeps']} 次，挡掉跳点 ${r['rejected']} 个'),
    ]);
  }
  return [
    (title: '设备', rows: device),
    (title: '定位与记录', rows: location),
  ];
}

String _span(int ms) {
  final s = ms ~/ 1000;
  if (s < 60) return '$s 秒';
  if (s < 3600) return '${s ~/ 60} 分 ${s % 60} 秒';
  if (s < 86400) return '${s ~/ 3600} 小时 ${s % 3600 ~/ 60} 分';
  return '${s ~/ 86400} 天 ${s % 86400 ~/ 3600} 小时';
}
