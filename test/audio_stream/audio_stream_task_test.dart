import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;

import 'package:bilimusic/core/audio/stream/audio_stream_task.dart';
import 'package:bilimusic/core/audio/stream/chunk_store.dart';
import 'package:bilimusic/core/audio/stream/range_fetcher.dart';

import 'support/fake_range_fetcher.dart';

Uint8List _payload(int length) =>
    Uint8List.fromList(List<int>.generate(length, (i) => (i * 7 + 3) % 251));

Future<void> _waitFor(
  bool Function() predicate, {
  Duration timeout = const Duration(seconds: 3),
}) async {
  final deadline = DateTime.now().add(timeout);
  while (DateTime.now().isBefore(deadline)) {
    if (predicate()) return;
    await Future<void>.delayed(const Duration(milliseconds: 5));
  }
  fail('等待条件超时');
}

void main() {
  late Directory tempDir;
  late DirectoryChunkStore store;

  setUp(() async {
    tempDir = await Directory.systemTemp.createTemp('audio_stream_task_');
    store = DirectoryChunkStore(tempDir);
  });

  tearDown(() async {
    try {
      await tempDir.delete(recursive: true);
    } on FileSystemException {
      // Windows 上偶发占用；不掩盖测试断言。
    }
  });

  AudioStreamTask makeTask({
    required FakeRangeFetcher fetcher,
    int? total,
    int chunkSize = 4,
    int maxRunChunks = 16,
    int maxRetries = 3,
    int maxUrlRefreshes = 3,
    Future<String> Function()? urlProvider,
  }) {
    return AudioStreamTask(
      key: 'test',
      store: store,
      urlProvider: urlProvider ?? () async => 'http://fake.local/audio.m4a',
      totalBytes: total,
      chunkSize: chunkSize,
      maxRunChunks: maxRunChunks,
      maxRetries: maxRetries,
      maxUrlRefreshes: maxUrlRefreshes,
      retryDelay: Duration.zero,
      requestTimeout: const Duration(seconds: 2),
      idleTimeout: const Duration(seconds: 2),
      fetcher: fetcher,
    );
  }

  test('顺序填满：total 未知时从首个 206 学习', () async {
    final data = _payload(64);
    final fetcher = FakeRangeFetcher(data, blockSize: 7);
    final task = makeTask(fetcher: fetcher);

    await task.start();
    await task.completion.timeout(const Duration(seconds: 3));

    final snapshot = task.snapshot();
    expect(snapshot.state, AudioStreamTaskState.complete);
    expect(snapshot.totalBytes, data.length);
    expect(snapshot.chunkCount, 16);
    expect(snapshot.cachedChunks, 16);
    expect(snapshot.cachedBytes, data.length);
    expect(snapshot.progress, 1.0);
    expect(fetcher.requests.first.start, 0);
    expect(fetcher.requests.first.end, 63);
    expect(fetcher.requests.any((request) => request.start > 0), isFalse);

    for (var index = 0; index < 16; index++) {
      expect(
        await store.read(index, 0, 4),
        data.sublist(index * 4, index * 4 + 4),
        reason: '块 $index',
      );
    }
  });

  test('readRange 在缺块时等待并按字节精确返回', () async {
    final data = _payload(40);
    final fetcher = FakeRangeFetcher(data, blockSize: 5);
    final task = makeTask(fetcher: fetcher, total: data.length, chunkSize: 8);

    final out = <int>[];
    await for (final chunk in task.readRange(3, 27)) {
      out.addAll(chunk);
    }

    expect(out, data.sublist(3, 28));
    expect(task.snapshot().cachedChunks, greaterThanOrEqualTo(4));
    await task.cancel();
  });

  test('seek demand 取消当前 run，并把 contentPtr 跳到新位置', () async {
    final data = _payload(64);
    final fetcher = FakeRangeFetcher(data);
    final controller = StreamController<List<int>>();
    final aborted = Completer<void>();

    fetcher.onFetch = (request) {
      if (request.sequence == 0) {
        controller.add(data.sublist(0, 4));
        return Future<RangeResponse>.value(
          RangeResponse(
            statusCode: 206,
            body: controller.stream,
            totalBytes: data.length,
            rangeStart: 0,
            rangeEnd: 15,
            contentLength: 16,
            abort: () async {
              if (!controller.isClosed) {
                controller.addError(StateError('aborted'));
              }
              if (!aborted.isCompleted) aborted.complete();
            },
          ),
        );
      }
      return Future<RangeResponse>.value(fetcher.responseFor(request));
    };

    final task = makeTask(
      fetcher: fetcher,
      total: data.length,
      maxRunChunks: 4,
    );
    addTearDown(() async {
      if (!controller.isClosed) await controller.close();
    });

    await task.start();
    await _waitFor(() => task.snapshot().cachedChunks >= 1);

    final seek = task.ensureCovered(32, 35);
    await aborted.future.timeout(const Duration(seconds: 3));
    await seek.timeout(const Duration(seconds: 3));

    expect(fetcher.requests.length, greaterThanOrEqualTo(2));
    expect(fetcher.requests[1].start, 32);
    expect(task.snapshot().contentChunk, greaterThanOrEqualTo(8));

    await task.cancel();
    expect(task.snapshot().state, AudioStreamTaskState.paused);
  });

  test('已有块中间的洞由 fill scan 补上，不重拉已完成块', () async {
    final data = _payload(16);
    await store.put(0, data.sublist(0, 4));
    await store.put(2, data.sublist(8, 12));
    await store.put(3, data.sublist(12, 16));

    final fetcher = FakeRangeFetcher(data);
    final task = makeTask(fetcher: fetcher, total: data.length);

    await task.start();
    await task.completion.timeout(const Duration(seconds: 3));

    expect(fetcher.requests.length, 1);
    expect(fetcher.requests.single.start, 4);
    expect(fetcher.requests.single.end, 7);
    expect(await store.read(1, 0, 4), data.sublist(4, 8));
    expect(task.snapshot().isComplete, isTrue);
  });

  test('短包只提交完整块，从缺口块起点重拉', () async {
    final data = _payload(16);
    final fetcher = FakeRangeFetcher(data);
    fetcher.onFetch = (request) async {
      if (request.sequence == 0) {
        return fetcher.responseFor(request, bodyLimit: 6);
      }
      return fetcher.responseFor(request);
    };

    final task = makeTask(fetcher: fetcher, total: data.length);

    await task.start();
    await task.completion.timeout(const Duration(seconds: 3));

    expect(fetcher.requests.length, greaterThanOrEqualTo(2));
    expect(fetcher.requests[0].start, 0);
    expect(fetcher.requests[1].start, 4, reason: '半块 1 不应被置位');
    expect(await store.read(0, 0, 4), data.sublist(0, 4));
    expect(await store.read(1, 0, 4), data.sublist(4, 8));
    expect(task.snapshot().isComplete, isTrue);
  });

  test('403 时刷新 URL，并从当前 contentPtr 继续', () async {
    final data = _payload(16);
    final fetcher = FakeRangeFetcher(data);
    var providerCalls = 0;

    fetcher.onFetch = (request) async {
      if (request.sequence == 0) {
        return RangeResponse(
          statusCode: 403,
          body: Stream<List<int>>.empty(),
          contentLength: 0,
        );
      }
      return fetcher.responseFor(request);
    };

    final task = makeTask(
      fetcher: fetcher,
      total: data.length,
      urlProvider: () async {
        providerCalls++;
        return providerCalls == 1
            ? 'http://cdn.one/audio.m4a'
            : 'http://cdn.two/audio.m4a';
      },
    );

    await task.start();
    await task.completion.timeout(const Duration(seconds: 3));

    expect(providerCalls, 2);
    expect(fetcher.requests.length, 2);
    expect(fetcher.requests[0].uri.host, 'cdn.one');
    expect(fetcher.requests[1].uri.host, 'cdn.two');
    expect(fetcher.requests[1].start, 0, reason: '403 没有写入任何字节');
    expect(task.snapshot().isComplete, isTrue);
  });

  test('连续 403 超过刷新上限后失败，已完成块保留', () async {
    final data = _payload(16);
    final fetcher = FakeRangeFetcher(data);
    fetcher.onFetch = (request) async {
      return RangeResponse(
        statusCode: 403,
        body: Stream<List<int>>.empty(),
        contentLength: 0,
      );
    };

    final task = makeTask(
      fetcher: fetcher,
      total: data.length,
      maxUrlRefreshes: 2,
    );

    await task.start();
    await task.completion.timeout(const Duration(seconds: 3));

    final snapshot = task.snapshot();
    expect(snapshot.state, AudioStreamTaskState.failed);
    expect(snapshot.lastError, isA<AudioStreamFailedException>());
    expect(fetcher.requests.length, 3);
  });

  test('416 带新的 total 时对账，已覆盖全部块则直接完成', () async {
    final data = _payload(12);
    for (var index = 0; index < 3; index++) {
      await store.put(index, data.sublist(index * 4, index * 4 + 4));
    }

    final fetcher = FakeRangeFetcher(data); // 服务端实际 total = 12
    final task = makeTask(
      fetcher: fetcher,
      total: 16, // 播放地址声称 16，尾部实际不存在
    );

    await task.start();
    await task.completion.timeout(const Duration(seconds: 3));

    final snapshot = task.snapshot();
    expect(snapshot.state, AudioStreamTaskState.complete);
    expect(snapshot.totalBytes, 12);
    expect(snapshot.totalRevision, greaterThan(1));
    expect(fetcher.requests.single.start, 12);
    expect(snapshot.cachedBytes, 12);
  });

  test('200 忽略 Range 时，从 0 开始仍可顺序整份写入', () async {
    final data = _payload(16);
    final fetcher = FakeRangeFetcher(data);
    fetcher.onFetch = (request) async {
      return fetcher.responseFor(request, ignoreRange: true);
    };

    final task = makeTask(fetcher: fetcher, total: data.length);

    await task.start();
    await task.completion.timeout(const Duration(seconds: 3));

    expect(task.snapshot().isComplete, isTrue);
    expect(task.snapshot().totalBytes, data.length);
    for (var index = 0; index < 4; index++) {
      expect(
        await store.read(index, 0, 4),
        data.sublist(index * 4, index * 4 + 4),
      );
    }
  });

  test('200 出现在中间位置时无法续传，task 失败', () async {
    final data = _payload(16);
    await store.put(0, data.sublist(0, 4));

    final fetcher = FakeRangeFetcher(data);
    fetcher.onFetch = (request) async {
      return fetcher.responseFor(request, ignoreRange: true);
    };

    final task = makeTask(fetcher: fetcher, total: data.length);
    await task.start();
    await task.completion.timeout(const Duration(seconds: 3));

    expect(task.snapshot().state, AudioStreamTaskState.failed);
    expect(task.snapshot().lastError, isA<AudioStreamFailedException>());
  });

  test('cancel 保留已完成块、清掉半块，并停止在途请求', () async {
    final data = _payload(16);
    final fetcher = FakeRangeFetcher(data);
    final controller = StreamController<List<int>>();
    var aborted = false;

    fetcher.onFetch = (request) {
      if (request.sequence == 0) {
        // 完整块 0 + 块 1 的前 2 字节，然后挂起。
        controller.add(data.sublist(0, 6));
        return Future<RangeResponse>.value(
          RangeResponse(
            statusCode: 206,
            body: controller.stream,
            totalBytes: data.length,
            rangeStart: 0,
            rangeEnd: 15,
            contentLength: 16,
            abort: () async {
              aborted = true;
              if (!controller.isClosed) {
                controller.addError(StateError('aborted'));
              }
            },
          ),
        );
      }
      return Future<RangeResponse>.value(fetcher.responseFor(request));
    };

    final task = makeTask(fetcher: fetcher, total: data.length);
    addTearDown(() async {
      if (!controller.isClosed) await controller.close();
    });

    await task.start();
    await _waitFor(() => task.snapshot().cachedChunks == 1);
    await Future<void>.delayed(const Duration(milliseconds: 20));
    await task.cancel();

    final snapshot = task.snapshot();
    expect(snapshot.state, AudioStreamTaskState.paused);
    expect(aborted, isTrue);
    expect(await store.has(0), isTrue);
    expect(await store.has(1), isFalse);
    expect(await store.diskBytes(), 4);

    final names = await tempDir
        .list()
        .map((entity) => p.basename(entity.path))
        .toList();
    expect(names.where((name) => name.endsWith('.part')), isEmpty);
  });

  test('重启后扫描目录，已完成块不重下', () async {
    final data = _payload(24);
    final firstFetcher = FakeRangeFetcher(data);
    final first = makeTask(fetcher: firstFetcher, total: data.length);

    await first.start();
    await first.completion.timeout(const Duration(seconds: 3));
    await first.dispose();

    final secondFetcher = FakeRangeFetcher(data);
    final second = makeTask(fetcher: secondFetcher, total: data.length);

    await second.start();
    await second.completion.timeout(const Duration(seconds: 3));

    expect(second.snapshot().state, AudioStreamTaskState.complete);
    expect(second.snapshot().cachedChunks, 6);
    expect(secondFetcher.requests, isEmpty);
  });

  test('单曲预算达到后停止 fill，ensureComplete 再拉完整首', () async {
    final data = _payload(64);
    final fetcher = FakeRangeFetcher(data);
    final task = AudioStreamTask(
      key: 'budget',
      store: store,
      urlProvider: () async => 'http://fake.local/audio.m4a',
      totalBytes: data.length,
      chunkSize: 4,
      maxRunChunks: 2,
      maxCacheBytes: 12,
      retryDelay: Duration.zero,
      requestTimeout: const Duration(seconds: 2),
      idleTimeout: const Duration(seconds: 2),
      fetcher: fetcher,
      log: (_) {},
    );

    await task.start();
    await _waitFor(() => task.snapshot().cachedChunks >= 4);
    await Future<void>.delayed(const Duration(milliseconds: 30));

    final limited = task.snapshot();
    expect(limited.cachedChunks, 4, reason: '12 B 预算下最多再超一个 run');
    expect(limited.cachedChunks, lessThan(limited.chunkCount));
    expect(limited.state, AudioStreamTaskState.running);

    await task.ensureComplete().timeout(const Duration(seconds: 3));
    final complete = task.snapshot();
    expect(complete.state, AudioStreamTaskState.complete);
    expect(complete.cachedChunks, complete.chunkCount);
    expect(complete.cachedBytes, data.length);
  });

  test('readAllBytes 顺序返回完整音频，未完成时拒绝导出', () async {
    final data = _payload(24);
    final fetcher = FakeRangeFetcher(data);
    final task = makeTask(fetcher: fetcher, total: data.length);

    final incomplete = <int>[];
    await expectLater(
      task.readAllBytes().forEach(incomplete.addAll),
      throwsStateError,
    );

    await task.start();
    await task.completion.timeout(const Duration(seconds: 3));

    final out = <int>[];
    await for (final chunk in task.readAllBytes()) {
      out.addAll(chunk);
    }
    expect(out, data);
  });

  test('完成时写完成标记，dispose 后仍可供下次启动转正', () async {
    final data = _payload(16);
    final task = makeTask(fetcher: FakeRangeFetcher(data), total: data.length);

    await task.start();
    await task.completion.timeout(const Duration(seconds: 3));

    for (var i = 0; i < 100; i++) {
      if (await store.completedTotalBytes() == data.length) break;
      await Future<void>.delayed(const Duration(milliseconds: 5));
    }
    expect(await store.completedTotalBytes(), data.length);

    await task.dispose();
    expect(await store.completedTotalBytes(), data.length);
    expect(await store.isExported(), isFalse);
  });

  test('readRange 取消后 activeReaders 归零，可以等待释放', () async {
    final data = _payload(16);
    final task = makeTask(fetcher: FakeRangeFetcher(data), total: data.length);
    await task.start();
    await task.completion.timeout(const Duration(seconds: 3));

    // 收到第一块就暂停，让响应保持打开，才能观察到 reader 计数。
    late StreamSubscription<List<int>> subscription;
    subscription = task.readRange(0, data.length - 1).listen((_) {
      subscription.pause();
    });
    await _waitFor(() => task.activeReaders == 1);
    await subscription.cancel();
    await _waitFor(() => task.activeReaders == 0);
    await task.waitForReaders(timeout: const Duration(seconds: 1));
  });

  test('cancel 后新 task 从第一个缺口继续，不重下已完成块', () async {
    final data = _payload(16);
    final firstFetcher = FakeRangeFetcher(data);
    final controller = StreamController<List<int>>();
    firstFetcher.onFetch = (request) {
      if (request.sequence == 0) {
        controller.add(data.sublist(0, 4));
        return Future<RangeResponse>.value(
          RangeResponse(
            statusCode: 206,
            body: controller.stream,
            totalBytes: data.length,
            rangeStart: 0,
            rangeEnd: 15,
            contentLength: 16,
            abort: () async {
              if (!controller.isClosed) {
                controller.addError(StateError('aborted'));
              }
            },
          ),
        );
      }
      return Future<RangeResponse>.value(firstFetcher.responseFor(request));
    };

    final first = makeTask(fetcher: firstFetcher, total: data.length);
    addTearDown(() async {
      if (!controller.isClosed) await controller.close();
    });

    await first.start();
    await _waitFor(() => first.snapshot().cachedChunks == 1);
    await first.cancel();

    final secondFetcher = FakeRangeFetcher(data);
    final second = makeTask(fetcher: secondFetcher, total: data.length);
    await second.start();
    await second.completion.timeout(const Duration(seconds: 3));

    expect(second.snapshot().isComplete, isTrue);
    expect(secondFetcher.requests.first.start, 4, reason: '块 0 已有，不应重拉');
    expect(await store.read(0, 0, 4), data.sublist(0, 4));
  });
}
