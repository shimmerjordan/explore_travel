import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

/// 假的安卓那一侧：记下向系统借了、还了几次声音，也能像导航那样把声音要走再还回来。
class FakeSound {
  FakeSound() {
    _messenger.setMockMethodCallHandler(_channel, (call) async {
      log.add(call.method);
      return call.method == 'borrow' ? answer : null;
    });
    addTearDown(() => _messenger.setMockMethodCallHandler(_channel, null));
  }

  static const _channel = MethodChannel('explorejournal/sound_focus');
  static TestDefaultBinaryMessenger get _messenger =>
      TestWidgetsFlutterBinding.ensureInitialized().defaultBinaryMessenger;

  /// `borrow` 和 `giveBack`，按先后排。
  final log = <String>[];

  /// 借的时候系统怎么答：1 给，0 不给，2 正打着电话、挂了再给。
  int answer = 1;

  /// 系统说声音的归属变了：−3、−2 临时让一让，−1 归别人了，1 还回来了。
  Future<void> change(int code) => _messenger.handlePlatformMessage(
      _channel.name,
      _channel.codec.encodeMethodCall(MethodCall('changed', code)),
      (_) {});
}
