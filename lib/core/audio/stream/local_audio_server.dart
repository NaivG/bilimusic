import 'dart:async';
import 'dart:io';
import 'dart:math';

import 'range_header.dart';

/// [LocalAudioServer] 暴露给 mpv 的字节源。
///
/// 服务器只关心「总长度」和「按范围读字节」，不关心这些字节来自 CDN、
/// 分片目录还是别的缓存后端。`AudioStreamTask` 实现了这个接口：
/// `readRange` 遇到未覆盖的块时注册 demand 并等待。
abstract interface class AudioStreamSource {
  /// 总字节数。允许晚于 [readRange] 完成（首个 206 才知道长度的情况）。
  Future<int> get totalBytes;

  /// 读取闭区间 `[start, end]` 的字节。必须按顺序产出，且总长度精确等于
  /// `end - start + 1`；缺块时允许 await，服务器会保持 HTTP body 不前进。
  Stream<List<int>> readRange(int start, int end);
}

/// 一次 [LocalAudioServer.publish] 的句柄。
final class PublishedAudioStream {
  const PublishedAudioStream({required this.token, required this.uri});

  /// 128-bit 随机 token，只存在于内存。
  final String token;

  /// 交给 mpv 的 loopback 地址。
  final Uri uri;

  String get url => uri.toString();
}

/// 仅绑定 loopback 的音频 HTTP 端点。
///
/// 职责只有一个：把 [AudioStreamSource] 的字节按 mpv 能理解的 HTTP
/// `Range` 语义连续暴露出去。它不决定下载顺序、不组装文件、不碰播放器
/// 状态。多段 Range 不支持（mpv 不会发），按 416 处理。
final class LocalAudioServer {
  LocalAudioServer({
    this.maxConnections = 4,
    this.totalTimeout = const Duration(seconds: 15),
    this.log,
  });

  /// 同时服务的请求上限；超出的请求回 503。mpv 通常只开 1~2 条连接，
  /// 但尾部 `moov` 与 `0-` 可能并发，留一点余量。
  final int maxConnections;

  /// 等待 [AudioStreamSource.totalBytes] 的上限；超时回 502。
  final Duration totalTimeout;

  /// 诊断日志；不会打印 token。
  final void Function(String message)? log;

  HttpServer? _server;
  Future<void>? _starting;
  final Map<String, _PublishedSource> _sources = <String, _PublishedSource>{};
  final Random _random = Random.secure();
  int _activeConnections = 0;
  bool _closed = false;

  bool get isRunning => _server != null;

  int? get port => _server?.port;

  int get activeConnections => _activeConnections;

  /// 绑定 `127.0.0.1:0`。幂等；重复调用共享同一次 bind。
  Future<void> start() {
    if (_closed) {
      return Future<void>.error(StateError('LocalAudioServer 已关闭'));
    }
    final running = _server;
    if (running != null) return Future<void>.value();
    return _starting ??= _bind().whenComplete(() => _starting = null);
  }

  Future<void> _bind() async {
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    server.autoCompress = false;
    _server = server;
    server.listen(
      (request) => unawaited(_handle(request)),
      onError: (Object error, StackTrace stack) {
        _log('server error: $error');
      },
      cancelOnError: false,
    );
    _log('listening on ${server.address.address}:${server.port}');
  }

  /// 注册一个字节源并返回 mpv 可访问的 URL。
  Future<PublishedAudioStream> publish(
    AudioStreamSource source, {
    String contentType = 'audio/mp4',
  }) async {
    await start();
    final server = _server;
    if (server == null) {
      throw StateError('LocalAudioServer 未启动');
    }
    final token = _newToken();
    final uri = Uri(
      scheme: 'http',
      host: InternetAddress.loopbackIPv4.address,
      port: server.port,
      pathSegments: <String>['audio', token],
    );
    _sources[token] = _PublishedSource(source, contentType);
    _log('published stream on port ${server.port}');
    return PublishedAudioStream(token: token, uri: uri);
  }

  /// 撤销一个 token；新请求立刻 404。已经开始的响应不会被这里掐断，
  /// 由调用方（切歌流程）自行停止读取 / 关闭源。
  Future<void> withdraw(String token) async {
    _sources.remove(token);
    _log('withdrew token');
  }

  /// 关闭监听并断开所有连接。
  Future<void> close() async {
    if (_closed) return;
    _closed = true;
    final server = _server;
    _server = null;
    _sources.clear();
    await server?.close(force: true);
    _log('closed');
  }

  // ── 请求处理 ────────────────────────────────────────────────────────────

  Future<void> _handle(HttpRequest request) async {
    try {
      if (request.method != 'GET' && request.method != 'HEAD') {
        await _sendStatus(request, HttpStatus.methodNotAllowed, 'method');
        return;
      }

      final token = _tokenOf(request.uri);
      final published = token == null ? null : _sources[token];
      if (published == null) {
        await _sendStatus(request, HttpStatus.notFound, 'unknown stream');
        return;
      }

      if (_activeConnections >= maxConnections) {
        _log('${request.method} -> 503 (too many connections)');
        await _sendStatus(request, HttpStatus.serviceUnavailable, 'busy');
        return;
      }

      _activeConnections++;
      try {
        await _serve(request, published);
      } finally {
        _activeConnections--;
      }
    } catch (error) {
      // 请求在响应头之前就失败：尽量给客户端一个明确的 500；已经发过
      // 响应头时 [HttpResponse] 会忽略状态码修改，只记录日志。
      // 不打印 path：里面带 token。
      _log('unhandled ${request.method}: $error');
      try {
        await _sendStatus(request, HttpStatus.internalServerError, 'error');
      } catch (_) {
        // 客户端已断开。
      }
    }
  }

