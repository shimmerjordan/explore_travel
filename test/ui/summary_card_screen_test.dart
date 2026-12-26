import 'package:drift/native.dart';
import 'package:explore_journal/data/db/database.dart';
import 'package:explore_journal/services/stats/summary_card_data.dart';
import 'package:explore_journal/ui/stats/summary_card.dart';
import 'package:explore_journal/ui/stats/summary_card_screen.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../support/screens.dart';

void main() {
  late AppDb db;
  setUp(() {
    SharedPreferences.setMockInitialValues({});
    db = AppDb.forTesting(NativeDatabase.memory());
  });
  tearDown(() => db.close());

  for (final MapEntry(key: name, value: size) in screens.entries) {
    testWidgets('总结卡（$name）：整张图和按钮同时看得到', (t) async {
      await openPage(
        t,
        size,
        SummaryCardScreen(
          data: SummaryCardData(
            range: SummaryRange.year(2026),
            totalMeters: 1234567,
            recordedDays: 128,
            longestStreakDays: 17,
            countries: const ['中国', '日本'],
            hourly: List.filled(24, 0.5),
            places: const [SummaryPlace('家', 3600), SummaryPlace('公司', 60)],
            shape: const [],
          ),
        ),
        db: db,
      );
      final screen = Offset.zero & size;
      final card = t.getRect(find.byType(SummaryCard));
      final save = t.getRect(find.text('保存到手机'));
      expect(screen.contains(card.topLeft), isTrue);
      expect(screen.contains(card.bottomRight), isTrue);
      expect(screen.contains(save.bottomRight), isTrue);
      expect(save.overlaps(card), isFalse);
      // 卡片是张图，不能跟着系统字号变样。
      expect(t.getSize(find.byType(SummaryCard)), kSummaryCardSize);
      expect(t.takeException(), isNull);
    });
  }
}
