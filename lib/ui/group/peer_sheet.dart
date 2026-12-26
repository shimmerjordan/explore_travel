import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../app/providers.dart';
import '../../core/prefs.dart' show PeerOverrideX, personOf;
import '../../services/group/group_session.dart' show GroupPeer;
import '../common/adaptive.dart';

/// 队友在我这里怎么显示：叫什么、什么颜色、地图上画不画。只影响自己这台设备。
Future<void> showPeerSheet(BuildContext context, GroupPeer peer) =>
    showAppSheet<void>(
      context: context,
      title: '显示设置',
      builder: (_) => _PeerSheet(peer),
    );

const _palette = <int>[
  0xFFEF5350, 0xFFEC407A, 0xFFAB47BC, 0xFF7E57C2, 0xFF5C6BC0, //
  0xFF42A5F5, 0xFF26C6DA, 0xFF26A69A, 0xFF66BB6A, 0xFF9CCC65,
  0xFFFFCA28, 0xFFFFA726, 0xFFFF7043, 0xFF8D6E63, 0xFF78909C,
];

class _PeerSheet extends ConsumerStatefulWidget {
  const _PeerSheet(this.peer);
  final GroupPeer peer;

  @override
  ConsumerState<_PeerSheet> createState() => _PeerSheetState();
}

class _PeerSheetState extends ConsumerState<_PeerSheet> {
  late final _start = ref.read(settingsProvider);
  late final _name = TextEditingController(
      text: _start.peerName(widget.peer.id) ?? widget.peer.name);
  late int _color = _start.peerColor(widget.peer.id) ?? widget.peer.color;
  late bool _visible = _start.peerVisible(widget.peer.id);

  @override
  void dispose() {
    _name.dispose();
    super.dispose();
  }

  /// [entry] 为 null 是不再单独设置，对方叫什么就显示什么。
  void _save(Map<String, dynamic>? entry) {
    final id = personOf(widget.peer.id);
    ref.read(settingsProvider.notifier).update((s) => s.copyWith(
        peerOverrides: {...s.peerOverrides}
          ..remove(id)
          ..addAll({if (entry != null) id: entry})));
    Navigator.of(context).pop();
  }

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    return Padding(
      padding: const EdgeInsets.fromLTRB(16, 8, 16, 16),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          TextField(
            controller: _name,
            textInputAction: TextInputAction.done,
            decoration: InputDecoration(
                labelText: '显示的名字',
                helperText: '对方的昵称是「${widget.peer.name}」'),
          ),
          const SizedBox(height: 16),
          Text('颜色', style: Theme.of(context).textTheme.labelLarge),
          const SizedBox(height: 4),
          Wrap(children: [
            for (final (i, c) in _palette.indexed)
              Semantics(
                button: true,
                selected: c == _color,
                label: '颜色 ${i + 1}',
                child: InkResponse(
                  onTap: () => setState(() => _color = c),
                  radius: 24,
                  child: SizedBox.square(
                    dimension: 48,
                    child: Center(
                      child: Container(
                        width: 36,
                        height: 36,
                        decoration: BoxDecoration(
                          color: Color(c),
                          shape: BoxShape.circle,
                          border: c == _color
                              ? Border.all(color: cs.onSurface, width: 3)
                              : null,
                        ),
                      ),
                    ),
                  ),
                ),
              ),
          ]),
          const SizedBox(height: 8),
          SwitchListTile(
            contentPadding: EdgeInsets.zero,
            title: const Text('在地图上显示'),
            value: _visible,
            onChanged: (v) => setState(() => _visible = v),
          ),
          const SizedBox(height: 8),
          Row(mainAxisAlignment: MainAxisAlignment.end, children: [
            TextButton(
                onPressed: () => _save(null), child: const Text('恢复原样')),
            const SizedBox(width: 8),
            FilledButton(
              onPressed: () => _save({
                // 名字没改就不存，他以后自己换了昵称这边才会跟着变。
                if (_name.text.trim() != widget.peer.name)
                  'name': _name.text.trim(),
                'color': _color,
                'visible': _visible,
              }),
              child: const Text('保存'),
            ),
          ]),
        ],
      ),
    );
  }
}
