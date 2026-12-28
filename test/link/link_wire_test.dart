import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:dio/dio.dart' show CancelToken;
import 'package:explore_journal/services/link/link_line.dart';
import 'package:explore_journal/services/link/link_wire.dart';
import 'package:explore_journal/services/sync/sync_storage.dart';
import 'package:flutter_test/flutter_test.dart';

import '../support/link_rig.dart' show until;

/// 认识了以后，两台设备之间怎么说话。

final _key = Uint8List.fromList(List.generate(32, (i) => i));

void main() {
  late ServerSocket server;
  setUp(() async => server = await ServerSocket.bind('127.0.0.1', 0));
  tearDown(() => server.close());

  /// 已经换好钥匙的一对。
  Future<(LinkWire, LinkWire)> wires() async {
    final accepted = server.first;
    final phone = LinkWire(await Socket.connect('127.0.0.1', server.port),
        car: false)
      ..secure(_key);
    final car = LinkWire(await accepted, car: true)..secure(_key);
    addTearDown(phone.close);
    addTearDown(car.close);
    return (car, phone);
  }

  Future<(LinkLine, LinkLine)> lines(
      Future<LinkReply> Function(LinkAsk ask) serve,
      {void Function(String, Map<String, dynamic>)? onTell}) async {
    final (c, p) = await wires();
    final car = LinkLine(c, peer: '手机', serve: serve, onTell: onTell);
    final phone = LinkLine(p, peer: '车机');
    addTearDown(car.close);
    addTearDown(phone.close);
    return (car, phone);
  }

  test('几件事同时说，各是各的，不会串', () async {
    final (_, phone) = await lines((ask) async {
      await Future<void>.delayed(Duration(milliseconds: ask.args['wait'] as int));
      return (data: {'n': ask.args['n']}, body: ask.body);
    });
    final replies = await Future.wait([
      for (var n = 0; n < 20; n++)
        phone.ask('x',
            args: {'n': n, 'wait': (20 - n) * 3},
            body: Uint8List.fromList(List.filled(n * 5000, n))),
    ]);
    for (var n = 0; n < 20; n++) {
      expect(replies[n].head['n'], n);
      expect(replies[n].body, List.filled(n * 5000, n));
    }
  });

  test('对方办不到时，原因原样带回来；刚被别人改过单独认得出来', () async {
    final (_, phone) = await lines((ask) async => throw switch (ask.what) {
          'full' => const FileSystemException('x', '', OSError('no space', 28)),
          'clash' => SyncConflict('a.zip'),
          'odd' => ArgumentError('english only'),
          _ => StateError('车机正忙'),
        });
    Future<String> why(String what) async {
      try {
        await phone.ask(what);
      } on StateError catch (e) {
        return e.message;
      }
      fail('该失败的');
    }

    expect(await why('busy'), '车机正忙');
    expect(await why('full'), '设备存储空间不足');
    expect(await why('odd'), '车机那边出错了');
    await expectLater(phone.ask('clash', args: {'rel': 'a.zip'}),
        throwsA(isA<SyncConflict>()));
    expect(phone.open, isTrue);
  });

  test('太大传不了的，问的、答的都当场说清，不让人干等，线还通着', () async {
    final big = Uint8List(kMaxLinkBody + 1);
    final (_, phone) = await lines((ask) async =>
        (data: const <String, Object?>{}, body: ask.what == 'get' ? big : null));
    await expectLater(
        phone.ask('get'),
        throwsA(isA<StateError>()
            .having((e) => e.message, 'm', '内容太大，传不了')));
    await expectLater(phone.ask('put', body: big), throwsArgumentError);
    await phone.ask('x');
    // 没发出去的那一句不能还记在等回话的单子上，断开时会冒出没人接的错误。
    phone.close();
  });

  test('不要了：这头马上放手，那头也停下', () async {
    CancelToken? theirs;
    final (_, phone) = await lines((ask) async {
      theirs = ask.cancel;
      await ask.cancel.whenCancel;
      throw StateError('停了');
    });
    final mine = CancelToken();
    final r = phone.ask('long', cancel: mine);
    await until(() => theirs != null);
    mine.cancel();
    await expectLater(
        r, throwsA(isA<StateError>().having((e) => e.message, 'm', '已取消')));
    await until(() => theirs!.isCancelled);
    expect(phone.open, isTrue, reason: '只是不要这一件，线还通着');
  });

  test('进展一路报过来，但不会报得太勤', () async {
    final (_, phone) = await lines((ask) async {
      for (var i = 0; i < 300; i++) {
        ask.report({'at': i / 300});
        await Future<void>.delayed(const Duration(milliseconds: 1));
      }
      return (data: const <String, Object?>{}, body: null);
    });
    final seen = <double>[], took = Stopwatch()..start();
    await phone.ask('x', onStep: (s) => seen.add((s['at'] as num).toDouble()));
    expect(seen.length,
        inInclusiveRange(2, took.elapsedMilliseconds ~/ 100 + 1));
    expect(seen, [...seen]..sort());
  });

  test('断开时，正等着的都说「断开了」，对方正做的也叫停', () async {
    CancelToken? theirs;
    final (car, phone) = await lines((ask) async {
      theirs = ask.cancel;
      return Completer<LinkReply>().future;
    });
    final r = phone.ask('x');
    await until(() => theirs != null);
    phone.close();
    await expectLater(
        r, throwsA(isA<StateError>().having((e) => e.message, 'm', '和车机断开了')));
    await car.done;
    expect(theirs!.isCancelled, isTrue);
    await expectLater(phone.ask('y'), throwsStateError);
  });

  test('对方没了声音，过一阵就当它走了；只是慢，不断', () async {
    LinkLine.beat = const Duration(milliseconds: 50);
    LinkLine.patience = const Duration(milliseconds: 1000);
    addTearDown(() {
      LinkLine.beat = const Duration(seconds: 5);
      LinkLine.patience = const Duration(seconds: 20);
    });
    final (_, phone) = await lines((ask) async {
      await Future<void>.delayed(const Duration(milliseconds: 1800));
      return (data: {'ok': true}, body: null);
    });
    expect((await phone.ask('slow')).head, {'ok': true});

    // 那头连空话也不说了（手机被系统冻住）。
    await server.close();
    server = await ServerSocket.bind('127.0.0.1', 0);
    final (_, p) = await wires();
    final lonely = LinkLine(p, peer: '车机');
    final since = Stopwatch()..start();
    await lonely.done;
    expect(since.elapsedMilliseconds, inInclusiveRange(900, 8000));
  });

  test('重放、调换次序、掐掉一段、改一个比特，都解不开', () async {
    // 先录下一段真的。
    final record = <Uint8List>[];
    final accepted = server.first;
    final phone = LinkWire(await Socket.connect('127.0.0.1', server.port),
        car: false)
      ..secure(_key);
    addTearDown(phone.close);
    final raw = await accepted;
    final all = BytesBuilder();
    raw.listen(all.add);
    await phone.send({'n': 1});
    await phone.send({'n': 2});
    await phone.send({'n': 3}, Uint8List(70000));
    await until(() => all.length > 70000 + 200);
    var bytes = all.toBytes();
    while (bytes.isNotEmpty) {
      final n = 4 + ByteData.sublistView(bytes).getUint32(0);
      record.add(Uint8List.sublistView(bytes, 0, n));
      bytes = Uint8List.sublistView(bytes, n);
    }
    expect(record.length, 2 + 1 + 3, reason: '三句话，最后一句带着三段数据');

    Future<List<Object?>> feed(List<Uint8List> frames) async {
      await server.close();
      server = await ServerSocket.bind('127.0.0.1', 0);
      final accepted = server.first;
      final s = await Socket.connect('127.0.0.1', server.port);
      final car = LinkWire(await accepted, car: true)..secure(_key);
      frames.forEach(s.add);
      await s.flush();
      await s.close();
      final got = <Object?>[];
      try {
        while (true) {
          got.add((await car.read(const Duration(seconds: 2))).head['n']);
        }
      } on FormatException {
        got.add('坏');
      } on SocketException {
        got.add('完');
      } finally {
        car.close();
        s.destroy();
      }
      return got;
    }

    expect(await feed(record), [1, 2, 3, '完']);
    expect(await feed([record[0], record[0], record[1]]), [1, '坏']);
    expect(await feed([record[1], record[0]]), ['坏']);
    expect(await feed([record[0], record[2]]), [1, '坏']);
    expect(await feed([...record.take(3), record[4], record[3], record[5]]),
        [1, 2, '坏']);
    expect(await feed([...record.take(4), record[5]]), [1, 2, '坏']);
    for (final at in [4, 20, record[0].length - 1]) {
      final bad = Uint8List.fromList(record[0])..[at] ^= 1;
      expect(await feed([bad]), ['坏'], reason: '第 $at 个字节');
    }
    // 手机说过的话，不能掉过头来放给手机听。
    await server.close();
    server = await ServerSocket.bind('127.0.0.1', 0);
    final back = server.first;
    final echo = LinkWire(await Socket.connect('127.0.0.1', server.port),
        car: false)
      ..secure(_key);
    addTearDown(echo.close);
    (await back).add(record[0]);
    await expectLater(
        echo.read(const Duration(seconds: 2)), throwsFormatException);
  });
}
