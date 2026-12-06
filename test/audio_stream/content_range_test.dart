import 'package:flutter_test/flutter_test.dart';

import 'package:bilimusic/core/audio/stream/content_range.dart';

void main() {
  group('ContentRange', () {
    test('解析 206 的 bytes a-b/total', () {
      final range = ContentRange.parse('bytes 100-199/1000');

      expect(range, isNotNull);
      expect(range!.start, 100);
      expect(range.end, 199);
      expect(range.total, 1000);
    });

    test('解析 416 的 bytes */total', () {
      final range = ContentRange.parse('bytes */1000');

      expect(range, isNotNull);
      expect(range!.start, isNull);
      expect(range.end, isNull);
      expect(range.total, 1000);
    });

    test('total 为 * 时保留范围', () {
      final range = ContentRange.parse('bytes 0-9/*');

      expect(range!.start, 0);
      expect(range.end, 9);
      expect(range.total, isNull);
    });

    test('非法头返回 null', () {
      for (final header in <String>[
        '',
        'bytes 0-9',
        'items 0-9/10',
        'bytes abc-9/10',
        'bytes 9-1/10',
        'bytes 0-9/abc',
        'bytes 0-1-2/10',
        'bytes 0-9/10,',
      ]) {
        expect(ContentRange.parse(header), isNull, reason: header);
      }
      expect(ContentRange.parse(null), isNull);
    });
  });
}
