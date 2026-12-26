import 'package:drift/isolate.dart';
import 'package:flutter/foundation.dart';

import '../../data/db/database.dart';

/// 对着库做一件费时的统计，不占界面 isolate：几十万个点光是搬到界面这边就要卡上几秒。
///
/// [job] 会被整个送到后台去，要由顶层或静态函数造出来，别在页面里现写：闭包会把所在的
/// 页面和 [AppDb] 一起带上，送不过去。
///
/// 库本来就开在界面这边时（网页版、测试）没有后台可去，就地做。
Future<T> offMain<T>(AppDb db, Future<T> Function(AppDb) job) async {
  if (kIsWeb || !await db.inBackground) return job(db);
  return db.computeWithDatabase(computation: job, connect: AppDb.attached);
}
