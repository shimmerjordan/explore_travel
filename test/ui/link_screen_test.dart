import 'package:drift/drift.dart' show driftRuntimeOptions;
import 'package:drift/native.dart';
import 'package:explore_journal/app/device_controller.dart';
import 'package:explore_journal/app/providers.dart';
import 'package:explore_journal/data/db/database.dart';
import 'package:explore_journal/services/device/device_profile.dart';
import 'package:explore_journal/services/device/shared_settings.dart';
import 'package:explore_journal/services/link/link_auth.dart';
import 'package:explore_journal/services/link/link_book.dart';
import 'package:explore_journal/services/link/link_car.dart';
import 'package:explore_journal/services/link/link_finder.dart';
import 'package:explore_journal/services/link/link_phone.dart';
import 'package:explore_journal/services/link/link_settings.dart';
import 'package:explore_journal/services/link/link_sync.dart';
import 'package:explore_journal/ui/common/app_theme.dart';
import 'package:explore_journal/ui/link/link_entry.dart';
import 'package:explore_journal/ui/link/link_gate.dart';
import 'package:explore_journal/ui/link/link_screen.dart';
import 'package:explore_journal/ui/link/phone_page.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../support/link_fakes.dart';
import '../support/screens.dart';

/// 互联那一页：手机和车机两种样子在各种屏上都放得下、点得着；该问的先问，做完说清楚。
void main() {
  driftRuntimeOptions.dontWarnAboutMultipleDatabases = true;
  late AppDb db;
  late FakePhone phone;
  late FakeCar car;

  setUp(() {
    SharedPreferences.setMockInitialValues({});
    FlutterSecureStorage.setMockInitialValues({});
    db = AppDb.forTesting(NativeDatabase.memory());
  });
  tearDown(() => db.close());

  List<Override> as({required bool aCar}) => [
        deviceProvider.overrideWith(
            (ref) => DeviceNotifier(ref, DeviceProfile(carChoice: aCar))),
        linkPhoneProvider.overrideWith((ref) => phone = FakePhone(ref)),
        linkCarProvider.overrideWith((ref) => car = FakeCar(ref)),
      ];

  Future<void> open(WidgetTester t, Size size, {bool aCar = false}) =>
      openPage(t, size, const LinkScreen(), db: db, overrides: as(aCar: aCar));

  Future<void> tap(WidgetTester t, String text) async {
    final at = find.text(text).last;
    await t.ensureVisible(at);
    await settle(t, 3);
    await t.tap(at);
    await settle(t, 5);
  }

  Finder tile<T extends Widget>(String title) =>
      find.ancestor(of: find.text(title), matching: find.byType(T));

  final hoursAgo = DateTime.now().subtract(const Duration(hours: 3));
  LinkPeer peer(LinkName who, [DateTime? synced]) => LinkPeer(who.id, who.name,
      host: '192.168.43.7',
      synced: synced,
      data: true,
      photos: true,
      skip: const []);

  /// 这里去连的另一台手机。[skip] 空着就是还没说是谁的。
  LinkPeer other({DateTime? synced, List<String>? skip}) =>
      LinkPeer(kOther.id, kOther.name,
          kind: LinkKind.phone, synced: synced, skip: skip);

  /// 来连这台的手机。
  LinkPeer visitor(LinkName who, [DateTime? synced]) => LinkPeer(
      who.id, who.name,
      guest: true, kind: LinkKind.phone, synced: synced);
  CarStatus status(
          {bool ui = true, bool recording = true, String version = '2.1.0'}) =>
      CarStatus({
        'version': version,
        'ui': ui,
        'recording': recording,
        'fixAgoMs': 4000,
        'free': 12 << 30,
        'now': DateTime.now().millisecondsSinceEpoch,
        if (ui) 'app': {'version': version, 'build': 11},
      });

  void linked({DateTime? synced, CarStatus? now}) => phone.show(() => phone
    ..phase = LinkPhase.linked
    ..car = kCar
    ..known = [peer(kCar, synced)]
    ..status = now ?? status());

  /// 连着另一台手机。
  void linkedPhone({DateTime? synced, List<String>? skip}) =>
      phone.show(() => phone
        ..phase = LinkPhase.linked
        ..car = kOther
        ..known = [other(synced: synced, skip: skip)]
        ..status = status(recording: false));

  final phoneStates = <String, void Function()>{
    '正在找': () => phone.show(() => phone.phase = LinkPhase.looking),
    '没联网': () => phone.show(() => phone
      ..phase = LinkPhase.looking
      ..ips = []),
    '找到了': () => phone.show(() => phone
      ..phase = LinkPhase.looking
      ..found = [
        const FoundCar(kCar, '192.168.43.7', 47841),
        const FoundCar(kOther, '192.168.43.8', 47841, LinkKind.phone),
      ]),
    '正在配对': () => phone.show(() => phone
      ..phase = LinkPhase.pairing
      ..car = kCar
      ..talk = FakeTalk()
      ..problem = '数字不对，还能再试 4 次'),
    '头一次连上': linked,
    '正在同步': () {
      linked(synced: hoursAgo);
      phone.show(() => phone.step = (text: '从车机取来 轨迹 2026-08 12/31', at: .4));
    },
    '同步完': () {
      linked(synced: DateTime.now());
      phone.show(() => phone
        ..newerApp = {'version': '2.1.0', 'build': 12}
        ..result = (LinkResult()
          ..toPhone['track_points'] = 1204
          ..photosGot = 3
          ..carGroups.addAll(SharedGroup.values)
          ..notes.add('有 2 张照片太大或者读不出来，没有带上')));
    },
    '没连着': () => phone.show(() => phone
      ..phase = LinkPhase.looking
      ..known = [peer(kCar, hoursAgo)]
      ..problem = '连不上车机。看看两台设备是不是在同一个 Wi-Fi 或热点里'),
    '头一次连上另一台手机': linkedPhone,
    '和另一台手机同步过': () => linkedPhone(synced: hoursAgo, skip: ['cloud']),
    '另一台手机连过来了': () {
      phone.show(() => phone
        ..phase = LinkPhase.looking
        ..visitors = [visitor(kOther, hoursAgo)]);
      car.show(() => car.guests = [(phone: kOther, line: FakeLine())]);
    },
    '另一台手机正从这里同步': () {
      phone.show(() => phone
        ..phase = LinkPhase.looking
        ..visitors = [visitor(kOther, hoursAgo)]);
      car.show(() => car
        ..guests = [(phone: kOther, line: FakeLine())]
        ..step = (text: '这台手机正在整理它的内容…', at: .2));
    },
  };
  void blank() {
    phone.show(() => phone
      ..phase = LinkPhase.idle
      ..car = null
      ..found = []
      ..known = []
      ..visitors = []
      ..ips = ['192.168.43.20']
      ..step = phone.result = phone.problem = phone.newerApp = null);
    car.show(() => car
      ..guests = []
      ..step = null);
  }

  final carStates = <String, void Function()>{
    '没配过': () {},
    '连着': () => car.show(() => car
      ..known = [visitor(kMyPhone, hoursAgo)]
      ..guests = [(phone: kMyPhone, line: FakeLine())]),
    '正在同步': () => car.show(() => car
      ..known = [visitor(kMyPhone, hoursAgo)]
      ..guests = [(phone: kMyPhone, line: FakeLine())]
      ..step = (text: '从车机取来 轨迹 2026-08 12/31', at: .4)),
    '关着': () => car.show(() => car
      ..on = false
      ..known = [visitor(kMyPhone, hoursAgo)]
      ..ips = []),
  };

  /// 每个能点的都够大、念得出名字，字都看得清。[whole] = 把窗口拉长到不用滚：只露出半截的
  /// 按钮会被当成太小。
  Future<void> easyToUse(WidgetTester t, {bool whole = true}) async {
    final was = t.view.physicalSize;
    if (whole) t.view.physicalSize = Size(was.width, 3000);
    await settle(t, 3);
    final semantics = t.ensureSemantics();
    await expectLater(t, meetsGuideline(androidTapTargetGuideline));
    await expectLater(t, meetsGuideline(labeledTapTargetGuideline));
    await expectLater(t, meetsGuideline(textContrastGuideline));
    semantics.dispose();
    t.view.physicalSize = was;
    await settle(t, 3);
  }

  for (final MapEntry(key: screen, value: size) in screens.entries) {
    testWidgets('$screen：手机的每种样子都放得下、点得着', (t) async {
      await open(t, size);
      for (final set in phoneStates.values) {
        blank();
        set();
        await settle(t, 4);
        await easyToUse(t);
      }
    });

    testWidgets('$screen：车机的每种样子都放得下、点得着', (t) async {
      await open(t, size, aCar: true);
      for (final set in carStates.values) {
        set();
        await settle(t, 4);
        await easyToUse(t);
      }
    });
  }

  group('手机', () {
    const size = Size(393, 852);

    testWidgets('找到一台点一下就配对，输满 6 位自己交上去，不对就清空重来', (t) async {
      await open(t, size);
      expect(phone.did, contains('watch'));
      expect(find.text('正在找…'), findsOneWidget);
      phoneStates['找到了']!();
      await settle(t);
      await tap(t, '坦克 400');
      expect(phone.did.last, 'connect 坦克 400');

      phoneStates['正在配对']!();
      phone.show(() => phone.problem = null);
      await settle(t);
      expect(find.text('1:43 后作废'), findsOneWidget);
      final field = find.byType(TextField);
      await t.enterText(field, '12345');
      expect(phone.did.last, 'connect 坦克 400', reason: '还差一位');
      await t.enterText(field, '123456');
      phone.show(() => phone.problem = '数字不对，还能再试 4 次');
      await settle(t);
      expect(phone.did.last, 'answer 123456');
      expect(find.text('数字不对，还能再试 4 次'), findsOneWidget);
      expect(t.widget<TextField>(field).controller!.text, isEmpty);
      await tap(t, '不配了');
      expect(phone.did.last, 'cancelPairing');
    });

    testWidgets('找不到就填地址', (t) async {
      await open(t, size);
      expect(find.textContaining('这台手机是 192.168.43.20'), findsOneWidget);
      await tap(t, '填对方的地址');
      await t.enterText(find.byType(TextField), '192.168.43.7');
      await tap(t, '连接');
      expect(phone.did.last, 'connectTo 192.168.43.7');
    });

    testWidgets('照着选的同步；一样都不选就点不动', (t) async {
      await open(t, size);
      linked();
      await settle(t);
      expect(find.textContaining('头一次要把两边整个对一遍'), findsOneWidget);
      await tap(t, '手账里的照片');
      await tap(t, '设置');
      expect(find.byType(CheckboxListTile),
          findsNWidgets(SharedGroup.values.length));
      await tap(t, '组队');
      await tap(t, '排行榜');
      await t.tapAt(const Offset(20, 20));
      await settle(t);
      expect(find.byType(CheckboxListTile), findsNothing);
      await tap(t, '现在同步');
      final plan = phone.synced!;
      expect((plan.data, plan.photos, plan.winner),
          (true, false, LinkWinner.newer));
      expect(SharedGroup.values.toSet().difference(plan.groups),
          {SharedGroup.group, SharedGroup.board});

      phone.did.clear();
      await phone.choose(data: false, photos: false, groups: {});
      await settle(t);
      expect(find.text('「同步哪些」里一样都没有选'), findsOneWidget);
      await tap(t, '现在同步');
      expect(phone.did, isEmpty);
    });

    testWidgets('正在做事时能停下，别的先不让点', (t) async {
      await open(t, size);
      phoneStates['正在同步']!();
      await settle(t);
      expect(find.text('现在同步'), findsNothing);
      await tap(t, '停下');
      expect(phone.did.last, 'cancel');
      await tap(t, '导出日志');
      await tap(t, '以一边的设置为准');
      expect(phone.did.last, 'cancel');
      expect(find.text('车机换成手机的'), findsNothing);
    });

    testWidgets('以一边的设置为准：先问清楚，只换选中的几类', (t) async {
      await open(t, size);
      linked(synced: hoursAgo);
      await phone.choose(groups: {SharedGroup.cloud, SharedGroup.map});
      await settle(t);
      await tap(t, '以一边的设置为准');
      expect(find.textContaining('云同步和图床、地图。'), findsOneWidget);
      await tap(t, '手机换成车机的');
      expect(phone.synced, isNull, reason: '还没点头');
      await tap(t, '取消');
      expect(phone.synced, isNull);
      await tap(t, '以一边的设置为准');
      await tap(t, '车机换成手机的');
      expect(find.textContaining('车机上这几类现在的设置和密码都会没掉'), findsOneWidget);
      await tap(t, '换掉');
      final plan = phone.synced!;
      expect((plan.data, plan.photos, plan.winner),
          (false, false, LinkWinner.phone));
      expect(plan.groups, {SharedGroup.cloud, SharedGroup.map});
    });

    testWidgets('车机上没开应用时，停记录要先说清楚后果', (t) async {
      await open(t, size);
      linked();
      await settle(t);
      await tap(t, '车机记录足迹');
      expect(phone.did.last, 'record false', reason: '开着应用，直接停');
      phone.did.clear();
      linked(now: status(ui: false));
      await settle(t);
      await tap(t, '车机记录足迹');
      expect(find.textContaining('停了以后手机就连不上它了'), findsOneWidget);
      await tap(t, '取消');
      expect(phone.did, isEmpty);
      await tap(t, '车机记录足迹');
      await tap(t, '停止');
      expect(phone.did.last, 'record false');
    });

    testWidgets('车机上的版本旧：能送就送，车机没开应用就说先打开', (t) async {
      await open(t, size);
      linked(now: status(version: '2.0.0'));
      phone.show(() => phone.newerApp = {'version': '2.1.0', 'build': 12});
      await settle(t);
      expect(find.textContaining('车机 2.0.0（11）→ 手机 2.1.0（12）'),
          findsOneWidget);
      await tap(t, '更新车机上的应用');
      expect(phone.did.last, 'pushApp');
      expect(find.textContaining('在那里点「现在安装」'), findsOneWidget);
      await tap(t, '知道了');

      phone.show(() => phone.newerApp = null);
      linked(now: status(version: '1.9.0', ui: false));
      await settle(t);
      expect(find.textContaining('先在车机上打开 Explore Journal'), findsOneWidget);
      expect(t.widget<ListTile>(tile<ListTile>('更新车机上的应用')).enabled, isFalse);
    });

    testWidgets('忘掉要先问；车机不认得这台了就点它重新配', (t) async {
      await open(t, size);
      phoneStates['没连着']!();
      await settle(t);
      expect(find.text('没连着 · 上次同步：3 小时前'), findsOneWidget);
      expect(find.textContaining('就会自己连上'), findsOneWidget);
      await t.tap(find.byTooltip('忘掉这台车机'));
      await settle(t);
      await tap(t, '取消');
      expect(phone.did.any((d) => d.startsWith('forget ')), isFalse);
      await t.tap(find.byTooltip('忘掉这台车机'));
      await settle(t);
      await tap(t, '忘掉');
      expect(phone.did.last, 'forget ${kCar.id}');

      phone.show(
          () => phone.found = [const FoundCar(kCar, '192.168.43.7', 47841)]);
      await settle(t);
      expect(find.text('坦克 400'), findsOneWidget, reason: '同一台不列两遍');
      expect(find.text('正在找…'), findsOneWidget, reason: '没有要人点的');
      phone.did.add('forgotten ${kCar.id}');
      phone.show();
      await settle(t);
      expect(find.text('正在找…'), findsNothing);
      expect(find.textContaining('就会自己连上'), findsNothing);
      await tap(t, '它不认得这台手机了，点一下重新配对');
      expect(phone.did.last, 'connect 坦克 400');
    });

    testWidgets('车机的钟差得多就提醒', (t) async {
      await open(t, size);
      linked(
          now: CarStatus({
        'version': '2.1.0',
        'recording': false,
        'now': DateTime.now()
            .subtract(const Duration(minutes: 90))
            .millisecondsSinceEpoch,
      }));
      await settle(t);
      expect(find.textContaining('车机的时间慢了 1 小时 30 分'), findsOneWidget);
    });

    testWidgets('连着车机时，旁边认得的另一台点一下就换过去', (t) async {
      await open(t, size);
      linked(synced: hoursAgo);
      phone.show(() => phone
        ..known = [peer(kCar, hoursAgo), other(skip: const [])]
        ..found = [
          const FoundCar(kOther, '192.168.43.8', 47841, LinkKind.phone),
        ]);
      await settle(t);
      await tap(t, '也在附近，点一下换成它');
      expect(phone.did.last, 'connect 小米 15');
      phone.did.clear();
      phone.show(() => phone.step = (text: '交换设置…', at: .1));
      await settle(t);
      await tap(t, '也在附近，点一下换成它');
      expect(phone.did, isEmpty, reason: '正同步着，先不换');
    });

    testWidgets('离开这一页就不再找', (t) async {
      await open(t, size);
      expect(phone.did, ['watch']);
      Navigator.of(t.element(find.byType(LinkScreen))).pop();
      await settle(t);
      expect(phone.did, ['watch', 'unwatch']);
    });
  });

  group('和另一台手机', () {
    const size = Size(393, 852);

    testWidgets('先问是谁的手机，说了才有「现在同步」和「同步哪些」', (t) async {
      for (final (answer, said, groups) in [
        ('也是我的', '全部，连同密码', SharedGroup.values.toSet()),
        (
          '别人的',
          '自己的服务器地址、组队、AI 旅伴和语音、地图、排行榜',
          {
            SharedGroup.server,
            SharedGroup.group,
            SharedGroup.board,
            SharedGroup.ai,
            SharedGroup.map,
          }
        ),
      ]) {
        await open(t, size);
        linkedPhone();
        await settle(t);
        expect(find.text('「小米 15」是谁的手机？'), findsOneWidget);
        expect(find.text('现在同步'), findsNothing);
        expect(find.textContaining('同步哪些'), findsNothing);
        await tap(t, answer);
        expect(find.textContaining('是谁的手机'), findsNothing);
        expect(phone.groups, groups);
        expect(phone.peer!.mine, answer == '也是我的');
        expect(find.text('和「小米 15」同步哪些'), findsOneWidget);
        expect(find.text(said), findsOneWidget);
        expect(find.textContaining('可能要几分钟'), findsNothing, reason: '不带足迹很快');
        await tap(t, '现在同步');
        final plan = phone.synced!;
        expect((plan.data, plan.photos), (false, false));
        expect(plan.groups, groups);
        await t.pumpWidget(const SizedBox());
      }
    });

    testWidgets('把两台的足迹并到一起，要先点头；关掉不用问', (t) async {
      await open(t, size);
      linkedPhone(skip: const []);
      await settle(t);
      await tap(t, '足迹、手账和图层');
      expect(find.textContaining('再也分不开'), findsOneWidget);
      await tap(t, '取消');
      expect(phone.wantsData, isFalse);
      await tap(t, '足迹、手账和图层');
      await tap(t, '并到一起');
      expect(phone.wantsData, isTrue);
      expect(find.textContaining('头一次要把两边整个对一遍'), findsOneWidget);
      await tap(t, '足迹、手账和图层');
      expect(phone.wantsData, isFalse);
    });

    testWidgets('说的都是「那台手机」，也管不着它记不记录', (t) async {
      await open(t, size);
      linkedPhone(synced: hoursAgo, skip: const []);
      phone.show(() => phone.newerApp = {'version': '2.2.0', 'build': 13});
      await settle(t);
      expect(find.text('连着 · 版本 2.1.0'), findsOneWidget);
      expect(find.text('车机记录足迹'), findsNothing);
      expect(find.textContaining('那台手机 2.1.0（11）→ 这台手机 2.2.0（13）'),
          findsOneWidget);
      expect(find.textContaining('两台都打开这一页时自己连'), findsOneWidget);
      await tap(t, '以一边的设置为准');
      await tap(t, '那台手机换成这台手机的');
      expect(find.text('换掉那台手机的设置？'), findsOneWidget);
      await tap(t, '换掉');
      expect(phone.synced!.winner, LinkWinner.phone);
      expect(
          find.descendant(
              of: find.byType(PhonePage), matching: find.textContaining('车机')),
          findsNothing);
    });

    testWidgets('它连过来了：能请它来同步，看得见做到哪；能忘掉它', (t) async {
      await open(t, size);
      phoneStates['另一台手机连过来了']!();
      await settle(t);
      expect(find.text('连着 · 上次同步：3 小时前'), findsOneWidget);
      expect(find.text('同步哪些，在「小米 15」上选'), findsOneWidget);
      expect(find.textContaining('在「小米 15」上导出'), findsOneWidget);
      expect(find.text('正在找…'), findsNothing);
      expect(find.text('填对方的地址'), findsNothing);
      await tap(t, '现在同步');
      expect(car.did.last, 'want sync');
      // 这时去连别的没连上，也得说。
      phone.show(() => phone.problem = '连不上车机');
      await settle(t);
      expect(find.text('连不上车机'), findsOneWidget);

      phoneStates['另一台手机正从这里同步']!();
      await settle(t);
      expect(find.text('这台手机正在整理它的内容…'), findsOneWidget);
      expect(find.text('现在同步'), findsNothing);
      expect(find.text('停下'), findsNothing, reason: '是那边在做，这边停不了');
      await t.tap(find.byTooltip('忘掉这台手机'));
      await settle(t);
      expect(find.textContaining('不再让它连'), findsOneWidget);
      await tap(t, '忘掉');
      expect(car.did.last, 'forget ${kOther.id}');
    });

    testWidgets('自己在同步、它正从这里同步，屏幕都亮着；做完、离开就放手', (t) async {
      const screen = MethodChannel('explorejournal/screen');
      final held = <Object?>[];
      t.binding.defaultBinaryMessenger.setMockMethodCallHandler(screen, (c) {
        held.add(c.arguments);
        return null;
      });
      addTearDown(() => t.binding.defaultBinaryMessenger
          .setMockMethodCallHandler(screen, null));
      await open(t, size);
      expect(held, isEmpty);
      const step = (text: '交换设置…', at: .1);
      phone.show(() => phone.step = step);
      car.show(() => car.step = step);
      expect(held, [true]);
      phone.show(() => phone.step = null);
      expect(held, [true], reason: '那台还没做完');
      car.show(() => car.step = null);
      expect(held, [true, false]);
      car.show(() => car.step = step);
      Navigator.of(t.element(find.byType(LinkScreen))).pop();
      await settle(t);
      expect(held, [true, false, true, false]);
    });

    testWidgets('配对时说清楚对方拿得到什么', (t) async {
      await open(t, size);
      phone.show(() => phone
        ..phase = LinkPhase.pairing
        ..car = kOther
        ..found = [
          const FoundCar(kOther, '192.168.43.8', 47841, LinkKind.phone),
        ]
        ..talk = FakeTalk());
      await settle(t);
      expect(find.text('那台手机屏幕上的 6 位数字'), findsOneWidget);
      expect(find.textContaining('只和信得过的人配'), findsOneWidget);
    });
  });

  group('车机', () {
    const size = Size(1368, 540);

    testWidgets('写着自己的地址；请手机来同步、来拿日志；能关掉', (t) async {
      await open(t, size, aCar: true);
      expect(find.text('192.168.43.7'), findsOneWidget);
      expect(find.textContaining('点一下「坦克 400」'), findsOneWidget);
      expect(find.text('现在同步'), findsNothing);
      carStates['连着']!();
      await settle(t);
      await tap(t, '现在同步');
      expect(car.did.last, 'want sync');
      await tap(t, '把日志发到手机');
      expect(car.did.last, 'want logs');
      expect(find.text('到手机上接着选保存还是分享'), findsOneWidget);

      car.ips = [];
      await t.pump(const Duration(seconds: 3));
      await settle(t);
      expect(find.text('现在没有连 Wi-Fi，也没有开热点'), findsOneWidget);
      await tap(t, '允许手机连接');
      expect(car.on, isFalse);
      expect(find.text('「允许手机连接」关着，手机连不上来。'), findsOneWidget);
    });

    testWidgets('忘掉一台手机要先问', (t) async {
      await open(t, size, aCar: true);
      carStates['连着']!();
      await settle(t);
      await t.tap(find.byTooltip('忘掉这台手机'));
      await settle(t);
      await tap(t, '忘掉');
      expect(car.did.last, 'forget ${kMyPhone.id}');
    });
  });

  group('不在那一页时', () {
    Future<void> home(WidgetTester t, {required bool aCar, Size? size}) async {
      t.view
        ..physicalSize = size ?? const Size(1368, 540)
        ..devicePixelRatio = 1;
      t.platformDispatcher.textScaleFactorTestValue = 1.25;
      addTearDown(t.view.reset);
      addTearDown(t.platformDispatcher.clearAllTestValues);
      await t.pumpWidget(ProviderScope(
        overrides: [dbProvider.overrideWithValue(db), ...as(aCar: aCar)],
        child: const _App(),
      ));
      await settle(t);
    }

    for (final MapEntry(key: screen, value: size) in screens.entries) {
      testWidgets('$screen：配对的数字弹得出来、放得下', (t) async {
        await home(t, aCar: true, size: size);
        final code = LinkCode(kMyPhone)..wrong = 2;
        car.show(() => car.code = code);
        await settle(t);
        expect(find.textContaining('还能再试 3 次'), findsOneWidget);
        await easyToUse(t, whole: false);
        final digits = find.text(
            '${code.digits.substring(0, 3)} ${code.digits.substring(3)}');
        expect(t.getRect(digits).height, greaterThan(24));
      });
    }

    testWidgets('手机要配对就弹出数字；配好了自己收起来，说一声', (t) async {
      await home(t, aCar: true);
      expect(car.did, ['open']);
      car.show(() => car.code = LinkCode(kMyPhone));
      await settle(t);
      expect(find.text('「Redmi K40 Pro+」想连接这台车机'), findsOneWidget);
      car.show(() => car.code = null);
      await settle(t);
      expect(find.byType(AlertDialog), findsNothing);
      expect(find.byType(SnackBar), findsNothing, reason: '还没连上，先别说配好了');
      car.show(() => car.guests = [(phone: kMyPhone, line: FakeLine())]);
      await settle(t);
      expect(find.text('和「Redmi K40 Pro+」配好了，以后在附近会自己连上'), findsOneWidget);
    });

    testWidgets('手机上开着那一页时，另一台手机来配对也弹数字；配好说去哪儿选', (t) async {
      await home(t, aCar: false, size: const Size(393, 852));
      car.show(() => car.code = LinkCode(kOther));
      await settle(t);
      expect(find.text('「小米 15」想连接这台手机'), findsOneWidget);
      await tap(t, '不让它连');
      expect(car.did, ['deny']);
      car.show(() => car.code = LinkCode(kOther));
      await settle(t);
      car.show(() => car
        ..code = null
        ..guests = [(phone: kOther, line: FakeLine())]);
      await settle(t);
      expect(find.text('和「小米 15」配好了，同步哪些在它上面选'), findsOneWidget);
    });

    testWidgets('不让它连：点按钮、按返回都算拒绝，只收起自己那个窗', (t) async {
      await home(t, aCar: true);
      for (final deny in [
        () => t.tap(find.text('不让它连')),
        () => t.binding.handlePopRoute(),
      ]) {
        car.did.clear();
        car.show(() => car.code = LinkCode(kMyPhone));
        await settle(t);
        await deny();
        await settle(t);
        expect(car.did, ['deny']);
        expect(find.byType(AlertDialog), findsNothing);
        expect(find.text('地图'), findsOneWidget);
      }
      // 数字上面又盖了别的窗：过期时只收自己的。
      car.show(() => car.code = LinkCode(kMyPhone));
      await settle(t);
      showDialog<void>(
          context: t.element(find.text('地图')),
          builder: (_) => const AlertDialog(title: Text('别的')));
      await settle(t);
      car.show(() => car.code = null);
      await settle(t);
      expect(find.byType(AlertDialog), findsOneWidget);
      expect(find.text('别的'), findsOneWidget);
    });

    testWidgets('手机上自动同步来了新东西，说一声', (t) async {
      await home(t, aCar: false, size: const Size(393, 852));
      expect(phone.did, ['open']);
      phone.onNews!(kCar, LinkResult()..toPhone['track_points'] = 20);
      await settle(t);
      expect(find.text('和「坦克 400」同步好了：手机更新了 轨迹点 20 条'), findsOneWidget);
    });

    testWidgets('退到后台、界面没了，都告诉互联那头', (t) async {
      Future<void> go(List<AppLifecycleState> states) async {
        for (final s in states) {
          t.binding.handleAppLifecycleStateChanged(s);
        }
        await t.pump();
      }

      const out = [
        AppLifecycleState.inactive,
        AppLifecycleState.hidden,
        AppLifecycleState.paused,
      ];
      addTearDown(() => go([AppLifecycleState.resumed]));
      await go([AppLifecycleState.resumed]);
      await home(t, aCar: false, size: const Size(393, 852));
      phone.did.clear();
      await go(out);
      expect(phone.did, ['back']);
      await go([...out.reversed.skip(1), AppLifecycleState.resumed]);
      expect(phone.did, ['back', 'front']);
      expect(car.did, isEmpty);
      await go([...out, AppLifecycleState.detached]);
      expect(phone.did, ['back', 'front', 'back', 'disconnect']);
      expect(car.did, ['leave'], reason: '正等着另一台手机的话，端口当场放开');

      await go([AppLifecycleState.resumed]);
      await t.pumpWidget(const SizedBox());
      await home(t, aCar: true);
      car.did.clear();
      await go(out);
      expect(car.did, isEmpty, reason: '退到后台还照样等手机');
      await go([AppLifecycleState.detached]);
      expect(car.did, ['leave']);
    });
  });

  group('入口那一行', () {
    Future<void> show(WidgetTester t, {required bool aCar}) => openPage(
        t, const Size(393, 852), const Scaffold(body: LinkEntry()),
        db: db, overrides: as(aCar: aCar));

    testWidgets('手机上写着连着没有、做到几成，点进去就是那一页', (t) async {
      await show(t, aCar: false);
      expect(find.text('和车机或手机同步'), findsOneWidget);
      expect(find.textContaining('不经过云端'), findsOneWidget);
      phone.show(() => phone.visitors = [visitor(kOther, hoursAgo)]);
      await settle(t);
      expect(find.text('「小米 15」没连着 · 上次同步：3 小时前'), findsOneWidget);
      phoneStates['没连着']!();
      await settle(t);
      expect(find.text('「坦克 400」没连着 · 上次同步：3 小时前'), findsOneWidget);
      phoneStates['正在同步']!();
      await settle(t);
      expect(find.text('从车机取来 轨迹 2026-08 12/31 40%'), findsOneWidget);
      phone.show(() => phone.step = null);
      await settle(t);
      expect(find.text('「坦克 400」连着 · 上次同步：3 小时前'), findsOneWidget);
      await t.tap(find.text('和车机或手机同步'));
      await settle(t);
      expect(find.byType(LinkScreen), findsOneWidget);
      expect(find.widgetWithText(AppBar, '和车机或手机同步'), findsOneWidget);
    });

    testWidgets('车机上也一样', (t) async {
      await show(t, aCar: true);
      expect(find.textContaining('都不用在这里打字'), findsOneWidget);
      carStates['连着']!();
      await settle(t);
      expect(find.text('「Redmi K40 Pro+」连着'), findsOneWidget);
      carStates['关着']!();
      car.show(() => car.guests = []);
      await settle(t);
      expect(find.text('关着，手机连不上来'), findsOneWidget);
    });
  });
}

/// 只有一页地图的应用，互联照真的那样接上。
class _App extends ConsumerStatefulWidget {
  const _App();

  @override
  ConsumerState<_App> createState() => _AppState();
}

class _AppState extends ConsumerState<_App> {
  final _navigator = GlobalKey<NavigatorState>();
  final _messenger = GlobalKey<ScaffoldMessengerState>();
  LinkGate? _gate;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addPostFrameCallback(
        (_) => _gate = LinkGate(ref, _navigator, _messenger));
  }

  @override
  void dispose() {
    _gate?.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => MaterialApp(
        navigatorKey: _navigator,
        scaffoldMessengerKey: _messenger,
        theme: buildAppTheme(Brightness.dark),
        home: const Scaffold(body: Center(child: Text('地图'))),
      );
}
