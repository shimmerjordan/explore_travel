import 'dart:convert';
import 'dart:math' as math;

import 'package:dio/dio.dart';
import 'package:flutter/foundation.dart' show debugPrint;

import '../../core/own_server.dart';
import '../security/http_guard.dart';
import 'leaderboard_model.dart';
import 'leaderboard_service.dart';

/// 和排行榜服务器（`backends/`）来往，接口见 `docs/leaderboard-server-api.md`。
///
/// 为慢网和丢包省着用：只取前 [top] 名加自己；没变过就只问一声；头像按内容编号，本机有的
/// 不再下；自己那份服务器上已经有了就不交，头像没换也不重传。
///
/// 旧服务端不认识这些参数，会回整份榜单，头像写在里面，一样能用。
class LeaderboardServer {
  LeaderboardServer(this.board, {Dio Function(String host)? dio})
      : _dio = dio ?? _open;

  final LeaderboardService board;
  final Dio Function(String host) _dio;

  static const top = 100;

  /// 自己在服务器上排第几、一共多少人。榜单只取前 [top] 名，排在后面时本机数不出来。
  int? rank, total;

  /// 上次取到的榜单的编号。只放在内存里：存下来的话，本机的榜单要是清掉了，服务器只会说
  /// 「没变」，就再也补不回来。
  ({String who, String etag})? _seen;

  /// 服务器上自己的那份：什么时候签的，头像是几号（旧服务端没有编号，是空的）。
  ({String who, DateTime at, String avatar})? _mine;

  final _running = <String, Future<void>>{};

  /// 来回同步一次；正在同步时再叫，等的是同一次。
  ///
  /// [publish] 把自己的成绩算出来放进 [board]。取榜单的同时先放一次，自己那行马上就是
  /// 新的；取完再放一次，因为服务器上可能有自己另一台设备刚交的，把它盖掉了。
  Future<void> sync(
    String url, {
    required String token,
    required String me,
    required Future<void> Function() publish,
  }) {
    final key = '$url $token $me';
    // 花括号不能省：箭头写法会把 remove 拿出来的那个 Future 交回去，自己等自己。
    return _running[key] ??=
        _sync(url, token, me, publish).whenComplete(() {
      _running.remove(key);
    });
  }

  Future<void> _sync(String url, String token, String me,
      Future<void> Function() publish) async {
    final uri = serverUri(url);
    if (uri == null) {
      await publish();
      throw StateError('服务器地址填得不对');
    }
    final base = '$uri';
    final dio = _dio(uri.host);
    try {
      await Future.wait([_pull(dio, base, me), publish()]);
      await publish();
      await _push(dio, base, token, me);
    } on DioException catch (e) {
      switch (e.response?.statusCode) {
        case 404:
          throw await _notHere(dio, base);
        case 429:
          throw StateError(_tooOften);
        default:
          rethrow;
      }
    } finally {
      dio.close();
    }
  }

  static const _tooOften = '刷新得太勤了，过一分钟再来';

  static Future<StateError> _notHere(Dio dio, String base) async =>
      StateError(await whichServer(dio, base) == OwnServer.web
          ? '这是网页版的地址，排行榜用的是另一个，和组队是同一台'
          : '这个地址上没有排行榜服务');

  Future<void> _pull(Dio dio, String base, String me) async {
    final who = '$base $me';
    final seen = _seen?.who == who ? _seen : null;
    final r = await dio.get<dynamic>(
      '$base/entries',
      queryParameters: {'top': top, 'me': me},
      options: Options(
        headers: {if (seen != null) 'if-none-match': seen.etag},
        validateStatus: (s) => s == 200 || s == 304,
      ),
    );
    if (r.statusCode == 304) return;
    // 填成了网页的地址，回来的是一张网页。
    if (r.data is! List) throw await _notHere(dio, base);
    final rows = {
      for (final row in (r.data as List).cast<Map<String, dynamic>>())
        LeaderboardEntry.fromJson(row): row
    };
    final mine = rows.entries.where((e) => e.key.peerId == me).firstOrNull;
    _mine = mine == null
        ? null
        : (
            who: who,
            at: mine.key.statsAt,
            avatar: mine.value['avatar'] as String? ?? ''
          );
    rank = mine?.value['rank'] as int?;
    final all = total = math.max(rows.length,
        int.tryParse(r.headers.value('x-total-count') ?? '') ?? 0);

    Map<String, String>? faces;
    final jobs = <Future<LeaderboardEntry?> Function()>[
      for (final MapEntry(key: e, value: row) in rows.entries)
        if (board.wants(e))
          () => _whole(dio, base, row, faces ??= _localFaces()),
    ];
    if (all > rows.length) {
      // 榜单不全。本机有、榜上没有、面积却够进前几名的，要么从没交过，要么后来变小掉出
      // 去了：不问清楚，旧的大数就会一直挂在前面。
      final listed = {for (final e in rows.keys) e.peerId};
      final last = rows.keys
          .where((e) => e.peerId != me)
          .fold(double.infinity, (m, e) => math.min(m, e.globalKm2));
      for (final e in board.current) {
        if (e.globalKm2 > last && e.peerId != me && !listed.contains(e.peerId)) {
          jobs.add(() => _one(dio, base, e.peerId));
        }
      }
    }

    // 从前往后一小批一小批地来，网慢时前几名先出来；断在一半，取到的也先收着。
    for (var i = 0; i < jobs.length; i += 6) {
      Object? trouble;
      final got = await Future.wait([
        for (final job in jobs.skip(i).take(6))
          job().catchError((Object e) {
            trouble ??= e;
            return null;
          })
      ]);
      await board.mergeBatch([...got.nonNulls]);
      if (trouble != null) throw trouble!;
    }
    // 有没收下的（头像刚好换了、本机的表不准），下次还得整份再问。
    final etag = r.headers.value('etag');
    if (etag != null && !rows.keys.any(board.wants)) {
      _seen = (who: who, etag: etag);
    }
  }

