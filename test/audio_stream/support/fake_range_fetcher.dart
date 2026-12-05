import 'dart:async';
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:bilimusic/core/audio/stream/range_fetcher.dart';

/// 一次 fake Range 请求。
final class FakeRangeRequest {
  const FakeRangeRequest({
    required this.sequence,
    required this.uri,
    required this.start,
    required this.end,
    required this.headers,
  });

  final int sequence;
  final Uri uri;
  final int start;
  final int end;
  final Map<String, String> headers;

  @override
  String toString() =>
      'FakeRangeRequest#$sequence ${uri.host}${uri.path} bytes=$start-$end';
}

typedef FakeRangeHandler = Future<RangeResponse> Function(
  FakeRangeRequest request,
);

/// 内存 Range 源。
///
/// 默认回复 206 + 正确的 `Content-Range`；测试可以用 [onFetch] 注入 403、
/// 短包、挂起的 body 等行为。[responseFor] 保留默认构造，方便 handler
/// 只改一个维度。
final class FakeRangeFetcher implements RangeFetcher {
  FakeRangeFetcher(
    this.bytes, {
    int? total,
    this.blockSize = 4096,
    this.delay = Duration.zero,
  }) : total = total ?? bytes.length;

  Uint8List bytes;

  /// 服务端声称的总长度；可以故意和 [bytes] 长度不一致。
  int total;

  int blockSize;
  Duration delay;

  FakeRangeHandler? onFetch;
  final List<FakeRangeRequest> requests = <FakeRangeRequest>[];
  bool closed = false;

  @override
  Future<RangeResponse> fetch(
    Uri uri, {
    required int start,
    required int end,
    Map<String, String> headers = const <String, String>{},
  }) async {
    final request = FakeRangeRequest(
      sequence: requests.length,
      uri: uri,
      start: start,
      end: end,
      headers: headers,
    );
    requests.add(request);
    final handler = onFetch;
    if (handler != null) return handler(request);
    return responseFor(request);
  }

  /// 默认 206 应答。`bodyLimit` 用来模拟短包（Content-Length 仍按完整
  /// 范围填写，body 提前结束）；`totalOverride` 用来模拟总长度变化。
  RangeResponse responseFor(
    FakeRangeRequest request, {
    int? totalOverride,
    int? bodyLimit,
    bool ignoreRange = false,
  }) {
    final effectiveTotal = totalOverride ?? total;

    if (ignoreRange) {
      return RangeResponse(
        statusCode: 200,
        body: _body(0, bytes.length - 1),
        contentLength: bytes.length,
        totalBytes: bytes.length,
      );
    }

    if (request.start >= effectiveTotal) {
      return RangeResponse(
        statusCode: 416,
        body: Stream<List<int>>.empty(),
        contentLength: 0,
        totalBytes: effectiveTotal,
      );
    }

    final realEnd = math.min(request.end, effectiveTotal - 1);
    final bodyEnd = bodyLimit == null
        ? realEnd
        : math.min(realEnd, request.start + bodyLimit - 1);
    return RangeResponse(
      statusCode: 206,
      body: _body(request.start, bodyEnd),
      totalBytes: effectiveTotal,
      rangeStart: request.start,
      rangeEnd: realEnd,
      contentLength: realEnd - request.start + 1,
    );
  }

  Stream<List<int>> _body(int start, int end) async* {
    var pos = start;
    while (pos <= end) {
      final next = math.min(pos + blockSize, end + 1);
      yield Uint8List.sublistView(bytes, pos, next);
      pos = next;
      if (delay > Duration.zero) {
        await Future<void>.delayed(delay);
      }
    }
  }

  @override
  Future<void> close() async {
    closed = true;
  }
}
