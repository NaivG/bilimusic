/// 音频流的 HTTP Range 拉取抽象。
///
/// `AudioStreamTask` 只依赖 [RangeFetcher]，单元测试可以注入可控的 fake；
/// 生产实现 [HttpRangeFetcher] 是唯一直接接触 CDN 的地方。
library;

// 私有字段无法用 `this._abort` 初始化；保留 abort 回调参数。
// ignore_for_file: prefer_initializing_formals

import 'dart:async';
import 'dart:io';

import 'content_range.dart';

/// 一次 Range 响应的元数据与 body。
///
/// body 只能被消费一次。调用方在读 body 时用 [abort] 取消在途请求
/// （切歌 / seek 需要立刻停止旧请求时）。
final class RangeResponse {
  RangeResponse({
    required this.statusCode,
    required this.body,
    this.totalBytes,
    this.rangeStart,
    this.rangeEnd,
    this.contentLength = -1,
    Future<void> Function()? abort,
  }) : _abort = abort;

  /// HTTP 状态码。
  final int statusCode;

  /// 响应体；206 时从 [rangeStart] 开始。
  final Stream<List<int>> body;

  /// 从 `Content-Range` 解析的总长度；未知为 null。
  final int? totalBytes;

  /// `Content-Range` 的起点；200/416 时通常为 null。
  final int? rangeStart;

  /// `Content-Range` 的终点；未知为 null。
  final int? rangeEnd;

  /// `Content-Length`；未知为 -1。
  final int contentLength;

  final Future<void> Function()? _abort;

  /// 取消这次请求。实现必须幂等，并且不能让异常漏到调用方。
  Future<void> abort() async {
    try {
      await _abort?.call();
    } on Object {
      // 客户端已经断开 / 请求已经结束：取消失败没有补救动作。
    }
  }
}

/// HTTP Range 客户端抽象。
abstract interface class RangeFetcher {
  /// 请求闭区间 `[start, end]`。
  Future<RangeResponse> fetch(
    Uri uri, {
    required int start,
    required int end,
    Map<String, String> headers = const <String, String>{},
  });

  /// 释放底层连接池。
  Future<void> close();
}

/// 基于 `dart:io` 的默认实现。
final class HttpRangeFetcher implements RangeFetcher {
  HttpRangeFetcher({HttpClient? client}) : _client = client ?? HttpClient() {
    _client.autoUncompress = false;
  }

  final HttpClient _client;
  bool _closed = false;

  @override
  Future<RangeResponse> fetch(
    Uri uri, {
    required int start,
    required int end,
    Map<String, String> headers = const <String, String>{},
  }) async {
    if (_closed) {
      throw StateError('HttpRangeFetcher 已关闭');
    }

    final request = await _client.getUrl(uri);
    try {
      headers.forEach((name, value) {
        request.headers.set(name, value);
      });
      request.headers.set(HttpHeaders.rangeHeader, 'bytes=$start-$end');

      final response = await request.close();
      final contentRange = ContentRange.parse(
        response.headers.value(HttpHeaders.contentRangeHeader),
      );
      final total =
          contentRange?.total ??
          (response.statusCode == HttpStatus.ok && response.contentLength > 0
              ? response.contentLength
              : null);

      return RangeResponse(
        statusCode: response.statusCode,
        body: response,
        totalBytes: total,
        rangeStart: contentRange?.start,
        rangeEnd: contentRange?.end,
        contentLength: response.contentLength,
        abort: () async {
          request.abort();
        },
      );
    } on Object {
      try {
        request.abort();
      } on Object {
        // 已经失败/断开。
      }
      rethrow;
    }
  }

  @override
  Future<void> close() async {
    if (_closed) return;
    _closed = true;
    _client.close(force: true);
  }
}
