import 'dart:convert';

/// 手账一行里存了什么：照片栏（换行分隔）和正文（富文本 JSON），两处都可能放图。
/// 纯函数，界面、上传、清理、搜索共用同一套认法。

/// 图片已经在网上（公开图床、自建图床，或只有自己能看的私有仓）。其余都是本机文件。
bool isRemoteImage(String src) =>
    src.startsWith('http://') ||
    src.startsWith('https://') ||
    src.startsWith('gh-private://');

/// 照片栏里的图。
List<String> photoStrip(String mediaPaths) => [
      for (final p in mediaPaths.split('\n'))
        if (p.trim().isNotEmpty) p.trim(),
    ];

/// 正文里插的图，按出现顺序。
List<String> bodyImages(String richContent) => [
      if (richContent.contains('"image"'))
        for (final op in _ops(richContent) ?? const [])
          if (_image(op) case final src?) src,
    ];

/// 一篇手账用到的全部图片，照片栏在前，不重复。
List<String> journalImages(String mediaPaths, String richContent) =>
    {...photoStrip(mediaPaths), ...bodyImages(richContent)}.toList();

/// 把两处的图片地址按 [swap] 换掉（返回 null 表示不动）。没有变化返回 null。
({String mediaPaths, String richContent})? swapImages(
  String mediaPaths,
  String richContent,
  String? Function(String src) swap,
) {
  final strip = photoStrip(mediaPaths);
  final newStrip = [for (final s in strip) swap(s) ?? s];
  final ops = _ops(richContent);
  var bodyChanged = false;
  for (final op in ops ?? const []) {
    final to = switch (_image(op)) { final src? => swap(src), _ => null };
    if (to == null) continue;
    ((op as Map)['insert'] as Map)['image'] = to;
    bodyChanged = true;
  }
  final stripChanged = [
    for (var i = 0; i < strip.length; i++) strip[i] != newStrip[i]
  ].contains(true);
  if (!stripChanged && !bodyChanged) return null;
  return (
    mediaPaths: stripChanged ? newStrip.join('\n') : mediaPaths,
    richContent: bodyChanged ? jsonEncode(ops) : richContent,
  );
}

/// 正文的纯文字，用于列表预览、朗读和搜索；插图的位置写成 [image]。
String quillToPreview(String deltaJson, {String image = '[图片]'}) {
  if (deltaJson.isEmpty) return '';
  final ops = _ops(deltaJson);
  if (ops == null) return deltaJson;
  return [
    for (final op in ops)
      if (op is Map && op['insert'] is String)
        op['insert'] as String
      else if (_image(op) != null)
        image,
  ].join().trim();
}

/// 列表里标题底下的摘要，换行压成空格。没写标题的手账，标题就是正文第一行：
/// 从第二行摘起，同一句话不写两遍。
String previewUnder(String title, String richContent) {
  final text = quillToPreview(richContent);
  final lines = text.split('\n');
  return (lines.first.trim() == title ? lines.skip(1).join(' ') : text)
      .replaceAll(RegExp(r'\s+'), ' ')
      .trim();
}

/// 标题或正文里包含全部关键词（空格隔开，不分大小写）。
bool journalMatches(String title, String richContent, String query) {
  final text = '$title\n${quillToPreview(richContent, image: '')}'.toLowerCase();
  return query
      .toLowerCase()
      .split(RegExp(r'\s+'))
      .every((word) => text.contains(word));
}

List<Object?>? _ops(String deltaJson) {
  if (deltaJson.isEmpty) return null;
  try {
    return jsonDecode(deltaJson) as List;
  } catch (_) {
    return null;
  }
}

String? _image(Object? op) => switch (op) {
      {'insert': {'image': final String src}} when src.isNotEmpty => src,
      _ => null,
    };
