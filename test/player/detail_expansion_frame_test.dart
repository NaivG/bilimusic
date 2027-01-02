import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import 'package:bilimusic/features/player/now_playing/detail_expansion_frame.dart';
import 'package:bilimusic/shared/theme/theme_registry.dart';

void main() {
  test('展开矩形的圆角从迷你胶囊收到 0', () {
    const from = Rect.fromLTWH(14, 700, 372, 52);
    const to = Rect.fromLTWH(0, 0, 400, 800);

    final start = detailExpansionRRect(from, to, 0);
    expect(start.outerRect, from);
    expect(start.tlRadiusX, 26);

    final mid = detailExpansionRRect(from, to, 0.5);
    expect(mid.outerRect, Rect.lerp(from, to, 0.5));
    expect(mid.tlRadiusX, closeTo(13, 0.001));

    final end = detailExpansionRRect(from, to, 1);
    expect(end.outerRect, to);
    expect(end.tlRadiusX, 0);
  });

  test('支持从自定义入口圆角展开（横屏底栏 info 卡片为 10）', () {
    const from = Rect.fromLTWH(24, 812, 300, 64);
    const to = Rect.fromLTWH(0, 0, 900, 500);

    final start = detailExpansionRRect(from, to, 0, fromRadius: 10);
    expect(start.outerRect, from);
    expect(start.tlRadiusX, 10);

    final mid = detailExpansionRRect(from, to, 0.5, fromRadius: 10);
    expect(mid.tlRadiusX, closeTo(5, 0.001));
  });

  testWidgets('DetailExpansionFrame 随进度展开且不抛异常', (tester) async {
    tester.view.devicePixelRatio = 1.0;
    tester.view.physicalSize = const Size(400, 800);
    addTearDown(tester.view.reset);

    final controller = AnimationController(vsync: const TestVSync(), value: 0);
    addTearDown(controller.dispose);
    const from = Rect.fromLTWH(14, 700, 372, 52);
    const to = Rect.fromLTWH(0, 0, 400, 800);

    await tester.pumpWidget(
      MaterialApp(
        theme: ThemeRegistry.defaultTheme.light(),
        home: Scaffold(
          body: SizedBox.expand(
            child: Stack(
              children: [
                DetailExpansionFrame(
                  progress: controller,
                  from: from,
                  to: to,
                  blur: true,
                ),
              ],
            ),
          ),
        ),
      ),
    );
    await tester.pump();
    expect(tester.takeException(), isNull);

    controller.value = 0.5;
    await tester.pump();
    expect(tester.takeException(), isNull);

    controller.value = 1;
    await tester.pump();
    expect(tester.takeException(), isNull);
  });
}
