import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:drift/drift.dart' show Value;
import 'package:drift/native.dart';
import 'package:explore_journal/data/db/database.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  late AppDb db;
  setUp(() => db = AppDb.forTesting(NativeDatabase.memory()));
  tearDown(() => db.close());

  final t0 = DateTime(2026, 8);
  Future<int> add(String title,
          {String text = '', DateTime? time, String? rich, String media = ''}) =>
      db.insertJournal(JournalEntriesCompanion.insert(
        time: time ?? t0,
        lat: 31.2,
        lng: 121.4,
        title: title,
        layerId: 1,
        mediaPaths: Value(media),
        richContent: Value(rich ??
            jsonEncode([
              {'insert': '$text\n'}
            ])),
      ));
  Future<List<String>> search(String q) async =>
      [for (final j in await db.journalPage(query: q)) j.title];

  test('搜得到一串中文中间的几个字，标题正文都算', () async {
    await add('上海外滩夜景');
    await add('周末', text: '去了趟外滩');
    await add('成都');
    expect(await search('上海'), ['上海外滩夜景']);
    expect(await search('外滩'), unorderedEquals(['上海外滩夜景', '周末']));
    expect(await search('  上海  夜景 '), ['上海外滩夜景'], reason: '空格隔开的都要有');
    expect(await search('北京'), isEmpty);
  });

  test('符号不会让搜索报错，也搜不到存储格式里的字', () async {
    await add('C++ 笔记', text: '2026-08 "引号" 100%');
    await add('带图', rich: jsonEncode([
      {'insert': '前半句'},
      {'insert': '后半句', 'attributes': {'bold': true}},
      {'insert': {'image': '/x/a.jpg'}},
    ]));
    for (final q in ['C++', 'c++', '2026-08', '"引号"', '100%']) {
      expect(await search(q), ['C++ 笔记'], reason: q);
    }
    expect(await search('半句后半'), ['带图'], reason: '中途换了粗体也是一句话');
    for (final q in ['insert', 'image', 'bold', '图片', 'a.jpg']) {
      expect(await search(q), isEmpty, reason: q);
    }
  });

  test('一页页翻：不重不漏，同一秒的也不丢', () async {
    for (var i = 0; i < 130; i++) {
      await add('第 $i 篇', time: t0.add(Duration(minutes: i ~/ 40)));
    }
    final seen = <String>[];
    JournalEntry? last;
    while (true) {
      final page = await db.journalPage(after: last);
      seen.addAll(page.map((j) => j.title));
      if (page.length < 50) break;
      last = page.last;
    }
    expect(seen, hasLength(130));
    expect(seen.toSet(), hasLength(130));
    expect(seen.first, '第 129 篇', reason: '从新到旧');
  });

  test('搜索结果也分页，跨过中间一大段不匹配的', () async {
    for (var i = 0; i < 420; i++) {
      await add(i % 7 == 0 ? '外滩 $i' : '别处 $i',
          time: t0.add(Duration(minutes: i)));
    }
    final first = await db.journalPage(query: '外滩');
    final rest = await db.journalPage(query: '外滩', after: first.last);
    expect((first.length, rest.length), (50, 10));
    expect({...first, ...rest}.map((j) => j.id).toSet(), hasLength(60));
  });

  test('五千篇里搜一个没有的词，中途界面一直有机会画', () async {
    // 和真机一样把库放在后台，否则查询之间根本不经过事件循环，量不出来。
    final dir = Directory.systemTemp.createTempSync('ej_page');
    addTearDown(() => dir.deleteSync(recursive: true));
    await db.close();
    db = AppDb.forTesting(
        NativeDatabase.createInBackground(File('${dir.path}/a.sqlite')));
    final body = jsonEncode([
      {'insert': '走了很远的路，看了很多风景。' * 40}
    ]);
    await db.batch((b) => b.insertAll(db.journalEntries, [
          for (var i = 0; i < 5000; i++)
            JournalEntriesCompanion.insert(
                time: t0.add(Duration(minutes: i)),
                lat: 0,
                lng: 0,
                title: '第 $i 篇',
                layerId: 1,
                richContent: Value(body)),
        ]));
    final total = Stopwatch()..start();
    var longest = 0, last = 0;
    final beat = Timer.periodic(const Duration(milliseconds: 1), (_) {
      longest = max(longest, total.elapsedMilliseconds - last);
      last = total.elapsedMilliseconds;
    });
    expect(await search('没有这个词'), isEmpty);
    beat.cancel();
    // ignore: avoid_print
    print('5000 篇搜索合计 ${total.elapsedMilliseconds} ms，最长一次占用 $longest ms');
    expect(longest, inInclusiveRange(1, 200));
  });

  test('找得出还有本机照片的手账', () async {
    await add('栏里', media: 'https://x/a.jpg\n/data/b.jpg');
    await add('正文里', rich: jsonEncode([
      {'insert': {'image': '/data/c.jpg'}}
    ]));
    await add('都传完了', media: 'gh-private://a/b@main/c.jpg');
    await add('没有图');
    expect((await db.journalWithLocalImages()).map((j) => j.title),
        unorderedEquals(['栏里', '正文里']));
  });
}
