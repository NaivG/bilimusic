import 'dart:io';
import 'dart:typed_data';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:image/image.dart' as img;

import 'package:bilimusic/features/settings/app_background_provider.dart';
import 'package:bilimusic/features/settings/logic/app_background_store.dart';
import 'package:bilimusic/features/settings/ui/widgets/app_background_settings_section.dart';
import 'package:bilimusic/shared/theme/theme_registry.dart';

Uint8List _png({required img.Color color}) {
  final image = img.Image(width: 8, height: 6);
  img.fill(image, color: color);
  return Uint8List.fromList(img.encodePng(image));
}

Widget _wrap(ProviderContainer container) {
  return UncontrolledProviderScope(
    container: container,
    child: MaterialApp(
      theme: ThemeRegistry.defaultTheme.light(),
      home: const Scaffold(
        body: SingleChildScrollView(child: AppBackgroundSettingsSection()),
      ),
    ),
  );
}

void main() {
  testWidgets('未设置背景时显示跟随主题与选择入口', (tester) async {
    final container = ProviderContainer();
    addTearDown(container.dispose);

    await tester.pumpWidget(_wrap(container));
    await tester.pump();

    expect(find.text('背景'), findsOneWidget);
    expect(find.text('跟随主题'), findsOneWidget);
    expect(find.text('选择图片'), findsOneWidget);
    expect(find.byKey(AppBackgroundSettingsSection.pickKey), findsOneWidget);
    expect(find.byKey(AppBackgroundSettingsSection.clearKey), findsNothing);
    expect(find.text('移除背景'), findsNothing);
    expect(find.byKey(AppBackgroundSettingsSection.previewKey), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('已设置背景时显示亮度、遮罩与移除入口', (tester) async {
    final root = (await tester.runAsync(
      () => Directory.systemTemp.createTemp('bilimusic-background-card-'),
    ))!;
    addTearDown(() async {
      if (await root.exists()) await root.delete(recursive: true);
    });
    final store = AppBackgroundStore(directory: root.path);
    await tester.runAsync(
      () => store.save(_png(color: img.ColorRgb8(255, 255, 255))),
    );
    final container = ProviderContainer(
      overrides: [appBackgroundStoreProvider.overrideWithValue(store)],
    );
    addTearDown(container.dispose);
    await tester.runAsync(
      () => container.read(appBackgroundProvider.notifier).initialize(),
    );

    await tester.pumpWidget(_wrap(container));
    await tester.pump();

    expect(find.text('自定义背景'), findsOneWidget);
    expect(find.textContaining('平均亮度 100%（偏亮）'), findsOneWidget);
    // 浅色主题、纯白图：暗尾巴为 1，bias = 0 → 50%。
    expect(find.textContaining('自动遮罩 50%'), findsOneWidget);
    expect(find.text('更换图片'), findsOneWidget);
    expect(find.byKey(AppBackgroundSettingsSection.clearKey), findsOneWidget);
    expect(find.text('移除背景'), findsOneWidget);
    expect(find.byKey(AppBackgroundSettingsSection.previewKey), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('手机窄屏：预览与文案上下堆叠且不溢出', (tester) async {
    tester.view.devicePixelRatio = 1.0;
    tester.view.physicalSize = const Size(360, 640);
    addTearDown(tester.view.reset);
    final root = (await tester.runAsync(
      () => Directory.systemTemp.createTemp('bilimusic-background-narrow-'),
    ))!;
    addTearDown(() async {
      if (await root.exists()) await root.delete(recursive: true);
    });
    final store = AppBackgroundStore(directory: root.path);
    await tester.runAsync(
      () => store.save(_png(color: img.ColorRgb8(0, 0, 0))),
    );
    final container = ProviderContainer(
      overrides: [appBackgroundStoreProvider.overrideWithValue(store)],
    );
    addTearDown(container.dispose);
    await tester.runAsync(
      () => container.read(appBackgroundProvider.notifier).initialize(),
    );

    await tester.pumpWidget(_wrap(container));
    await tester.pump();

    expect(find.text('自定义背景'), findsOneWidget);
    expect(find.textContaining('平均亮度 0%（偏暗）'), findsOneWidget);
    // 浅色主题、纯黑图：暗尾巴为 0，bias = 1 → 90%。
    expect(find.textContaining('自动遮罩 90%'), findsOneWidget);
    expect(find.byKey(AppBackgroundSettingsSection.clearKey), findsOneWidget);
    expect(tester.takeException(), isNull);
  });
}
