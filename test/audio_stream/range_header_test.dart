import 'package:flutter_test/flutter_test.dart';

import 'package:bilimusic/core/audio/stream/range_header.dart';

void main() {
  group('ByteRangeParser', () {
    test('没有 Range 头返回 null', () {
      expect(ByteRangeParser.parse(null, total: 100), isNull);
      expect(ByteRangeParser.parse('   ', total: 100), isNull);
    });

    test('bytes=a-b 闭区间', () {
      final range = ByteRangeParser.parse('bytes=10-19', total: 100);
      expect(range, isNotNull);
      expect(range!.start, 10);
      expect(range.end, 19);
      expect(range.length, 10);
    });

    test('bytes=a- 到文件末尾', () {
      final range = ByteRangeParser.parse('bytes=90-', total: 100);
      expect(range!.start, 90);
      expect(range.end, 99);
    });

    test('bytes=-n 后缀范围', () {
      final range = ByteRangeParser.parse('bytes=-10', total: 100);
      expect(range!.start, 90);
      expect(range.end, 99);
      expect(range.length, 10);
    });

    test('后缀大于总长时从 0 开始', () {
      final range = ByteRangeParser.parse('bytes=-1000', total: 100);
      expect(range!.start, 0);
      expect(range.end, 99);
    });

    test('结束位置越界时裁到 total-1', () {
      final range = ByteRangeParser.parse('bytes=90-999', total: 100);
      expect(range!.start, 90);
      expect(range.end, 99);
    });

    test('起点等于总长不可满足', () {
      expect(
        () => ByteRangeParser.parse('bytes=100-', total: 100),
        throwsA(
          isA<ByteRangeException>().having(
            (e) => e.problem,
            'problem',
            ByteRangeProblem.unsatisfiable,
          ),
        ),
      );
    });

    test('零长度后缀不可满足', () {
      expect(
        () => ByteRangeParser.parse('bytes=-0', total: 100),
        throwsA(
          isA<ByteRangeException>().having(
            (e) => e.problem,
            'problem',
            ByteRangeProblem.unsatisfiable,
          ),
        ),
      );
    });

    test('多段 Range 不支持', () {
      expect(
        () => ByteRangeParser.parse('bytes=0-1,4-5', total: 100),
        throwsA(
          isA<ByteRangeException>().having(
            (e) => e.problem,
            'problem',
            ByteRangeProblem.multipleRanges,
          ),
        ),
      );
    });

    test('非 bytes 单位不支持', () {
      expect(
        () => ByteRangeParser.parse('items=0-1', total: 100),
        throwsA(
          isA<ByteRangeException>().having(
            (e) => e.problem,
            'problem',
            ByteRangeProblem.unsupportedUnit,
          ),
        ),
      );
    });

    test('非法语法', () {
      for (final header in <String>[
        'bytes=',
        'bytes=-',
        'bytes=abc-def',
        'bytes=8-4',
        'bytes=1-2-3',
        '0-1',
      ]) {
        expect(
          () => ByteRangeParser.parse(header, total: 100),
          throwsA(isA<ByteRangeException>()),
          reason: header,
        );
      }
    });
  });
}
