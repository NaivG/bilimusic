import 'package:flutter_lyric/flutter_lyric.dart';
import 'package:flutter_test/flutter_test.dart';

import 'package:bilimusic/domain/artist.dart' as domain;
import 'package:bilimusic/domain/music.dart';
import 'package:bilimusic/features/lyrics/logic/super_lyric_document.dart';

void main() {
  group('SuperLyricDocumentBuilder', () {
    test('maps track metadata, lines, words and translation', () {
      final music = _music();
      final document = LyricDocument(
        lines: [
          LyricLine(
            start: const Duration(seconds: 1),
            end: const Duration(seconds: 4),
            text: 'Hello 世界',
            translation: '你好世界',
            words: const [
              LyricWord(
                text: 'Hello ',
                start: Duration(seconds: 1),
                end: Duration(milliseconds: 2500),
              ),
              LyricWord(
                text: '世',
                start: Duration(milliseconds: 2500),
                end: Duration(seconds: 3),
              ),
              LyricWord(
                text: '界',
                start: Duration(seconds: 3),
                end: Duration(seconds: 4),
              ),
            ],
          ),
          LyricLine(
            start: const Duration(seconds: 5),
            end: const Duration(seconds: 9),
            text: '下一句',
          ),
        ],
      );

      final payload = SuperLyricDocumentBuilder.build(
        music: music,
        document: document,
      );

      expect(payload, isNotNull);
      expect(payload!['id'], 'BV1xx:123');
      expect(payload['title'], '晴天');
      expect(payload['artist'], '周杰伦');
      expect(payload['album'], '叶惠美');
      expect(payload['durationMs'], 269000);

      final lines = payload['lines']! as List<Map<String, Object?>>;
      expect(lines, hasLength(2));
      expect(lines[0]['text'], 'Hello 世界');
      expect(lines[0]['startMs'], 1000);
      expect(lines[0]['endMs'], 4000);
      expect(lines[0]['translation'], '你好世界');
      expect(lines[0]['words'], [
        {'text': 'Hello ', 'startMs': 1000, 'endMs': 2500},
        {'text': '世', 'startMs': 2500, 'endMs': 3000},
        {'text': '界', 'startMs': 3000, 'endMs': 4000},
      ]);
      expect(lines[1]['text'], '下一句');
      expect(lines[1]['startMs'], 5000);
      expect(lines[1]['endMs'], 9000);
      expect(lines[1].containsKey('translation'), isFalse);
      expect(lines[1].containsKey('words'), isFalse);
    });

    test('converts lyric timeline to player time with document offset', () {
      final document = LyricDocument(
        offset: const Duration(milliseconds: 500),
        lines: [
          LyricLine(
            start: const Duration(milliseconds: 300),
            end: const Duration(milliseconds: 2300),
            text: 'early',
            words: const [
              LyricWord(
                text: 'early',
                start: Duration(milliseconds: 300),
                end: Duration(milliseconds: 1300),
              ),
            ],
          ),
          LyricLine(
            start: const Duration(seconds: 5),
            end: const Duration(seconds: 6),
            text: 'later',
          ),
        ],
      );

      final payload = SuperLyricDocumentBuilder.build(
        music: _music(),
        document: document,
      )!;
      final lines = payload['lines']! as List<Map<String, Object?>>;

      expect(lines[0]['startMs'], 0);
      expect(lines[0]['endMs'], 1800);
      expect(lines[0]['words'], [
        {'text': 'early', 'startMs': 0, 'endMs': 800},
      ]);
      expect(lines[1]['startMs'], 4500);
      expect(lines[1]['endMs'], 5500);
    });

    test('derives missing line end and drops bad line end', () {
      final document = LyricDocument(
        lines: [
          LyricLine(start: Duration.zero, text: 'a'),
          LyricLine(
            start: const Duration(seconds: 3),
            end: const Duration(seconds: 2),
            text: 'b',
          ),
          LyricLine(start: const Duration(seconds: 6), text: 'c'),
        ],
      );

      final payload = SuperLyricDocumentBuilder.build(
        music: _music(),
        document: document,
      )!;
      final lines = payload['lines']! as List<Map<String, Object?>>;

      expect(lines[0]['endMs'], 3000);
      expect(lines[1]['endMs'], 6000);
      expect(lines[2]['endMs'], 14000);
    });

    test('omits words that do not cover the line text', () {
      final document = LyricDocument(
        lines: [
          LyricLine(
            start: Duration.zero,
            end: const Duration(seconds: 2),
            text: '完整一行',
            words: const [
              LyricWord(
                text: '完整',
                start: Duration.zero,
                end: Duration(seconds: 1),
              ),
            ],
          ),
        ],
      );

      final payload = SuperLyricDocumentBuilder.build(
        music: _music(),
        document: document,
      )!;
      final line = (payload['lines']! as List).single as Map<String, Object?>;

      expect(line.containsKey('words'), isFalse);
    });

    test('omits words with non-monotonic timing', () {
      final document = LyricDocument(
        lines: [
          LyricLine(
            start: Duration.zero,
            end: const Duration(seconds: 2),
            text: 'ab',
            words: const [
              LyricWord(
                text: 'a',
                start: Duration(seconds: 1),
                end: Duration(milliseconds: 1500),
              ),
              LyricWord(
                text: 'b',
                start: Duration(milliseconds: 500),
                end: Duration(seconds: 2),
              ),
            ],
          ),
        ],
      );

      final payload = SuperLyricDocumentBuilder.build(
        music: _music(),
        document: document,
      )!;
      final line = (payload['lines']! as List).single as Map<String, Object?>;

      expect(line.containsKey('words'), isFalse);
    });

    test('returns null for blank title or empty lines', () {
      final lyrics = LyricDocument(
        lines: [LyricLine(start: Duration.zero, text: 'line')],
      );
      final blankTitle = _music(title: '   ');

      expect(
        SuperLyricDocumentBuilder.build(music: blankTitle, document: lyrics),
        isNull,
      );
      expect(
        SuperLyricDocumentBuilder.build(
          music: _music(),
          document: LyricDocument(lines: const []),
        ),
        isNull,
      );
    });
  });
}

Music _music({String title = '晴天'}) => Music(
  id: 'BV1xx',
  cid: '123',
  title: title,
  artist: const domain.Artist(name: '周杰伦'),
  album: '叶惠美',
  coverUrl: '',
  audioUrl: '',
  duration: const Duration(minutes: 4, seconds: 29),
);
