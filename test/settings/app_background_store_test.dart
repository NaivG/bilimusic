import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:image/image.dart' as img;
import 'package:path/path.dart' as p;

import 'package:bilimusic/features/settings/logic/app_background_store.dart';

Uint8List _png({
  required int width,
  required int height,
  required img.Color color,
}) {
  final image = img.Image(width: width, height: height);
  img.fill(image, color: color);
  return Uint8List.fromList(img.encodePng(image));
}

void main() {
  late Directory root;

  setUp(() async {
    root = await Directory.systemTemp.createTemp('bilimusic-background-');
  });

  tearDown(() async {
    if (await root.exists()) await root.delete(recursive: true);
  });

  test('保存时缩放到固定路径并测量亮度', () async {
    final store = AppBackgroundStore(directory: root.path);
    expect(store.path, p.join(root.path, AppBackgroundStore.fileName));

    final image = await store.save(
      _png(width: 6000, height: 2, color: img.ColorRgb8(255, 255, 255)),
    );

    expect(image.width, AppBackgroundStore.maxSide);
    expect(image.height, 1);
    expect(image.luminance, closeTo(1, 0.01));
    expect(image.lowLuminance, closeTo(1, 0.01));
    expect(image.highLuminance, closeTo(1, 0.01));
    final stored = await File(store.path).readAsBytes();
    expect(stored, image.bytes);
    final decoded = img.decodeImage(stored);
    expect(decoded, isNotNull);
    expect(decoded!.width, AppBackgroundStore.maxSide);
    // 固定文件名不累积第二份副本。
    final files = (await root.list().toList()).whereType<File>();
    expect(files, hasLength(1));
  });

  test('第二次保存覆盖同一个文件', () async {
    final store = AppBackgroundStore(directory: root.path);
    await store.save(
      _png(width: 8, height: 8, color: img.ColorRgb8(255, 255, 255)),
    );
    await store.save(_png(width: 8, height: 8, color: img.ColorRgb8(0, 0, 0)));

    final loaded = await store.load();
    expect(loaded, isNotNull);
    expect(loaded!.luminance, closeTo(0, 0.01));
    final files = (await root.list().toList()).whereType<File>();
    expect(files, hasLength(1));
  });

  test('没有文件时 load 返回 null，clear 删除文件且可重复调用', () async {
    final store = AppBackgroundStore(directory: root.path);
    expect(await store.load(), isNull);

    await store.save(
      _png(width: 8, height: 8, color: img.ColorRgb8(128, 128, 128)),
    );
    expect(await File(store.path).exists(), isTrue);

    await store.clear();
    expect(await File(store.path).exists(), isFalse);
    expect(await store.load(), isNull);
    // 重复移除不应失败。
    await store.clear();
  });

  test('半透明图片按叠在白底上测量亮度', () async {
    final store = AppBackgroundStore(directory: root.path);
    final image = img.Image(width: 4, height: 4, numChannels: 4);
    img.fill(image, color: img.ColorRgba8(0, 0, 0, 0));

    final saved = await store.save(Uint8List.fromList(img.encodePng(image)));

    expect(saved.luminance, closeTo(1, 0.01));
  });

  test('拒绝不是图片的数据', () async {
    final store = AppBackgroundStore(directory: root.path);
    await expectLater(
      store.save(Uint8List.fromList(<int>[1, 2, 3, 4])),
      throwsA(isA<FormatException>()),
    );
  });

  test('磁盘上的损坏文件在 load 时报告格式错误', () async {
    final store = AppBackgroundStore(directory: root.path);
    await File(store.path).writeAsBytes(<int>[1, 2, 3, 4]);
    await expectLater(store.load(), throwsA(isA<FormatException>()));
  });

  test('inert store 不碰磁盘并拒绝保存', () async {
    const store = AppBackgroundStore.inert();
    expect(store.isReady, isFalse);
    expect(await store.load(), isNull);
    await store.clear();
    await expectLater(
      store.save(_png(width: 2, height: 2, color: img.ColorRgb8(0, 0, 0))),
      throwsA(isA<StateError>()),
    );
  });
}
