import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;

import 'package:bilimusic/core/audio/stream/audio_stream_cache.dart';
import 'package:bilimusic/core/audio/stream/chunk_store.dart';

Uint8List _bytes(int length, {int seed = 0}) =>
    Uint8List.fromList(List<int>.generate(length, (i) => (i + seed) % 251));

void main() {
  late Directory root;
  late AudioStreamCache cache;

  setUp(() async {
    root = await Directory.systemTemp.createTemp('audio_stream_cache_');
    cache = AudioStreamCache(
      rootProvider: () async => root,
      chunkSize: 4,
      staleAfter: const Duration(days: 7),
      log: (_) {},
    );
  });

  tearDown(() async {
    try {
      if (root.existsSync()) await root.delete(recursive: true);
    } on FileSystemException {
      // Windows 上偶发占用；不掩盖断言。
    }
  });

  Directory trackDir(String key) => Directory(p.join(root.path, key));

  Future<File> chunk(String key, int index, int length) async {
    final dir = trackDir(key);
    await dir.create(recursive: true);
    final file = File(
      p.join(dir.path, 'chunk_${index.toString().padLeft(6, '0')}.bin'),
    );
    await file.writeAsBytes(_bytes(length, seed: index), flush: true);
    return file;
  }

  Future<void> access(String key, DateTime time) async {
    final dir = trackDir(key);
    await dir.create(recursive: true);
    final marker = File(p.join(dir.path, DirectoryChunkStore.accessFileName));
    await marker.writeAsString('', flush: true);
    await marker.setLastModified(time);
  }

  test('清理 `.part`、过期目录与没有 `.bin` 的空目录', () async {
    final fresh = await chunk('fresh', 0, 4);
    await access('fresh', DateTime.now());

    final stale = await chunk('stale', 0, 4);
    await access('stale', DateTime.now().subtract(const Duration(days: 8)));

    final partialOnly = File(
      p.join(trackDir('partial').path, 'chunk_000000.bin.part'),
    );
    await partialOnly.create(recursive: true);
    await partialOnly.writeAsBytes(_bytes(2), flush: true);

    await trackDir('empty').create(recursive: true);

    await cache.maintain(limitBytes: -1);

    expect(await fresh.exists(), isTrue);
    expect(await stale.exists(), isFalse);
    expect(await partialOnly.exists(), isFalse);
    expect(await trackDir('partial').exists(), isFalse);
    expect(await trackDir('empty').exists(), isFalse);
  });

  test('protected 目录不清理半块、不按过期淘汰', () async {
    await chunk('active', 0, 4);
    await access('active', DateTime.now().subtract(const Duration(days: 30)));
    final partial = File(
      p.join(trackDir('active').path, 'chunk_000001.bin.part'),
    );
    await partial.writeAsBytes(_bytes(2), flush: true);

    await cache.maintain(protectedKeys: const {'active'}, limitBytes: -1);

    expect(await partial.exists(), isTrue);
    expect(await trackDir('active').exists(), isTrue);
  });

  test('完整目录经 adopt 转正后删除，字节顺序与分片一致', () async {
    final data = _bytes(10);
    await trackDir('done').create(recursive: true);
    for (var index = 0; index < 3; index++) {
      final start = index * 4;
      final end = (start + 4).clamp(0, data.length);
      final file = File(
        p.join(
          trackDir('done').path,
          'chunk_${index.toString().padLeft(6, '0')}.bin',
        ),
      );
      await file.writeAsBytes(data.sublist(start, end), flush: true);
    }
    final store = DirectoryChunkStore(trackDir('done'));
    await store.markComplete(data.length);
    await access('done', DateTime.now());

    Uint8List? adopted;
    await cache.maintain(
      limitBytes: -1,
      adopt: (track) async {
        expect(track.isComplete, isTrue);
        expect(track.completedTotalBytes, data.length);
        final builder = BytesBuilder(copy: false);
        await for (final part in store.readAll(data.length, 4)) {
          builder.add(part);
        }
        adopted = builder.takeBytes();
        return true;
      },
    );

    expect(adopted, data);
    expect(await trackDir('done').exists(), isFalse);
  });

  test('完成标记与分片长度不符时不算完成，也不转正', () async {
    await chunk('broken', 0, 4);
    await chunk('broken', 1, 2);
    final store = DirectoryChunkStore(trackDir('broken'));
    await store.markComplete(10); // 实际只有 6 字节
    await access('broken', DateTime.now());

    var called = false;
    await cache.maintain(
      limitBytes: -1,
      adopt: (_) async {
        called = true;
        return true;
      },
    );

    expect(called, isFalse);
    expect(await trackDir('broken').exists(), isTrue);
  });

  test('adopt 返回 false 时保留目录', () async {
    await chunk('keep', 0, 4);
    final store = DirectoryChunkStore(trackDir('keep'));
    await store.markComplete(4);
    await access('keep', DateTime.now());

    await cache.maintain(limitBytes: -1, adopt: (_) async => false);

    expect(await trackDir('keep').exists(), isTrue);
  });

  test('exported 标记的目录直接删除', () async {
    await chunk('saved', 0, 4);
    final store = DirectoryChunkStore(trackDir('saved'));
    await store.markComplete(4);
    await store.markExported();
    await access('saved', DateTime.now());

    await cache.maintain(limitBytes: -1);

    expect(await trackDir('saved').exists(), isFalse);
  });

  test('全局预算按 LRU 淘汰整首目录，跳过 protected', () async {
    for (final key in ['old', 'new', 'active']) {
      await chunk(key, 0, 4);
    }
    await access('old', DateTime.now().subtract(const Duration(days: 2)));
    await access('new', DateTime.now());
    await access('active', DateTime.now().subtract(const Duration(days: 3)));

    await cache.maintain(protectedKeys: const {'active'}, limitBytes: 5);

    expect(await trackDir('old').exists(), isFalse);
    expect(await trackDir('new').exists(), isFalse);
    expect(await trackDir('active').exists(), isTrue, reason: '正在播放的目录不能被淘汰');
  });

  test('usageBytes 统计整棵分片根目录，clear 保留 protected', () async {
    await chunk('a', 0, 4);
    await chunk('b', 0, 4);
    final partial = File(p.join(trackDir('b').path, 'chunk_000001.bin.part'));
    await partial.writeAsBytes(_bytes(3), flush: true);

    expect(await cache.usageBytes(), 11);

    await cache.clear(protectedKeys: const {'a'});
    expect(await trackDir('a').exists(), isTrue);
    expect(await trackDir('b').exists(), isFalse);
  });

  test('分片预算按音乐缓存一半推导并夹到上下限', () {
    addTearDown(AudioStreamCacheBudget.resetToDefaults);

    expect(
      AudioStreamCacheBudget.limitForMusicBudget(512 * 1024 * 1024),
      256 * 1024 * 1024,
    );
    expect(
      AudioStreamCacheBudget.limitForMusicBudget(64 * 1024 * 1024),
      AudioStreamCacheBudget.minLimitBytes,
    );
    expect(
      AudioStreamCacheBudget.limitForMusicBudget(8 * 1024 * 1024 * 1024),
      AudioStreamCacheBudget.maxLimitBytes,
    );
    expect(
      AudioStreamCacheBudget.limitForMusicBudget(0),
      AudioStreamCacheBudget.defaultLimitBytes,
    );

    expect(
      AudioStreamCacheBudget.trackLimitForGlobal(256 * 1024 * 1024),
      256 * 1024 * 1024,
    );
    expect(
      AudioStreamCacheBudget.trackLimitForGlobal(1024 * 1024 * 1024),
      AudioStreamCacheBudget.defaultPerTrackLimitBytes,
    );
  });

  test('touch 写入访问标记并把时间推到当前', () async {
    final dir = trackDir('touched');
    await dir.create(recursive: true);
    final marker = File(p.join(dir.path, DirectoryChunkStore.accessFileName));
    await marker.writeAsString('', flush: true);
    await marker.setLastModified(
      DateTime.now().subtract(const Duration(days: 30)),
    );

    await cache.touch('touched');

    final modified = await marker.lastModified();
    expect(
      DateTime.now().difference(modified).abs(),
      lessThan(const Duration(minutes: 1)),
    );
  });
}