  /// 本机已经有的头像，按编号找。
  Map<String, String> _localFaces() => {
        for (final e in board.current)
          if (e.avatarBase64.isNotEmpty) e.avatarId: e.avatarBase64
      };

  /// 把头像补上。补不上的整行不要：头像盖在签名里，缺了就验不了真假。
  Future<LeaderboardEntry?> _whole(Dio dio, String base,
      Map<String, dynamic> row, Map<String, String> faces) async {
    final id = row['avatar'] as String?;
    if (id == null) return LeaderboardEntry.fromJson(row);
    var face = faces[id];
    if (face == null) {
      final r = await dio.get<List<int>>('$base/avatars/$id.jpg',
          options: _orGone.copyWith(responseType: ResponseType.bytes));
      if (r.statusCode == 404) return null;
      face = faces[id] = base64.encode(r.data!);
    }
    return LeaderboardEntry.fromJson({...row, 'avatarBase64': face});
  }

  Future<LeaderboardEntry?> _one(Dio dio, String base, String peerId) async {
    final r = await dio.get<Map<String, dynamic>>(
        '$base/entries/${Uri.encodeComponent(peerId)}',
        options: _orGone);
    return r.statusCode == 404 ? null : LeaderboardEntry.fromJson(r.data!);
  }

  static final _orGone =
      Options(validateStatus: (s) => s == 200 || s == 404);

  Future<void> _push(Dio dio, String base, String token, String me) async {
    final e = board[me];
    if (e == null) return;
    final who = '$base $me';
    final theirs = _mine?.who == who ? _mine : null;
    if (theirs != null && theirs.at == e.statsAt) return;
    Future<Response<dynamic>> post(Map<String, dynamic> body) =>
        dio.post<dynamic>('$base/entries',
            data: body,
            options: Options(
              headers: {if (token.isNotEmpty) 'authorization': 'Bearer $token'},
              validateStatus: (s) => const [200, 401, 409, 422].contains(s),
            ));

    final whole = e.toJson();
    final id = e.avatarId;
    final brief = id.isNotEmpty && id == theirs?.avatar;
    var r = await post(
        brief ? ({...whole, 'avatar': id}..remove('avatarBase64')) : whole);
    // 头像刚好被换掉了，服务器不认识这个编号。
    if (r.statusCode == 409) r = await post(whole);
    final reply = r.data;
    if (r.statusCode != 200 || reply is! Map || reply['accepted'] != true) {
      debugPrint('[Leaderboard] 成绩没交上去：${r.statusCode} $reply');
      final why = '$reply';
      throw StateError(r.statusCode == 401
          ? '服务器的访问口令不对'
          : why.contains('future')
              ? '这台设备的时间不准，校准以后再刷新'
              : why.contains('publicKey')
                  ? '这台设备的身份和第一次上榜时不一样，服务器不收'
                  : why.contains('is full')
                      ? '服务器上的榜单已经满了'
                      : '服务器没有收下你的成绩');
    }
    // 会报名次的才认得头像编号。
    _mine = (
      who: who,
      at: e.statsAt,
      avatar: reply.containsKey('rank') ? id : ''
    );
    rank = reply['rank'] as int? ?? rank;
    total = reply['total'] as int? ?? total;
  }

  static Dio _open(String host) => guardedDio(
      BaseOptions(
        connectTimeout: const Duration(seconds: 15),
        receiveTimeout: const Duration(seconds: 30),
        sendTimeout: const Duration(seconds: 60),
      ),
      // 地址是用户自己填的：没配证书的服务器也要能用，和组队一样。
      {host});
}
