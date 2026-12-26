import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';

import '../../app/providers.dart';
import '../../services/ai/trip_plan.dart';
import '../common/adaptive.dart';
import '../common/empty_state.dart';
import '../common/location_help.dart';
import '../common/pixel.dart';
import '../companion/chat_history_list.dart';
import '../companion/chat_view.dart';
import 'trip_card.dart';

/// AI 行程规划：填条件，出方案，接着追问。宽屏左边条件右边方案，窄屏一次看一样。
///
/// 方案写在 [TripBook] 里，离开这一页也接着写，回来就在。
class AiPlannerScreen extends ConsumerStatefulWidget {
  const AiPlannerScreen({super.key});

  @override
  ConsumerState<AiPlannerScreen> createState() => _AiPlannerScreenState();
}

class _AiPlannerScreenState extends ConsumerState<AiPlannerScreen> {
  /// 窄屏上正在填条件。
  bool _filling = false;

  @override
  void initState() {
    super.initState();
    // 上次离开后，同步可能带来了别的设备上的方案。
    unawaited(ref.read(tripBookProvider).reload());
  }

  void _openHistory(TripBook book) => showAppSheet<void>(
        context: context,
        title: '最近 30 天的规划',
        scrollable: false,
        builder: (context) => ChatHistoryList(
          book: book,
          empty: '还没有规划过',
          deleteNote: '删掉就找不回来了，别的设备同步后也会删掉。',
          onOpen: () {
            Navigator.of(context).pop();
            if (mounted) setState(() => _filling = false);
          },
        ),
      );

  @override
  Widget build(BuildContext context) {
    final book = ref.watch(tripBookProvider);
    final wide = context.isWide;
    final started = book.messages.isNotEmpty;
    final form = TripForm(
      book: book,
      onStart: () => setState(() => _filling = false),
    );
    final result = started
        ? Column(children: [
            Expanded(child: ChatView(book: book, answer: TripReply.new)),
            SafeArea(
              top: false,
              child: ChatInput(book: book, hint: '接着问，比如「再便宜一点」'),
            ),
          ])
        : const Center(
            child: SingleChildScrollView(
              child: EmptyState(
                title: '还没有方案',
                hint: '填好条件，点「生成方案」',
                sprite: PixelSprites.book,
                expand: false,
              ),
            ),
          );
    return Scaffold(
      appBar: AppBar(
        title: const Text('AI 行程规划'),
        actions: [
          if (!wide && started)
            _filling
                ? TextButton(
                    onPressed: () => setState(() => _filling = false),
                    child: const Text('看方案'))
                : IconButton(
                    tooltip: '换个条件，再写一份',
                    onPressed: () => setState(() => _filling = true),
                    icon: const Icon(Icons.tune_rounded)),
          IconButton(
            tooltip: '以前的规划',
            onPressed: () => _openHistory(book),
            icon: const Icon(Icons.history_rounded),
          ),
        ],
      ),
      body: wide
          ? Row(children: [
              SizedBox(width: 380, child: form),
              const VerticalDivider(width: 1),
              Expanded(child: result),
            ])
          : started && !_filling
              ? result
              : form,
    );
  }
}

/// 规划的条件。可以滚动，「生成方案」一直钉在底下。
class TripForm extends ConsumerStatefulWidget {
  const TripForm({super.key, required this.book, required this.onStart});

  final TripBook book;
  final VoidCallback onStart;

  @override
  ConsumerState<TripForm> createState() => _TripFormState();
}

class _TripFormState extends ConsumerState<TripForm> {
  TripRequest get _r => widget.book.request;
  late final _origin = TextEditingController(text: _r.origin);
  bool _locating = false;

  @override
  void initState() {
    super.initState();
    if (_r.origin.isEmpty) unawaited(_locate());
  }

  @override
  void dispose() {
    _origin.dispose();
    super.dispose();
  }

