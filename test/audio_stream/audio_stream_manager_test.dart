import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;

import 'package:bilimusic/core/audio/stream/audio_stream_manager.dart';
import 'package:bilimusic/core/audio/stream/audio_stream_resolution.dart';
import 'package:bilimusic/core/audio/stream/chunk_store.dart';
import 'package:bilimusic/domain/artist.dart';
import 'package:bilimusic/domain/music.dart';

import 'support/fake_cdn_server.dart';
import 'support/fake_range_fetcher.dart';

Uint8List _payload(int length) =>
    Uint8List.fromList(List<int>.generate(length, (i) => i % 251));

Music _music() => Music(
  id: 'BV1stream',
  cid: '12345',
  title: 'long track',
  artist: const Artist(name: 'UP'),
  album: '',
  coverUrl: '',
  audioUrl: '',
  duration: const Duration(minutes: 20),
);

Future<Uint8List> _getBytes(HttpClient client, Uri uri, {String? range}) async {
  final request = await client.getUrl(uri);
  if (range != null) request.headers.set(HttpHeaders.rangeHeader, range);
  final response = await request.close();
  expect(response.statusCode, anyOf(HttpStatus.ok, HttpStatus.partialContent));
  final builder = BytesBuilder(copy: false);
  await for (final chunk in response) {
    builder.add(chunk);
  }
  return builder.takeBytes();
}

Future<int> _statusOf(HttpClient client, Uri uri) async {
  final request = await client.getUrl(uri);
  final response = await request.close();
  await response.drain<void>();
  return response.statusCode;
}

