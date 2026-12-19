import 'dart:math' as math;

import 'package:flutter_lyric/flutter_lyric.dart';

import 'package:bilimusic/domain/music.dart';
import 'package:bilimusic/features/lyrics/lyrics_service.dart';

/// 把 `flutter_lyric` 的文档转换成 SuperLyricApi 发布载荷（纯 Dart）。
///
/// SuperLyricApi 的帧模型要求：
/// - 行按 `start` 升序，时间非负；
/// - 行 `end` 不早于 `start`；
/// - 逐字数据按 `start` 升序。
///
/// SuperLyricApi 的时间轴直接用播放器时间，因此这里统一减去 `offset` 并钳到 0。
class SuperLyricDocumentBuilder {
  const SuperLyricDocumentBuilder._();

  /// 行 / 逐字时间缺失时的兜底时长，与歌词解析侧的普通 LRC 行上限一致。
  static const int defaultLineDurationMs = 8000;

  /// 构建发布载荷；标题空白或没有可发布的行时返回 null。
  static Map<String, Object?>? build({
    required Music music,
    required LyricDocument document,
  }) {
    if (music.title.trim().isEmpty) return null;
    final sourceLines = document.lines;
    if (sourceLines.isEmpty) return null;

    final id = LyricsService.songKeyOf(music);
    if (id.trim().isEmpty) return null;

    final offsetMs = document.offset.inMilliseconds;
    int toPlayerTimeMs(Duration time) {
      final shifted = time.inMilliseconds - offsetMs;
      return shifted < 0 ? 0 : shifted;
    }

    final starts = <int>[
      for (final line in sourceLines) toPlayerTimeMs(line.start),
    ];
    final lines = <Map<String, Object?>>[];
    for (var i = 0; i < sourceLines.length; i++) {
      final line = sourceLines[i];
      final start = starts[i];
      var end = start;
      if (line.end != null && line.end! > line.start) {
        end = math.max(start, toPlayerTimeMs(line.end!));
      } else if (i + 1 < starts.length && starts[i + 1] > start) {
        end = starts[i + 1];
      } else {
        end = start + defaultLineDurationMs;
      }
      if (end < start) end = start;

      final translation = line.translation;
      final words = _buildWords(line, offsetMs, end);
      lines.add(<String, Object?>{
        'text': line.text,
        'startMs': start,
        'endMs': end,
        if (translation != null && translation.isNotEmpty)
          'translation': translation,
        'words': ?words,
      });
    }

    return <String, Object?>{
      'id': id,
      'title': music.title,
      'artist': music.artist.displayName,
      'album': music.album,
      'durationMs': math.max(0, music.duration?.inMilliseconds ?? 0),
      'lines': lines,
    };
  }

  /// 逐字只保留覆盖整行文本、且时间单调的数据；普通 LRC 的合成整行
  /// word 不覆盖切分结果或时间不可信时直接省略，交给接收端按行处理。
  static List<Map<String, Object?>>? _buildWords(
    LyricLine line,
    int offsetMs,
    int lineEndMs,
  ) {
    final words = line.words;
    if (words == null || words.isEmpty) return null;

    final buffer = StringBuffer();
    for (final word in words) {
      buffer.write(word.text);
    }
    if (buffer.toString() != line.text) return null;

    int toPlayerTimeMs(Duration time) {
      final shifted = time.inMilliseconds - offsetMs;
      return shifted < 0 ? 0 : shifted;
    }

    final starts = <int>[];
    for (final word in words) {
      final start = toPlayerTimeMs(word.start);
      if (starts.isNotEmpty && start < starts.last) return null;
      starts.add(start);
    }

    final result = <Map<String, Object?>>[];
    for (var i = 0; i < words.length; i++) {
      final word = words[i];
      final start = starts[i];
      var end = lineEndMs;
      if (word.end != null && word.end! >= word.start) {
        end = math.max(start, toPlayerTimeMs(word.end!));
      } else if (i + 1 < starts.length && starts[i + 1] > start) {
        end = starts[i + 1];
      }
      if (end < start) end = start;
      result.add(<String, Object?>{
        'text': word.text,
        'startMs': start,
        'endMs': end,
      });
    }
    return result;
  }
}
