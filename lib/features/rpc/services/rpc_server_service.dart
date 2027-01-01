import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:path_provider/path_provider.dart';

import 'package:bilimusic/core/network/api_service.dart';
import 'package:bilimusic/core/rpc/rpc_endpoint_file.dart';
import 'package:bilimusic/core/rpc/rpc_method_registry.dart';
import 'package:bilimusic/core/rpc/rpc_websocket_server.dart';
import 'package:bilimusic/features/player/logic/dual_audio_service.dart';
import 'package:bilimusic/features/player/logic/player_coordinator.dart';
import 'package:bilimusic/features/playlist/playlist_service.dart';
import 'package:bilimusic/features/rpc/rpc_methods.dart';
import 'package:bilimusic/features/settings/settings_manager.dart';

/// 应用内 JSON-RPC 服务器的生命周期封装。
///
/// 负责注册业务方法 → 监听设置里的「本地 RPC」开关 → 开启时绑定 
/// loopback WebSocket 并把 `{url, token}` 写进应用数据目录的 `rpc.json`，
/// 关闭或退出时关闭服务器并清理发现文件。
///
/// 服务器启动失败只记录日志，不影响 App 启动。服务运行后可经 [emit] 向
/// 订阅了主题的客户端推送事件（离线下载进度、任务完成等）。
class RpcServerService {
  RpcServerService({
    required PlayerCoordinator coordinator,
    required DualAudioService audio,
    required PlaylistService playlists,
    required ApiService api,
    required SettingsManager settings,
    Future<String> Function()? supportDirectoryResolver,
    void Function(String message)? log,
  }) : _settings = settings,
       _supportDirectory = supportDirectoryResolver ?? _defaultSupportDirectory,
       _log = log ?? _debugLog {
    final registry = RpcMethodRegistry(onLog: _log);
    registerRpcMethods(
      registry,
      coordinator: coordinator,
      audio: audio,
      playlists: playlists,
      api: api,
      settings: settings,
    );
    _registry = registry;
  }

  late final RpcMethodRegistry _registry;
  final SettingsManager _settings;
  final Future<String> Function() _supportDirectory;
  final void Function(String message) _log;
  RpcWebSocketServer? _server;
  RpcEndpointFile? _endpointFile;
  Future<void> _reconcileChain = Future<void>.value();
  bool _started = false;
  bool _disposed = false;

  bool get isRunning => _server?.isRunning ?? false;

  int? get port => _server?.port;

  /// 可连接的 loopback WebSocket 地址；未启动时为 null。
  Uri? get endpointUri => _server?.uri;

  /// 开始监听设置并按其当前值收敛：关闭时不绑定端口、不写发现文件。
  ///
  /// 幂等；失败只记录日志，不向调用方抛出。
  Future<void> start() {
    if (_disposed || _started) return _reconcileChain;
    _started = true;
    _settings.addListener(_onSettingsChanged);
    return _enqueueReconcile();
  }

  void _onSettingsChanged() {
    if (!_started || _disposed) return;
    unawaited(_enqueueReconcile());
  }

  bool get _shouldRun => _started && !_disposed && _settings.localRpcEnabled;

  /// 串行收敛启停：同一时刻只跑一轮，后到的变更排在队尾读到最新设置值。
  Future<void> _enqueueReconcile() {
    final next = _reconcileChain.then((_) => _reconcile());
    _reconcileChain = next.catchError((Object error, StackTrace stack) {
      _log('JSON-RPC reconcile failed: $error\n$stack');
    });
    return _reconcileChain;
  }

  Future<void> _reconcile() async {
    if (_shouldRun) {
      if (_server != null) return;
      await _startServer();
    } else {
      await _stopServer();
    }
  }

  Future<void> _startServer() async {
    RpcWebSocketServer? server;
    try {
      server = RpcWebSocketServer(registry: _registry, onLog: _log);
      await server.start();
      if (!_shouldRun) {
        await server.close();
        return;
      }
      _server = server;
      final uri = server.uri!;
      try {
        final directory = await _supportDirectory();
        final file = RpcEndpointFile(directory);
        await file.write(uri: uri, token: server.token);
        if (!_shouldRun) {
          await file.remove();
          await _stopServer();
          return;
        }
        _endpointFile = file;
        _log(
          'JSON-RPC WebSocket listening on $uri; endpoint file: ${file.path}',
        );
      } on Object catch (error, stack) {
        _log('JSON-RPC endpoint file write failed: $error\n$stack');
      }
    } on Object catch (error, stack) {
      _log('JSON-RPC server start failed: $error\n$stack');
      if (server != null && _server != server) {
        try {
          await server.close();
        } on Object catch (_) {
          // 启动失败时套接字可能尚未建立。
        }
      } else if (server != null) {
        await _stopServer();
      }
    }
  }

  Future<void> _stopServer() async {
    final file = _endpointFile;
    _endpointFile = null;
    final server = _server;
    _server = null;
    if (server != null) {
      try {
        await server.close();
      } on Object catch (error) {
        _log('JSON-RPC server close failed: $error');
      }
    }
    if (file != null) {
      try {
        await file.remove();
      } on Object catch (error) {
        _log('JSON-RPC endpoint file cleanup failed: $error');
      }
    }
  }

  /// 向订阅了 [topic] 的连接推送一条 JSON-RPC 通知。
  ///
  /// 通知形状：`{"method":"event","params":{"topic":...,"data":...}}`。
  /// 供长耗时任务（例如离线下载）在请求返回之后继续回传进度 / 完成状态。
  void emit(String topic, Object? data) => _server?.emit(topic, data);

  Future<void> dispose() async {
    if (_disposed) return;
    _disposed = true;
    _started = false;
    _settings.removeListener(_onSettingsChanged);
    await _reconcileChain;
    await _stopServer();
  }
}

Future<String> _defaultSupportDirectory() async =>
    (await getApplicationSupportDirectory()).path;

void _debugLog(String message) => debugPrint('[rpc] $message');
