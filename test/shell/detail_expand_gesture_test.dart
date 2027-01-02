import 'package:flutter_test/flutter_test.dart';

import 'package:bilimusic/app/shells/logic/detail_expand_gesture.dart';

void main() {
  group('DetailExpandGesture', () {
    const gesture = DetailExpandGesture(extent: 300);

    test('向上拖动按位移线性跟手，向下拖动停在 0', () {
      expect(gesture.progressFor(0), 0);
      expect(gesture.progressFor(-150), closeTo(0.5, 0.0001));
      expect(gesture.progressFor(-300), 1);
      expect(gesture.progressFor(-900), 1);
      expect(gesture.progressFor(80), 0);
    });

    test('松手阈值：慢速看进度，快速甩手看方向', () {
      expect(gesture.shouldOpen(progress: 0.5, velocity: 0), isTrue);
      expect(gesture.shouldOpen(progress: 0.2, velocity: 0), isFalse);
      expect(
        gesture.shouldOpen(progress: 0.05, velocity: -900),
        isTrue,
        reason: '快速上滑直接展开',
      );
      expect(
        gesture.shouldOpen(progress: 0.9, velocity: 900),
        isFalse,
        reason: '快速下滑直接回弹',
      );
    });

    test('拖满距离随高度缩放并夹在合理区间', () {
      expect(DetailExpandGesture.forHeight(900).extent, closeTo(306, 0.01));
      expect(DetailExpandGesture.forHeight(400).extent, 220);
      expect(DetailExpandGesture.forHeight(2000).extent, 420);
    });
  });
}
