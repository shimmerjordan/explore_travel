import 'dart:io';
import 'dart:math';

import 'package:drift/drift.dart' show driftRuntimeOptions;
import 'package:flutter/foundation.dart';
import 'package:flutter_test/flutter_test.dart';

import '../support/sync_world.dart';

/// 几台设备加一台装着世界迷雾的手机，随机走路、擦除、同步、断网，最后逐格核对：不丢、
/// 不复活、处处一致。`SYNC_FUZZ=500` 多跑一些。
void main() {
  driftRuntimeOptions.dontWarnAboutMultipleDatabases = true;
  final rounds = int.parse(Platform.environment['SYNC_FUZZ'] ?? '6');
  final first = int.parse(Platform.environment['SYNC_FUZZ_FROM'] ?? '1');

  late DebugPrintCallback print;
  setUp(() {
    print = debugPrint;
    debugPrint = (_, {wrapWidth}) {};
  });
  tearDown(() => debugPrint = print);

  Future<void> play(int seed,
      {bool ignoreConditions = false, bool overlap = false}) async {
    final world = SyncWorld(seed,
        count: 2 + seed % 3, ignoreConditions: ignoreConditions);
    await world.setUp();
    final rng = world.rng;
    for (var step = 0; step < 60; step++) {
      final d = world.pick(world.devices);
      switch (rng.nextInt(100)) {
        case < 30:
          await world.walk(d);
        case < 38:
          world.walkFow();
        case < 50:
          await world.erase(d);
        case < 54:
          await world.deletePoint(d);
        case < 56:
          await world.forget(d);
        case < 60:
          await world.syncFow();
        case < 66:
          if (overlap) {
            // 对到一半，世界迷雾也来同步。
            var skip = rng.nextInt(12);
            world.folder.between = () async {
              if (skip-- == 0) await world.syncFow();
            };
          }
          await world.link(world.pick(world.linked));
          world.folder.between = null;
        case < 70:
          await world.link(world.pick(world.linked),
              failAfter: rng.nextInt(8), late: rng.nextBool());
        case < 83:
          if (overlap) {
            // 同步到一半，别的设备也来同步。
            var left = 1 + rng.nextInt(2), skip = rng.nextInt(12);
            final others = world.devices.where((o) => o != d).toList();
            world.cloud.between = () async {
              if (left == 0 || skip-- > 0) return;
              left--;
              skip = rng.nextInt(12);
              await world.sync(world.pick(others));
            };
          }
          await world.sync(d);
          world.cloud.between = null;
        case < 90:
          await world.sync(d, pullOnly: true);
        default:
          await world.sync(d,
              failAfter: rng.nextInt(20),
              late: rng.nextBool(),
              pullOnly: rng.nextInt(4) == 0);
      }
    }
    await world.settle(onlyNeverSwept: ignoreConditions);
    await world.tearDown();
  }

  for (var i = 0; i < max(1, rounds); i++) {
    final seed = first + i;
    test('轮流同步，随时断网 #$seed', () => play(seed),
        timeout: const Timeout(Duration(minutes: 2)));
    test('同时同步 #$seed', () => play(seed, overlap: true),
        timeout: const Timeout(Duration(minutes: 2)));
    test('同时同步，服务器不认条件写 #$seed',
        () => play(seed, overlap: true, ignoreConditions: true),
        timeout: const Timeout(Duration(minutes: 2)));
  }
}
