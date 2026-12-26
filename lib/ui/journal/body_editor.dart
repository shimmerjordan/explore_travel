import 'dart:convert';
import 'dart:math' as math;

import 'package:flutter/material.dart';
import 'package:flutter_quill/flutter_quill.dart' as q;
import 'package:image_picker/image_picker.dart';

import '../../core/journal_content.dart';
import '../../services/media/journal_media_store.dart';
import '../common/journal_image.dart';
import 'pick_photos.dart';

/// 正文存的是富文本 JSON。读不懂的按纯文字打开：当成空白页的话，一保存原文就没了。
q.QuillController bodyController(String json, {bool readOnly = false}) {
  var document = q.Document();
  if (json.isNotEmpty) {
    try {
      document = q.Document.fromJson(jsonDecode(json) as List);
    } catch (e) {
      debugPrint('[Journal] 正文不是富文本：$e');
      final text = quillToPreview(json);
      if (text.isNotEmpty) document.insert(0, text);
    }
  }
  return q.QuillController(
    document: document,
    selection: const TextSelection.collapsed(offset: 0),
    readOnly: readOnly,
  );
}

/// [bodyController] 的反向。什么都没写就存空串。
String bodyJson(q.QuillController controller) {
  final delta = controller.document.toDelta();
  return delta.length == 1 && delta.first.data == '\n'
      ? ''
      : jsonEncode(delta.toJson());
}

/// 正文编辑区：自己不滚动，随内容长高，由外面整页（[scroll]）一起滚；打字打到屏幕外时，
/// 编辑器靠它把光标滚回来。换 [controller] 要换 key。
class BodyEditor extends StatefulWidget {
  const BodyEditor(this.controller, {super.key, required this.scroll});

  final q.QuillController controller;
  final ScrollController scroll;

  @override
  State<BodyEditor> createState() => _BodyEditorState();
}

class _BodyEditorState extends State<BodyEditor> {
  final _focus = FocusNode();

  /// 只建一次。每次重建都给新焦点的话，定位一完成、照片一传好，正在打字的键盘就收走了。
  late final _editor = q.QuillEditor(
    controller: widget.controller,
    focusNode: _focus,
    scrollController: widget.scroll,
    config: const q.QuillEditorConfig(
      placeholder: '写点什么……文字和照片可以穿插',
      scrollable: false,
      minHeight: 200,
      padding: EdgeInsets.zero,
      embedBuilders: [_ImageEmbed()],
    ),
  );

  @override
  void dispose() {
    _focus.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => _editor;
}

/// 正文的格式按钮和插图按钮，一行，放不下时左右滑。
class BodyToolbar extends StatelessWidget {
  const BodyToolbar(this.controller, {super.key});

  final q.QuillController controller;

  Future<void> _insert(BuildContext context, ImageSource source) async {
    final photos = await pickPhotos(context, source);
    for (final picked in photos) {
      final path = await JournalMediaStore.persist(picked);
      if (!context.mounted) return;
      final at = controller.selection;
      final end = controller.document.length - 1;
      final start = at.isValid ? math.min(at.start, end) : end;
      controller
        ..skipRequestKeyboard = true
        ..replaceText(start, at.isValid ? math.min(at.end, end) - start : 0,
            q.BlockEmbed.image(path), null)
        ..moveCursorToPosition(start + 1);
    }
  }

  @override
  Widget build(BuildContext context) => Row(children: [
        Expanded(
          child: q.QuillSimpleToolbar(
            controller: controller,
            config: const q.QuillSimpleToolbarConfig(
              showFontFamily: false,
              showFontSize: false,
              showCodeBlock: false,
              showBackgroundColorButton: false,
              showSearchButton: false,
              showAlignmentButtons: false,
              showInlineCode: false,
              showDividers: false,
              showSubscript: false,
              showSuperscript: false,
              showClipboardCopy: false,
              showClipboardCut: false,
              showClipboardPaste: false,
              showLineHeightButton: false,
              showLink: false,
              multiRowsDisplay: false,
              color: Colors.transparent,
            ),
          ),
        ),
        PopupMenuButton<ImageSource>(
          tooltip: '在正文里插照片',
          icon: const Icon(Icons.add_photo_alternate_outlined),
          onSelected: (source) => _insert(context, source),
          itemBuilder: (_) => const [
            PopupMenuItem(value: ImageSource.camera, child: Text('拍照')),
            PopupMenuItem(value: ImageSource.gallery, child: Text('从相册选')),
          ],
        ),
      ]);
}

/// 正文里的图。`expanded => false` 让它走行内那条路：不这样，编辑器会因为拿到的不是可编辑的
/// 行而整个报错。同理这里绝不能抛异常，[JournalImage] 出什么问题都只显示占位。
class _ImageEmbed extends q.EmbedBuilder {
  const _ImageEmbed();

  @override
  String get key => q.BlockEmbed.imageType;

  @override
  bool get expanded => false;

  @override
  String toPlainText(q.Embed node) => '[图片]';

  @override
  Widget build(BuildContext context, q.EmbedContext embedContext) {
    final width = math.min(MediaQuery.sizeOf(context).width * 0.8, 560.0);
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 4),
      child: ConstrainedBox(
        constraints: BoxConstraints(maxWidth: width, maxHeight: 320),
        child: ClipRRect(
          borderRadius: BorderRadius.circular(8),
          child: JournalImage('${embedContext.node.value.data}',
              width: width, fit: BoxFit.contain),
        ),
      ),
    );
  }
}

/// 只读的正文。
class BodyReader extends StatefulWidget {
  /// 换了内容要换 key，这里只在创建时解析一次。
  const BodyReader(this.json, {super.key});

  final String json;

  @override
  State<BodyReader> createState() => _BodyReaderState();
}

class _BodyReaderState extends State<BodyReader> {
  late final _controller = bodyController(widget.json, readOnly: true);
  late final _view = q.QuillEditor.basic(
    controller: _controller,
    config: const q.QuillEditorConfig(
      scrollable: false,
      showCursor: false,
      padding: EdgeInsets.zero,
      embedBuilders: [_ImageEmbed()],
    ),
  );

  @override
  void dispose() {
    _view.focusNode.dispose();
    _view.scrollController.dispose();
    _controller.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => _view;
}
