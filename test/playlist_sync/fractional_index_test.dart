import 'dart:math';

import 'package:flutter_test/flutter_test.dart';

import 'package:bilimusic/features/playlist_sync/crdt/fractional_index.dart';

void main() {
  group('FractionalIndex', () {
    test('空列表返回中间键，非法区间抛错', () {
      expect(FractionalIndex.between(null, null), 'V');
      expect(() => FractionalIndex.between('b', 'a'), throwsArgumentError);
      expect(() => FractionalIndex.between('a', 'a'), throwsArgumentError);
    });

    test('连续在尾部追加严格递增', () {
      var prev = FractionalIndex.between(null, null);
      for (var i = 0; i < 300; i++) {
        final next = FractionalIndex.between(prev, null);
        expect(prev.compareTo(next) < 0, isTrue, reason: '$prev < $next');
        prev = next;
      }
    });

    test('连续在头部插入严格递减', () {
      var next = FractionalIndex.between(null, null);
      for (var i = 0; i < 300; i++) {
        final prev = FractionalIndex.between(null, next);
        expect(prev.compareTo(next) < 0, isTrue, reason: '$prev < $next');
        next = prev;
      }
    });

    test('随机插入 600 次后 key 列表始终严格升序', () {
      final random = Random(20261227);
      final keys = <String>[FractionalIndex.between(null, null)];
      for (var i = 0; i < 600; i++) {
        final index = random.nextInt(keys.length + 1);
        final before = index == 0 ? null : keys[index - 1];
        final after = index == keys.length ? null : keys[index];
        final inserted = FractionalIndex.between(before, after);
        if (before != null) {
          expect(before.compareTo(inserted) < 0, isTrue);
        }
        if (after != null) {
          expect(inserted.compareTo(after) < 0, isTrue);
        }
        keys.insert(index, inserted);
      }
      for (var i = 1; i < keys.length; i++) {
        expect(
          keys[i - 1].compareTo(keys[i]) < 0,
          isTrue,
          reason: '${keys[i - 1]} < ${keys[i]}',
        );
      }
    });
  });
}
