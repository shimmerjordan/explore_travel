import 'dart:async';
import 'dart:ffi';
import 'dart:io';

/// 每个测试文件跑之前都先经过这里（文件名是 flutter_test 定的）。
///
/// 把临时目录换到内存里。不少测试要写真实的库文件，每次都等磁盘写实；而 `flutter test`
/// 自己正往磁盘上写几百 MB 的编译结果，一次能等两百多毫秒，单条测试就拖过半分钟、超时。
/// 没有 /dev/shm 的系统照旧。
///
/// 不用 `IOOverrides` 换临时目录：装上它以后 `FileSystemEntity.type` 一律说「不存在」
/// （Dart 3.8 传路径时少了结尾的零），测到的就不是平时的行为了。
Future<void> testExecutable(FutureOr<void> Function() testMain) async {
  if (Directory('/dev/shm').existsSync()) _setenv('TMPDIR', '/dev/shm');
  await testMain();
}

void _setenv(String name, String value) {
  final libc = DynamicLibrary.process();
  final malloc = libc.lookupFunction<Pointer<Uint8> Function(Size),
      Pointer<Uint8> Function(int)>('malloc');
  final setenv = libc.lookupFunction<
      Int Function(Pointer<Uint8>, Pointer<Uint8>, Int),
      int Function(Pointer<Uint8>, Pointer<Uint8>, int)>('setenv');
  Pointer<Uint8> c(String s) => malloc(s.length + 1)
    ..asTypedList(s.length + 1).setAll(0, [...s.codeUnits, 0]);
  setenv(c(name), c(value), 1);
}
