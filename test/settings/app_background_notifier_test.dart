import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:image/image.dart' as img;

import 'package:bilimusic/features/settings/app_background_provider.dart';
import 'package:bilimusic/features/settings/logic/app_background_store.dart';

Uint8List _png({required img.Color color}) {
  final image = img.Image(width: 6, height: 4);
  img.fill(image, color: color);
  return Uint8List.fromList(img.encodePng(image));
}

void main() {
  late Directory root;
  late AppBackgroundStore store;

  setUp(() async {
    root = await Directory.systemTemp.createTemp('bilimusic-background-state-');
    store = AppBackgroundStore(directory: root.path);
  });

  tearDown(() async {
    if (await root.exists()) await root.delete(recursive: true);
  });

  test('initialize 加载已保存的背景（与启动路径一致）', () async {
    await store.save(_png(color: img.ColorRgb8(255, 255, 255)));

    final container = ProviderContainer(
      overrides: [appBackgroundStoreProvider.overrideWithValue(store)],
    );
    addTearDown(container.dispose);

    expect(container.read(appBackgroundProvider).hasBackground, isFalse);
    await container.read(appBackgroundProvider.notifier).initialize();

    final state = container.read(appBackgroundProvider);
    expect(state.hasBackground, isTrue);
    expect(state.image!.luminance, closeTo(1, 0.01));
    expect(state.picture, isNotNull);
    expect(state.busy, isFalse);
    expect(state.error, isNull);
  });

  test('setBackground 与 clear 发布新图片并删除文件', () async {
    final container = ProviderContainer(
      overrides: [appBackgroundStoreProvider.overrideWithValue(store)],
    );
    addTearDown(container.dispose);

    await container
        .read(appBackgroundProvider.notifier)
        .setBackground(_png(color: img.ColorRgb8(0, 0, 0)));

    var state = container.read(appBackgroundProvider);
    expect(state.hasBackground, isTrue);
    expect(state.image!.luminance, closeTo(0, 0.01));
    expect(state.error, isNull);
    expect(await File(store.path).exists(), isTrue);

    await container.read(appBackgroundProvider.notifier).clear();

    state = container.read(appBackgroundProvider);
    expect(state.hasBackground, isFalse);
    expect(state.busy, isFalse);
    expect(await File(store.path).exists(), isFalse);
  });

  test('保存失败时保留上一张背景并记录错误', () async {
    final container = ProviderContainer(
      overrides: [appBackgroundStoreProvider.overrideWithValue(store)],
    );
    addTearDown(container.dispose);
    final notifier = container.read(appBackgroundProvider.notifier);
    await notifier.setBackground(_png(color: img.ColorRgb8(255, 255, 255)));
    final previous = container.read(appBackgroundProvider).image;

    await expectLater(
      notifier.setBackground(Uint8List.fromList(<int>[9, 9, 9])),
      throwsA(isA<FormatException>()),
    );

    final state = container.read(appBackgroundProvider);
    expect(state.image, previous);
    expect(state.busy, isFalse);
    expect(state.error, isNotNull);
  });

  test('inert store 保持空状态并拒绝保存', () async {
    final container = ProviderContainer();
    addTearDown(container.dispose);

    await container.read(appBackgroundProvider.notifier).initialize();
    expect(container.read(appBackgroundProvider).hasBackground, isFalse);

    await expectLater(
      container
          .read(appBackgroundProvider.notifier)
          .setBackground(_png(color: img.ColorRgb8(0, 0, 0))),
      throwsA(isA<StateError>()),
    );
    expect(container.read(appBackgroundProvider).hasBackground, isFalse);
  });
}
