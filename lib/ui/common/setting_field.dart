import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../app/providers.dart';
import '../../core/prefs.dart';

/// 一列输入框里，每个框四周留多少空。带说明的下面多留一点，不然说明和下一个框的名字
/// 挤在一起，分不清是谁的。
EdgeInsets fieldInsets({required bool helper}) =>
    EdgeInsets.fromLTRB(16, 6, 16, helper ? 14 : 6);

/// 一项文本设置：停手片刻、离开输入框、离开页面或切到别的应用时存一次；清空就是
/// 撤掉这一项，存下空串。
///
/// 不逐字存：存一次就要把整份设置写一遍盘，敲一串地址就是几十遍。
class SettingField extends ConsumerStatefulWidget {
  const SettingField(
    this.label,
    this.value,
    this.apply, {
    super.key,
    this.icon,
    this.hint,
    this.helper,
    this.secret = false,
    this.maxLines = 1,
    this.keyboardType,
    this.padding,
  });

  final String label;
  final String? value;

  /// 把打好的字放进设置里的哪一项。
  final AppSettings Function(AppSettings settings, String text) apply;
  final IconData? icon;

  /// 框里空着时的样例。
  final String? hint;

  /// 框下面的说明。
  final String? helper;

  /// 口令、密钥：默认遮住，点眼睛才看得见。
  final bool secret;
  final int maxLines;
  final TextInputType? keyboardType;

  /// 不给就是 [fieldInsets]。
  final EdgeInsets? padding;

  static const settle = Duration(milliseconds: 600);

  /// 把还没到点的都存掉。「测试连接」「立即同步」这类按钮要先叫一声：点按钮不会让
  /// 输入框失去焦点，不叫的话用的还是改之前的地址。
  static void commit() {
    for (final field in [..._SettingFieldState._waiting]) {
      field._flush();
    }
  }

  @override
  ConsumerState<SettingField> createState() => _SettingFieldState();
}

class _SettingFieldState extends ConsumerState<SettingField> {
  static final _waiting = <_SettingFieldState>{};

  // 离开页面后还要用它存最后一次，那时已经不能再问 ref 要了。
  late final SettingsNotifier _settings;
  late final _text = TextEditingController(text: widget.value);
  late final _focus = FocusNode()..addListener(_onFocus);
  late final AppLifecycleListener _lifecycle;
  late var _hidden = widget.secret;
  Timer? _pending;

  /// 输入法爱在词尾补一个空格，地址和口令多这一个就连不上了。
  String get _typed => _text.text.trim();

  @override
  void initState() {
    super.initState();
    _settings = ref.read(settingsProvider.notifier);
    _lifecycle = AppLifecycleListener(onInactive: _flush);
  }

  @override
  void didUpdateWidget(SettingField old) {
    super.didUpdateWidget(old);
    // 恢复备份等别处改了设置才跟着变；正在打的字不去动它。
    final value = widget.value ?? '';
    if (_pending == null && value != (old.value ?? '') && value != _typed) {
      _text.text = value;
    }
  }

  @override
  void dispose() {
    if (_pending != null) {
      _pending!.cancel();
      _waiting.remove(this);
      // 正在拆页面，这时改设置会让别的部件在拆的半路上重建。
      final apply = widget.apply, typed = _typed;
      scheduleMicrotask(() => _settings.update((s) => apply(s, typed)));
    }
    _lifecycle.dispose();
    _focus.dispose();
    _text.dispose();
    super.dispose();
  }

  void _onFocus() {
    if (!_focus.hasFocus) _flush();
  }

  void _changed(String _) {
    _pending?.cancel();
    _pending = Timer(SettingField.settle, _flush);
    _waiting.add(this);
  }

  void _flush() {
    if (_pending == null) return;
    _pending!.cancel();
    _pending = null;
    _waiting.remove(this);
    final typed = _typed;
    if (typed != (widget.value ?? '')) {
      _settings.update((s) => widget.apply(s, typed));
    }
  }

  @override
  Widget build(BuildContext context) => Padding(
        padding: widget.padding ?? fieldInsets(helper: widget.helper != null),
        child: TextField(
          controller: _text,
          focusNode: _focus,
          obscureText: _hidden,
          autocorrect: false,
          enableSuggestions: false,
          keyboardType: widget.keyboardType,
          maxLines: widget.secret ? 1 : widget.maxLines,
          decoration: InputDecoration(
            labelText: widget.label,
            hintText: widget.hint,
            helperText: widget.helper,
            helperMaxLines: 4,
            border: const OutlineInputBorder(),
            prefixIcon: widget.icon == null ? null : Icon(widget.icon),
            suffixIcon: widget.secret
                ? IconButton(
                    tooltip: _hidden ? '显示' : '遮住',
                    icon: Icon(_hidden
                        ? Icons.visibility_off_rounded
                        : Icons.visibility_rounded),
                    onPressed: () => setState(() => _hidden = !_hidden),
                  )
                : null,
          ),
          onChanged: _changed,
        ),
      );
}
