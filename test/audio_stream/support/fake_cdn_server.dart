import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:bilimusic/core/audio/stream/range_header.dart';

/// 一次 fake CDN 请求的记录，供测试断言分片任务实际发了什么 Range。
final class FakeCdnRequest {
  const FakeCdnRequest({
    required this.method,
    required this.rangeHeader,
    required this.status,
    this.start,
    this.end,
  });

  final String method;
  final String? rangeHeader;
  final int status;
  final int? start;
  final int? end;

  @override
  String toString() =>
      'FakeCdnRequest($method, range=$rangeHeader, status=$status, '
      'start=$start, end=$end)';
}

/// 支持 206 / HEAD 的最小 fake CDN。
///
/// 只服务一段内存字节；`bodyChunkSize` + `chunkDelay` 用来模拟真实网络，
/// 让分片任务不会在起播瞬间把整份文件吞完。
final class FakeCdnServer {
  FakeCdnServer(
    this.bytes, {
    this.bodyChunkSize = 32 * 1024,
    this.chunkDelay = Duration.zero,
    this.path = '/audio.m4a',
    this.contentType = 'audio/mp4',
  });

  final Uint8List bytes;
  final int bodyChunkSize;
  final Duration chunkDelay;
  final String path;
  final String contentType;

  final List<FakeCdnRequest> requests = <FakeCdnRequest>[];
  HttpServer? _server;
  StreamSubscription<HttpRequest>? _subscription;

  Uri get uri {
    final server = _server;
    if (server == null) throw StateError('FakeCdnServer 未启动');
    return Uri(
      scheme: 'http',
      host: InternetAddress.loopbackIPv4.address,
      port: server.port,
      path: path,
    );
  }

  Future<void> start() async {
    if (_server != null) return;
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    _server = server;
    _subscription = server.listen(
      (request) => unawaited(_handle(request)),
      onError: (Object _) {},
      cancelOnError: false,
    );
  }

  Future<void> close() async {
    await _subscription?.cancel();
    _subscription = null;
    final server = _server;
    _server = null;
    await server?.close(force: true);
  }

  Future<void> _handle(HttpRequest request) async {
    final response = request.response;
    try {
      if (request.uri.path != path) {
        response.statusCode = HttpStatus.notFound;
        await response.close();
        return;
      }
      if (request.method != 'HEAD' && request.method != 'GET') {
        response.statusCode = HttpStatus.methodNotAllowed;
        await response.close();
        return;
      }

      final total = bytes.length;
      final rangeHeader = request.headers.value(HttpHeaders.rangeHeader);
      ByteRange? range;
      try {
        range = ByteRangeParser.parse(rangeHeader, total: total);
      } on ByteRangeException {
        requests.add(
          FakeCdnRequest(
            method: request.method,
            rangeHeader: rangeHeader,
            status: HttpStatus.requestedRangeNotSatisfiable,
          ),
        );
        response.statusCode = HttpStatus.requestedRangeNotSatisfiable;
        response.headers.set(HttpHeaders.contentRangeHeader, 'bytes */$total');
        await response.close();
        return;
      }

      final start = range?.start ?? 0;
      final end = range?.end ?? total - 1;
      final status = range == null ? HttpStatus.ok : HttpStatus.partialContent;
      requests.add(
        FakeCdnRequest(
          method: request.method,
          rangeHeader: rangeHeader,
          status: status,
          start: start,
          end: end,
        ),
      );

      response.statusCode = status;
      response.headers.contentType = ContentType.parse(contentType);
      response.headers.set(HttpHeaders.acceptRangesHeader, 'bytes');
      if (range != null) {
        response.headers.set(
          HttpHeaders.contentRangeHeader,
          'bytes $start-$end/$total',
        );
      }
      response.contentLength = end - start + 1;

      if (request.method == 'HEAD') {
        await response.close();
        return;
      }

      response.bufferOutput = false;
      var pos = start;
      while (pos <= end) {
        final next = pos + bodyChunkSize > end + 1
            ? end + 1
            : pos + bodyChunkSize;
        response.add(bytes.sublist(pos, next));
        await response.flush();
        pos = next;
        if (chunkDelay > Duration.zero) {
          await Future<void>.delayed(chunkDelay);
        }
      }
      await response.close();
    } catch (_) {
      // 客户端断开 / 测试收尾：不把 fake CDN 的异常抛到 zone 外。
      try {
        await response.close();
      } catch (_) {}
    }
  }
}
