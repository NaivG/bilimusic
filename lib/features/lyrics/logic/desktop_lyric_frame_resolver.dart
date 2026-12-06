import 'package:desktop_lyrics/desktop_lyrics.dart';
import 'package:flutter_lyric/flutter_lyric.dart';

/// 把「播放位置 + 已解析歌词文档」换算成桌面歌词的一帧。
class DesktopLyricFrameResolver {
  const DesktopLyricFrameResolver._();

  /// 当前播放位置对应的一帧；返回 null 表示没有可显示的主歌词。
  static DesktopLyricsFrame? resolve({
    required LyricDocument document,
    required Duration position,
  }) {
    final lines = document.lines;
    if (lines.isEmpty) return null;

    final effective = position + document.offset;
    final index = _activeLineIndex(lines, effective);
    if (index == null) return null;

    final line = lines[index];
    final text = line.text;
    if (text.trim().isEmpty) return null;

    final lineEnd = _lineEnd(lines, index, line);
    final lineProgress = _fraction(effective, line.start, lineEnd);

    final words = line.words;
    final tokens = <DesktopLyricsToken>[];
    if (words != null && words.isNotEmpty && _wordsCoverLine(words, text)) {
      for (var i = 0; i < words.length; i++) {
        final word = words[i];
        final end =
            word.end ?? (i + 1 < words.length ? words[i + 1].start : lineEnd);
        tokens.add(
          DesktopLyricsToken(
            text: word.text,
            progress: _fraction(effective, word.start, end),
          ),
        );
      }
    }

    return DesktopLyricsFrame.tokenized(
      tokens: tokens,
      translation: line.translation,
      lineProgress: lineProgress,
      resolvedLine: text,
    );
  }

  /// 最后一个 `start <= position` 的行；二分查找与 `LyricController` 保持
  /// 一致（重复时间戳取最后一条）。
  static int? _activeLineIndex(List<LyricLine> lines, Duration position) {
    var low = 0;
    var high = lines.length;
    while (low < high) {
      final mid = low + ((high - low) >> 1);
      if (lines[mid].start <= position) {
        low = mid + 1;
      } else {
        high = mid;
      }
    }
    return low == 0 ? null : low - 1;
  }

  static Duration _lineEnd(List<LyricLine> lines, int index, LyricLine line) {
    final end = line.end;
    if (end != null && end > line.start) return end;
    if (index + 1 < lines.length) {
      final next = lines[index + 1].start;
      if (next > line.start) return next;
    }
    return line.start + const Duration(seconds: 8);
  }

  /// 逐字时间只有在覆盖完整行文本时才可信；普通 LRC 的合成 word
  /// 只覆盖整行，交给行级进度即可。
  static bool _wordsCoverLine(List<LyricWord> words, String text) {
    final buffer = StringBuffer();
    for (final word in words) {
      buffer.write(word.text);
    }
    return buffer.toString() == text;
  }

  static double _fraction(Duration position, Duration start, Duration end) {
    final total = (end - start).inMicroseconds;
    if (total <= 0) return position >= start ? 1.0 : 0.0;
    final elapsed = (position - start).inMicroseconds;
    if (elapsed <= 0) return 0.0;
    if (elapsed >= total) return 1.0;
    return elapsed / total;
  }
}
