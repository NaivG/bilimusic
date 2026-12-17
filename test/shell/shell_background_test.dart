import 'dart:io';
import 'dart:typed_data';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:image/image.dart' as img;

import 'package:bilimusic/app/shells/app_shell.dart';
import 'package:bilimusic/features/settings/app_background_provider.dart';
import 'package:bilimusic/features/settings/logic/app_background_store.dart';
import 'package:bilimusic/shared/theme/theme_registry.dart';
import 'package:bilimusic/shared/ui/theme/bm_app_backdrop.dart';

Uint8List _png() {
  final image = img.Image(width: 6, height: 4);
  img.fill(image, color: img.ColorRgb8(200, 200, 200));
  return Uint8List.fromList(img.encodePng(image));
}

Widget _wrap(ProviderContainer container) {
  return UncontrolledProviderScope(
    container: container,
    child: MaterialApp(
      theme: ThemeRegistry.defaultTheme.light(),
      home: const AppBackgroundHost(child: SizedBox.expand()),
    ),
  );
}

void main() {
  testWidgets('壳层背景走应用背景层：默认主题底色，不依赖流体背景设置', (tester) async {
    final container = ProviderContainer();
    addTearDown(container.dispose);

    await tester.pumpWidget(_wrap(container));
    await tester.pump();

    expect(find.byType(BmAppBackdrop), findsOneWidget);
    expect(find.byKey(BmAppBackdrop.imageKey), findsNothing);
    expect(find.byKey(BmAppBackdrop.scrimKey), findsNothing);
    expect(tester.takeException(), isNull);
  });

  testWidgets('保存的应用背景在壳层背景里铺开并叠遮罩', (tester) async {
    final root = (await tester.runAsync(
      () => Directory.systemTemp.createTemp('bilimusic-shell-bg-'),
    ))!;
    addTearDown(() async {
      if (await root.exists()) await root.delete(recursive: true);
    });
    final store = AppBackgroundStore(directory: root.path);
    await tester.runAsync(() => store.save(_png()));
    final container = ProviderContainer(
      overrides: [appBackgroundStoreProvider.overrideWithValue(store)],
    );
    addTearDown(container.dispose);
    await tester.runAsync(
      () => container.read(appBackgroundProvider.notifier).initialize(),
    );

    await tester.pumpWidget(_wrap(container));
    await tester.pump();

    expect(find.byType(BmAppBackdrop), findsOneWidget);
    expect(find.byKey(BmAppBackdrop.imageKey), findsOneWidget);
    expect(find.byKey(BmAppBackdrop.scrimKey), findsOneWidget);
    expect(tester.takeException(), isNull);
  });
}
