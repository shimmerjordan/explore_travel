import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:dio/dio.dart' show CancelToken;
import 'package:flutter/foundation.dart' show debugPrint, visibleForTesting;

import '../../ui/common/failure.dart' show describeFailure;
import '../sync/sync_storage.dart' show SyncConflict;
import 'link_wire.dart';

/// 对方要这边做的一件事。
class LinkAsk {
  LinkAsk(this.what, this.args, this.body, this.cancel, this._report);

  final String what;
  final Map<String, dynamic> args;
  final Uint8List? body;

  /// 对方不要了，或者连接断了。
  final CancelToken cancel;
  final void Function(Map<String, Object?> step) _report;
  final _since = Stopwatch()..start();
  int _told = -1000;

  /// 说一声做到哪儿了。说得太勤只会占着线路，所以一秒最多十次。
  void report(Map<String, Object?> step) {
    if (_since.elapsedMilliseconds - _told < 100) return;
    _told = _since.elapsedMilliseconds;
    _report(step);
  }
}

typedef LinkReply = ({Map<String, Object?> data, Uint8List? body});

/// 认识了的两台设备之间：你问我答，几件事可以同时进行。
///
///     问    {q: 编号, do: 做什么, …}
///     进展  {p: 编号, …}
///     答    {a: 编号, ok: {…}} 或 {a: 编号, err: 能直接给人看的原因}
///     不用了 {x: 编号}
///     说一声 {do: …}            不用回
///
/// 每 5 秒说一句空话，20 秒什么都没听到就当对方走了。只要线还通着，一件事做多久都等。
class LinkLine {
  LinkLine(this._wire, {required this.peer, this.serve, this.onTell}) {
    _beat = Timer.periodic(beat, (_) => _wire.send(const {}).ignore());
    unawaited(_listen());
  }

  @visibleForTesting
  static Duration beat = const Duration(seconds: 5),
      patience = const Duration(seconds: 20);

  final LinkWire _wire;

  /// 对方怎么称呼：车机，或者手机。
  final String peer;
  final Future<LinkReply> Function(LinkAsk ask)? serve;
  final void Function(String what, Map<String, dynamic> args)? onTell;

  late final Timer _beat;
  final _asked = <int, _Asked>{};
  final _doing = <int, CancelToken>{};
  final _done = Completer<void>();
  int _next = 0;

  Future<void> get done => _done.future;
  bool get open => !_done.isCompleted;
  StateError get _lost => StateError('和$peer断开了');

  /// 多久没听到对方的动静了。
  Duration get silence => _wire.silence;
  String get host => _wire.peerHost;

  /// 对方办不到时抛 [StateError]，里面是能直接给人看的原因；文件刚被别人改过时抛
  /// [SyncConflict]。
  Future<LinkPacket> ask(
    String what, {
    Map<String, Object?> args = const {},
    Uint8List? body,
    CancelToken? cancel,
    void Function(Map<String, dynamic> step)? onStep,
  }) async {
    if (!open) throw _lost;
    if (cancel?.isCancelled ?? false) throw StateError('已取消');
    final id = _next++, asked = _Asked(onStep, args['rel']);
    // 太大的当场就抛，不会记在等着回话的那张单子上。
    _wire.send({'q': id, 'do': what, ...args}, body).ignore();
    _asked[id] = asked;
    if (cancel != null) {
      unawaited(cancel.whenCancel.then((_) {
        if (_asked.remove(id) == null) return;
        _wire.send({'x': id}).ignore();
        asked.reply.completeError(StateError('已取消'));
      }));
    }
    return asked.reply.future;
  }

  void tell(String what, [Map<String, Object?> args = const {}]) {
    if (open) _wire.send({'do': what, ...args}).ignore();
  }

  Future<void> _listen() async {
    Object? why;
    try {
      while (true) {
        final p = await _wire.read(patience);
        _take(p.head, p.body);
      }
    } on Object catch (e) {
      why = e;
    }
    _end(why);
  }

  void _take(Map<String, dynamic> head, Uint8List? body) {
    switch (head) {
      case {'q': final int id, 'do': final String what}:
        unawaited(_answer(id, what, head, body));
      case {'do': final String what}:
        onTell?.call(what, head);
      case {'p': final int id}:
        _asked[id]?.onStep?.call(head);
      case {'a': final int id, 'ok': final Map<String, dynamic> ok}:
        _asked.remove(id)?.reply.complete((head: ok, body: body));
      case {'a': final int id, 'err': final String err}:
        final asked = _asked.remove(id);
        asked?.reply.completeError(head['conflict'] == true
            ? SyncConflict('${asked.rel}')
            : StateError(err.isEmpty ? '$peer那边出错了' : err));
      case {'x': final int id}:
        _doing.remove(id)?.cancel();
    }
  }

  Future<void> _answer(
      int id, String what, Map<String, dynamic> args, Uint8List? body) async {
    final cancel = _doing[id] = CancelToken();
    Map<String, Object?> head;
    Uint8List? data;
    try {
      final serve = this.serve;
      if (serve == null) throw UnsupportedError(what);
      final r = await serve(LinkAsk(what, args, body, cancel,
          (step) => _wire.send({'p': id, ...step}).ignore()));
      head = {'a': id, 'ok': r.data};
      data = r.body;
    } on SyncConflict {
      head = {'a': id, 'err': '', 'conflict': true};
    } catch (e, st) {
      if (!cancel.isCancelled) debugPrint('[互联] $what 没做成: $e\n$st');
      head = {'a': id, 'err': describeFailure(e) ?? ''};
    }
    // 已经说了不用的，对方不在等了。
    if (_doing.remove(id) == null || !open) return;
    try {
      await _wire.send(head, data);
    } on ArgumentError catch (_) {
      _wire.send({'a': id, 'err': '内容太大，传不了'}).ignore();
    } on Object catch (_) {
      // 断了，对方那头自己会知道。
    }
  }

  void close() => _end(null);

  void _end(Object? why) {
    if (!open) return;
    _done.complete();
    if (why != null && why is! SocketException) debugPrint('[互联] 断开: $why');
    _beat.cancel();
    _wire.close();
    for (final a in _asked.values) {
      a.reply.completeError(_lost);
    }
    _asked.clear();
    for (final t in _doing.values) {
      t.cancel();
    }
    _doing.clear();
  }
}

class _Asked {
  _Asked(this.onStep, this.rel);
  final void Function(Map<String, dynamic> step)? onStep;
  final Object? rel;
  final reply = Completer<LinkPacket>();
}
