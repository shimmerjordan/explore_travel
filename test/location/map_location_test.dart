import 'package:explore_journal/ui/map/map_location.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:geolocator/geolocator.dart';

/// 地图上那个蓝点的定位来源。
void main() {
  testWidgets('没给定位权限：打开地图问一次，之后自己重试但不再弹窗', (tester) async {
    final asked = <bool>[];
    var subscribed = 0;
    final source = MapLocationSource(
      isRecording: () => false,
      livePoints: () => const Stream.empty(),
      positions: (_) {
        subscribed++;
        return Stream.error(const PermissionDeniedException('denied'));
      },
      currentOnce: ({bool ask = true}) async {
        asked.add(ask);
        return null;
      },
      onUnavailable: () {},
    );
    await source.begin();
    expect(asked, [true]);

    // 弹窗关掉，应用回到前台。
    source
      ..background = true
      ..background = false;
    await tester.pump(const Duration(minutes: 10));
    expect(subscribed, greaterThan(10), reason: '权限给回来了要能自己好');
    expect(asked.skip(1), isNotEmpty);
    expect(asked.skip(1), everyElement(isFalse),
        reason: '用户刚拒绝过，不能每分钟再弹一次');
    source.dispose();
  });
}
