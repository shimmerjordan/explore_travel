import 'dart:convert';
import 'dart:math';
import 'dart:typed_data';

import 'package:explore_journal/services/group/group_wire.dart';
import 'package:explore_journal/services/group/p2p_crypto.dart';
import 'package:flutter_test/flutter_test.dart';

Uint8List bytes(List<int> b) => Uint8List.fromList(b);

void main() {
  group('帧', () {
    test('客户端发出的字节和协议表一致', () {
      expect(stateFrame(1, bytes([9, 8])), [0x01, 1, 9, 8]);
      expect(msgFrame(kToAll, 0x01020304, bytes([7])),
          [0x02, 0xFF, 1, 2, 3, 4, 7]);
      expect(rateFrame(60), [0x03, 60]);
      expect(ackFrame(0xFFFFFFFF), [0x14, 255, 255, 255, 255]);
    });

    test('服务端来的五种帧', () {
      final w = decodeFrame(bytes([
        0x10, 0, 0, 0, 7, 0, 0, 1, 0, 0, 0, 0, 9, 3, //
        0, 1, 3, ...ascii.encode('aaa'), 5, 0, 2, ...ascii.encode('bb'),
      ])) as WelcomeFrame;
      expect((w.boot, w.stateSeq, w.msgSeq, w.slot), (7, 256, 9, 3));
      expect(w.peers, [
        (slot: 0, online: true, id: 'aaa'),
        (slot: 5, online: false, id: 'bb'),
      ]);

      final p = decodeFrame(bytes([0x11, 4, 1, 1, 0x7A])) as PeerFrame;
      expect(p.peer, (slot: 4, online: true, id: 'z'));

      final s = decodeFrame(bytes([
        0x12, 0, 0, 0, 5, 1, 0, 0, 2, 11, 12, 2, 1, 0, 0, //
      ])) as StatesFrame;
      expect(s.seq, 5);
      expect([for (final x in s.states) (x.slot, x.key, x.payload.toList())].toString(),
          '[(1, 0, [11, 12]), (2, 1, [])]');

      final m = decodeFrame(bytes([0x13, 0, 0, 0, 8, 2, 0, 0, 0, 6, 1, 2])) as RelayedMsg;
      expect((m.seq, m.from, m.cid), (8, 2, 6));
      expect(m.payload, [1, 2]);
      expect((decodeFrame(ackFrame(77)) as AckFrame).cid, 77);
    });

    test('局域网直连用的帧自己编自己解', () {
      final nonce = bytes(List.generate(kNonceLength, (i) => 250 - i));
      final h = decodeFrame(helloFrame('0123456789abcdef0123', 'peer-一', 47830, nonce))
          as HelloFrame;
      expect((h.roomId, h.peerId, h.port), ('0123456789abcdef0123', 'peer-一', 47830));
      expect(h.nonce, nonce);
      expect((decodeFrame(proofFrame(bytes([1, 2, 3]))) as ProofFrame).sealed, [1, 2, 3]);
      final st = decodeFrame(stateFrame(3, bytes([1, 2]))) as DirectState;
      expect((st.key, st.payload.toList().toString()), (3, '[1, 2]'));
      final m = decodeFrame(msgFrame(kToAll, 9, bytes([5]))) as DirectMsg;
      expect((m.cid, m.payload.toList().toString()), (9, '[5]'));
    });

    test('截断、乱填、不认识的都不抛', () {
      final samples = [
        stateFrame(1, bytes([1, 2, 3])),
        msgFrame(1, 2, bytes(List.filled(40, 7))),
        helloFrame('0123456789abcdef0123', 'peer', 1, bytes(List.filled(kNonceLength, 9))),
        proofFrame(bytes([1, 2])),
        bytes([0x10, ...List.filled(13, 1), 0, 1, 3, 65, 65, 65]),
        bytes([0x12, 0, 0, 0, 5, 1, 0, 0, 2, 11, 12]),
        bytes([0x13, 0, 0, 0, 8, 2, 0, 0, 0, 6, 1, 2]),
      ];
      for (final s in samples) {
        for (var n = 0; n <= s.length; n++) {
          decodeFrame(Uint8List.sublistView(s, 0, n));
        }
      }
      final r = Random(1);
      for (var i = 0; i < 20000; i++) {
        final b = bytes(List.generate(r.nextInt(60), (_) => r.nextInt(256)));
        if (b.isNotEmpty) {
          b[0] = const [1, 2, 3, 16, 17, 18, 19, 20, 32, 33, 99][r.nextInt(11)];
        }
        decodeFrame(b);
        decodePosition(b);
        decodeProfile(b);
        decodeBody(b);
        if (b.isNotEmpty) decodePosition(b..[0] = 1);
      }
      expect(decodeFrame(bytes([])), isNull);
      expect(decodeFrame(bytes([0x99, 1, 2, 3])), isNull);
      // 声称的长度超过实际，整帧不要。
      expect(decodeFrame(bytes([0x12, 0, 0, 0, 5, 1, 0, 0xFF, 0xFF, 1])), isNull);
    });
  });

  group('位置', () {
    final t = DateTime(2026, 12, 25, 10);
    GroupFix at(int s, double lat, double lng) =>
        GroupFix(time: t.subtract(Duration(seconds: s)), lat: lat, lng: lng);

    test('往返：第一个点精确到 1e-6 度，后面的到 1e-5 度，误差不累积', () {
      final r = Random(3);
      var lat = 30.123456, lng = 103.654321;
      final fixes = [
        GroupFix(time: t, lat: lat, lng: lng, speed: 27.5, heading: 270),
        for (var i = 1; i < 60; i++)
          at(i * 3, lat -= r.nextDouble() * 1e-3, lng += r.nextDouble() * 1e-3 - 5e-4),
      ];
      final wire = encodePosition(fixes);
      final back = decodePosition(wire)!;
      expect(back.length, fixes.length);
      expect(back.first.lat, closeTo(30.123456, 1e-9));
      expect(back.first.speed, 27.5);
      expect(back.first.heading, closeTo(270, 1));
      for (var i = 0; i < fixes.length; i++) {
        expect(back[i].sec, fixes[i].sec);
        expect(back[i].lat, closeTo(fixes[i].lat, 0.6e-5));
        expect(back[i].lng, closeTo(fixes[i].lng, 0.6e-5));
      }
      expect(wire.length, lessThan(15 + 59 * 6));
    });

    test('南半球、西经、跨零点都对', () {
      for (final (lat, lng) in [(-33.86, 151.2), (40.7, -74.0), (0.00001, -0.00001)]) {
        final back = decodePosition(encodePosition([at(0, lat, lng), at(5, -lat, -lng)]))!;
        expect(back[0].lat, closeTo(lat, 1e-6));
        expect(back[1].lng, closeTo(-lng, 1e-5));
      }
    });

    test('尾巴坏了留下好的点；坐标越界整份不要', () {
      final wire = encodePosition([at(0, 30, 103), at(5, 30.001, 103), at(10, 30.002, 103)]);
      expect(decodePosition(Uint8List.sublistView(wire, 0, wire.length - 1)), hasLength(2));
      expect(decodePosition(Uint8List.sublistView(wire, 0, 14)), isNull);
      final bad = Uint8List.fromList(wire);
      ByteData.sublistView(bad).setInt32(5, 91 * 1000000);
      expect(decodePosition(bad), isNull);
    });
  });

  group('资料与正文', () {
    test('资料往返；名字去空白、最长四十个字、表情不会切成半个', () {
      final p = decodeProfile(encodeProfile((name: '  小王🚙 ', color: 0xFFEF5350)))!;
      expect(p, (name: '小王🚙', color: 0xFFEF5350));
      final long = decodeProfile(encodeProfile((name: '🚙' * 60, color: 1)))!;
      expect(long.name, '🚙' * 40);
    });

    test('文字往返，私聊标记在正文里', () {
      final time = DateTime.fromMillisecondsSinceEpoch(1766600000000);
      for (final private in [true, false]) {
        final b = decodeBody(encodeText('到了吗？', private: private, time: time)) as TextBody;
        expect((b.text, b.private, b.time), ('到了吗？', private, time));
      }
    });

    test('语音切块再拼回去一个字节不差，每块加密后不超过上限', () {
      final audio = bytes(List.generate(180123, (i) => i * 7 & 0xFF));
      final parts = encodeVoice(audio,
          private: false, time: DateTime.now(), length: const Duration(milliseconds: 12340));
      expect(parts, hasLength(23));
      final crypto = P2PCrypto(List.filled(32, 1));
      final out = BytesBuilder();
      for (final (i, p) in parts.indexed) {
        expect(crypto.seal(p, 'x').length, lessThanOrEqualTo(kMaxMessage));
        final v = decodeBody(p) as VoiceBody;
        expect((v.index, v.total, v.length), (i, 23, const Duration(milliseconds: 12300)));
        out.add(v.data);
      }
      expect(out.takeBytes(), audio);
    });
  });

  group('加密', () {
    test('同一个口令两边推出同一把钥匙', () async {
      final a = P2PCrypto(await P2PCrypto.deriveKey('川西自驾'));
      final b = P2PCrypto(await P2PCrypto.deriveKey('川西自驾'));
      final plain = bytes(utf8.encode('你好'));
      final sealed = a.seal(plain, 'm1|a');
      expect(sealed[0], 1);
      expect(sealed.length, plain.length + 29);
      expect(b.open(sealed, 'm1|a'), plain);
      expect(b.open(sealed, 'm2|a'), isNull, reason: '挪到别的消息号上就解不开');
      expect(a.seal(plain, 'm1|a'), isNot(sealed), reason: '每次随机数都不同');
    });

    test('口令不同、一边没设、被改过，都得到 null', () {
      final a = P2PCrypto(List.filled(32, 1)), b = P2PCrypto(List.filled(32, 2));
      final none = P2PCrypto(null);
      final sealed = a.seal(bytes([1, 2, 3]), '');
      expect(b.open(sealed, ''), isNull);
      expect(none.open(sealed, ''), isNull);
      expect(a.open(none.seal(bytes([1]), ''), ''), isNull);
      expect(none.open(none.seal(bytes([1]), ''), ''), [1]);
      for (var i = 0; i < sealed.length; i++) {
        expect(a.open(Uint8List.fromList(sealed)..[i] ^= 1, ''), isNull);
      }
      for (var n = 0; n < sealed.length; n++) {
        expect(a.open(Uint8List.sublistView(sealed, 0, n), ''), isNull);
      }
    });
  });

  group('房间与地址', () {
    test('中文群名各是各的房间；大小写和空格不算数', () {
      expect(roomIdOf('川西自驾2026'), isNot(roomIdOf('2026')));
      expect(roomIdOf('川西自驾'), isNot(roomIdOf('滇西自驾')));
      expect(roomIdOf(' Trip 1 '), roomIdOf('trip1'));
      expect(roomIdOf('x'), matches(RegExp(r'^[0-9a-f]{20}$')));
    });

    test('服务器地址怎么填都认', () {
      String? url(String s) => relayUri(s, '/group/v2/ws')?.toString();
      expect(url('https://ej.example.org'), 'wss://ej.example.org/group/v2/ws');
      expect(url(' http://1.2.3.4:48081/ '), 'ws://1.2.3.4:48081/group/v2/ws');
      expect(url('ej.example.org'), 'wss://ej.example.org/group/v2/ws');
      expect(url('ej.example.org：8443'), 'wss://ej.example.org:8443/group/v2/ws');
      expect(url('192.168.1.5:48081'), 'ws://192.168.1.5:48081/group/v2/ws');
      expect(url('https://x.org/ej/'), 'wss://x.org/ej/group/v2/ws');
      expect(url('wss://x.org/group/v1/ws'), 'wss://x.org/group/v2/ws');
      expect(url('HTTPS://X.org'), 'wss://x.org/group/v2/ws');
      expect(
          relayUri('x.org', '/group/v2/ws', {'since': '1.2.3', 'peer': 'a b'}).toString(),
          'wss://x.org/group/v2/ws?since=1.2.3&peer=a+b');
      for (final bad in ['', '   ', 'https://', 'ftp://', '我的 服务器']) {
        expect(url(bad), isNull, reason: bad);
      }
    });
  });
}
