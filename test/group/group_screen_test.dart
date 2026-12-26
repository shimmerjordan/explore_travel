import 'dart:convert';
import 'dart:io';

import 'package:drift/native.dart';
import 'package:explore_journal/app/providers.dart';
import 'package:explore_journal/core/prefs.dart';
import 'package:explore_journal/data/db/database.dart';
import 'package:explore_journal/models/models.dart' show GroupTransport;
import 'package:explore_journal/services/group/group_chat.dart';
import 'package:explore_journal/services/group/group_session.dart';
import 'package:explore_journal/services/group/group_voice.dart';
import 'package:explore_journal/services/group/group_wire.dart';
import 'package:explore_journal/ui/common/app_theme.dart';
import 'package:explore_journal/ui/group/chat_panel.dart';
import 'package:explore_journal/ui/group/group_screen.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:record/record.dart';
import 'package:shared_preferences/shared_preferences.dart';

/// 界面只看状态、只调生命周期的几个方法，所以这里给它一个只记账的假生命周期。
class FakeLifecycle extends Fake implements GroupLifecycle {
  int reconciled = 0;
  final sent = <(String, String?)>[];
  final resent = <String>[];
  Object? refuse;
  ({GroupTransport via, String server})? tested;

  @override
  List<String> get lanIps => const ['192.168.1.5'];

  @override
  Future<void> reconcile() async => reconciled++;

  @override
  Future<void> sendText(String text, {String? to}) async {
    if (refuse case final e?) throw e;
    sent.add((text, to));
  }

  @override
  Future<void> resend(ChatMessage m) async => resent.add(m.uuid);

  @override
  Future<({bool ok, String text})> test(
      {required GroupTransport via,
      required String group,
      required String server,
      required String token}) async {
    tested = (via: via, server: server);
    return (ok: false, text: '服务器要访问口令，没填或者填错了');
  }
}

/// 没给权限的话筒。
class NoMic extends Fake implements AudioRecorder {
  @override
  Future<bool> hasPermission({bool request = true}) async => false;
  @override
  Future<void> dispose() async {}
}

/// 第一次按没录成，第二次好好录完。
class BrokenOnce extends PttController {
  BrokenOnce() : super((_, __, ___) async {}, recorder: NoMic.new);
  bool _broken = true;

  @override
  Future<String?> press({String? to}) async {
    if (_broken) {
      _broken = false;
      return '麦克风用不了';
    }
    state = PttPhase.talking;
    return null;
  }

  @override
  Future<String?> release() async {
    state = PttPhase.idle;
    return null;
  }
}

const phone = Size(360, 740), split = Size(950, 540), car = Size(1368, 540);

