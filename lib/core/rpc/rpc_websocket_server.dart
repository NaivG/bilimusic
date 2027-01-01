import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'json_rpc.dart';
import 'rpc_method_registry.dart';
import 'rpc_session.dart';

/// 只绑定 loopback 的 JSON-RPC 2.0 over WebSocket 服务器。
///
/// 一个文本帧是一条 JSON-RPC 请求或批量请求，响应通过同一连接回写。
/// 每条消息在独立异步任务里处理。服务端主动推送走 [emit] 或
/// [RpcSession.notify]，以 JSON-RPC 通知（无 id）发出；客户端用
/// [subscribeMethod] 订阅主题。
///
/// 鉴权在 WebSocket 升级前完成：`Authorization: Bearer <token>` 或
/// `?token=<token>`。token 由构造时生成，只在内存与发现文件里存在。
class RpcWebSocketServer {
  RpcWebSocketServer({
    required this.registry,
    this.path = '/rpc',
    this.requestedPort = 0,
    String? token,
    this.maxMessageBytes = 1024 * 1024,
    this.maxConnections = 32,
    this.onLog,
  }) : assert(path.startsWith('/'), 'path must start with /'),
       token = token ?? _generateToken() {
    _registerTransportMethods();
  }

  /// 内置订阅方法名。
  static const String subscribeMethod = 'rpc.subscribe';

  /// 内置取消订阅方法名。
  static const String unsubscribeMethod = 'rpc.unsubscribe';

  /// 服务端事件通知的 JSON-RPC method 名。
  ///
  /// 通知形状：`{"jsonrpc":"2.0","method":"event","params":{"topic":...,"data":...}}`。
  static const String eventMethod = 'event';

  final RpcMethodRegistry registry;
  final String path;
  final int requestedPort;
  final String token;
  final int maxMessageBytes;
  final int maxConnections;
  final void Function(String message)? onLog;

  HttpServer? _server;
  Future<void>? _starting;
  bool _closed = false;
  int _sessionSequence = 0;
  final Set<_WsRpcSession> _sessions = <_WsRpcSession>{};

  bool get isRunning => _server != null;

  int? get port => _server?.port;

  /// 握手用的 loopback WebSocket 地址；未启动时为 null。
  Uri? get uri {
    final server = _server;
    if (server == null) return null;
    return Uri(
      scheme: 'ws',
      host: InternetAddress.loopbackIPv4.address,
      port: server.port,
      path: path,
    );
  }

  int get sessionCount => _sessions.length;

  /// 绑定 `127.0.0.1:<requestedPort>`。幂等；启动后关闭再启动会抛
  /// [StateError]。
  Future<void> start() {
    if (_closed) {
      return Future<void>.error(StateError('RpcWebSocketServer 已关闭'));
    }
    if (_server != null) return Future<void>.value();
    return _starting ??= _bind().whenComplete(() => _starting = null);
  }

  Future<void> _bind() async {
    final server = await HttpServer.bind(
      InternetAddress.loopbackIPv4,
      requestedPort,
    );
    server.autoCompress = false;
    _server = server;
    server.listen(
      (request) => unawaited(_handleRequest(request)),
      onError: (Object error, StackTrace stack) {
        _log('server error: $error');
      },
      cancelOnError: false,
    );
    _log('listening on ws://${server.address.address}:${server.port}$path');
  }

  /// 向所有订阅了 [topic] 的连接推送一条事件通知。
  ///
  /// 没有连接订阅时空转；不可 JSON 编码的 [data] 会记录日志并跳过。
  void emit(String topic, Object? data) {
    if (topic.isEmpty) return;
    final payload = <String, Object?>{'topic': topic, 'data': data};
    for (final session in List<_WsRpcSession>.of(_sessions)) {
      if (session.isOpen && session.topics.contains(topic)) {
        session.notify(eventMethod, payload);
      }
    }
  }

