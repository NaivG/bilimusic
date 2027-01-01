import 'package:bilimusic/domain/detail_background_style.dart';
import 'package:bilimusic/shared/ui/stage/bm_stage_backdrop.dart';
import 'package:bilimusic/shared/ui/stage/bm_stage_fluid.dart';
import 'package:bilimusic/shared/ui/tokens/bm_colors.dart';
import 'package:bilimusic/shared/ui/tokens/bm_tokens.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

/// BmStageBackdrop：纯黑底座、三档详情页背景样式（纯色 / 高斯模糊 / 动态流体）
/// 与切歌颜色过渡。
void main() {
  const blue = Color(0xFF3B6EA5);
  const red = Color(0xFFB53B4A);
  const solidKey = ValueKey<String>('bm-stage-solid');
  const fluidKey = ValueKey<String>('bm-stage-fluid');

  Future<void> pumpBackdrop(
    WidgetTester tester, {
    Color? color = blue,
    DetailBackgroundStyle style = DetailBackgroundStyle.blur,
    bool reduceMotion = false,
    String coverUrl = '',
  }) async {
    await tester.pumpWidget(
      MaterialApp(
        home: MediaQuery(
          data: MediaQueryData(disableAnimations: reduceMotion),
          child: Scaffold(
            body: BmStageBackdrop(
              coverUrl: coverUrl,
              dominantColor: color,
              style: style,
            ),
          ),
        ),
      ),
    );
  }

  /// 色雾层（与渐隐层的 CustomPaint 区分开）。
  CustomPaint fluidLayer(WidgetTester tester) {
    return tester.widget<CustomPaint>(find.byKey(fluidKey));
  }

  /// 纯色层当前渲染出来的颜色（动画中间态也能读到）。
  Color? solidColor(WidgetTester tester) {
    final box = tester.widget<DecoratedBox>(
      find
          .descendant(
            of: find.byKey(solidKey),
            matching: find.byType(DecoratedBox),
          )
          .first,
    );
    return (box.decoration as BoxDecoration).color;
  }

  /// 纯色层这帧的目标颜色（AnimatedContainer 的 color 参数折进 decoration）。
  Color? targetSolidColor(WidgetTester tester) {
    final container = tester.widget<AnimatedContainer>(find.byKey(solidKey));
    return (container.decoration as BoxDecoration?)?.color;
  }

  testWidgets('底座是不透明纯黑', (tester) async {
    await pumpBackdrop(tester, style: DetailBackgroundStyle.fluid);

    final base = tester.widget<ColoredBox>(
      find.byKey(const ValueKey<String>('bm-stage-base')),
    );
    expect(base.color, Colors.black);
    expect(base.color.a, 1.0);
  });

  testWidgets('纯色样式铺封面主色纯色层，不画封面虚化 / 流体层', (tester) async {
    await pumpBackdrop(
      tester,
      style: DetailBackgroundStyle.solid,
      coverUrl: 'https://example.com/a.jpg',
    );

    expect(find.byKey(solidKey), findsOneWidget);
    expect(solidColor(tester), isNot(Colors.black));
    expect(find.byKey(fluidKey), findsNothing);
    expect(find.byType(BmStageFluid), findsNothing);
    expect(
      find.descendant(
        of: find.byType(BmStageBackdrop),
        matching: find.byType(ImageFiltered),
      ),
      findsNothing,
    );
    expect(
      find.byKey(const ValueKey<String>('bm-stage-cover-blur')),
      findsNothing,
    );
  });

  testWidgets('高斯模糊样式有封面时走预烘焙渐进模糊，不再走整层高斯', (tester) async {
    final ready = await tester.runAsync(precacheStageCoverBlur);
    expect(ready, isTrue);

    await pumpBackdrop(
      tester,
      style: DetailBackgroundStyle.blur,
      coverUrl: 'https://example.com/a.jpg',
    );

    expect(
      find.byKey(const ValueKey<String>('bm-stage-cover-blur')),
      findsOneWidget,
    );
    expect(find.byType(BmStageFluid), findsNothing);
    expect(BmTokens.stageCoverBlurSigma, 64);
    expect(
      find.descendant(
        of: find.byType(BmStageBackdrop),
        matching: find.byType(ImageFiltered),
      ),
      findsNothing,
    );
  });

  testWidgets('动态流体样式有封面时挂 BmStageFluid 着色器层', (tester) async {
    final ready = await tester.runAsync(precacheStageFluidShader);
    expect(ready, isTrue);

    await pumpBackdrop(
      tester,
      style: DetailBackgroundStyle.fluid,
      coverUrl: 'https://example.com/a.jpg',
    );

    expect(find.byType(BmStageFluid), findsOneWidget);
    expect(
      find.byKey(const ValueKey<String>('bm-stage-cover-blur')),
      findsNothing,
    );
    expect(
      find.descendant(
        of: find.byType(BmStageBackdrop),
        matching: find.byType(ImageFiltered),
      ),
      findsNothing,
    );
  });

  testWidgets('有封面时封面层按 token 不透明度叠加', (tester) async {
    await pumpBackdrop(
      tester,
      style: DetailBackgroundStyle.fluid,
      coverUrl: 'https://example.com/a.jpg',
    );

    final opacity = tester.widget<Opacity>(
      find
          .descendant(
            of: find.byType(BmStageBackdrop),
            matching: find.byType(Opacity),
          )
          .first,
    );
    expect(opacity.opacity, closeTo(BmAlpha.stageCover, 1e-6));
  });

  testWidgets('没有封面时 blur / fluid 都走色雾层，不套封面虚化 / 流体层', (tester) async {
    for (final style in <DetailBackgroundStyle>[
      DetailBackgroundStyle.blur,
      DetailBackgroundStyle.fluid,
    ]) {
      await pumpBackdrop(tester, style: style);

      expect(find.byKey(fluidKey), findsOneWidget);
      expect(find.byType(BmStageFluid), findsNothing);
      expect(
        find.byKey(const ValueKey<String>('bm-stage-cover-blur')),
        findsNothing,
      );
    }
  });

  testWidgets('主色压到 Stage 暗色区间，色相保持不变', (tester) async {
    await pumpBackdrop(tester, style: DetailBackgroundStyle.solid);
    await tester.pumpAndSettle();

    final solid = HSLColor.fromColor(solidColor(tester)!);
    final source = HSLColor.fromColor(blue);
    expect(solid.hue, closeTo(source.hue, 0.5));
    expect(solid.lightness, closeTo(0.40, 0.001));
    expect(solid.lightness, lessThan(source.lightness));
  });

  testWidgets('没有主色时纯色层保持纯黑', (tester) async {
    await pumpBackdrop(tester, style: DetailBackgroundStyle.solid, color: null);

    expect(find.byKey(solidKey), findsOneWidget);
    expect(solidColor(tester), Colors.black);
  });

  testWidgets('静态层各自包 RepaintBoundary，位置 tick 不重绘背景', (tester) async {
    await pumpBackdrop(tester, style: DetailBackgroundStyle.fluid);
    expect(
      find.descendant(
        of: find.byType(BmStageBackdrop),
        matching: find.byType(RepaintBoundary),
      ),
      findsNWidgets(2),
    );

    await pumpBackdrop(tester, style: DetailBackgroundStyle.solid);
    expect(
      find.descendant(
        of: find.byType(BmStageBackdrop),
        matching: find.byType(RepaintBoundary),
      ),
      findsOneWidget,
    );
  });

  testWidgets('纯色样式切歌会做颜色过渡', (tester) async {
    await pumpBackdrop(tester, style: DetailBackgroundStyle.solid);
    await tester.pumpAndSettle();
    final before = solidColor(tester);

    await pumpBackdrop(tester, style: DetailBackgroundStyle.solid, color: red);
    final target = targetSolidColor(tester);

    await tester.pump(const Duration(milliseconds: 120));
    final mid = solidColor(tester);
    expect(mid, isNot(before));
    expect(mid, isNot(target));

    await tester.pumpAndSettle();
    expect(solidColor(tester), target);
  });

  testWidgets('reduce motion 下纯色切歌直接落到目标色', (tester) async {
    await pumpBackdrop(
      tester,
      style: DetailBackgroundStyle.solid,
      reduceMotion: true,
    );
    await tester.pumpAndSettle();

    await pumpBackdrop(
      tester,
      style: DetailBackgroundStyle.solid,
      color: red,
      reduceMotion: true,
    );
    final target = targetSolidColor(tester);
    await tester.pump();

    expect(solidColor(tester), target);
    expect(tester.binding.transientCallbackCount, 0);
  });

  testWidgets('切歌时色雾层色彩过渡会重绘', (tester) async {
    await pumpBackdrop(tester, style: DetailBackgroundStyle.fluid);
    final before = fluidLayer(tester).painter;

    await pumpBackdrop(tester, style: DetailBackgroundStyle.fluid, color: red);
    await tester.pump(const Duration(milliseconds: 120));

    expect(identical(before, fluidLayer(tester).painter), isFalse);
    await tester.pumpAndSettle();
  });

  testWidgets('reduce motion 下切歌色雾层直接落到目标色', (tester) async {
    await pumpBackdrop(
      tester,
      style: DetailBackgroundStyle.fluid,
      reduceMotion: true,
    );
    final before = fluidLayer(tester).painter;

    await pumpBackdrop(
      tester,
      style: DetailBackgroundStyle.fluid,
      color: red,
      reduceMotion: true,
    );
    expect(tester.binding.transientCallbackCount, 0);
    expect(identical(before, fluidLayer(tester).painter), isFalse);
  });
}
