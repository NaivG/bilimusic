import 'dart:typed_data';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:image/image.dart' as img;

import 'package:bilimusic/features/settings/logic/app_background_store.dart';
import 'package:bilimusic/shared/theme/theme_registry.dart';
import 'package:bilimusic/shared/ui/theme/bm_app_backdrop.dart';

Uint8List _png() {
  final image = img.Image(width: 2, height: 2);
  img.fill(image, color: img.ColorRgb8(96, 96, 96));
  return Uint8List.fromList(img.encodePng(image));
}

AppBackgroundImage _background({
  double luminance = 0.5,
  double low = 0.2,
  double high = 0.8,
}) => AppBackgroundImage(
  bytes: _png(),
  width: 2,
  height: 2,
  luminance: luminance,
  lowLuminance: low,
  highLuminance: high,
);

Widget _wrap(Widget child, {Brightness brightness = Brightness.light}) =>
    MaterialApp(
      theme: brightness == Brightness.dark
          ? ThemeRegistry.defaultTheme.dark()
          : ThemeRegistry.defaultTheme.light(),
      home: Scaffold(body: child),
    );

void main() {
  test('遮罩：深色主题防亮图、浅色主题防暗图，上下限 50%-90%', () {
    expect(
      bmAppBackdropScrimAlpha(brightness: Brightness.dark, luminance: 0),
      0.5,
    );
    expect(
      bmAppBackdropScrimAlpha(brightness: Brightness.dark, luminance: 1),
      0.9,
    );
    expect(
      bmAppBackdropScrimAlpha(brightness: Brightness.light, luminance: 0),
      0.9,
    );
    expect(
      bmAppBackdropScrimAlpha(brightness: Brightness.light, luminance: 1),
      0.5,
    );
    // 越界亮度被夹回 0..1。
    expect(
      bmAppBackdropScrimAlpha(brightness: Brightness.dark, luminance: 2),
      0.9,
    );
    expect(
      bmAppBackdropScrimAlpha(brightness: Brightness.dark, luminance: -1),
      0.5,
    );
    // 深色主题下随亮度单调递增。
    var previous = -1.0;
    for (var value = 0.0; value <= 1.0; value += 0.1) {
      final alpha = bmAppBackdropScrimAlpha(
        brightness: Brightness.dark,
        luminance: value,
      );
      expect(alpha, greaterThanOrEqualTo(previous));
      expect(alpha, inInclusiveRange(0.5, 0.9));
      previous = alpha;
    }
  });

  testWidgets('有图时铺满图片并叠按亮尾巴推导的遮罩（深色主题）', (tester) async {
    await tester.pumpWidget(
      _wrap(const BmAppBackdrop(image: null), brightness: Brightness.dark),
    );
    await tester.pumpWidget(
      _wrap(
        BmAppBackdrop(image: _background(luminance: 0.8, low: 0.4, high: 0.95)),
        brightness: Brightness.dark,
      ),
    );

    expect(find.byKey(BmAppBackdrop.imageKey), findsOneWidget);
    final image = tester.widget<Image>(find.byKey(BmAppBackdrop.imageKey));
    expect(image.fit, BoxFit.cover);
    expect(image.image, isA<MemoryImage>());
    final scrim = tester.widget<ColoredBox>(find.byKey(BmAppBackdrop.scrimKey));
    expect(
      scrim.color.a,
      closeTo(
        bmAppBackdropScrimAlpha(brightness: Brightness.dark, luminance: 0.95),
        0.001,
      ),
    );
  });

  testWidgets('浅色主题改用暗尾巴计算遮罩', (tester) async {
    await tester.pumpWidget(
      _wrap(
        BmAppBackdrop(image: _background(luminance: 0.5, low: 0.2, high: 0.8)),
        brightness: Brightness.light,
      ),
    );

    final scrim = tester.widget<ColoredBox>(find.byKey(BmAppBackdrop.scrimKey));
    expect(
      scrim.color.a,
      closeTo(
        bmAppBackdropScrimAlpha(brightness: Brightness.light, luminance: 0.2),
        0.001,
      ),
    );
  });

  testWidgets('没有背景图时只铺主题底色，不出现图片与遮罩层', (tester) async {
    await tester.pumpWidget(_wrap(const BmAppBackdrop()));

    expect(find.byKey(BmAppBackdrop.imageKey), findsNothing);
    expect(find.byKey(BmAppBackdrop.scrimKey), findsNothing);
    final boxes = tester.widgetList<ColoredBox>(
      find.descendant(
        of: find.byType(BmAppBackdrop),
        matching: find.byType(ColoredBox),
      ),
    );
    expect(boxes, hasLength(1));
    expect(
      boxes.single.color,
      ThemeRegistry.defaultTheme.light().colorScheme.surface,
    );
  });
}