  /// 关闭监听与所有连接。幂等。
  Future<void> close() async {
    if (_closed) return;
    _closed = true;
    final server = _server;
    _server = null;
    final sessions = List<_WsRpcSession>.of(_sessions);
    _sessions.clear();
    await Future.wait(
      sessions.map((session) async {
        try {
          await session.close(
            WebSocketStatus.goingAway,
            'server shutting down',
          );
        } on Object catch (_) {
          // 连接已经断开，忽略。
        }
      }),
    );
    await server?.close(force: true);
    _log('closed');
  }

  void _registerTransportMethods() {
    if (!registry.contains(subscribeMethod)) {
      registry.register(subscribeMethod, (call) {
        final session = _requireSession(call);
        final topics = _readTopics(call);
        for (final topic in topics) {
          session.subscribe(topic);
        }
        return _topicsResponse(session);
      }, description: '订阅服务端事件主题（topics: string[]）');
    }
    if (!registry.contains(unsubscribeMethod)) {
      registry.register(unsubscribeMethod, (call) {
        final session = _requireSession(call);
        final topics = _readTopics(call);
        for (final topic in topics) {
          session.unsubscribe(topic);
        }
        return _topicsResponse(session);
      }, description: '取消订阅服务端事件主题（topics: string[]）');
    }
  }

  RpcSession _requireSession(RpcCall call) {
    final session = call.session;
    if (session == null) {
      throw JsonRpcException(
        JsonRpcErrorCode.unavailable,
        'This method requires an active session',
      );
    }
    return session;
  }

  List<String> _readTopics(RpcCall call) {
    final params = call.namedParams();
    final rawTopics = params['topics'];
    final rawTopic = params['topic'];
    if (rawTopics == null && rawTopic == null) {
      throw JsonRpcException.invalidParams(
        'Parameter "topics" is required (array of strings)',
      );
    }
    final topics = <String>[];
    if (rawTopic != null) {
      if (rawTopic is! String || rawTopic.isEmpty) {
        throw JsonRpcException.invalidParams(
          'Parameter "topic" must be a non-empty string',
        );
      }
      topics.add(rawTopic);
    }
    if (rawTopics != null) {
      if (rawTopics is! List) {
        throw JsonRpcException.invalidParams(
          'Parameter "topics" must be an array of strings',
        );
      }
      for (final item in rawTopics) {
        if (item is! String || item.isEmpty) {
          throw JsonRpcException.invalidParams(
            'Parameter "topics" must contain non-empty strings',
          );
        }
        topics.add(item);
      }
    }
    return topics;
  }

  Map<String, Object?> _topicsResponse(RpcSession session) {
    final topics = session.topics.toList()..sort();
    return <String, Object?>{'topics': topics};
  }

  Future<void> _handleRequest(HttpRequest request) async {
    final response = request.response;
    try {
      if (request.uri.path != path) {
        response.statusCode = HttpStatus.notFound;
        response.write('Not found');
        await response.close();
        return;
      }
      if (!WebSocketTransformer.isUpgradeRequest(request)) {
        response.statusCode = HttpStatus.upgradeRequired;
        response.headers.set(HttpHeaders.upgradeHeader, 'websocket');
        response.write('WebSocket upgrade required');
        await response.close();
        return;
      }
      if (!_isAuthorized(request)) {
        _log(
          'rejected unauthorized connection from '
          '${request.connectionInfo?.remoteAddress.address ?? 'unknown'}',
        );
        response.statusCode = HttpStatus.unauthorized;
        response.headers.set('www-authenticate', 'Bearer');
        response.write('Unauthorized');
        await response.close();
        return;
      }
      if (_sessions.length >= maxConnections) {
        response.statusCode = HttpStatus.serviceUnavailable;
        response.write('Too many connections');
        await response.close();
        return;
      }
      final socket = await WebSocketTransformer.upgrade(request);
      if (_closed) {
        try {
          await socket.close(WebSocketStatus.goingAway, 'server shutting down');
        } on Object catch (_) {
          // 已经断开。
        }
        return;
      }
      final session = _WsRpcSession(
        id: 's${++_sessionSequence}',
        socket: socket,
        onLog: _log,
      );
      _sessions.add(session);
      _log('session ${session.id} connected');
      _listenSession(session);
    } on Object catch (error, stack) {
      _log('request error: $error\n$stack');
      try {
        response.statusCode = HttpStatus.internalServerError;
        await response.close();
      } on Object catch (_) {
        // 升级后连接可能已经关闭。
      }
    }
  }

