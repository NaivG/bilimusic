import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';

import 'package:bilimusic/core/audio/stream/audio_stream_task.dart';
import 'package:bilimusic/core/audio/stream/chunk_store.dart';
import 'package:bilimusic/core/audio/stream/range_fetcher.dart';

import 'support/fake_cdn_server.dart';

Uint8List _payload(int length) =>
    Uint8List.fromList(List<int>.generate(length, (i) => (i * 11 + 5) % 251));

Future<List<int>> _readAll(Stream<List<int>> stream) async {
  final out = <int>[];
  await for (final chunk in stream) {
    out.addAll(chunk);
  }
  return out;
}

void main() {
  late FakeCdnServer cdn;
  late HttpRangeFetcher fetcher;
  final data = _payload(64 * 1024);

  setUp(() async {
    cdn = FakeCdnServer(data, bodyChunkSize: 16 * 1024);
    await cdn.start();
    fetcher = HttpRangeFetcher();
  });

  tearDown(() async {
    await fetcher.close();
    await cdn.close();
  });

  test('HttpRangeFetcher 解析 206 的元数据并读取精确范围', () async {
    final response = await fetcher.fetch(
      cdn.uri,
      start: 1000,
      end: 1999,
      headers: const <String, String>{
        HttpHeaders.userAgentHeader: 'BiliMusic-Test',
        HttpHeaders.refererHeader: 'https://www.bilibili.com',
      },
    );

    expect(response.statusCode, HttpStatus.partialContent);
    expect(response.rangeStart, 1000);
    expect(response.rangeEnd, 1999);
    expect(response.totalBytes, data.length);
    expect(response.contentLength, 1000);
    expect(await _readAll(response.body), data.sublist(1000, 2000));
  });

  test('HttpRangeFetcher 解析 416 的 total', () async {
    final response = await fetcher.fetch(
      cdn.uri,
      start: data.length,
      end: data.length + 99,
    );

    expect(response.statusCode, HttpStatus.requestedRangeNotSatisfiable);
    expect(response.totalBytes, data.length);
    await response.body.drain<void>();
  });

  test('AudioStreamTask + 真实 HTTP Range 源顺序填满分片', () async {
    final tempDir = await Directory.systemTemp.createTemp('audio_stream_http_');
    final store = DirectoryChunkStore(tempDir);
    final task = AudioStreamTask(
      key: 'http-test',
      store: store,
      urlProvider: () async => cdn.uri.toString(),
      chunkSize: 8 * 1024,
      maxRunChunks: 4,
      retryDelay: Duration.zero,
    );

    try {
      await task.start();
      await task.completion.timeout(const Duration(seconds: 5));

      expect(task.snapshot().state, AudioStreamTaskState.complete);
      expect(task.snapshot().totalBytes, data.length);
      expect(task.snapshot().cachedBytes, data.length);
      expect(
        cdn.requests.every(
          (request) => request.status == HttpStatus.partialContent,
        ),
        isTrue,
      );

      final first = await store.read(0, 0, 8 * 1024);
      expect(first, data.sublist(0, 8 * 1024));
    } finally {
      await task.dispose();
      try {
        await tempDir.delete(recursive: true);
      } on FileSystemException {
        // Windows 上偶发占用；不掩盖测试断言。
      }
    }
  });
}
