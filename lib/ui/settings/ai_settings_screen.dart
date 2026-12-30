import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../app/providers.dart';
import '../../core/prefs.dart';
import '../../services/ai/ai_service.dart';
import '../common/failure.dart';
import '../common/section_header.dart';
import '../common/setting_field.dart';
import '../common/status_palette.dart';
import '../widgets/responsive_content.dart';

/// AI 服务：旅伴、通话和行程规划共用。改了就存，没有「保存」。
///
/// 先露出不填就用不了的几项，其余折起来。
class AiSettingsScreen extends ConsumerStatefulWidget {
  const AiSettingsScreen({super.key});

  @override
  ConsumerState<AiSettingsScreen> createState() => _AiSettingsScreenState();
}

class _AiSettingsScreenState extends ConsumerState<AiSettingsScreen> {
  late final _tts = ref.read(ttsServiceProvider);
  bool _speaking = false;

  /// 正在拖的语速。松手才存，不必每动一格就把设置重写一遍。
  double? _speed;

  @override
  void dispose() {
    if (_speaking) unawaited(_tts.stop());
    super.dispose();
  }

  /// 换一套现成的。正在打的字先存掉，免得随后又盖回来。
  void _set(AppSettings Function(AppSettings) change) {
    SettingField.commit();
    ref.read(settingsProvider.notifier).update(change);
  }

  Future<String> _connect() async {
    final took = await ref.read(aiServiceProvider).ping(ref.read(settingsProvider));
    return '接通了，${(took.inMilliseconds / 1000).toStringAsFixed(1)} 秒有回应';
  }

  Future<String> _listen() async {
    if (ref.read(companionProvider).inCall) {
      throw const AiException('正在通话，挂断后再试听');
    }
    final settings = ref.read(settingsProvider);
    _speaking = true;
    try {
      final silent = await _tts.whyNot(settings);
      if (silent != null) throw AiException(silent);
      final say = await _tts.prepare(settings, '你好呀，我是小岚，接下来的路一起走。');
      if (mounted) await say();
    } finally {
      _speaking = false;
    }
    return '念完了。没听见的话，把媒体音量调大';
  }

