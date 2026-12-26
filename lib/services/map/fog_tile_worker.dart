import 'dart:async';
import 'dart:collection';
import 'dart:isolate';

import 'package:flutter/foundation.dart'
    show debugPrint, kIsWeb, visibleForTesting;

import 'fog_tile_baker.dart';

typedef _Task = FogPicture? Function(FogTileBaker baker);

/// 住在后台 isolate 里的 [FogTileBaker]。
///
/// 迷雾块只在那边存一份，这边只发「装这些块」「画这张」。任务严格按发出的顺序做：
/// 改动发出之后再要的瓦片，一定带着那次改动。
///
/// 网页没有后台 isolate，就在界面线程里画，每张之间让出一次，别把一整屏挤进同一帧。
class FogTileWorker {
  /// 测试用：每派出一张就告诉它。
  @visibleForTesting
  static void Function(FogTileJob job)? onBake;

  final FogTileBaker? _local = kIsWeb ? FogTileBaker() : null;
  Future<void> _lastLocal = Future.value();

  ReceivePort? _inbox;
  Isolate? _isolate;
  SendPort? _to;
  final List<Object> _early = []; // isolate 起来之前攒下的任务
  final Queue<Completer<FogPicture?>> _waiting = Queue();
  bool _closed = false;

  FogTileWorker() {
    if (_local != null) return;
    final inbox = _inbox = ReceivePort();
    inbox.listen((m) {
      if (m is SendPort) {
        _to = m;
        _early.forEach(m.send);
        _early.clear();
      } else {
        _waiting.removeFirst().complete(m as FogPicture?);
      }
    });
    Isolate.spawn(_serve, inbox.sendPort, debugName: 'fog').then((i) {
      _isolate = i;
      if (_closed) i.kill(priority: Isolate.immediate);
    });
  }

  void setStyle(FogTileStyle style) => _run(_setStyle(style));
  void putRegion(int region, FogRows rows) => _run(_put(region, rows));
  void patch(FogRows rows) => _run(_patch(rows));
  void dropBitmaps(int region) => _run(_drop(region));
  void clear() => _run(_clear);

  /// 画一张；画的时候出错返回 null。
  Future<FogPicture?> bake(FogTileJob job) {
    onBake?.call(job);
    final local = _local;
    if (local != null) {
      final done = _lastLocal.then((_) => Future.delayed(
          const Duration(milliseconds: 1),
          () => _closed ? null : _guarded(_bake(job), local)));
      _lastLocal = done;
      return done;
    }
    final reply = Completer<FogPicture?>();
    _waiting.add(reply);
    _run(_bake(job), reply: true);
    return reply.future;
  }

  void close() {
    _closed = true;
    _isolate?.kill(priority: Isolate.immediate);
    _inbox?.close();
  }

  void _run(_Task task, {bool reply = false}) {
    if (_closed) return;
    final local = _local, to = _to;
    if (local != null) {
      task(local);
    } else if (to != null) {
      to.send((reply, task));
    } else {
      _early.add((reply, task));
    }
  }

  // 任务要整个搬去另一个 isolate，只能带着自己的参数走：写成静态函数，免得闭包顺手
  // 捎上 this（里面有搬不走的端口）。
  static _Task _setStyle(FogTileStyle style) => (b) {
        b.style = style;
        return null;
      };
  static _Task _put(int region, FogRows rows) =>
      (b) => _none(b.putRegion(region, rows));
  static _Task _patch(FogRows rows) => (b) => _none(b.patch(rows));
  static _Task _drop(int region) => (b) => _none(b.dropBitmaps(region));
  static FogPicture? _clear(FogTileBaker b) => _none(b.clear());
  static _Task _bake(FogTileJob job) => (b) => b.bake(job);
  static FogPicture? _none(void _) => null;

  /// 画坏一张只是那一格暂时盖着雾，不能让后面的全都等不到。
  static FogPicture? _guarded(_Task task, FogTileBaker baker) {
    try {
      return task(baker);
    } catch (e) {
      debugPrint('[FOG] $e');
      return null;
    }
  }

  static void _serve(SendPort out) {
    final baker = FogTileBaker();
    final inbox = ReceivePort();
    out.send(inbox.sendPort);
    inbox.listen((m) {
      final (reply, task) = m as (bool, _Task);
      final picture = _guarded(task, baker);
      if (reply) out.send(picture);
    });
  }
}
