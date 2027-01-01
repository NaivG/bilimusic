import 'dart:async';
import 'dart:convert';

import 'json_rpc.dart';
import 'rpc_session.dart';

/// 一个 JSON-RPC 方法处理器。返回值必须能被 `jsonEncode` 编码。
typedef RpcMethodHandler = FutureOr<Object?> Function(RpcCall call);

/// 注册表里的方法描述，供 `system.methods` 之内的自省使用。
class RpcMethodDescriptor {
  const RpcMethodDescriptor({
    required this.name,
    required this.handler,
    this.description,
  });

  final String name;
  final String? description;
  final RpcMethodHandler handler;

  Map<String, Object?> toJson() => {
    'name': name,
    if (description != null) 'description': description,
  };
}

/// JSON-RPC 2.0 方法注册表与分发器。
///
/// 支持单个请求、通知、批量请求，以及处理器在 [RpcCall.session] 上回推通知。
class RpcMethodRegistry {
  RpcMethodRegistry({this.maxBatchSize = 64, this.onLog});

  /// 单个批量请求最多包含多少个调用。
  final int maxBatchSize;

  /// 诊断日志回调；不会收到请求参数里的 token。
  final void Function(String message)? onLog;

  final Map<String, RpcMethodDescriptor> _methods =
      <String, RpcMethodDescriptor>{};

  /// 注册一个方法。同名重复注册会抛 [StateError]。
  void register(String name, RpcMethodHandler handler, {String? description}) {
    if (name.isEmpty) {
      throw ArgumentError.value(name, 'name', 'method name must not be empty');
    }
    if (_methods.containsKey(name)) {
      throw StateError('RPC method already registered: $name');
    }
    _methods[name] = RpcMethodDescriptor(
      name: name,
      handler: handler,
      description: description,
    );
  }

  /// 注销一个方法；返回是否确实存在过。
  bool unregister(String name) => _methods.remove(name) != null;

  bool contains(String name) => _methods.containsKey(name);

  List<String> get methodNames => List<String>.unmodifiable(_methods.keys);

  /// 方法名 + 描述的列表（按注册顺序）。
  List<Map<String, Object?>> describe() => [
    for (final descriptor in _methods.values) descriptor.toJson(),
  ];

  /// 处理一条已经 `jsonDecode` 过的 JSON-RPC 消息。
  ///
  /// 返回：单个响应 Map、批量响应 List、或 null（纯通知 / 批量里全是通知）。
  Future<Object?> dispatch(Object? message, {RpcSession? session}) async {
    if (message is List) {
      return _dispatchBatch(List<Object?>.from(message), session: session);
    }
    return _dispatchSingle(message, session: session);
  }

  /// 处理一条原始文本消息，返回待发送的 JSON 文本；无响应时返回 null。
  Future<String?> handleText(String raw, {RpcSession? session}) async {
    Object? decoded;
    try {
      decoded = jsonDecode(raw);
    } on FormatException catch (error) {
      _log('parse error: ${error.message}');
      return jsonEncode(
        _errorResponse(
          null,
          JsonRpcException(JsonRpcErrorCode.parseError, 'Parse error'),
        ),
      );
    }
    final result = await dispatch(decoded, session: session);
    if (result == null) return null;
    try {
      return jsonEncode(result);
    } on Object catch (error, stack) {
      _log('encode response failed: $error\n$stack');
      return jsonEncode(
        _errorResponse(
          null,
          JsonRpcException(JsonRpcErrorCode.internalError, 'Internal error'),
        ),
      );
    }
  }

  Future<Object?> _dispatchBatch(
    List<Object?> batch, {
    RpcSession? session,
  }) async {
    if (batch.isEmpty) {
      return _errorResponse(
        null,
        JsonRpcException.invalidRequest('Invalid Request: empty batch'),
      );
    }
    if (batch.length > maxBatchSize) {
      _log('batch too large: ${batch.length} > $maxBatchSize');
      return _errorResponse(
        null,
        JsonRpcException.invalidRequest('Invalid Request: batch too large'),
      );
    }
    final responses = <Map<String, Object?>>[];
    // 按顺序处理，保证同一批次内的副作用有确定顺序；不同连接/不同帧之间
    // 仍然是并发执行的，长耗时调用不会堵住整个连接。
    for (final item in batch) {
      final response = await _dispatchSingle(item, session: session);
      if (response != null) responses.add(response);
    }
    if (responses.isEmpty) return null;
    return responses;
  }

  Future<Map<String, Object?>?> _dispatchSingle(
    Object? message, {
    RpcSession? session,
  }) async {
    if (message is! Map) {
      return _errorResponse(null, JsonRpcException.invalidRequest());
    }
    final hasId = message.containsKey('id');
    final id = message['id'];
    final jsonrpc = message['jsonrpc'];
    final method = message['method'];
    final validId = !hasId || id == null || id is String || id is num;
    if (jsonrpc != '2.0' || method is! String || !validId) {
      return _errorResponse(null, JsonRpcException.invalidRequest());
    }
    final hasParams = message.containsKey('params');
    final rawParams = message['params'];
    if (hasParams &&
        rawParams != null &&
        rawParams is! Map &&
        rawParams is! List) {
      if (!hasId) return null;
      return _errorResponse(
        id,
        JsonRpcException.invalidParams(
          'Invalid params: params must be an array or object',
        ),
      );
    }

    final isNotification = !hasId;
    final descriptor = _methods[method];
    if (descriptor == null) {
      if (isNotification) return null;
      return _errorResponse(id, JsonRpcException.methodNotFound(method));
    }

    final call = RpcCall(
      method: method,
      params: hasParams ? rawParams : null,
      isNotification: isNotification,
      session: session,
    );
    try {
      final result = await Future<Object?>.sync(() => descriptor.handler(call));
      if (isNotification) return null;
      // 提前验证可编码性，避免等整包响应编码时才发现处理器返回了非法对象。
      jsonEncode(result);
      return <String, Object?>{'jsonrpc': '2.0', 'id': id, 'result': result};
    } on JsonRpcException catch (error) {
      if (isNotification) {
        _log('notification $method failed: $error');
        return null;
      }
      return _errorResponse(id, error);
    } on Object catch (error, stack) {
      _log('method $method failed: $error\n$stack');
      if (isNotification) return null;
      return _errorResponse(
        id,
        JsonRpcException(JsonRpcErrorCode.internalError, 'Internal error'),
      );
    }
  }

  Map<String, Object?> _errorResponse(Object? id, JsonRpcException error) {
    return <String, Object?>{
      'jsonrpc': '2.0',
      'id': id,
      'error': error.toJson(),
    };
  }

  void _log(String message) => onLog?.call(message);
}
