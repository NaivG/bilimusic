import 'package:flutter_lyric/flutter_lyric.dart';
import 'package:flutter_test/flutter_test.dart';

import 'package:bilimusic/features/lyrics/logic/desktop_lyric_frame_resolver.dart';

void main() {
  group('DesktopLyricFrameResolver', () {
    test('returns null before the first line', () {
      final document = LyricDocument(
        lines: [
          LyricLine(
            start: const Duration(seconds: 5),
            end: const Duration(seconds: 7),
            text: 'later',
          ),
        ],
      );

      expect(
        DesktopLyricFrameResolver.resolve(
          document: document,
          position: const Duration(seconds: 1),
        ),
        isNull,
      );
    });

    test('computes line progress from line timestamps', () {
      final document = LyricDocument(
        lines: [
          LyricLine(
            start: Duration.zero,
            end: const Duration(seconds: 2),
            text: 'first',
          ),
        ],
      );

      final frame = DesktopLyricFrameResolver.resolve(
        document: document,
        position: const Duration(seconds: 1),
      );

      expect(frame, isNotNull);
      expect(frame!.currentLine, 'first');
      expect(frame.lineProgress, closeTo(0.5, 1e-9));
      expect(frame.tokens, isEmpty);
    });

    test('maps word timings to per-token progress', () {
      final document = LyricDocument(
        lines: [
          LyricLine(
            start: Duration.zero,
            end: const Duration(seconds: 2),
            text: 'Hello 世界',
            words: const [
              LyricWord(
                text: 'Hello ',
                start: Duration.zero,
                end: Duration(milliseconds: 500),
              ),
              LyricWord(
                text: '世',
                start: Duration(milliseconds: 500),
                end: Duration(milliseconds: 1000),
              ),
              LyricWord(
                text: '界',
                start: Duration(milliseconds: 1000),
                end: Duration(milliseconds: 1500),
              ),
            ],
          ),
        ],
      );

      final frame = DesktopLyricFrameResolver.resolve(
        document: document,
        position: const Duration(milliseconds: 750),
      );

      expect(frame, isNotNull);
      expect(frame!.tokens.map((token) => token.text).join(), 'Hello 世界');
      expect(frame.tokens[0].progress, 1.0);
      expect(frame.tokens[1].progress, closeTo(0.5, 1e-9));
      expect(frame.tokens[2].progress, 0.0);
    });

    test('applies document offset', () {
      final document = LyricDocument(
        offset: const Duration(seconds: 1),
        lines: [
          LyricLine(
            start: const Duration(seconds: 2),
            end: const Duration(seconds: 3),
            text: 'offset line',
          ),
        ],
      );

      // effective = 1.5s + 1s = 2.5s -> half of the line.
      final frame = DesktopLyricFrameResolver.resolve(
        document: document,
        position: const Duration(milliseconds: 1500),
      );

      expect(frame, isNotNull);
      expect(frame!.currentLine, 'offset line');
      expect(frame.lineProgress, closeTo(0.5, 1e-9));
    });

    test('falls back to line progress when words do not cover the line', () {
      final document = LyricDocument(
        lines: [
          LyricLine(
            start: Duration.zero,
            end: const Duration(seconds: 2),
            text: 'full line',
            words: const [
              LyricWord(
                text: 'full',
                start: Duration.zero,
                end: Duration(seconds: 2),
              ),
            ],
          ),
        ],
      );

      final frame = DesktopLyricFrameResolver.resolve(
        document: document,
        position: const Duration(seconds: 1),
      );

      expect(frame, isNotNull);
      expect(frame!.tokens, isEmpty);
      expect(frame.lineProgress, closeTo(0.5, 1e-9));
    });

    test('keeps the last line fully lit until the next line', () {
      final document = LyricDocument(
        lines: [
          LyricLine(
            start: Duration.zero,
            end: const Duration(seconds: 1),
            text: 'first',
          ),
          LyricLine(
            start: const Duration(seconds: 5),
            end: const Duration(seconds: 6),
            text: 'second',
          ),
        ],
      );

      final frame = DesktopLyricFrameResolver.resolve(
        document: document,
        position: const Duration(seconds: 3),
      );

      expect(frame, isNotNull);
      expect(frame!.currentLine, 'first');
      expect(frame.lineProgress, 1.0);
    });

    test('carries the translation line', () {
      final document = LyricDocument(
        lines: [
          LyricLine(
            start: Duration.zero,
            end: const Duration(seconds: 2),
            text: 'hello',
            translation: '你好',
          ),
        ],
      );

      final frame = DesktopLyricFrameResolver.resolve(
        document: document,
        position: const Duration(seconds: 1),
      );

      expect(frame, isNotNull);
      expect(frame!.translation, '你好');
    });

    test('hides empty lines', () {
      final document = LyricDocument(
        lines: [
          LyricLine(
            start: Duration.zero,
            end: const Duration(seconds: 2),
            text: '   ',
          ),
        ],
      );

      expect(
        DesktopLyricFrameResolver.resolve(
          document: document,
          position: const Duration(seconds: 1),
        ),
        isNull,
      );
    });
  });
}
