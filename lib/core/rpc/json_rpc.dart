/// JSON-RPC 2.0 协议层的公共类型（平台无关）
library;

import 'rpc_session.dart';

/// JSON-RPC 2.0 标准错误码 + 实现自定义错误码。
abstract final class JsonRpcErrorCode {
  /// 收到无法解析的 JSON。
  static const int parseError = -32700;

  /// 请求对象不符合 JSON-RPC 2.0 结构。
  static const int invalidRequest = -32600;

  /// 方法不存在。
  static const int methodNotFound = -32601;

  /// 方法存在但参数不合法。
  static const int invalidParams = -32602;

  /// 处理器内部未预期异常。
  static const int internalError = -32603;

  // -32000 ~ -32099 预留给实现自定义的服务端错误。
  static const int notFound = -32001;
  static const int conflict = -32002;
  static const int unavailable = -32003;
}

/// 处理器主动抛出的 JSON-RPC 错误；会被原样写进响应。
class JsonRpcException implements Exception {
  JsonRpcException(this.code, this.message, {this.data});

  factory JsonRpcException.invalidRequest([
    String message = 'Invalid Request',
  ]) => JsonRpcException(JsonRpcErrorCode.invalidRequest, message);

  factory JsonRpcException.invalidParams(String message, {Object? data}) =>
      JsonRpcException(JsonRpcErrorCode.invalidParams, message, data: data);

  factory JsonRpcException.methodNotFound(String method) => JsonRpcException(
    JsonRpcErrorCode.methodNotFound,
    'Method not found: $method',
  );

  factory JsonRpcException.notFound(String message, {Object? data}) =>
      JsonRpcException(JsonRpcErrorCode.notFound, message, data: data);

  factory JsonRpcException.unavailable(String message, {Object? data}) =>
      JsonRpcException(JsonRpcErrorCode.unavailable, message, data: data);

  final int code;
  final String message;
  final Object? data;

  Map<String, Object?> toJson() => {
    'code': code,
    'message': message,
    if (data != null) 'data': data,
  };

  @override
  String toString() =>
      'JsonRpcException($code, $message${data == null ? '' : ', $data'})';
}

/// 一次 JSON-RPC 方法调用的上下文。
class RpcCall {
  RpcCall({
    required this.method,
    required this.params,
    required this.isNotification,
    this.session,
  });

  /// 方法名，例如 `player.play`。
  final String method;

  /// 原始 `params` 值：省略或 null 时为 null；合法情况下是 Map 或 List。
  final Object? params;

  /// 没有 `id` 的通知：执行处理器但不回响应。
  final bool isNotification;

  /// 承载这次调用的传输会话；脱离传输层直接分发时为 null。
  final RpcSession? session;

  /// 取命名参数对象。省略 `params` 视为空对象，数组参数会报参数错误。
  Map<String, Object?> namedParams() {
    final raw = params;
    if (raw == null) return const <String, Object?>{};
    if (raw is! Map) {
      throw JsonRpcException.invalidParams('Params must be a JSON object');
    }
    final result = <String, Object?>{};
    for (final entry in raw.entries) {
      final key = entry.key;
      if (key is! String) {
        throw JsonRpcException.invalidParams('Params keys must be strings');
      }
      result[key] = entry.value;
    }
    return result;
  }

  /// 是否显式传入了某个参数（值为 null 也算传入）。
  bool hasParam(String key) => namedParams().containsKey(key);

  String requireString(String key) {
    final value = namedParams()[key];
    if (value is String) return value;
    throw JsonRpcException.invalidParams('Parameter "$key" must be a string');
  }

  String? optionalString(String key) {
    final value = namedParams()[key];
    if (value == null) return null;
    if (value is String) return value;
    throw JsonRpcException.invalidParams('Parameter "$key" must be a string');
  }

  int requireInt(String key) {
    final value = namedParams()[key];
    if (value is int) return value;
    if (value is num && value.isFinite && value == value.roundToDouble()) {
      return value.toInt();
    }
    throw JsonRpcException.invalidParams('Parameter "$key" must be an integer');
  }

  int? optionalInt(String key) {
    if (!hasParam(key) || namedParams()[key] == null) return null;
    return requireInt(key);
  }

  double requireDouble(String key) {
    final value = namedParams()[key];
    if (value is num) return value.toDouble();
    throw JsonRpcException.invalidParams('Parameter "$key" must be a number');
  }

  double? optionalDouble(String key) {
    if (!hasParam(key) || namedParams()[key] == null) return null;
    return requireDouble(key);
  }

  bool requireBool(String key) {
    final value = namedParams()[key];
    if (value is bool) return value;
    throw JsonRpcException.invalidParams('Parameter "$key" must be a boolean');
  }

  bool? optionalBool(String key) {
    final value = namedParams()[key];
    if (value == null) return null;
    if (value is bool) return value;
    throw JsonRpcException.invalidParams('Parameter "$key" must be a boolean');
  }

  Map<String, Object?> requireMap(String key) {
    final value = namedParams()[key];
    if (value == null) {
      throw JsonRpcException.invalidParams('Parameter "$key" is required');
    }
    if (value is! Map) {
      throw JsonRpcException.invalidParams(
        'Parameter "$key" must be an object',
      );
    }
    final result = <String, Object?>{};
    for (final entry in value.entries) {
      final k = entry.key;
      if (k is! String) {
        throw JsonRpcException.invalidParams(
          'Parameter "$key" has a non-string key',
        );
      }
      result[k] = entry.value;
    }
    return result;
  }

  Map<String, Object?>? optionalMap(String key) {
    if (!hasParam(key) || namedParams()[key] == null) return null;
    return requireMap(key);
  }

  List<Object?> requireList(String key) {
    final value = namedParams()[key];
    if (value == null) {
      throw JsonRpcException.invalidParams('Parameter "$key" is required');
    }
    if (value is! List) {
      throw JsonRpcException.invalidParams('Parameter "$key" must be an array');
    }
    return List<Object?>.from(value);
  }

  List<Object?>? optionalList(String key) {
    if (!hasParam(key) || namedParams()[key] == null) return null;
    return requireList(key);
  }
}
