import 'dart:async';
import 'dart:io';
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';

import 'package:bilimusic/core/audio/stream/audio_stream_task.dart';
import 'package:bilimusic/core/audio/stream/chunk_store.dart';
import 'package:bilimusic/core/audio/stream/local_audio_server.dart';
import 'package:bilimusic/core/audio/stream/range_fetcher.dart';
import 'package:bilimusic/core/audio/stream/range_header.dart';

import 'support/fake_cdn_server.dart';
import 'support/fake_range_fetcher.dart';

/// 可控制「总长度何时可知」「某次读何时放行」的内存字节源。
final class _TestSource implements AudioStreamSource {
  _TestSource(this.bytes);

  final Uint8List bytes;

  /// 非 null 时 [totalBytes] 等它完成。
  Completer<int>? totalGate;

  /// 非 null 时下一次 [readRange] 等它完成；用一次后清空。
  Completer<void>? readGate;

  /// 第一次进入 [readRange] 时完成，用来确认服务器已经接住请求。
  Completer<void>? readStarted;

  final List<ByteRange> reads = <ByteRange>[];

  @override
  Future<int> get totalBytes =>
      totalGate?.future ?? Future<int>.value(bytes.length);

  @override
  Stream<List<int>> readRange(int start, int end) async* {
    reads.add(ByteRange(start, end));
    final started = readStarted;
    if (started != null && !started.isCompleted) {
      readStarted = null;
      started.complete();
    }
    final gate = readGate;
    if (gate != null) {
      await gate.future;
      readGate = null;
    }
    var pos = start;
    while (pos <= end) {
      final next = math.min(pos + 4096, end + 1);
      yield bytes.sublist(pos, next);
      pos = next;
    }
  }
}

Uint8List _payload(int length) =>
    Uint8List.fromList(List<int>.generate(length, (i) => i % 251));

Future<Uint8List> _readBody(HttpClientResponse response) async {
  final builder = BytesBuilder(copy: false);
  await for (final chunk in response) {
    builder.add(chunk);
  }
  return builder.takeBytes();
}

Future<HttpClientResponse> _get(
  HttpClient client,
  Uri uri, {
  String? range,
  String method = 'GET',
}) async {
  final request = method == 'HEAD'
      ? await client.headUrl(uri)
      : await client.getUrl(uri);
  if (range != null) request.headers.set(HttpHeaders.rangeHeader, range);
  return request.close();
}