  /// 把出发地填成现在的城市；查不到地名就填坐标。等的时候用户自己填了，就不去动它。
  /// [asked] 是用户自己按的，没权限就问，定不到要说一声；打开页面时顺手定的那次都算了。
  Future<void> _locate({bool asked = false}) async {
    final location = ref.read(locationServiceProvider);
    setState(() => _locating = true);
    final before = _origin.text;
    var here = '';
    try {
      final at = await location.currentOnce(ask: asked);
      if (at != null) {
        here = '${at.latitude.toStringAsFixed(2)}, '
            '${at.longitude.toStringAsFixed(2)}';
        if (!mounted) return;
        final place = await ref
            .read(geocodingServiceProvider)
            .resolve(at.latitude, at.longitude)
            .timeout(const Duration(seconds: 4));
        if (place.city.isNotEmpty) here = place.city;
      }
    } catch (_) {
      // 没定到、查不到都不要紧，用户自己填。
    }
    if (!mounted) return;
    if (here.isNotEmpty && _origin.text == before) {
      _origin.text = _r.origin = here;
    }
    setState(() => _locating = false);
    if (asked && here.isEmpty) await explainNoFix(context, location);
  }

  Widget _number(String label, String value, ValueChanged<String> onChanged) =>
      Expanded(
        child: TextFormField(
          initialValue: value,
          keyboardType: TextInputType.number,
          decoration: InputDecoration(
              labelText: label, border: const OutlineInputBorder()),
          onChanged: (v) => onChanged(v.trim()),
        ),
      );

  Widget _choice(String label, String value, List<String> options,
          ValueChanged<String> onChanged) =>
      Expanded(
        child: DropdownButtonFormField<String>(
          value: value,
          isExpanded: true,
          decoration: InputDecoration(
              labelText: label, border: const OutlineInputBorder()),
          items: [
            for (final o in options)
              DropdownMenuItem(
                  value: o,
                  child: Text(o, maxLines: 1, overflow: TextOverflow.ellipsis)),
          ],
          onChanged: (v) => onChanged(v!),
        ),
      );

  @override
  Widget build(BuildContext context) {
    final ready = ref.watch(
        settingsProvider.select((s) => (s.aiApiKey ?? '').isNotEmpty));
    final busy = widget.book.busy;
    return Column(children: [
      Expanded(
        child: ListView(
          padding: const EdgeInsets.fromLTRB(16, 16, 16, 8),
          children: [
            Row(spacing: 8, children: [
              _number('预算（元）', _r.budget, (v) => _r.budget = v),
              _number('天数', _r.days, (v) => _r.days = v),
              _number('人数', _r.people, (v) => _r.people = v),
            ]),
            const SizedBox(height: 14),
            TextField(
              controller: _origin,
              decoration: InputDecoration(
                labelText: '从哪出发',
                hintText: _locating ? '正在定位…' : '不填就不限',
                border: const OutlineInputBorder(),
                suffixIcon: IconButton(
                  tooltip: '用现在的位置',
                  onPressed: _locating ? null : () => _locate(asked: true),
                  icon: const Icon(Icons.my_location_rounded),
                ),
              ),
              onChanged: (v) => _r.origin = v.trim(),
            ),
            const SizedBox(height: 14),
            Row(spacing: 8, children: [
              _choice('和谁去', _r.company, TripRequest.companies,
                  (v) => _r.company = v),
              _choice('体力', _r.stamina, TripRequest.staminas,
                  (v) => _r.stamina = v),
            ]),
            const SizedBox(height: 14),
            TextFormField(
              initialValue: _r.wishes,
              minLines: 2,
              maxLines: 4,
              decoration: const InputDecoration(
                  labelText: '想要什么、要避开什么', border: OutlineInputBorder()),
              onChanged: (v) => _r.wishes = v.trim(),
            ),
          ],
        ),
      ),
      SafeArea(
        top: false,
        child: Padding(
          padding: const EdgeInsets.fromLTRB(16, 4, 16, 8),
          child: SizedBox(
            width: double.infinity,
            height: 48,
            child: !ready
                ? FilledButton.tonalIcon(
                    onPressed: () => context.push('/settings/ai'),
                    icon: const Icon(Icons.settings_rounded),
                    label: const Text('先去配置 AI 服务'),
                  )
                : busy
                    ? OutlinedButton.icon(
                        onPressed: widget.book.stop,
                        icon: const Icon(Icons.stop_rounded),
                        label: const Text('停下'),
                      )
                    : FilledButton.icon(
                        onPressed: () {
                          FocusScope.of(context).unfocus();
                          unawaited(widget.book.plan());
                          widget.onStart();
                        },
                        icon: const Icon(Icons.auto_awesome_rounded),
                        label: const Text('生成方案'),
                      ),
          ),
        ),
      ),
    ]);
  }
}
