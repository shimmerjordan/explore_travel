import 'dart:async';
import 'dart:io';

import 'package:dio/dio.dart';
import 'package:drift/native.dart' show SqliteException;
import 'package:explore_journal/services/security/http_guard.dart';
import 'package:explore_journal/ui/common/failure.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

/// drift 从后台连接转回来的异常：类型换了，文字还是原来的。
class _Remote implements Exception {
  _Remote(this.cause);
  final Object cause;
  @override
  String toString() => '$cause';
}

void main() {
  group('describeFailure', () {
    test('网络类异常各归各位', () {
      expect(describeFailure(const SocketException('nope')), '网络连不上');
      expect(describeFailure(const HttpException('500')), '服务器没有正常响应');
      expect(describeFailure(TimeoutException('slow')), '等太久了，超时');
    });

    test('服务器拒绝了：看状态码，不看文字里有没有哪个数字', () {
      DioException status(int code) => DioException.badResponse(
          statusCode: code,
          // 地址里带着别的数字，不能被当成状态码。
          requestOptions: RequestOptions(path: 'http://10.0.0.5:8500/404/401'),
          response: Response(
              requestOptions: RequestOptions(), statusCode: code));
      expect(describeFailure(status(400)), '请求没成功');
      expect(describeFailure(status(401)), '凭据无效或已过期');
      expect(describeFailure(status(403)), '凭据无效或已过期');
      expect(describeFailure(status(404)), '服务器上没有这个东西');
      expect(describeFailure(status(413)), '文件太大，服务器不收');
      expect(describeFailure(status(415)), '请求没成功');
      expect(describeFailure(status(429)), '请求太频繁，过一会儿再试');
      expect(describeFailure(status(500)), '服务器出错了');
      expect(describeFailure(status(502)), '服务器出错了');
    });

    test('没等到回复：连不上、超时、证书、明文外网各说各的', () {
      DioException none(DioExceptionType type, [Object? cause]) =>
          DioException(
              requestOptions: RequestOptions(path: 'http://10.0.0.5:8500/'),
              type: type,
              error: cause);
      expect(
          describeFailure(none(DioExceptionType.connectionError,
              const SocketException('Failed host lookup'))),
          '网络连不上');
      expect(describeFailure(none(DioExceptionType.unknown)), '网络连不上');
      expect(describeFailure(none(DioExceptionType.receiveTimeout)), '等太久了，超时');
      expect(describeFailure(none(DioExceptionType.cancel)), '已取消');
      expect(
          describeFailure(none(DioExceptionType.unknown,
              const HandshakeException('CERTIFICATE_VERIFY_FAILED'))),
          startsWith('服务器的安全证书有问题'));
      expect(
          describeFailure(none(DioExceptionType.badResponse,
              const CleartextRefusedError('img.example.com'))),
          '外网地址要用 https:// 开头');
      expect(
          describeFailure(none(DioExceptionType.unknown,
              const FormatException('not json'))),
          '内容格式不对，解析不了');
    });

    test('系统那边用不了的', () {
      expect(describeFailure(PlatformException(code: 'x')), '这台设备上用不了这个功能');
      expect(describeFailure(MissingPluginException()), '这台设备上用不了这个功能');
    });

    test('文件系统按 errno 分开说', () {
      FileSystemException fs(int code) => FileSystemException(
          'x', '/p', OSError('boom', code));
      expect(describeFailure(fs(28)), '设备存储空间不足');
      expect(describeFailure(fs(13)), '没有访问这个文件的权限');
      expect(describeFailure(fs(2)), '文件已经不在了');
      expect(describeFailure(fs(999)), '读写文件出错');
      expect(describeFailure(const FileSystemException('x', '/p')), '读写文件出错');
    });

    test('数据库写满了，说的也是存储空间不足（后台那条连接会把异常包一层）', () {
      final full = SqliteException(13, 'database or disk is full');
      expect(describeFailure(full), '设备存储空间不足');
      expect(describeFailure(_Remote(full)), '设备存储空间不足');
      expect(describeFailure(SqliteException(1, 'no such table: x')), isNull);
    });

    test('格式错误', () {
      expect(describeFailure(const FormatException('bad json')), '内容格式不对，解析不了');
    });

    test('认不出来的异常返回 null，让调用方只说「失败」', () {
      expect(describeFailure(Exception('mystery')), isNull);
      expect(describeFailure(null), isNull);
    });

    test('service 层用中文 StateError 携带的用户指引要原样透出', () {
      // 这些是仓库里真实存在的文案。
      expect(describeFailure(StateError('WebDAV 未配置')), 'WebDAV 未配置');
      expect(describeFailure(ArgumentError('服务器地址要写全，以 http:// 或 https:// 开头')),
          '服务器地址要写全，以 http:// 或 https:// 开头');
    });

    test('开发者向的英文断言不上屏', () {
      // 同样两个类型也承载大量内部断言，这些必须被挡住。
      expect(describeFailure(StateError('No element')), isNull);
      expect(describeFailure(StateError('WebDAV not configured')), isNull);
      expect(describeFailure(StateError('zoom past native')), isNull);
      expect(describeFailure(StateError('')), isNull);
      expect(describeFailure(ArgumentError('plan yields no frames')), isNull);
    });
  });

  group('failureMessage', () {
    test('认得出原因就带上，认不出就只说动作', () {
      expect(failureMessage('播放', const SocketException('')), '播放失败 · 网络连不上');
      expect(failureMessage('导出视频', StateError('x')), '导出视频失败');
    });

    test('不会把异常原文塞进用户看到的字串', () {
      final msg = failureMessage(
          '同步',
          const SocketException(
              "Failed host lookup: 'nas.local' (OS Error: nodata, errno = 7)"));
      expect(msg, isNot(contains('errno')));
      expect(msg, isNot(contains('SocketException')));
      expect(msg, '同步失败 · 网络连不上');
    });
  });

  group('showFailure', () {
    Widget host(void Function(BuildContext) onTap) => MaterialApp(
          home: Scaffold(
            body: Builder(
              builder: (ctx) => TextButton(
                  onPressed: () => onTap(ctx), child: const Text('go')),
            ),
          ),
        );

    testWidgets('弹出人话提示，不带重试时没有按钮', (tester) async {
      await tester.pumpWidget(host((ctx) => showFailure(ctx,
          action: '播放', error: const SocketException('x'))));
      await tester.tap(find.text('go'));
      await tester.pump();
      expect(find.text('播放失败 · 网络连不上'), findsOneWidget);
      expect(find.text('重试'), findsNothing);
    });

    testWidgets('给了 onRetry 就有「重试」，点了会回调', (tester) async {
      var retried = 0;
      await tester.pumpWidget(host((ctx) => showFailure(ctx,
          action: '上传',
          error: TimeoutException('t'),
          onRetry: () => retried++)));
      await tester.tap(find.text('go'));
      await tester.pump();
      expect(find.text('上传失败 · 等太久了，超时'), findsOneWidget);
      // SnackBar 有入场动画，动画跑完才可点。
      await tester.pumpAndSettle();
      await tester.tap(find.text('重试'));
      await tester.pump();
      expect(retried, 1);
    });
  });
}