void main() {
  late LocalAudioServer server;
  late HttpClient client;
  late String baseUrl;

  setUp(() async {
    server = LocalAudioServer(
      totalTimeout: const Duration(seconds: 2),
      log: (_) {},
    );
    await server.start();
    client = HttpClient();
    baseUrl = 'http://127.0.0.1:${server.port}';
  });

  tearDown(() async {
    client.close(force: true);
    await server.close();
  });

  Future<PublishedAudioStream> publish(AudioStreamSource source) =>
      server.publish(source);

  test('HEAD 返回长度、Range 支持与音频类型', () async {
    final published = await publish(_TestSource(_payload(1000)));
    final response = await _get(client, published.uri, method: 'HEAD');

    expect(response.statusCode, HttpStatus.ok);
    expect(response.contentLength, 1000);
    expect(response.headers.value(HttpHeaders.acceptRangesHeader), 'bytes');
    expect(response.headers.contentType?.mimeType, 'audio/mp4');
    expect(await _readBody(response), isEmpty);
  });

  test('GET 无 Range 返回完整 200', () async {
    final bytes = _payload(1000);
    final published = await publish(_TestSource(bytes));
    final response = await _get(client, published.uri);

    expect(response.statusCode, HttpStatus.ok);
    expect(response.contentLength, 1000);
    expect(await _readBody(response), bytes);
  });

  test('GET bytes=a-b 返回 206 与精确范围', () async {
    final bytes = _payload(1000);
    final published = await publish(_TestSource(bytes));
    final response = await _get(client, published.uri, range: 'bytes=100-199');

    expect(response.statusCode, HttpStatus.partialContent);
    expect(
      response.headers.value(HttpHeaders.contentRangeHeader),
      'bytes 100-199/1000',
    );
    expect(response.contentLength, 100);
    expect(await _readBody(response), bytes.sublist(100, 200));
  });

  test('GET bytes=a- 与 bytes=-n', () async {
    final bytes = _payload(1000);
    final published = await publish(_TestSource(bytes));

    final openEnded = await _get(client, published.uri, range: 'bytes=900-');
    expect(openEnded.statusCode, HttpStatus.partialContent);
    expect(
      openEnded.headers.value(HttpHeaders.contentRangeHeader),
      'bytes 900-999/1000',
    );
    expect(await _readBody(openEnded), bytes.sublist(900));

    final suffix = await _get(client, published.uri, range: 'bytes=-10');
    expect(suffix.statusCode, HttpStatus.partialContent);
    expect(
      suffix.headers.value(HttpHeaders.contentRangeHeader),
      'bytes 990-999/1000',
    );
    expect(await _readBody(suffix), bytes.sublist(990));
  });

  test('越界 Range 与多段 Range 返回 416', () async {
    final published = await publish(_TestSource(_payload(1000)));

    for (final header in <String>[
      'bytes=1000-',
      'bytes=0-1,5-6',
      'items=0-1',
    ]) {
      final response = await _get(client, published.uri, range: header);
      expect(response.statusCode, 416, reason: header);
      expect(
        response.headers.value(HttpHeaders.contentRangeHeader),
        'bytes */1000',
        reason: header,
      );
      await _readBody(response);
    }
  });

  test('未知 token 返回 404，非 GET/HEAD 返回 405', () async {
    final missing = await _get(client, Uri.parse('$baseUrl/audio/deadbeef'));
    expect(missing.statusCode, HttpStatus.notFound);
    await _readBody(missing);

    final published = await publish(_TestSource(_payload(100)));
    final request = await client.postUrl(published.uri);
    final response = await request.close();
    expect(response.statusCode, HttpStatus.methodNotAllowed);
    await _readBody(response);
  });

  test('total 未就绪时先等长度，再发响应头', () async {
    final source = _TestSource(_payload(1000));
    source.totalGate = Completer<int>();
    final published = await publish(source);

    var headersDone = false;
    final responseFuture = _get(client, published.uri)
      ..then((_) => headersDone = true);
    await Future<void>.delayed(const Duration(milliseconds: 150));
    expect(headersDone, isFalse, reason: '总长度未知时不应提前回响应头');

    source.totalGate!.complete(1000);
    final response = await responseFuture;
    expect(response.statusCode, HttpStatus.ok);
    expect(await _readBody(response), source.bytes);
  });

  test('缺块时 body 等待，源放行后继续', () async {
    final bytes = _payload(1000);
    final source = _TestSource(bytes);
    source.readGate = Completer<void>();
    source.readStarted = Completer<void>();
    final published = await publish(source);

    var headersDone = false;
    final responseFuture = _get(client, published.uri, range: 'bytes=0-99')
      ..then((_) => headersDone = true);
    await source.readStarted!.future;

    // 源在等块时 body / 响应头都还不能完成；放行后才一起到达。
    await Future<void>.delayed(const Duration(milliseconds: 150));
    expect(headersDone, isFalse, reason: '源未放行前不应回响应');

    source.readGate!.complete();
    final response = await responseFuture;
    expect(response.statusCode, HttpStatus.partialContent);
    expect(await _readBody(response), bytes.sublist(0, 100));
  });

  test('AudioStreamTask 作为源：Range 请求驱动分块落盘', () async {
    final data = _payload(64 * 1024);
    const chunkSize = 8 * 1024;
    final fetcher = FakeRangeFetcher(data, blockSize: 1024);
    final firstBody = StreamController<List<int>>();
    final firstStarted = Completer<void>();
    final firstAborted = Completer<void>();

    fetcher.onFetch = (request) {
      if (request.sequence == 0) {
        if (!firstStarted.isCompleted) firstStarted.complete();
        return Future<RangeResponse>.value(
          RangeResponse(
            statusCode: HttpStatus.partialContent,
            body: firstBody.stream,
            totalBytes: data.length,
            rangeStart: 0,
            rangeEnd: chunkSize - 1,
            contentLength: chunkSize,
            abort: () async {
              if (!firstBody.isClosed) {
                firstBody.addError(StateError('aborted'));
              }
              if (!firstAborted.isCompleted) firstAborted.complete();
            },
          ),
        );
      }
      return Future<RangeResponse>.value(fetcher.responseFor(request));
    };

    final tempDir = await Directory.systemTemp.createTemp(
      'audio_stream_server_',
    );
    final task = AudioStreamTask(
      key: 'server-integration',
      store: DirectoryChunkStore(tempDir),
      urlProvider: () async => 'http://fake.local/audio.m4a',
      totalBytes: data.length,
      chunkSize: chunkSize,
      maxRunChunks: 1,
      readAheadChunks: 1,
      retryDelay: Duration.zero,
      fetcher: fetcher,
    );

    addTearDown(() async {
      await task.dispose();
      if (!firstBody.isClosed) await firstBody.close();
      try {
        await tempDir.delete(recursive: true);
      } on FileSystemException {
        // Windows 上偶发占用；测试收尾不掩盖断言。
      }
    });

    await task.start();
    await firstStarted.future.timeout(const Duration(seconds: 3));

    final published = await publish(task);
    final start = chunkSize * 4 + 123;
    final end = chunkSize * 5 + 456;
    final response = await _get(
      client,
      published.uri,
      range: 'bytes=$start-$end',
    );

    expect(response.statusCode, HttpStatus.partialContent);
    expect(
      response.headers.value(HttpHeaders.contentRangeHeader),
      'bytes $start-$end/${data.length}',
    );
    expect(await _readBody(response), data.sublist(start, end + 1));
    await firstAborted.future.timeout(const Duration(seconds: 3));
    expect(fetcher.requests[1].start, chunkSize * 4);
    expect(fetcher.requests[2].start, chunkSize * 5);
    expect(task.snapshot().cachedChunks, greaterThanOrEqualTo(2));
  });

  test('AudioStreamTask + 真实 HTTP CDN：Range 落盘后按字节返回', () async {
    final data = _payload(96 * 1024);
    final cdn = FakeCdnServer(data, bodyChunkSize: 4 * 1024);
    await cdn.start();
    final tempDir = await Directory.systemTemp.createTemp(
      'audio_stream_server_http_',
    );
    final task = AudioStreamTask(
      key: 'server-http',
      store: DirectoryChunkStore(tempDir),
      urlProvider: () async => cdn.uri.toString(),
      totalBytes: data.length,
      chunkSize: 8 * 1024,
      maxRunChunks: 4,
      retryDelay: Duration.zero,
    );

    addTearDown(() async {
      await task.dispose();
      await cdn.close();
      try {
        await tempDir.delete(recursive: true);
      } on FileSystemException {
        // Windows 上偶发占用；测试收尾不掩盖断言。
      }
    });

    await task.start();
    final published = await publish(task);
    const start = 12345;
    const end = 54321;
    final response = await _get(
      client,
      published.uri,
      range: 'bytes=$start-$end',
    );

    expect(response.statusCode, HttpStatus.partialContent);
    expect(
      response.headers.value(HttpHeaders.contentRangeHeader),
      'bytes $start-$end/${data.length}',
    );
    expect(await _readBody(response), data.sublist(start, end + 1));
    expect(
      cdn.requests.every(
        (request) => request.status == HttpStatus.partialContent,
      ),
      isTrue,
      reason: '分片任务应只向 CDN 发 Range 请求',
    );
    expect(task.snapshot().cachedBytes, greaterThan(0));
  });

  test('超过并发上限返回 503，释放后恢复', () async {
    await server.close();
    server = LocalAudioServer(maxConnections: 1);
    await server.start();
    baseUrl = 'http://127.0.0.1:${server.port}';

    final source = _TestSource(_payload(8192));
    source.readGate = Completer<void>();
    source.readStarted = Completer<void>();
    final published = await publish(source);

    final firstClient = HttpClient();
    addTearDown(() => firstClient.close(force: true));
    final firstResponseFuture = _get(
      firstClient,
      published.uri,
      range: 'bytes=0-1023',
    );
    await source.readStarted!.future;

    final secondClient = HttpClient();
    addTearDown(() => secondClient.close(force: true));
    final secondResponse = await _get(
      secondClient,
      published.uri,
      range: 'bytes=0-1023',
    );
    expect(secondResponse.statusCode, HttpStatus.serviceUnavailable);
    await _readBody(secondResponse);

    source.readGate!.complete();
    final firstResponse = await firstResponseFuture;
    expect(firstResponse.statusCode, HttpStatus.partialContent);
    expect((await _readBody(firstResponse)).length, 1024);
  });

  test('客户端中途断开不影响后续请求', () async {
    final source = _TestSource(_payload(64 * 1024));
    source.readGate = Completer<void>();
    source.readStarted = Completer<void>();
    final published = await publish(source);

    final doomedClient = HttpClient();
    final doomedResponse = () async {
      try {
        return await _get(doomedClient, published.uri);
      } catch (_) {
        // 预期：连接在响应头之前被客户端关掉。
        return null;
      }
    }();
    await source.readStarted!.future;
    try {
      doomedClient.close(force: true);
    } catch (_) {
      // 同上。
    }

    source.readGate!.complete();
    // 让服务器处理写失败并释放并发槽。
    await Future<void>.delayed(const Duration(milliseconds: 300));
    final doomed = await doomedResponse;
    if (doomed != null) {
      try {
        await _readBody(doomed);
      } catch (_) {
        // 同上。
      }
    }

    final head = await _get(client, published.uri, method: 'HEAD');
    expect(head.statusCode, HttpStatus.ok);
    expect(head.contentLength, 64 * 1024);
  });
}
