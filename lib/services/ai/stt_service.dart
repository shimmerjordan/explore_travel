import 'dart:isolate';
import 'dart:typed_data';

import 'package:dio/dio.dart';

import '../../core/prefs.dart';
import '../security/http_guard.dart';
import 'ai_service.dart';
import 'flac_encoder.dart';

/// 语音转文字：任何 OpenAI 兼容的 `/audio/transcriptions`（硅基流动、Groq、自建 whisper）。
class SttService {
  SttService({this.retryAfter = const Duration(seconds: 1)});

  final Duration retryAfter;
  final Dio _dio = guardedDio();

  /// 不收 FLAC 的服务器。记住它，后面每句直接发 WAV，不用先碰一次壁。
  final _wavOnly = <String>{};

  /// [pcm] 是一句话（16 kHz 单声道 16 位）。没听出字来返回空串。
  Future<String> transcribe({
    required AppSettings settings,
    required Uint8List pcm,
    CancelToken? cancelToken,
  }) async {
    final url = aiEndpoint(settings.sttBaseUrl, '/audio/transcriptions');
    final own = (settings.sttApiKey ?? '').trim();
    final key = own.isNotEmpty ? own : settings.aiApiKey ?? '';

    Future<String> send(Uint8List audio, String name) =>
        aiRequest(retryAfter: retryAfter, () async {
          final resp = await _dio.postUri<Object?>(
            url,
            data: FormData.fromMap({
              'model': settings.sttModel,
              'file': MultipartFile.fromBytes(audio, filename: name),
            }),
            options: Options(
              headers: {'Authorization': 'Bearer $key'},
              sendTimeout: const Duration(seconds: 45),
              receiveTimeout: const Duration(seconds: 30),
            ),
            cancelToken: cancelToken,
          );
          final data = resp.data;
          final text = '${data is Map ? data['text'] ?? '' : ''}'.trim();
          // 对着噪声，识别有时会回一个句号或表情。
          return hasWords(text) ? text : '';
        });

    if (!_wavOnly.contains(url.host)) {
      try {
        return await send(await _compress(pcm), 'speech.flac');
      } on AiException catch (e) {
        if (!const {400, 415, 422}.contains(e.status)) rethrow;
      }
    }
    final text = await send(wavOf(pcm), 'speech.wav');
    _wavOnly.add(url.host);
    return text;
  }
}

/// 单独成函数，闭包里才不会把网络客户端一起带上（它不能跨 isolate）。
Future<Uint8List> _compress(Uint8List pcm) => Isolate.run(() => encodeFlac(pcm));

/// 给 16 kHz 单声道 16 位的声音加上 WAV 文件头。
Uint8List wavOf(Uint8List pcm) {
  final head = ByteData(44);
  void tag(int at, String s) {
    for (var i = 0; i < 4; i++) {
      head.setUint8(at + i, s.codeUnitAt(i));
    }
  }

  tag(0, 'RIFF');
  head.setUint32(4, 36 + pcm.length, Endian.little);
  tag(8, 'WAVE');
  tag(12, 'fmt ');
  head
    ..setUint32(16, 16, Endian.little)
    ..setUint16(20, 1, Endian.little)
    ..setUint16(22, 1, Endian.little)
    ..setUint32(24, 16000, Endian.little)
    ..setUint32(28, 32000, Endian.little)
    ..setUint16(32, 2, Endian.little)
    ..setUint16(34, 16, Endian.little);
  tag(36, 'data');
  head.setUint32(40, pcm.length, Endian.little);
  return (BytesBuilder(copy: false)
        ..add(head.buffer.asUint8List())
        ..add(pcm))
      .takeBytes();
}