void main() {
  late Directory root;
  late FakeCdnServer cdn;
  late AudioStreamManager manager;
  late HttpClient client;
  late Uint8List bytes;
  late AudioStreamResolution resolution;

  AudioStreamManager makeManager({
    Future<bool> Function(String key, Stream<List<int>> bytes)? adopt,
    Future<String?> Function(String key, Stream<List<int>> bytes)? materialize,
  }) {
    return AudioStreamManager(
      urlResolver: (music, qualityId, cid) async => cdn.uri.toString(),
      directoryProvider: () async => root,
      chunkSize: 64 * 1024,
      // 默认不转正：保留分片，验证切歌后能续传。
      adoptToCache: adopt ?? (key, stream) async => false,
      materializeToCache: materialize,
      log: (_) {},
    );
  }

  setUp(() async {
    root = await Directory.systemTemp.createTemp('audio_stream_manager');
    bytes = _payload(700 * 1024 + 123);
    cdn = FakeCdnServer(bytes, bodyChunkSize: 16 * 1024);
    await cdn.start();
    manager = makeManager();
    client = HttpClient();
    resolution = AudioStreamResolution.remote(
      url: cdn.uri.toString(),
      qualityId: '30280',
      cid: '12345',
      size: bytes.length,
    );
  });

  tearDown(() async {
    client.close(force: true);
    await manager.dispose();
    await cdn.close();
    if (root.existsSync()) await root.delete(recursive: true);
  });

  test('open 返回 loopback 地址，完整读取后分片落盘；重开不再请求 CDN', () async {
    final music = _music();
    final session = await manager.open(music: music, resolution: resolution);

    expect(session.url, startsWith('http://127.0.0.1:'));
    expect(session.totalBytes, bytes.length);
    expect(await _getBytes(client, Uri.parse(session.url)), bytes);

    await session.task.completion;
    expect(session.task.snapshot().cachedBytes, bytes.length);
    final requestsBefore = cdn.requests.length;

    await session.release();
    expect(
      await _statusOf(client, Uri.parse(session.url)),
      HttpStatus.notFound,
    );

    // 分片目录还在：新 task 只扫盘，不重新从 CDN 拉。
    final again = await manager.open(music: music, resolution: resolution);
    expect(again.task.snapshot().cachedBytes, bytes.length);
    expect(await _getBytes(client, Uri.parse(again.url)), bytes);
    expect(cdn.requests.length, requestsBefore);

    await again.release();
  });

  test('queryLocalFile：先等正在拉起的任务，完成后导出本地文件', () async {
    final gate = Completer<Directory>();
    final fetchGate = Completer<void>();
    final materialized = <String, Uint8List>{};
    late final FakeRangeFetcher fetcher;
    fetcher = FakeRangeFetcher(bytes, blockSize: 16 * 1024);
    fetcher.onFetch = (request) async {
      await fetchGate.future;
      return fetcher.responseFor(request);
    };
    final querying = AudioStreamManager(
      urlResolver: (music, qualityId, cid) async => cdn.uri.toString(),
      directoryProvider: () => gate.future,
      chunkSize: 64 * 1024,
      fetcherFactory: () => fetcher,
      adoptToCache: (_, _) async => false,
      materializeToCache: (key, stream) async {
        final builder = BytesBuilder(copy: false);
        await for (final chunk in stream) {
          builder.add(chunk);
        }
        final data = builder.takeBytes();
        materialized[key] = data;
        final file = File(p.join(root.path, '$key.m4a'));
        await file.writeAsBytes(data);
        return file.path;
      },
      log: (_) {},
    );
    final music = _music();
    final key = AudioStreamManager.cacheKeyFor(music, resolution);

    try {
      final opening = querying.open(music: music, resolution: resolution);
      // 让 _opening 先登记，但目录 provider 还没完成（任务仍在拉起）。
      await Future<void>.delayed(Duration.zero);
      var queryDone = false;
      String? firstQuery;
      final pending = querying.queryLocalFile(key).then((value) {
        queryDone = true;
        firstQuery = value;
        return value;
      });
      await Future<void>.delayed(const Duration(milliseconds: 20));
      expect(
        queryDone,
        isFalse,
        reason: '任务正在拉起时应等待 _opening，而不是立即当成不存在返回 null',
      );

      gate.complete(root);
      final session = await opening;
      expect(await pending, isNull, reason: '任务还在下载，查询应返回 null');
      expect(firstQuery, isNull);

      fetchGate.complete();
      await session.task.ensureComplete();
      final path = await querying.queryLocalFile(key);
      expect(path, isNotNull);
      expect(materialized[key], bytes);
      expect(await File(path!).readAsBytes(), bytes);

      // 已经导出到音乐缓存：释放时直接删除分片，不再重复转正。
      await session.release();
      expect(Directory(p.join(root.path, key)).existsSync(), isFalse);
    } finally {
      await querying.dispose();
    }
  });

  test('acquireDownload 等整首完成并给出本地文件，release 后删除分片', () async {
    final materialized = <String, Uint8List>{};
    final downloading = makeManager(
      materialize: (key, stream) async {
        final builder = BytesBuilder(copy: false);
        await for (final chunk in stream) {
          builder.add(chunk);
        }
        materialized[key] = builder.takeBytes();
        final file = File(p.join(root.path, '$key.m4a'));
        await file.writeAsBytes(materialized[key]!);
        return file.path;
      },
    );
    final music = _music();
    final key = AudioStreamManager.cacheKeyFor(music, resolution);

    try {
      final download = await downloading.acquireDownload(
        music: music,
        resolution: resolution,
      );
      final path = await download.materialize();

      expect(path, isNotNull);
      expect(materialized[key], bytes);
      expect(await File(path!).readAsBytes(), bytes);

      await download.release();
      expect(Directory(p.join(root.path, key)).existsSync(), isFalse);
    } finally {
      await downloading.dispose();
    }
  });

  test('materialize 导出期间 release 会等导出结束再删分片', () async {
    final gate = Completer<void>();
    final started = Completer<void>();
    final materialized = <String, Uint8List>{};
    final downloading = makeManager(
      materialize: (key, stream) async {
        started.complete();
        await gate.future;
        final builder = BytesBuilder(copy: false);
        await for (final chunk in stream) {
          builder.add(chunk);
        }
        materialized[key] = builder.takeBytes();
        final file = File(p.join(root.path, '$key.m4a'));
        await file.writeAsBytes(materialized[key]!);
        return file.path;
      },
    );
    final music = _music();
    final key = AudioStreamManager.cacheKeyFor(music, resolution);

    try {
      final download = await downloading.acquireDownload(
        music: music,
        resolution: resolution,
      );
      final materializing = download.materialize();
      await started.future;

      var released = false;
      final release = download.release().then((_) => released = true);
      await Future<void>.delayed(const Duration(milliseconds: 20));
      expect(released, isFalse, reason: '导出还没结束，不能先删分片');

      gate.complete();
      final path = await materializing;
      await release;

      expect(path, isNotNull);
      expect(materialized[key], bytes);
      expect(Directory(p.join(root.path, key)).existsSync(), isFalse);
    } finally {
      await downloading.dispose();
    }
  });

  test('同一首歌并发打开共享 task，逐个 release 不影响另一个 token', () async {
    final first = await manager.open(music: _music(), resolution: resolution);
    final second = await manager.open(music: _music(), resolution: resolution);

    expect(first.task, same(second.task));
    expect(first.url, isNot(second.url));
    expect(
      await _getBytes(client, Uri.parse(first.url), range: 'bytes=0-1023'),
      bytes.sublist(0, 1024),
    );

    await first.release();
    expect(await _statusOf(client, Uri.parse(first.url)), HttpStatus.notFound);
    expect(
      await _getBytes(client, Uri.parse(second.url), range: 'bytes=0-1023'),
      bytes.sublist(0, 1024),
    );

    await second.release();
    expect(await _statusOf(client, Uri.parse(second.url)), HttpStatus.notFound);
  });

  test('下载中 release 保留完整分片，重开从第一个缺口继续', () async {
    final slowBytes = _payload(4 * 1024 * 1024);
    final slowCdn = FakeCdnServer(
      slowBytes,
      bodyChunkSize: 16 * 1024,
      chunkDelay: const Duration(milliseconds: 5),
    );
    await slowCdn.start();
    final slowRoot = await Directory.systemTemp.createTemp(
      'audio_stream_resume',
    );
    final slowManager = AudioStreamManager(
      urlResolver: (music, qualityId, cid) async => slowCdn.uri.toString(),
      directoryProvider: () async => slowRoot,
      chunkSize: 64 * 1024,
      log: (_) {},
    );
    final slowResolution = AudioStreamResolution.remote(
      url: slowCdn.uri.toString(),
      qualityId: '30280',
      cid: '12345',
      size: slowBytes.length,
    );

    try {
      final first = await slowManager.open(
        music: _music(),
        resolution: slowResolution,
      );
      for (var i = 0; i < 200; i++) {
        if (first.task.snapshot().cachedChunks >= 2) break;
        await Future<void>.delayed(const Duration(milliseconds: 10));
      }
      expect(first.task.snapshot().cachedChunks, greaterThan(0));
      await first.release();

      final cached = first.task.snapshot().cachedChunks;
      expect(cached, lessThan(first.task.snapshot().chunkCount));

      final requestsBefore = slowCdn.requests.length;
      final again = await slowManager.open(
        music: _music(),
        resolution: slowResolution,
      );
      expect(
        again.task.snapshot().cachedChunks,
        greaterThanOrEqualTo(cached),
        reason: '重开应直接恢复已有分片',
      );

      // 等待 pump 发出下一段请求；起点必须是第一个缺口，而不是 0。
      for (var i = 0; i < 200; i++) {
        if (slowCdn.requests.length > requestsBefore) break;
        await Future<void>.delayed(const Duration(milliseconds: 10));
      }
      final next = slowCdn.requests
          .skip(requestsBefore)
          .where((request) => request.method == 'GET')
          .toList();
      expect(next, isNotEmpty);
      expect(next.first.start, cached * 64 * 1024);

      await again.release();
    } finally {
      await slowManager.dispose();
      await slowCdn.close();
      if (slowRoot.existsSync()) await slowRoot.delete(recursive: true);
    }
  });

  test('完整任务释放时转正到音乐缓存并删除分片目录', () async {
    final promoted = <String, Uint8List>{};
    final promoting = makeManager(
      adopt: (key, stream) async {
        final builder = BytesBuilder(copy: false);
        await for (final chunk in stream) {
          builder.add(chunk);
        }
        promoted[key] = builder.takeBytes();
        return true;
      },
    );
    final music = _music();
    final key = AudioStreamManager.cacheKeyFor(music, resolution);

    try {
      final session = await promoting.open(
        music: music,
        resolution: resolution,
      );
      expect(await _getBytes(client, Uri.parse(session.url)), bytes);
      await session.task.completion.timeout(const Duration(seconds: 5));

      await session.release();

      expect(promoted[key], bytes);
      expect(Directory(p.join(root.path, key)).existsSync(), isFalse);
    } finally {
      await promoting.dispose();
    }
  });

  test('标记外部消费后释放只删分片，不转正到音乐缓存', () async {
    var promoteCalled = false;
    final promoting = makeManager(
      adopt: (key, stream) async {
        promoteCalled = true;
        return true;
      },
    );
    final music = _music();
    final key = AudioStreamManager.cacheKeyFor(music, resolution);

    try {
      final session = await promoting.open(
        music: music,
        resolution: resolution,
      );
      await expectLater(session.task.ensureComplete(), completes);
      await session.markExternallySaved();
      await session.release();

      expect(promoteCalled, isFalse);
      expect(Directory(p.join(root.path, key)).existsSync(), isFalse);
    } finally {
      await promoting.dispose();
    }
  });

  test('initialize 扫描上次留下的完整分片并转正', () async {
    final music = _music();
    final key = AudioStreamManager.cacheKeyFor(music, resolution);
    final directory = Directory(p.join(root.path, key));
    await directory.create(recursive: true);
    final store = DirectoryChunkStore(directory);
    const chunkSize = 64 * 1024;
    final chunkCount = (bytes.length + chunkSize - 1) ~/ chunkSize;
    for (var index = 0; index < chunkCount; index++) {
      final start = index * chunkSize;
      final end = (start + chunkSize).clamp(0, bytes.length);
      await store.put(index, bytes.sublist(start, end));
    }
    await store.markComplete(bytes.length);

    final promoted = <String, Uint8List>{};
    final scanning = makeManager(
      adopt: (key, stream) async {
        final builder = BytesBuilder(copy: false);
        await for (final chunk in stream) {
          builder.add(chunk);
        }
        promoted[key] = builder.takeBytes();
        return true;
      },
    );
    try {
      await scanning.initialize();
      expect(promoted[key], bytes);
      expect(directory.existsSync(), isFalse);
    } finally {
      await scanning.dispose();
    }
  });

  test('cacheKey 默认分 P 归一为 _default，非默认分 P 清洗 cid 并带上实际音质', () {
    final defaultMusic = Music(
      id: 'BV1/../x',
      cid: '12:3',
      title: 'bad',
      artist: const Artist(),
      album: '',
      coverUrl: '',
      audioUrl: '',
    );
    final defaultKey = AudioStreamManager.cacheKeyFor(
      defaultMusic,
      const AudioStreamResolution.remote(
        url: 'https://cdn.example.com/a',
        qualityId: '30280',
        cid: '12:3',
        size: 1,
      ),
    );
    expect(defaultKey, 'BV1_.._x_12_3_q30280_default');
    expect(defaultKey, isNot(contains('/')));
    expect(defaultKey, isNot(contains(':')));

    final secondPageMusic = Music(
      id: 'BV1/../x',
      cid: '12:3',
      title: 'bad',
      artist: const Artist(),
      album: '',
      coverUrl: '',
      audioUrl: '',
      currentPageIndex: 1,
    );
    final secondPageKey = AudioStreamManager.cacheKeyFor(
      secondPageMusic,
      const AudioStreamResolution.remote(
        url: 'https://cdn.example.com/a',
        qualityId: '30280',
        cid: '12:3',
        size: 1,
      ),
    );
    expect(secondPageKey, 'BV1_.._x_12_3_q30280');
    expect(secondPageKey, isNot(contains('/')));
    expect(secondPageKey, isNot(contains(':')));
  });

  test('非在线流不接受本地路径', () async {
    await expectLater(
      manager.open(
        music: _music(),
        resolution: const AudioStreamResolution.local(
          path: '/tmp/a.m4a',
          qualityId: '30280',
        ),
      ),
      throwsArgumentError,
    );
  });
}
