import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:drift/native.dart';
import 'package:explore_journal/data/db/database.dart';
import 'package:explore_journal/services/group/group_chat.dart';
import 'package:explore_journal/services/group/group_lifecycle.dart'
    show splitText;
import 'package:explore_journal/services/group/group_wire.dart' show kMaxChunk;
import 'package:flutter_test/flutter_test.dart';

void main() {
  late AppDb db;
  late Directory home;
  late GroupChat chat;

  setUp(() {
    db = AppDb.forTesting(NativeDatabase.memory());
    home = Directory.systemTemp.createTempSync('group_chat');
    chat = GroupChat(db, home: () async => home);
  });
  tearDown(() async {
    await db.close();
    home.deleteSync(recursive: true);
  });

  Future<bool> save(String id, DateTime time, {String to = kGroupChat}) =>
      chat.save(
          id: id, peerId: to, author: '阿甲', time: time, mine: false, content: id);

  test('同一个编号只存一次；群聊和私聊分开', () async {
    final t = DateTime(2026, 1, 1, 8);
    expect(await save('jia#1', t), isTrue);
    expect(await save('jia#1', t), isFalse);
    expect(await save('jia#2', t, to: 'jia'), isTrue);
    expect((await chat.watch(kGroupChat).first).map((m) => m.uuid), ['jia#1']);
    expect((await chat.watch('jia').first).map((m) => m.uuid), ['jia#2']);
  });

  test('后到的总在最下面，哪怕对方的钟慢了、或者是补收的旧消息', () async {
    final t = DateTime(2026, 1, 1, 8);
    await save('jia#1', t);
    await save('yi#1', t.subtract(const Duration(hours: 3)));
    await save('jia#2', t.add(const Duration(minutes: 1)));
    final got = await chat.watch(kGroupChat).first;
    expect(got.map((m) => m.uuid), ['jia#2', 'yi#1', 'jia#1']);
    expect(got[1].time, t);
  });

  test('一次只取最近的若干条', () async {
    final t = DateTime(2026, 1, 1, 8);
    for (var i = 0; i < 10; i++) {
      await save('jia#$i', t.add(Duration(minutes: i)));
    }
    expect((await chat.watch(kGroupChat, limit: 3).first).map((m) => m.uuid),
        ['jia#9', 'jia#8', 'jia#7']);
  });

  test('语音：库里一行字，声音在文件里', () async {
    final line = await chat.keepVoice('3f2a-41#ff', Uint8List.fromList([1, 2]),
        const Duration(milliseconds: 7600));
    final v = GroupChat.voiceOf(line)!;
    expect((v.seconds, v.file), (8, '3f2a-41_ff.m4a'));
    expect(await (await chat.voiceFile(v.file))!.readAsBytes(), [1, 2]);
    expect(await chat.voiceFile('没有.m4a'), isNull);
    expect(GroupChat.voiceOf('[语音 8 秒] ../../x.m4a'), isNull);
    expect(GroupChat.voiceOf('普通的话'), isNull);
    // 队友照着这个样子打的字，不能让聊天页一画就报错。
    expect(GroupChat.voiceOf('[语音 ${'9' * 30} 秒] x.m4a'), isNull);
  });

  test('清理：一个月以前的删掉，总量超了从最旧的删起', () async {
    final dir = Directory('${home.path}/group_voice')..createSync();
    File file(String name, int bytes, Duration age) =>
        File('${dir.path}/$name.m4a')
          ..writeAsBytesSync(Uint8List(bytes))
          ..setLastModifiedSync(DateTime.now().subtract(age));
    const mb = 1024 * 1024;
    final old = file('old', 10, const Duration(days: 31));
    final a = file('a', 20 * mb, const Duration(days: 3));
    final b = file('b', 20 * mb, const Duration(days: 2));
    final c = file('c', 20 * mb, const Duration(days: 1));
    await chat.prune();
    expect([old, a, b, c].map((f) => f.existsSync()), [false, false, true, true]);
  });

  test('长文章拆成几条：每条都装得下，不切开一个字，拼回去一字不差', () {
    expect(splitText('你好'), ['你好']);
    final long = '走过的地方🚙abc' * 2000;
    final parts = splitText(long);
    expect(parts.length, greaterThan(1));
    expect(parts.join(), long);
    for (final p in parts) {
      expect(utf8.encode(p).length, lessThanOrEqualTo(kMaxChunk));
    }
  });
}
