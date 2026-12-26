/// 面向用户的数值/时间格式化。全 App 共用，别在页面里再抄一份。
library;

/// 字节数 → `B / KB / MB / GB`，KB 与 MB 一位小数，GB 两位。
String fmtBytes(int b) {
  if (b < 1024) return '$b B';
  if (b < 1024 * 1024) return '${(b / 1024).toStringAsFixed(1)} KB';
  if (b < 1024 * 1024 * 1024) {
    return '${(b / 1024 / 1024).toStringAsFixed(1)} MB';
  }
  return '${(b / 1024 / 1024 / 1024).toStringAsFixed(2)} GB';
}

/// 带千分位的整数：`1,234,567`。
String fmtCount(int n) => '$n'.replaceAllMapped(
    RegExp(r'(?<=\d)(?=(\d{3})+$)'), (_) => ',');

/// 相对时间：「刚刚 / N 分钟前 / N 小时前 / N 天前」，满一周落回 `yyyy-MM-dd`。
/// [now] 只为测试注入。
String fmtRelativeTime(DateTime t, {DateTime? now}) {
  final diff = (now ?? DateTime.now()).difference(t);
  if (diff.inMinutes < 1) return '刚刚';
  if (diff.inMinutes < 60) return '${diff.inMinutes} 分钟前';
  if (diff.inHours < 24) return '${diff.inHours} 小时前';
  if (diff.inDays < 7) return '${diff.inDays} 天前';
  final m = t.month.toString().padLeft(2, '0');
  final d = t.day.toString().padLeft(2, '0');
  return '${t.year}-$m-$d';
}

/// 路程、距离（米）：「350 m」「3.2 km」「128 km」。
String fmtDistance(double meters) => meters < 1000
    ? '${meters.round()} m'
    : '${(meters / 1000).toStringAsFixed(meters < 10000 ? 1 : 0)} km';

/// 多长时间：「45 秒」「4 分钟」「1 小时 20 分」「2 天 3 小时」。跨天的动辄几十个小时，
/// 换成天才看得懂。
String fmtDuration(Duration d) {
  if (d.inMinutes < 1) return '${d.inSeconds} 秒';
  if (d.inHours < 1) return '${d.inMinutes} 分钟';
  final (big, unit, small, smallUnit) = d.inDays < 1
      ? (d.inHours, '小时', d.inMinutes % 60, '分')
      : (d.inDays, '天', d.inHours % 24, '小时');
  return '$big $unit${small == 0 ? '' : ' $small $smallUnit'}';
}

/// 面积（km²）→ `m² / km²`。不到 0.1 km² 换成 m²，走一小段路才不会显示成
/// 「0.00 km²」；满 100 km² 不带小数。
String fmtArea(double km2) => km2 < 0.1
    ? '${(km2 * 1e6).round()} m²'
    : '${km2.toStringAsFixed(km2 < 100 ? 2 : 0)} km²';

/// 占比（0 到 1）→ 百分数。1% 以上留两位小数，更小的写到看得出不是零，最多四位。
String fmtPercent(double fraction) {
  final p = fraction * 100;
  if (p <= 0) return '0%';
  for (var digits = 2; digits <= 4; digits++) {
    final s = p.toStringAsFixed(digits);
    if (double.parse(s) > 0) return '$s%';
  }
  return '<0.0001%';
}

/// 钟点「14:32」，不是今天的带上日期「12月24日 14:32」。放着不刷新也不会过时，
/// 所以位置、聊天这类不定时重画的地方用它，不用「几分钟前」。
String fmtClock(DateTime t, {DateTime? now}) {
  final n = now ?? DateTime.now();
  final clock = '${t.hour}:${t.minute.toString().padLeft(2, '0')}';
  if (t.year == n.year && t.month == n.month && t.day == n.day) return clock;
  return '${t.year == n.year ? '' : '${t.year}年'}${t.month}月${t.day}日 $clock';
}
