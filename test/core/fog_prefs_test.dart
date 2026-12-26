import 'package:explore_journal/core/prefs.dart';
import 'package:explore_journal/models/models.dart';
import 'package:flutter_test/flutter_test.dart';

/// 迷雾颜色与浓度：新装就是黑雾；旧版的出厂值跟着换新，用户自己调过的不动。
void main() {
  FogStyle? styleOf(AppSettings s) => FogStyle.of(s.fogColor, s.fogOpacity);
  AppSettings stored(int color, double opacity) => AppSettings.fromJson(
      {'fogColor': color, 'fogOpacity': opacity, 'trailLevel': 3});

  test('新装的、存档里没有这两项的，都是黑雾', () {
    expect(styleOf(const AppSettings()), FogStyle.black);
    expect(styleOf(AppSettings.fromJson({})), FogStyle.black);
  });

  test('旧版出厂值从没动过：换成黑雾，别的设置不受影响', () {
    final s = stored(0xFF101820, 0.78);
    expect(styleOf(s), FogStyle.black);
    expect(s.trailLevel, 3);
  });

  test('颜色或浓度动过任何一项：原样保留', () {
    for (final (color, opacity) in [
      (0xFF101820, 0.6), // 只调过浓度
      (0xFF37474F, 0.78), // 只换过颜色
      (0xFF4E342E, 0.35),
    ]) {
      final s = stored(color, opacity);
      expect((s.fogColor, s.fogOpacity), (color, opacity));
      expect(styleOf(s), isNull);
    }
  });

  test('四种样式存下来再读出来，还认得是哪一种', () {
    for (final style in FogStyle.values) {
      final s = AppSettings.fromJson(const AppSettings()
          .copyWith(fogColor: style.color, fogOpacity: style.opacity)
          .toJson());
      expect(styleOf(s), style);
    }
  });
}