  @override
  Widget build(BuildContext context) {
    final s = ref.watch(settingsProvider);
    return Scaffold(
      appBar: AppBar(title: const Text('AI 服务')),
      body: ResponsiveContent(
        child: ListView(
          padding: const EdgeInsets.only(bottom: 32),
          children: [
            const Padding(
              padding: EdgeInsets.fromLTRB(16, 8, 16, 0),
              child: Text('旅伴聊天、语音通话和行程规划都用它。'
                  '聊天的内容、发的照片和你在哪里，会发给下面这家服务。'),
            ),
            const SectionHeader('接上 AI'),
            SettingField('地址', s.aiBaseUrl,
                (p, v) => p.copyWith(aiBaseUrl: v),
                hint: 'https://api.siliconflow.cn/v1',
                helper: '默认是硅基流动主站。pt- 开头的密钥是词元优选 TokenPlus 的，'
                    '地址填 https://api.tokenplus.cn/v1。别家 OpenAI 兼容的也行',
                keyboardType: TextInputType.url),
            SettingField('密钥', s.aiApiKey, (p, v) => p.copyWith(aiApiKey: v),
                secret: true,
                helper: '在那家的网站上新建后拿到。密钥和地址要是同一家：'
                    '硅基流动主站的 sk-，词元优选的 pt-'),
            SettingField('模型', s.aiModel, (p, v) => p.copyWith(aiModel: v),
                hint: 'Qwen/Qwen2.5-7B-Instruct'),
            _Try('测试连接', _connect),
            const SectionHeader('通话时说话的声音'),
            Padding(
              padding: const EdgeInsets.symmetric(horizontal: 16),
              child: SegmentedButton<String>(
                showSelectedIcon: false,
                segments: const [
                  ButtonSegment(value: 'system', label: Text('系统自带')),
                  ButtonSegment(value: 'volcano', label: Text('火山引擎')),
                  ButtonSegment(value: 'openai', label: Text('其他在线')),
                ],
                selected: {s.ttsEngine},
                onSelectionChanged: (v) =>
                    _set((p) => p.copyWith(ttsEngine: v.first)),
              ),
            ),
            Padding(
              padding: const EdgeInsets.fromLTRB(16, 8, 16, 4),
              child: Text(switch (s.ttsEngine) {
                'volcano' => '收费，最像真人。先在火山引擎控制台开通「语音合成大模型」和要用的音色',
                'openai' => '硅基流动、OpenAI，或者自己搭的，声音从网上来，要花流量',
                _ => '免费，不用联网。想换声音，去系统设置里找「文字转语音」',
              }),
            ),
            _Try('试听', _listen),
            const SectionHeader('更多'),
            ExpansionTile(
              // 换一种声音就重新决定要不要展开。
              key: ValueKey(s.ttsEngine),
              title: const Text('音色和语速'),
              initiallyExpanded: s.ttsEngine == 'volcano' &&
                  ((s.volcTtsAppId ?? '').isEmpty ||
                      (s.volcTtsToken ?? '').isEmpty),
              children: [
                if (s.ttsEngine == 'volcano') ..._volcano(s),
                if (s.ttsEngine == 'openai') ..._online(s),
                _speedRow(s),
              ],
            ),
            ExpansionTile(
              title: const Text('看照片的模型、旅伴的性格'),
              children: [
                SettingField('看照片的模型', s.aiVisionModel,
                    (p, v) => p.copyWith(aiVisionModel: v),
                    hint: 'Qwen/Qwen2.5-VL-32B-Instruct',
                    helper: '空着就用上面那个模型。很多模型看不了照片，发照片出错时填这里'),
                SettingField('旅伴的性格', s.aiPersona,
                    (p, v) => p.copyWith(aiPersona: v),
                    maxLines: 3, helper: '叫什么、怎么说话。空着就是小岚'),
              ],
            ),
            ExpansionTile(
              title: const Text('语音识别'),
              subtitle: Text((s.sttApiKey ?? '').isEmpty &&
                      _host(s.sttBaseUrl) != _host(s.aiBaseUrl)
                  ? '和上面不是同一家，可能要另填密钥'
                  : '通话时把你说的话变成文字'),
              children: [
                _presets([
                  (
                    '硅基流动 · 免费',
                    (p) => p.copyWith(
                        sttBaseUrl: 'https://api.siliconflow.cn/v1',
                        sttModel: 'FunAudioLLM/SenseVoiceSmall')
                  ),
                  (
                    'Groq',
                    (p) => p.copyWith(
                        sttBaseUrl: 'https://api.groq.com/openai/v1',
                        sttModel: 'whisper-large-v3-turbo')
                  ),
                  (
                    'OpenAI',
                    (p) => p.copyWith(
                        sttBaseUrl: 'https://api.openai.com/v1',
                        sttModel: 'gpt-4o-mini-transcribe')
                  ),
                ]),
                SettingField('识别的地址', s.sttBaseUrl,
                    (p, v) => p.copyWith(sttBaseUrl: v),
                    keyboardType: TextInputType.url),
                SettingField('识别的密钥', s.sttApiKey,
                    (p, v) => p.copyWith(sttApiKey: v),
                    secret: true, helper: '空着就用上面那把'),
                SettingField('识别的模型', s.sttModel,
                    (p, v) => p.copyWith(sttModel: v)),
              ],
            ),
          ],
        ),
      ),
    );
  }

  List<Widget> _volcano(AppSettings s) => [
        SettingField('AppID', s.volcTtsAppId,
            (p, v) => p.copyWith(volcTtsAppId: v)),
        SettingField('Access Token', s.volcTtsToken,
            (p, v) => p.copyWith(volcTtsToken: v),
            secret: true),
        _presets([
          for (final (name, voice) in const [
            ('湾湾小何', 'zh_female_wanwanxiaohe_moon_bigtts'),
            ('爽快思思', 'zh_female_shuangkuaisisi_moon_bigtts'),
            ('温暖阿虎', 'zh_male_wennuanahu_moon_bigtts'),
            ('灿灿', 'zh_female_cancan_mars_bigtts'),
          ])
            (name, (p) => p.copyWith(volcTtsVoice: voice)),
        ]),
        SettingField('音色', s.volcTtsVoice,
            (p, v) => p.copyWith(volcTtsVoice: v)),
        SettingField('Cluster', s.volcTtsCluster,
            (p, v) => p.copyWith(volcTtsCluster: v),
            helper: '一般是 volcano_tts'),
      ];

