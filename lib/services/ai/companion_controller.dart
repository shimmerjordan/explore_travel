import 'dart:async';

import '../geo/geocoding_service.dart';
import 'chat_book.dart';
import 'chat_session.dart';
import 'stt_service.dart';
import 'tts_service.dart';
import 'voice_call.dart';

/// 地图页的 AI 旅伴：知道人在哪、现在几点，能打字聊，也能打电话。
///
/// 挂在全局：卡片收起、离开地图页，通话和正在写的回复都照常进行。
class CompanionController extends ChatBook {
  CompanionController({
    required super.ai,
    required super.settingsOf,
    required super.history,
    required SttService stt,
    required TtsService tts,
    required this.geocodingOf,
    Mic Function()? mic,
  }) {
    call = VoiceCall(book: this, stt: stt, tts: tts, mic: mic)
      ..addListener(_onCall);
  }

  final GeocodingService Function() geocodingOf;

  /// 语音通话；它有变化时旅伴一起通知。
  late final VoiceCall call;
  bool get inCall => call.active;

  /// 通话里轮到谁说由通话管，屏幕上不再插一条进来。
  @override
  bool get canResume => super.canResume && !inCall;

  bool cardOpen = false;

  /// 卡片收着的时候有新动静，头像上亮一点。
  bool unread = false;

  ({double lat, double lng})? _at;
  String _place = '';

  void setCardOpen(bool open) {
    cardOpen = open;
    if (open) unread = false;
    notifyListeners();
  }

  /// 地图页把人在哪告诉旅伴。地名查得到就用，查不到只报坐标。
  Future<void> updatePosition(double? lat, double? lng) async {
    if (lat == null || lng == null) return;
    _at = (lat: lat, lng: lng);
    _place = '';
    try {
      final r = await geocodingOf()
          .resolve(lat, lng)
          .timeout(const Duration(seconds: 4));
      final parts = {r.country, r.province, r.city}..remove('');
      if (parts.isNotEmpty) _place = parts.join(' · ');
    } catch (_) {}
  }

  @override
  Future<AiMessage?> send(
    String text, {
    String? imagePath,
    String? title,
    int? maxTokens,
    void Function(String piece)? onPiece,
  }) async {
    final reply = await super.send(text,
        imagePath: imagePath,
        title: title,
        maxTokens: maxTokens,
        onPiece: onPiece);
    if (reply != null) _news();
    return reply;
  }

  void _news() {
    unread = unread || !cardOpen;
    notifyListeners();
  }

  void _onCall() => call.ended == null ? notifyListeners() : _news();

  static const _persona = '你是「小岚」，旅行手账 App 里的像素小人旅行搭子，陪用户走路、'
      '坐车、逛城市。性格轻快、好奇、真诚，偶尔一点小幽默，从不说教。'
      '你擅长路线规划、当地美食、冷门景点、交通换乘和旅行摄影。'
      '默认用简体中文，回答简洁直接，只有列清单时才用 markdown。';

  @override
  String systemPrompt() {
    final persona = settingsOf().aiPersona.trim();
    final now = DateTime.now(), at = _at;
    String two(int n) => '$n'.padLeft(2, '0');
    return [
      persona.isEmpty ? _persona : persona,
      '当前时间：${now.year}-${two(now.month)}-${two(now.day)} '
          '${two(now.hour)}:${two(now.minute)}'
          '（周${'一二三四五六日'[now.weekday - 1]}）',
      if (at != null)
        '用户此刻位置：${_place.isEmpty ? '' : '$_place，'}坐标 '
            '${at.lat.toStringAsFixed(3)}, ${at.lng.toStringAsFixed(3)}。',
      if (inCall)
        '现在是语音通话：像朋友打电话那样口语化，每次最多两三句话，'
            '不用 markdown、不用表情符号、不用列表。',
    ].join('\n');
  }

  @override
  void dispose() {
    call
      ..removeListener(_onCall)
      ..dispose();
    super.dispose();
  }
}
