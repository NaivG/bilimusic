import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;

import 'package:bilimusic/core/audio/stream/chunk_store.dart';

Uint8List _bytes(int length, {int seed = 0}) =>
    Uint8List.fromList(List<int>.generate(length, (i) => (i + seed) % 251));

void main() {
  late Directory tempDir;
  late DirectoryChunkStore store;

  setUp(() async {
    tempDir = await Directory.systemTemp.createTemp('audio_stream_store_');
    store = DirectoryChunkStore(tempDir);
  });

  tearDown(() async {
    try {
      await tempDir.delete(recursive: true);
    } on FileSystemException {
      // Windows 上偶发占用；测试收尾不掩盖断言失败。
    }
  });

  test('put / read / has / diskBytes', () async {
    expect(await store.init(), isEmpty);

    final chunk = _bytes(16, seed: 3);
    expect(await store.put(2, chunk), 16);

    expect(await store.has(2), isTrue);
    expect(await store.has(1), isFalse);
    expect(await store.diskBytes(), 16);
    expect(await store.read(2, 0, 16), chunk);
    expect(await store.read(2, 3, 5), chunk.sublist(3, 8));
    expect(await store.read(2, 16, 0), isEmpty);
  });

  test('put 是原子的：目录里只出现完整 .bin', () async {
    await store.put(0, _bytes(8));

    final names = await tempDir
        .list()
        .map((entity) => p.basename(entity.path))
        .toList();

    expect(names, <String>['chunk_000000.bin']);
  });

  test('重复 put 覆盖旧块', () async {
    await store.put(1, _bytes(8, seed: 0));
    final replacement = _bytes(8, seed: 50);
    await store.put(1, replacement);

    expect(await store.read(1, 0, 8), replacement);
  });

  test('init 清理 .part 半块，只返回完整块', () async {
    await store.put(0, _bytes(8));
    final partial = File(p.join(tempDir.path, 'chunk_000001.bin.part'));
    await partial.writeAsBytes(_bytes(3), flush: true);

    final stored = await store.init();

    expect(stored.length, 1);
    expect(stored.single.index, 0);
    expect(stored.single.length, 8);
    expect(await partial.exists(), isFalse);
  });

  test('init 忽略无关文件，返回按编号排序的块', () async {
    await store.put(2, _bytes(4));
    await store.put(0, _bytes(4));
    await File(p.join(tempDir.path, 'readme.txt')).writeAsString('ignore');

    final stored = await store.init();

    expect(stored.map((chunk) => chunk.index), <int>[0, 2]);
  });

  test('read 越界报错', () async {
    await store.put(0, _bytes(4));

    expect(() => store.read(0, 0, 5), throwsRangeError);
    expect(() => store.read(9, 0, 1), throwsA(isA<FileSystemException>()));
    expect(() => store.read(0, -1, 1), throwsRangeError);
  });

  test('remove / delete / removePartials', () async {
    await store.put(0, _bytes(4));
    await store.put(1, _bytes(4));
    await File(p.join(tempDir.path, 'chunk_000002.bin.part'))
        .writeAsBytes(_bytes(2));

    await store.removePartials();
    expect(await store.has(0), isTrue);
    expect(await store.has(1), isTrue);

    await store.remove(0);
    expect(await store.has(0), isFalse);
    expect(await store.has(1), isTrue);

    expect(await store.diskBytes(), 4);
    await store.delete();
    expect(await tempDir.exists(), isFalse);
  });
}