  List<Widget> _online(AppSettings s) => [
        _presets([
          (
            '硅基流动',
            (p) => p.copyWith(
                ttsBaseUrl: 'https://api.siliconflow.cn/v1',
                ttsModel: 'FunAudioLLM/CosyVoice2-0.5B',
                ttsVoice: 'FunAudioLLM/CosyVoice2-0.5B:anna')
          ),
          (
            'OpenAI',
            (p) => p.copyWith(
                ttsBaseUrl: 'https://api.openai.com/v1',
                ttsModel: 'tts-1',
                ttsVoice: 'alloy')
          ),
          (
            '自己搭的 EdgeTTS',
            (p) => p.copyWith(
                ttsModel: 'edge-tts', ttsVoice: 'zh-CN-XiaoxiaoNeural')
          ),
        ]),
        SettingField('声音的地址', s.ttsBaseUrl,
            (p, v) => p.copyWith(ttsBaseUrl: v),
            keyboardType: TextInputType.url,
            helper: s.ttsModel == 'edge-tts'
                ? '在 NAS 上运行 tools/edge_tts_proxy.py，这里填 http://NAS 的地址:8123/v1'
                : null),
        SettingField('声音的密钥', s.ttsApiKey,
            (p, v) => p.copyWith(ttsApiKey: v),
            secret: true, helper: '空着就用上面那把'),
        SettingField('声音的模型', s.ttsModel,
            (p, v) => p.copyWith(ttsModel: v)),
        SettingField('音色', s.ttsVoice, (p, v) => p.copyWith(ttsVoice: v),
            helper: '硅基流动要写成「模型:音色」'),
      ];

  Widget _speedRow(AppSettings s) {
    final speed = (_speed ?? s.ttsSpeed).clamp(0.5, 2.0);
    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: 16),
      child: Row(children: [
        Text('语速 ${speed.toStringAsFixed(1)} 倍'),
        Expanded(
          child: Slider(
            value: speed,
            min: 0.5,
            max: 2,
            divisions: 15,
            label: '${speed.toStringAsFixed(1)} 倍',
            onChanged: (v) => setState(() => _speed = v),
            onChangeEnd: (v) {
              _set((p) => p.copyWith(ttsSpeed: v));
              setState(() => _speed = null);
            },
          ),
        ),
      ]),
    );
  }

  Widget _presets(List<(String, AppSettings Function(AppSettings))> all) =>
      Padding(
        padding: const EdgeInsets.symmetric(horizontal: 16),
        child: Align(
          alignment: Alignment.centerLeft,
          child: Wrap(spacing: 8, children: [
            for (final (name, change) in all)
              ActionChip(label: Text(name), onPressed: () => _set(change)),
          ]),
        ),
      );

  /// 是哪一家的：一把密钥只在同一家管用。
  static String? _host(String? url) {
    try {
      return aiEndpoint(url, '').host;
    } on AiException {
      return null;
    }
  }
}

/// 点一下就用现在填的试一次，结果写在旁边。
class _Try extends StatefulWidget {
  const _Try(this.label, this.run);

  final String label;

  /// 返回成了之后说的话，不成就抛错。
  final Future<String> Function() run;

  @override
  State<_Try> createState() => _TryState();
}

class _TryState extends State<_Try> {
  bool _running = false;
  ({bool ok, String text})? _result;

  Future<void> _go() async {
    SettingField.commit();
    setState(() {
      _running = true;
      _result = null;
    });
    ({bool ok, String text}) result;
    try {
      result = (ok: true, text: await widget.run());
    } catch (e) {
      debugPrint('[UI] ${widget.label}失败：$e');
      result = (ok: false, text: describeFailure(e) ?? '没有成功');
    }
    if (!mounted) return;
    setState(() {
      _running = false;
      _result = result;
    });
  }

  @override
  Widget build(BuildContext context) {
    final result = _result;
    final status = Theme.of(context).status;
    return Padding(
      padding: const EdgeInsets.fromLTRB(16, 4, 16, 8),
      child: Row(spacing: 12, children: [
        OutlinedButton(
          onPressed: _running ? null : _go,
          child: Text(_running ? '请稍等…' : widget.label),
        ),
        if (result != null)
          Expanded(
            child: Text(result.text,
                style: TextStyle(
                    color: result.ok ? status.success : status.danger)),
          ),
      ]),
    );
  }
}