void main() {
  late AppDb db;
  late Directory home;
  late FakeLifecycle life;
  late ProviderContainer app;

  setUp(() {
    db = AppDb.forTesting(NativeDatabase.memory());
    life = FakeLifecycle();
    home = Directory.systemTemp.createTempSync('group_ui');
  });
  tearDown(() async {
    await db.close();
    home.deleteSync(recursive: true);
  });

  Future<void> open(
    WidgetTester tester, {
    Size size = phone,
    GroupStatus status = kGroupOff,
    List<GroupPeer> peers = const [],
    Map<String, Object?> settings = const {},
    Map<String, Object> prefs = const {},
    Widget page = const GroupScreen(),
    double textScale = 1,
    List<Override> extra = const [],
  }) async {
    SharedPreferences.setMockInitialValues({
      'app_settings_v1': jsonEncode({'selfPeerId': 'me', ...settings}),
      ...prefs,
    });
    tester.view
      ..devicePixelRatio = 1
      ..physicalSize = size;
    addTearDown(tester.view.reset);
    await tester.pumpWidget(ProviderScope(
      overrides: [
        dbProvider.overrideWithValue(db),
        groupChatProvider
            .overrideWithValue(GroupChat(db, home: () async => home)),
        groupLifecycleProvider.overrideWithValue(life),
        groupStatusProvider.overrideWith((_) => status),
        groupPeersProvider.overrideWith((_) => peers),
        ...extra,
      ],
      child: MaterialApp(
        theme: buildAppTheme(Brightness.dark),
        builder: (context, child) => MediaQuery(
          data: MediaQuery.of(context)
              .copyWith(textScaler: TextScaler.linear(textScale)),
          child: child!,
        ),
        home: page,
      ),
    ));
    app = ProviderScope.containerOf(tester.element(find.byType(MaterialApp)));
    await tester.pumpAndSettle();
  }

  void ui(String name, Future<void> Function(WidgetTester) body) =>
      testWidgets(name, (tester) async {
        await body(tester);
        // 取消数据库的监听会留一个零时长的定时器，收场前让它走完。
        await tester.pumpWidget(const SizedBox());
        await tester.pump(const Duration(seconds: 1));
      });

  AppSettings settingsNow() => app.read(settingsProvider);
  Finder field(String label) => find.widgetWithText(TextField, label);

  const online = (phase: GroupPhase.online, note: null);
  final jia = GroupPeer(
      id: 'jia',
      name: '阿甲',
      color: 0xFFFFA726,
      online: true,
      fix: GroupFix(time: DateTime(2020, 1, 2, 8, 5), lat: 30, lng: 104));
  const yi = GroupPeer(id: 'yi', name: '阿乙', color: 0xFF7E57C2, online: false);

  Future<void> say(String id,
          {String to = kGroupChat,
          String text = '',
          bool mine = false,
          DateTime? time}) =>
      GroupChat(db).save(
          id: id,
          peerId: to,
          author: mine ? '我' : '阿甲',
          time: time ?? DateTime.now(),
          mine: mine,
          content: text);

  group('没开的时候', () {
    ui('先说缺什么；填好才能连，连接时一次存好', (tester) async {
      await open(tester, settings: {'groupTransport': 4});
      expect(find.text('先填群组 ID'), findsOneWidget);
      expect(tester.widget<FilledButton>(find.byType(FilledButton)).onPressed,
          isNull);

      await tester.enterText(field('群组 ID'), ' 川藏线 ');
      await tester.pump();
      expect(find.text('先填服务器地址'), findsOneWidget);
      await tester.enterText(field('服务器地址'), 'https://ej.example.com');
      await tester.enterText(field('群组口令（选填）'), '芝麻 ');
      await tester.pump();
      await tester.ensureVisible(find.text('连接'));
      await tester.tap(find.text('连接'));
      await tester.pumpAndSettle();

      final s = settingsNow();
      expect((s.groupId, s.p2pPassphrase, s.relayServerUrl),
          ('川藏线', '芝麻', 'https://ej.example.com'));
      expect(s.groupAutoConnect, isTrue);
      expect(life.reconciled, 1);
    });

    ui('排行榜填过服务器的，这里先填好；昵称去个人资料里改', (tester) async {
      await open(tester, settings: {
        'displayName': '老王',
        'groupTransport': 4,
        'leaderboardServerUrl': 'https://board.example.com',
      });
      expect(find.text('https://board.example.com'), findsOneWidget);
      await tester.ensureVisible(find.text('老王'));
      await tester.tap(find.text('老王'));
      for (var i = 0; i < 5; i++) {
        await tester.pump(const Duration(milliseconds: 200));
      }
      expect(find.text('个人资料'), findsOneWidget);
    });

    ui('填了一半就离开：存着，但不会自己连上', (tester) async {
      await open(tester);
      await tester.enterText(field('群组 ID'), '川藏线');
      FocusManager.instance.primaryFocus!.unfocus();
      await tester.pumpAndSettle();
      expect(settingsNow().groupId, '川藏线');
      expect(settingsNow().groupAutoConnect, isFalse);
    });

    ui('光标还在框里就退出这一页，也存着', (tester) async {
      await open(tester,
          page: Builder(
              builder: (context) => TextButton(
                    onPressed: () => Navigator.of(context).push(
                        MaterialPageRoute<void>(
                            builder: (_) => const GroupScreen())),
                    child: const Text('进来'),
                  )));
      await tester.tap(find.text('进来'));
      await tester.pumpAndSettle();
      await tester.enterText(field('群组 ID'), '川藏线');
      await tester.pageBack();
      await tester.pumpAndSettle();
      expect(find.byType(GroupScreen), findsNothing);
      expect(settingsNow().groupId, '川藏线');
    });

    ui('两种连接方式各要填的东西不一样', (tester) async {
      await open(tester);
      expect(field('服务器地址'), findsNothing);
      await tester.ensureVisible(find.text('服务器中转'));
      await tester.tap(find.text('服务器中转'));
      await tester.pumpAndSettle();
      expect(field('服务器地址'), findsOneWidget);
      expect(settingsNow().groupTransport, GroupTransport.relay);
    });

    ui('停下来的原因写在最上面，按钮变成「重新连接」', (tester) async {
      await open(tester, settings: {
        'groupId': '川藏线',
        'groupTransport': 4,
        'relayServerUrl': 'https://ej.example.com',
      }, status: (
        phase: GroupPhase.stopped,
        note: '服务器要访问口令，没填或者填错了'
      ));
      expect(find.text('服务器要访问口令，没填或者填错了').hitTestable(), findsOneWidget);
      await tester.ensureVisible(find.text('重新连接'));
      await tester.tap(find.text('重新连接'));
      await tester.pumpAndSettle();
      expect(life.reconciled, 1, reason: '什么都没改也要能再试');
    });

    ui('测试连接用的是框里现在填的，一句话说结果', (tester) async {
      await open(tester, settings: {
        'groupId': '川藏线',
        'groupTransport': 4,
        'relayServerUrl': 'https://old.example.com',
      });
      await tester.enterText(field('服务器地址'), 'https://new.example.com');
      await tester.ensureVisible(find.text('测试连接'));
      await tester.tap(find.text('测试连接'));
      await tester.pumpAndSettle();
      expect(life.tested,
          (via: GroupTransport.relay, server: 'https://new.example.com'));
      expect(find.text('服务器要访问口令，没填或者填错了'), findsOneWidget);
      expect(life.reconciled, 0);
    });

    ui('原来的连接方式取消了：说一次，再进来就不说了', (tester) async {
      await open(tester, settings: {'groupTransport': 3, 'groupId': '川藏线'});
      expect(find.textContaining('已经换成「同一个 Wi-Fi」'), findsOneWidget);
      await tester.pumpWidget(const SizedBox());
      final p = await SharedPreferences.getInstance();
      expect(p.getBool(PrefsStore.kGroupTransportMoved), isFalse);
    });
  });

  group('开着的时候', () {
    ui('看得到谁在、位置是什么时候的；断开就是关掉', (tester) async {
      await open(tester,
          status: online, peers: [jia, yi], settings: {'groupId': '川藏线'});
      expect(find.text('已连接，2 人在线'), findsOneWidget);
      expect(find.text('在线，2020年1月2日 8:05 的位置'), findsOneWidget);
      expect(find.text('已离线'), findsOneWidget);
      await tester.tap(find.text('断开'));
      await tester.pumpAndSettle();
      expect(settingsNow().groupAutoConnect, isFalse);
    });

    ui('局域网里还没找到人：说「正在找」，给地址和手动添加', (tester) async {
      await open(tester, status: online);
      expect(find.text('正在找队友'), findsOneWidget);
      await tester.scrollUntilVisible(find.text('再找一遍'), 200,
          scrollable: find.byType(Scrollable).first);
      expect(find.text('让队友填这台设备的地址：192.168.1.5'), findsOneWidget);
    });

    ui('中继不显示局域网那几样', (tester) async {
      await open(tester, status: online, settings: {'groupTransport': 4});
      expect(find.text('已连接，只有你在线'), findsOneWidget);
      expect(find.text('找不到队友？', skipOffstage: false), findsNothing);
    });

    ui('改队友的名字和颜色，恢复原样', (tester) async {
      await open(tester, status: online, peers: [jia]);
      await tester.tap(find.byTooltip('改名字和颜色'));
      await tester.pumpAndSettle();
      await tester.enterText(field('显示的名字'), '老王');
      await tester.tap(find.text('保存'));
      await tester.pumpAndSettle();
      expect(find.text('老王'), findsOneWidget);

      await tester.tap(find.byTooltip('改名字和颜色'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('恢复原样'));
      await tester.pumpAndSettle();
      expect(find.text('阿甲'), findsOneWidget);
      expect(settingsNow().peerOverrides, isEmpty);
    });

    ui('窄屏点进去才是聊天', (tester) async {
      await open(tester, status: online, peers: [jia]);
      expect(find.byType(ChatPanel), findsNothing);
      await tester.tap(find.text('阿甲'));
      await tester.pumpAndSettle();
      expect(find.byType(ChatPanel), findsOneWidget);
      expect(find.text('私聊 阿甲'), findsOneWidget);
    });

    ui('宽屏左边队伍右边聊天，点谁就换成跟谁的', (tester) async {
      await say('jia#1', to: 'jia', text: '悄悄话');
      await open(tester, size: car, status: online, peers: [jia, yi]);
      expect(find.text('说给全队'), findsOneWidget);
      app.read(groupUnreadProvider.notifier).state = {'jia', kGroupChat};
      await tester.pumpAndSettle();
      expect(app.read(groupUnreadProvider), {'jia'}, reason: '正看着的那栏不算未读');

      await tester.tap(find.text('阿甲'));
      await tester.pumpAndSettle();
      expect(find.text('私聊 阿甲'), findsOneWidget);
      expect(find.text('悄悄话'), findsOneWidget);
      expect(app.read(groupUnreadProvider), isEmpty);
      final chat = tester.getRect(find.byType(ChatPanel));
      expect((chat.left, chat.right), (381, 1368));
    });
  });

  group('聊天', () {
    const page = ChatPage(kGroupChat);

    ui('新的在最下面，翻上去能接着看更早的', (tester) async {
      final t0 = DateTime(2026, 1, 1, 8);
      for (var i = 0; i < 450; i++) {
        await say('jia#$i', text: '第 $i 条', time: t0.add(Duration(seconds: i)));
      }
      await open(tester, status: online, page: page);
      expect(find.text('第 449 条').hitTestable(), findsOneWidget);
      expect(tester.getCenter(find.text('第 448 条')).dy,
          lessThan(tester.getCenter(find.text('第 449 条')).dy));
      for (var i = 0; i < 60 && find.text('第 0 条').evaluate().isEmpty; i++) {
        await tester.fling(find.byType(ListView), const Offset(0, 600), 6000);
        await tester.pumpAndSettle();
      }
      expect(find.text('第 0 条').hitTestable(), findsOneWidget);
    });

    ui('自己说的：已发出、发送中、没发出去（点一下重发）', (tester) async {
      await say('me#1', text: '一', mine: true);
      await say('me#2', text: '二', mine: true);
      await say('me#3', text: '三', mine: true);
      await open(tester, status: online, page: page);
      app.read(groupUnsentProvider.notifier).state = {
        'me#2': true,
        'me#3': false
      };
      await tester.pumpAndSettle();
      expect(find.byIcon(Icons.done_rounded), findsOneWidget);
      expect(find.text('发送中'), findsOneWidget);
      await tester.tap(find.text('没发出去，点这里重发'));
      expect(life.resent, ['me#3']);
    });

    ui('发送：发完清空、键盘不收；发不出去把字还回来', (tester) async {
      await open(tester, status: online, page: page);
      await tester.enterText(find.byType(TextField), ' 到哪了 ');
      await tester.testTextInput.receiveAction(TextInputAction.send);
      await tester.pumpAndSettle();
      expect(life.sent, [('到哪了', null)]);
      final input = tester.widget<TextField>(find.byType(TextField));
      expect(input.controller!.text, isEmpty);
      expect(tester.testTextInput.isVisible, isTrue);

      life.refuse = StateError('没发出去的消息太多了，等网络恢复再说');
      await tester.enterText(find.byType(TextField), '还在吗');
      await tester.tap(find.byTooltip('发送'));
      await tester.pumpAndSettle();
      expect(input.controller!.text, '还在吗');
      expect(find.textContaining('没发出去的消息太多了'), findsOneWidget);
    });

    ui('语音是一个能点的条；声音不在了要说一声', (tester) async {
      await say('jia#9', text: '[语音 8 秒] jia_9.m4a');
      await open(tester, status: online, page: page);
      expect(find.textContaining('m4a'), findsNothing);
      await tester.runAsync(() => tester.tap(find.text('8 秒')));
      final told = find.textContaining('这段声音不在这台设备上');
      // 去磁盘上看文件在不在，花的是真的时间。
      for (var i = 0; i < 500 && told.evaluate().isEmpty; i++) {
        await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 10)));
        await tester.pump();
      }
      expect(told, findsOneWidget);
    });

    for (final (name, size, page) in [
      ('手机聊天页', phone, const ChatPage(kGroupChat)),
      ('手机队伍页', phone, const GroupScreen()),
      ('车机', car, const GroupScreen()),
    ]) {
      ui('$name：没录成的原因写在按钮上方，不盖住要再按的按钮，几秒后消失', (tester) async {
        await open(tester,
            size: size,
            status: online,
            peers: [jia],
            page: page,
            extra: [
              pttProvider.overrideWith((ref) =>
                  PttController((_, __, ___) async {}, recorder: NoMic.new)),
            ]);
        final button = find.byType(PttButton);
        await tester.tap(button);
        await tester.pumpAndSettle();
        final why = find.textContaining('没有麦克风权限');
        expect(tester.getRect(why).bottom,
            lessThanOrEqualTo(tester.getRect(button).top));
        expect(button.hitTestable(), findsOneWidget);
        await tester.pump(const Duration(seconds: 7));
        expect(why, findsNothing);
      });
    }

    ui('再按一次录成了，上次没录成的原因不再冒出来', (tester) async {
      await open(tester, status: online, peers: [jia], page: page, extra: [
        pttProvider.overrideWith((ref) => BrokenOnce()),
      ]);
      final button = find.byType(PttButton);
      await tester.tap(button);
      await tester.pumpAndSettle();
      expect(find.text('麦克风用不了'), findsOneWidget);
      final finger = await tester.startGesture(tester.getCenter(button));
      await tester.pump();
      expect(find.text('麦克风用不了'), findsNothing);
      await finger.up();
      await tester.pumpAndSettle();
      expect(find.text('麦克风用不了'), findsNothing);
    });

    ui('没开组队也看得到以前的，只是不能说话', (tester) async {
      await say('jia#1', text: '上次的话');
      await open(tester, page: page);
      expect(find.text('上次的话'), findsOneWidget);
      expect(find.byType(TextField), findsNothing);
      expect(find.byType(PttButton), findsNothing);
    });
  });

  group('放得下', () {
    final long = GroupPeer(
        id: 'x', name: '名字特别特别长的一位队友' * 2, color: 0xFF26C6DA, online: true);
    const trouble = (
      phase: GroupPhase.stopped,
      note: '服务器在，但它前面的反向代理没有转发 WebSocket'
    );
    for (final (name, size) in [
      ('手机', phone),
      ('车机', car),
      ('车机分屏', split),
    ]) {
      for (final scale in [1.0, 1.5]) {
        ui('$name，字号 $scale，弹不弹键盘都不溢出', (tester) async {
          for (var i = 0; i < 12; i++) {
            await say('jia#$i', text: '很长的一句话' * (i + 1));
          }
          await say('me#1', text: '自己的' * 30, mine: true);
          for (final (status, peers) in [
            (kGroupOff, <GroupPeer>[]),
            (trouble, <GroupPeer>[]),
            (online, [long, jia, yi]),
          ]) {
            await open(tester,
                size: size,
                status: status,
                peers: peers,
                textScale: scale,
                settings: {'groupId': '川藏线' * 5, 'groupTransport': 4});
            expect(tester.takeException(), isNull);
            tester.view.viewInsets = const FakeViewPadding(bottom: 308);
            await tester.pumpAndSettle();
            expect(tester.takeException(), isNull);
            await tester.pumpWidget(const SizedBox());
            tester.view.resetViewInsets();
          }
        });
      }
    }

    ui('车机上弹着键盘，输入框和说话键都还露着', (tester) async {
      await open(tester, size: car, status: online, peers: [jia]);
      tester.view.viewInsets = const FakeViewPadding(bottom: 308);
      await tester.pumpAndSettle();
      expect(
          find
              .descendant(
                  of: find.byType(ChatPanel), matching: find.byType(TextField))
              .hitTestable(),
          findsOneWidget);
      final ptt = tester.getRect(find.byType(PttButton));
      expect(ptt.bottom, lessThanOrEqualTo(540 - 308));
      expect(ptt.size, const Size(160, 56));
    });
  });

  group('无障碍', () {
    for (final brightness in Brightness.values) {
      ui('触控目标、标签、对比度（${brightness.name}）', (tester) async {
        final handle = tester.ensureSemantics();
        await say('me#1', text: '一', mine: true);
        await say('jia#1', text: '二');
        for (final (status, size) in [
          (kGroupOff, phone),
          (online, phone),
          (online, car),
        ]) {
          await open(tester,
              size: size,
              status: status,
              peers: [jia, yi],
              settings: {'groupTransport': 4, 'groupId': '川藏线'});
          await expectLater(tester, meetsGuideline(androidTapTargetGuideline));
          await expectLater(tester, meetsGuideline(labeledTapTargetGuideline));
          await expectLater(tester, meetsGuideline(textContrastGuideline));
          await tester.pumpWidget(const SizedBox());
        }
        handle.dispose();
      });
    }
  });
}

