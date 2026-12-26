import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:dio/dio.dart';
import 'package:flutter_tts/flutter_tts.dart';
import 'package:path_provider/path_provider.dart';
import 'package:uuid/uuid.dart';

import '../../core/prefs.dart';
import '../device/sound_focus.dart';
import '../security/http_guard.dart';
import 'ai_service.dart';

/// 一句准备好的话：叫它就念出来，念完返回。
typedef Speech = Future<void> Function();

/// 把字念出来。声音有三种，在设置里换：
///
///  * `system`  系统自带的，免费、离线、不花流量；
///  * `volcano` 火山引擎豆包（付费，湾湾小何在这里）；
///  * `openai`  任何 OpenAI 兼容的 `/audio/speech`：硅基流动、自建的 EdgeTTS 中转
///    （`tools/edge_tts_proxy.py`；微软那边按客户端指纹放行，应用里直接连会被拒绝）。
class TtsService {
  TtsService({this.retryAfter = const Duration(seconds: 1)});

  final Duration retryAfter;
  final _focus = SoundFocus.shared;
  final Dio _dio = guardedDio();
  late final _system = FlutterTts();
  late final _player = SoundFocus.player();
  bool _usedSystem = false, _usedPlayer = false;
  int _stops = 0;

  /// 最近合成过的，同一句不再花一次流量。
  final _made = <String, Uint8List>{};
  int _slot = 0;

  /// 现在为什么出不了声；能出声返回空。拨号前先问：没有语音引擎的车机上，系统的
  /// 「朗读」一去不回，不能等接通了才发现。
  Future<String?> whyNot(AppSettings s) async {
    switch (s.ttsEngine) {
      case 'volcano':
        return _filled(s.volcTtsAppId) && _filled(s.volcTtsToken)
            ? null
            : '火山引擎的 AppID 和 Token 还没填，去 设置 → AI 服务 填上';
      case 'openai':
        return null;
    }
    _usedSystem = true;
    try {
      final chinese = await _system
          .isLanguageAvailable('zh-CN')
          .timeout(const Duration(seconds: 6));
      if (chinese == true) return null;
    } catch (_) {
      // 没有引擎时有的设备干脆不回话。
    }
    return '这台设备没有会说中文的系统语音。去 设置 → AI 服务，把说话的声音换成在线的';
  }

  /// 把一句话准备好。在线的声音这时就去合成，放上一句的同时可以先备着下一句。
  Future<Speech> prepare(AppSettings s, String sentence) async {
    final text = speakable(sentence);
    if (s.ttsEngine == 'system') return () => _speak(s, text);
    final volcano = s.ttsEngine == 'volcano';
    final key = [
      s.ttsEngine,
      ...volcano ? [s.volcTtsVoice] : [s.ttsBaseUrl, s.ttsModel, s.ttsVoice],
      s.ttsSpeed,
      text,
    ].join('\n');
    final audio = _made.remove(key) ??
        await aiRequest<Uint8List>(
            retryAfter: retryAfter,
            () => volcano ? _volcano(s, text) : _openai(s, text));
    if (audio.isEmpty) throw const AiException('没有合成出声音');
    _made[key] = audio;
    if (_made.length > 40) _made.remove(_made.keys.first);
    return () => play(audio);
  }

  /// 立刻闭嘴，正在念的那句随之返回。
  Future<void> stop() async {
    _stops++;
    try {
      if (_usedSystem) await _system.stop();
      if (_usedPlayer) await _player.stop();
    } catch (_) {}
  }

  Future<void> _speak(AppSettings s, String text) async {
    _usedSystem = true;
    // 有的手机念完了不通知。按字数估个时间，到点就当它念完，不能一直等下去。
    final limit = Duration(
        milliseconds: 4000 + (text.length * 400 / s.ttsSpeed).round());
    final turn = _stops;
    Object? said;
    await _system.awaitSpeakCompletion(true);
    await _system.setLanguage('zh-CN');
    // 这个插件的 0.5 是正常语速。
    await _system.setSpeechRate((s.ttsSpeed * 0.5).clamp(0.1, 1.0));
    try {
      await _focus.say(
        start: () async => said =
            await _system.speak(text, focus: SoundFocus.speechAsks),
        pause: _system.stop,
        done: () => said == 1 || turn != _stops,
        limit: limit,
      );
    } on TimeoutException {
      await stop();
      throw const AiException('系统语音没有反应');
    }
    if (said != 1) throw const AiException('系统语音没有念出来');
  }

