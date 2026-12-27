import 'package:flutter/foundation.dart';

/// 一个第三方开源库及其附带的许可证文本。
@immutable
class OpenSourceLibrary {
  const OpenSourceLibrary({required this.name, required this.licenseText});

  /// 包名。
  final String name;

  /// 该库注册的全部许可证文本（多条条目按出现顺序合并）。
  final String licenseText;
}

/// 把 `LicenseRegistry` 的许可条目按库名合并、去重并按字典序排序。
///
/// [licenses] 由调用方传入（生产环境是 `LicenseRegistry.licenses`），
/// 方便测试注入固定的许可流。没有任何段落的条目会被忽略。
Future<List<OpenSourceLibrary>> collectOpenSourceLibraries({
  required Stream<LicenseEntry> licenses,
}) async {
  final grouped = <String, List<String>>{};
  await for (final entry in licenses) {
    final text = _formatEntry(entry);
    if (text.isEmpty) continue;
    for (final package in entry.packages) {
      final name = package.trim();
      if (name.isEmpty) continue;
      final texts = grouped.putIfAbsent(name, () => <String>[]);
      if (!texts.contains(text)) texts.add(text);
    }
  }
  final names = grouped.keys.toList()
    ..sort((a, b) => a.toLowerCase().compareTo(b.toLowerCase()));
  return <OpenSourceLibrary>[
    for (final name in names)
      OpenSourceLibrary(name: name, licenseText: grouped[name]!.join('\n\n')),
  ];
}

/// 保留段落的缩进与居中信息，拼回接近许可证原文的排版。
String _formatEntry(LicenseEntry entry) {
  final paragraphs = <String>[];
  for (final paragraph in entry.paragraphs) {
    final text = paragraph.text.trim();
    if (text.isEmpty) continue;
    if (paragraph.indent == LicenseParagraph.centeredIndent) {
      paragraphs.add(text);
    } else {
      paragraphs.add('${'  ' * paragraph.indent}$text');
    }
  }
  return paragraphs.join('\n\n');
}