  bool _isAuthorized(HttpRequest request) {
    final authorization = request.headers.value(
      HttpHeaders.authorizationHeader,
    );
    if (authorization != null) {
      final parts = authorization.split(' ');
      if (parts.length == 2 &&
          parts[0].toLowerCase() == 'bearer' &&
          _constantTimeEquals(parts[1], token)) {
        return true;
      }
    }
    final queryToken = request.uri.queryParameters['token'];
    if (queryToken != null && _constantTimeEquals(queryToken, token)) {
      return true;
    }
    return false;
  }

  void _listenSession(_WsRpcSession session) {
    final socket = session.socket;
    socket.pingInterval = const Duration(seconds: 30);
    socket.listen(
      (Object? data) {
        if (!session.isOpen) return;
        if (data is! String) {
          _log('session ${session.id} sent binary frame; closing');
          unawaited(
            session.close(WebSocketStatus.unsupportedData, 'text frames only'),
          );
          return;
        }
        if (utf8.encode(data).length > maxMessageBytes) {
          _log('session ${session.id} message too big');
          unawaited(
            session.close(WebSocketStatus.messageTooBig, 'message too big'),
          );
          return;
        }
        unawaited(_handleText(session, data));
      },
      onError: (Object error, StackTrace stack) {
        _log('session ${session.id} error: $error');
      },
      onDone: () {
        _sessions.remove(session);
        session.markClosed();
        _log('session ${session.id} disconnected');
      },
      cancelOnError: false,
    );
  }

  Future<void> _handleText(_WsRpcSession session, String text) async {
    try {
      final reply = await registry.handleText(text, session: session);
      if (reply != null) session.sendRaw(reply);
    } on Object catch (error, stack) {
      _log('session ${session.id} dispatch error: $error\n$stack');
    }
  }

  void _log(String message) => onLog?.call(message);

  static String _generateToken() {
    final random = Random.secure();
    final bytes = List<int>.generate(32, (_) => random.nextInt(256));
    return bytes.map((b) => b.toRadixString(16).padLeft(2, '0')).join();
  }

  static bool _constantTimeEquals(String a, String b) {
    if (a.length != b.length) return false;
    var diff = 0;
    for (var i = 0; i < a.length; i++) {
      diff |= a.codeUnitAt(i) ^ b.codeUnitAt(i);
    }
    return diff == 0;
  }
}

class _WsRpcSession implements RpcSession {
  _WsRpcSession({
    required this.id,
    required this.socket,
    required void Function(String message) onLog,
  }) : _log = onLog;

  @override
  final String id;

  final WebSocket socket;
  final void Function(String message) _log;
  final Set<String> _topics = <String>{};
  bool _open = true;

  @override
  bool get isOpen => _open;

  @override
  Set<String> get topics => Set<String>.unmodifiable(_topics);

  @override
  void subscribe(String topic) {
    if (!_open || topic.isEmpty) return;
    _topics.add(topic);
  }

  @override
  void unsubscribe(String topic) {
    _topics.remove(topic);
  }

  @override
  void notify(String method, [Object? params]) {
    if (!_open) return;
    final message = <String, Object?>{'jsonrpc': '2.0', 'method': method};
    if (params != null) message['params'] = params;
    try {
      sendRaw(jsonEncode(message));
    } on Object catch (error) {
      _log('session $id notify failed: $error');
    }
  }

  void sendRaw(String payload) {
    if (!_open) return;
    try {
      socket.add(payload);
    } on Object catch (error) {
      _log('session $id send failed: $error');
    }
  }

  void markClosed() {
    _open = false;
    _topics.clear();
  }

  Future<void> close([int? code, String? reason]) async {
    if (!_open) return;
    _open = false;
    _topics.clear();
    try {
      await socket.close(code, reason);
    } on Object catch (_) {
      // 已关闭。
    }
  }
}