  /// 播放一段合成好的声音。
  Future<void> play(Uint8List audio) async {
    _usedPlayer = true;
    final dir = await getTemporaryDirectory();
    final file = File('${dir.path}/companion_tts_${_slot++ % 4}.mp3');
    await file.writeAsBytes(audio);
    final length = await _player.setFilePath(file.path);
    try {
      await _focus.play(_player,
          limit: (length ?? const Duration(minutes: 1)) +
              const Duration(seconds: 5));
    } finally {
      await _player.stop();
    }
  }

  Future<Uint8List> _volcano(AppSettings s, String text) async {
    final resp = await _dio.post<Map<String, dynamic>>(
      'https://openspeech.bytedance.com/api/v1/tts',
      options: Options(
        // 火山就是这么规定的，分号不是笔误。
        headers: {'Authorization': 'Bearer;${s.volcTtsToken?.trim()}'},
        sendTimeout: const Duration(seconds: 20),
        receiveTimeout: const Duration(seconds: 30),
      ),
      data: {
        'app': {
          'appid': s.volcTtsAppId?.trim(),
          'token': 'access_token',
          'cluster': s.volcTtsCluster,
        },
        'user': {'uid': 'explore_journal'},
        'audio': {
          'voice_type': s.volcTtsVoice,
          'encoding': 'mp3',
          'speed_ratio': s.ttsSpeed,
        },
        'request': {
          'reqid': const Uuid().v4(),
          'text': text,
          'operation': 'query',
        },
      },
    );
    final data = resp.data?['data'];
    if (resp.data?['code'] != 3000 || data is! String) {
      throw AiException('火山引擎没有合成（${resp.data?['code']}）：'
          '看看 AppID 和 Token 对不对，音色要单独开通');
    }
    return base64Decode(data);
  }

  Future<Uint8List> _openai(AppSettings s, String text) async {
    final key = _filled(s.ttsApiKey) ? s.ttsApiKey!.trim() : s.aiApiKey ?? '';
    final resp = await _dio.postUri<List<int>>(
      aiEndpoint(s.ttsBaseUrl, '/audio/speech'),
      options: Options(
        headers: {'Authorization': 'Bearer $key'},
        responseType: ResponseType.bytes,
        sendTimeout: const Duration(seconds: 20),
        receiveTimeout: const Duration(seconds: 40),
      ),
      data: {
        'model': s.ttsModel,
        'input': text,
        'voice': s.ttsVoice,
        'response_format': 'mp3',
        'speed': s.ttsSpeed,
      },
    );
    return Uint8List.fromList(resp.data ?? const []);
  }

  static bool _filled(String? s) => (s ?? '').trim().isNotEmpty;

  void dispose() {
    unawaited(stop());
    if (_usedPlayer) unawaited(_player.dispose());
  }
}

/// 去掉念不出来的：排版符号、表情。
String speakable(String text) => text
    .replaceAll(RegExp(r'^\s*[-+]+\s+', multiLine: true), ' ')
    .replaceAll(RegExp(r'[*#`>~_|\[\]()]'), '')
    .replaceAll(
        RegExp(r'[\u{1F000}-\u{1FAFF}\u{2600}-\u{27BF}\u{FE0F}\u{200D}]',
            unicode: true),
        '')
    .replaceAll(RegExp(r'\s+'), ' ')
    .trim();

/// 从 [carry] 里取走说完整了的句子，剩下的半句留着；[all] 为真时半句也取走。
///
/// 太短的（「好的！」）和下一句并着念，少跑一趟网络；太长还没标点的在逗号处断开，不让
/// 第一声等太久。
List<String> takeSentences(StringBuffer carry, {bool all = false}) {
  final out = <String>[];
  var rest = carry.toString();
  while (true) {
    var end = rest.length < 6
        ? 0
        : rest.indexOf(RegExp(r'[。！？!?；;\n]'), 5) + 1;
    if (end == 0 && rest.length > 80) {
      final comma = rest.lastIndexOf(RegExp(r'[，,、\s]'), 79);
      end = comma > 20 ? comma + 1 : 80;
    }
    if (end == 0) break;
    out.add(rest.substring(0, end));
    rest = rest.substring(end);
  }
  if (all) {
    out.add(rest);
    rest = '';
  }
  carry
    ..clear()
    ..write(rest);
  return [...out.where(hasWords)];
}
