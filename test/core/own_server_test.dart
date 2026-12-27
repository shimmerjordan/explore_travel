import 'dart:async';
import 'dart:io';

import 'package:dio/dio.dart';
import 'package:explore_journal/core/own_server.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  test('地址怎么填都认：全角冒号、少了开头、多了斜杠、粘了整条接口', () {
    String? of(String s) => serverUri(s)?.toString();
    expect(of(' https://ej-front.example.com/ '), 'https://ej-front.example.com');
    expect(of('ej-front.example.com'), 'https://ej-front.example.com');
    expect(of('HTTPS://X.org//'), 'https://x.org');
    expect(of('x.org：8443'), 'https://x.org:8443');
    expect(of('https://x.org:443/ej/'), 'https://x.org/ej');
    expect(of('wss://x.org/group/v2/ws'), 'https://x.org');
    expect(of('ws://1.2.3.4:48081'), 'http://1.2.3.4:48081');
    // 自己家里的没有证书，不写开头就按 http。
    for (final home in ['192.168.1.9:48080', 'nas:48080', 'nas.lan', 'localhost:1']) {
      expect(of(home), 'http://$home');
    }
    expect(of('https://nas.lan'), 'https://nas.lan', reason: '写了的照他写的');
    for (final bad in ['', '  ', 'https://', 'ftp://x.org', '我的 服务器']) {
      expect(of(bad), isNull, reason: bad);
    }
  });

  test('哪些算自己家里', () {
    for (final home in [
      'localhost', 'nas', 'nas.local', 'nas.lan', 'x.home', 'x.internal', //
      '127.0.0.1', '10.0.0.1', '192.168.1.9', '169.254.3.4', //
      '172.16.0.1', '172.31.255.1', '100.64.0.1', '100.127.0.1',
    ]) {
      expect(isHomeHost(home), isTrue, reason: home);
    }
    for (final away in [
      '', 'example.com', '8.8.8.8', '172.15.0.1', '172.32.0.1', //
      '100.63.0.1', '100.128.0.1', '192.169.1.1', '10.0.0', '10.0.0.256', //
      // 名字里带着网段的样子，和用一整个数写的 IP。
      '10.a.b.c', '192.168.1.9.example.com', '134744072', '0x08080808', //
      'nas.local.example.com', '2408:4001::1',
    ]) {
      expect(isHomeHost(away), isFalse, reason: away);
    }
  });

  group('那头是哪一个', () {
    Future<OwnServer?> ask(FutureOr<void> Function(HttpRequest q) answer) async {
      final s = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(() => s.close(force: true));
      s.listen((q) async {
        expect(q.uri.path, '/ej/healthz');
        await answer(q);
        await q.response.close();
      });
      return whichServer(Dio(), 'http://127.0.0.1:${s.port}/ej');
    }

    test('网页版回 JSON，组队的只回 ok，别的都不认', () async {
      expect(
          await ask((q) => q.response
            ..headers.contentType = ContentType.json
            ..write('{"status":"ok"}')),
          OwnServer.web);
      expect(await ask((q) => q.response.write('ok')), OwnServer.group);
      expect(await ask((q) => q.response.write('<html>ok</html>')), isNull);
      expect(await ask((q) => q.response.statusCode = 404), isNull);
      expect(await ask((_) {}), isNull);
    });

    test('连不上、一直不回，都当不认识', () async {
      expect(await whichServer(Dio(), 'http://127.0.0.1:1'), isNull);
      final hung = Completer<void>();
      addTearDown(hung.complete);
      expect(await ask((_) => hung.future), isNull);
    });
  });
}
