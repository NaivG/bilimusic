import 'package:flutter_test/flutter_test.dart';

import 'package:bilimusic/core/audio/stream/coverage.dart';

void main() {
  group('Coverage', () {
    test('块数与尾块长度按 total 截断', () {
      final coverage = Coverage(totalBytes: 10, chunkSize: 4);

      expect(coverage.chunkCount, 3);
      expect(coverage.chunkLength(0), 4);
      expect(coverage.chunkLength(1), 4);
      expect(coverage.chunkLength(2), 2);
      expect(coverage.isComplete, isFalse);
    });

    test('mark / clear / popCount / coveredBytes', () {
      final coverage = Coverage(totalBytes: 10, chunkSize: 4);

      expect(coverage.mark(0), isTrue);
      expect(coverage.mark(0), isFalse, reason: '重复置位不重复计数');
      expect(coverage.popCount(), 1);
      expect(coverage.coveredBytes, 4);

      expect(coverage.mark(2), isTrue);
      expect(coverage.popCount(), 2);
      expect(coverage.coveredBytes, 6, reason: '尾块只算实际 2 字节');

      expect(coverage.clear(0), isTrue);
      expect(coverage.popCount(), 1);
      expect(coverage.coveredBytes, 2);
      expect(coverage.clear(0), isFalse);
    });

    test('isComplete 需要所有块都置位', () {
      final coverage = Coverage(totalBytes: 10, chunkSize: 4);
      coverage.mark(0);
      coverage.mark(1);
      expect(coverage.isComplete, isFalse);
      coverage.mark(2);
      expect(coverage.isComplete, isTrue);
      expect(coverage.coveredBytes, 10);
    });

    test('firstGap 从 from 开始并在末尾绕回 0', () {
      final coverage = Coverage(totalBytes: 20, chunkSize: 4);
      for (final index in <int>[0, 2, 3, 4]) {
        coverage.mark(index);
      }

      expect(coverage.firstGap(0), 1);
      expect(coverage.firstGap(1), 1);
      expect(coverage.firstGap(2), 1, reason: '2/3/4 已覆盖，应绕回前面的洞');
      expect(coverage.firstGap(5), 1, reason: '超出块数按取模处理');
      expect(coverage.firstGap(-1), 1);
    });

    test('全部完成后 firstGap 返回 null', () {
      final coverage = Coverage(totalBytes: 8, chunkSize: 4);
      coverage.mark(0);
      coverage.mark(1);
      expect(coverage.firstGap(0), isNull);
    });

    test('越界索引', () {
      final coverage = Coverage(totalBytes: 10, chunkSize: 4);
      expect(coverage.isCovered(-1), isFalse);
      expect(coverage.isCovered(3), isFalse);
      expect(() => coverage.mark(3), throwsRangeError);
      expect(() => coverage.chunkLength(3), throwsRangeError);
    });

    test('total 变大时清掉少一截的旧尾块', () {
      final coverage = Coverage(totalBytes: 10, chunkSize: 4);
      coverage.mark(0);
      coverage.mark(1);
      coverage.mark(2);
      expect(coverage.isComplete, isTrue);

      coverage.reconcileTotal(12);

      expect(coverage.chunkCount, 3);
      expect(coverage.chunkLength(2), 4);
      expect(coverage.isCovered(0), isTrue);
      expect(coverage.isCovered(1), isTrue);
      expect(coverage.isCovered(2), isFalse, reason: '旧尾块只有 2 字节');
      expect(coverage.popCount(), 2);
      expect(coverage.coveredBytes, 8);
    });

    test('total 变小时保留仍是有效前缀的块', () {
      final coverage = Coverage(totalBytes: 12, chunkSize: 4);
      coverage.mark(0);
      coverage.mark(1);
      coverage.mark(2);

      coverage.reconcileTotal(10);

      expect(coverage.chunkCount, 3);
      expect(coverage.chunkLength(2), 2);
      expect(coverage.isCovered(2), isTrue, reason: '块 2 的前 2 字节仍然有效');
      expect(coverage.isComplete, isTrue);
      expect(coverage.coveredBytes, 10);

      coverage.reconcileTotal(8);
      expect(coverage.chunkCount, 2);
      expect(coverage.popCount(), 2);
      expect(coverage.isComplete, isTrue);
    });

    test('空文件语义', () {
      final coverage = Coverage(totalBytes: 0, chunkSize: 4);
      expect(coverage.chunkCount, 0);
      expect(coverage.isComplete, isTrue);
      expect(coverage.firstGap(0), isNull);
      expect(coverage.coveredBytes, 0);
    });
  });
}