  Future<void> _serve(HttpRequest request, _PublishedSource published) async {
    final response = request.response;
    final source = published.source;

    int total;
    try {
      total = await source.totalBytes.timeout(totalTimeout);
    } on TimeoutException {
      _log('${request.method} -> 502 (total timeout)');
      await _sendStatus(request, HttpStatus.badGateway, 'length timeout');
      return;
    } catch (error) {
      _log('${request.method} -> 502 (total failed: $error)');
      await _sendStatus(request, HttpStatus.badGateway, 'length failed');
      return;
    }

    if (total <= 0) {
      _log('${request.method} -> 502 (invalid total $total)');
      await _sendStatus(request, HttpStatus.badGateway, 'invalid length');
      return;
    }

    final rangeHeader = request.headers.value(HttpHeaders.rangeHeader);
    ByteRange? range;
    try {
      range = ByteRangeParser.parse(rangeHeader, total: total);
    } on ByteRangeException catch (error) {
      _log(
        '${request.method} range="$rangeHeader" -> 416 (${error.problem.name})',
      );
      response.statusCode = HttpStatus.requestedRangeNotSatisfiable;
      response.headers.set(HttpHeaders.acceptRangesHeader, 'bytes');
      response.headers.set(HttpHeaders.contentRangeHeader, 'bytes */$total');
      response.contentLength = 0;
      await response.close();
      return;
    }

    final start = range?.start ?? 0;
    final end = range?.end ?? total - 1;
    final length = end - start + 1;

    response.statusCode = range == null
        ? HttpStatus.ok
        : HttpStatus.partialContent;
    response.headers.contentType = ContentType.parse(published.contentType);
    response.headers.set(HttpHeaders.acceptRangesHeader, 'bytes');
    if (range != null) {
      response.headers.set(
        HttpHeaders.contentRangeHeader,
        'bytes $start-$end/$total',
      );
    }
    response.contentLength = length;

    _log(
      '${request.method} ${range == null ? 'full' : range.toString()} '
      '-> ${response.statusCode} ($length/$total)',
    );

    if (request.method == 'HEAD') {
      await response.close();
      return;
    }

    // 让每个块直接出 socket，别把整段堆在 HttpResponse 缓冲区里。
    response.bufferOutput = false;
    var sent = 0;
    try {
      // 用 addStream 而不是手动 add + flush：Dart 的 HttpResponse 只有
      // 在第一次写 body 或绑定 stream 时才发送响应头；addStream 让第一
      // 个块到达时自动带出 Content-Length / Content-Range，后续块按
      // 背压逐块出 socket，不会把整段堆进 HttpResponse 缓冲区。
      await response.addStream(
        _validatedRange(source, start, end, length, (count) => sent = count),
      );
      await response.close();
    } on Object catch (error) {
      // 客户端中途 seek / 断开是常态：不要再把它当 server 错误。
      _log('client disconnected / source failed after $sent bytes: $error');
      try {
        await response.close();
      } catch (_) {
        // 已经断了。
      }
    }
  }

  /// 校验源返回的字节数，防止短读/超读把 HTTP body 写坏。
  Stream<List<int>> _validatedRange(
    AudioStreamSource source,
    int start,
    int end,
    int expected,
    void Function(int sent) onProgress,
  ) async* {
    var sent = 0;
    await for (final chunk in source.readRange(start, end)) {
      if (chunk.isEmpty) continue;
      if (sent + chunk.length > expected) {
        throw StateError(
          'source 返回超长数据: sent=$sent chunk=${chunk.length} '
          'expected=$expected',
        );
      }
      sent += chunk.length;
      onProgress(sent);
      yield chunk;
    }
    if (sent != expected) {
      throw StateError('source 短读: sent=$sent expected=$expected');
    }
  }

  Future<void> _sendStatus(
    HttpRequest request,
    int status,
    String message,
  ) async {
    final response = request.response;
    response.statusCode = status;
    final body = '$status $message';
    response.headers.contentType = ContentType.text;
    response.contentLength = body.length;
    if (request.method != 'HEAD') {
      response.write(body);
    }
    await response.close();
  }

  String? _tokenOf(Uri uri) {
    final segments = uri.pathSegments;
    if (segments.length != 2 || segments.first != 'audio') return null;
    final token = segments.last;
    return token.isEmpty ? null : token;
  }

  String _newToken() {
    final bytes = List<int>.generate(16, (_) => _random.nextInt(256));
    return bytes.map((byte) => byte.toRadixString(16).padLeft(2, '0')).join();
  }

  void _log(String message) => log?.call('[LocalAudioServer] $message');
}

final class _PublishedSource {
  const _PublishedSource(this.source, this.contentType);

  final AudioStreamSource source;
  final String contentType;
}
