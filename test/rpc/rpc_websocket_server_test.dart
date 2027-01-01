import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';

import 'package:bilimusic/core/rpc/json_rpc.dart';
import 'package:bilimusic/core/rpc/rpc_method_registry.dart';
import 'package:bilimusic/core/rpc/rpc_websocket_server.dart';

Future<Map<String, dynamic>> _readMessage(
  StreamIterator<dynamic> iterator,
) async {
  final hasNext = await iterator.moveNext().timeout(
    const Duration(seconds: 5),
    onTimeout: () => false,
  );
  expect(hasNext, isTrue, reason: 'timed out waiting for WebSocket message');
  final raw = iterator.current;
  expect(raw, isA<String>());
  return jsonDecode(raw as String) as Map<String, dynamic>;
}

Future<(WebSocket, StreamIterator<dynamic>)> _open(
  RpcWebSocketServer server,
) async {
  final socket = await WebSocket.connect(
    server.uri.toString(),
    headers: {'Authorization': 'Bearer ${server.token}'},
  );
  addTearDown(socket.close);
  final iterator = StreamIterator<dynamic>(socket);
  addTearDown(iterator.cancel);
  return (socket, iterator);
}

void main() {
  late RpcMethodRegistry registry;
  late List<String> logs;
  late RpcWebSocketServer server;

  setUp(() async {
    logs = [];
    registry = RpcMethodRegistry(onLog: logs.add);
    registry.register('echo', (call) => call.namedParams());
    server = RpcWebSocketServer(
      registry: registry,
      token: 'test-token',
      onLog: logs.add,
    );
    await server.start();
    addTearDown(server.close);
  });

  test('只绑定 loopback 并暴露 ws 地址', () {
    expect(server.isRunning, isTrue);
    expect(server.port, isNotNull);
    final uri = server.uri!;
    expect(uri.scheme, 'ws');
    expect(uri.host, InternetAddress.loopbackIPv4.address);
    expect(uri.path, '/rpc');
    expect(server.token, 'test-token');
  });

  test('未带 token 或 token 错误时拒绝升级', () async {
    await expectLater(
      WebSocket.connect(server.uri.toString()),
      throwsA(isA<WebSocketException>()),
    );
    await expectLater(
      WebSocket.connect(
        server.uri.toString(),
        headers: {'Authorization': 'Bearer wrong-token'},
      ),
      throwsA(isA<WebSocketException>()),
    );
    await expectLater(
      WebSocket.connect('${server.uri}?token=wrong-token'),
      throwsA(isA<WebSocketException>()),
    );
    expect(server.sessionCount, 0);
  });

  test('Authorization 头鉴权并完成请求/响应', () async {
    final (socket, iterator) = await _open(server);
    socket.add(
      jsonEncode({
        'jsonrpc': '2.0',
        'id': 1,
        'method': 'echo',
        'params': {'hello': 'world'},
      }),
    );
    final response = await _readMessage(iterator);
    expect(response, {
      'jsonrpc': '2.0',
      'id': 1,
      'result': {'hello': 'world'},
    });
  });

  test('query token 鉴权也可用，通知不返回响应', () async {
    final socket = await WebSocket.connect(
      '${server.uri}?token=${server.token}',
    );
    addTearDown(socket.close);
    final iterator = StreamIterator<dynamic>(socket);
    addTearDown(iterator.cancel);

    socket.add(
      jsonEncode({
        'jsonrpc': '2.0',
        'method': 'echo',
        'params': {'ignored': true},
      }),
    );
    socket.add(
      jsonEncode({
        'jsonrpc': '2.0',
        'id': 'n1',
        'method': 'echo',
        'params': {'after': 'notification'},
      }),
    );
    final response = await _readMessage(iterator);
    expect(response, {
      'jsonrpc': '2.0',
      'id': 'n1',
      'result': {'after': 'notification'},
    });
  });

  test('非法 JSON 文本返回 -32700', () async {
    final (socket, iterator) = await _open(server);
    socket.add('{broken');
    final response = await _readMessage(iterator);
    expect(response['id'], isNull);
    expect((response['error'] as Map)['code'], JsonRpcErrorCode.parseError);
  });

  test('长耗时 async 请求不阻塞同一连接上的后续请求', () async {
    final release = Completer<void>();
    registry.register('slow', (call) async {
      await release.future;
      return 'slow-done';
    });
    registry.register('fast', (call) => 'fast-done');

    final (socket, iterator) = await _open(server);

    socket.add(jsonEncode({'jsonrpc': '2.0', 'id': 1, 'method': 'slow'}));
    socket.add(jsonEncode({'jsonrpc': '2.0', 'id': 2, 'method': 'fast'}));

    final first = await _readMessage(iterator);
    expect(first['id'], 2, reason: 'fast request should finish first');
    expect(first['result'], 'fast-done');

    release.complete();
    final second = await _readMessage(iterator);
    expect(second['id'], 1);
    expect(second['result'], 'slow-done');
  });

  test('订阅后 emit 推送给订阅者，不推给未订阅连接', () async {
    Future<(WebSocket, StreamIterator<dynamic>)> connectAndSubscribe(
      List<String> topics,
    ) async {
      final socket = await WebSocket.connect(
        server.uri.toString(),
        headers: {'Authorization': 'Bearer ${server.token}'},
      );
      addTearDown(socket.close);
      final iterator = StreamIterator<dynamic>(socket);
      addTearDown(iterator.cancel);
      socket.add(
        jsonEncode({
          'jsonrpc': '2.0',
          'id': 1,
          'method': RpcWebSocketServer.subscribeMethod,
          'params': {'topics': topics},
        }),
      );
      final response = await _readMessage(iterator);
      expect(response['result'], {'topics': topics});
      return (socket, iterator);
    }

    final (_, subscribed) = await connectAndSubscribe(['task.progress']);
    final (plainSocket, plainIterator) = await connectAndSubscribe([]);

    server.emit('task.progress', {'done': 3, 'total': 10});

    final event = await _readMessage(subscribed);
    expect(event, {
      'jsonrpc': '2.0',
      'method': RpcWebSocketServer.eventMethod,
      'params': {
        'topic': 'task.progress',
        'data': {'done': 3, 'total': 10},
      },
    });

    // 未订阅者不应收到事件：下一条消息应该是对普通请求的响应。
    plainSocket.add(jsonEncode({'jsonrpc': '2.0', 'id': 2, 'method': 'echo'}));
    final plainResponse = await _readMessage(plainIterator);
    expect(plainResponse['id'], 2);
    expect(plainResponse['result'], isEmpty);
  });

  test('处理器可经会话主动推送通知（请求内进度）', () async {
    registry.register('withNotify', (call) {
      call.session?.notify('custom.progress', {'percent': 25});
      return 'done';
    });
    final socket = await WebSocket.connect(
      server.uri.toString(),
      headers: {'Authorization': 'Bearer ${server.token}'},
    );
    addTearDown(socket.close);
    final iterator = StreamIterator<dynamic>(socket);
    addTearDown(iterator.cancel);
    socket.add(jsonEncode({'jsonrpc': '2.0', 'id': 7, 'method': 'withNotify'}));

    final first = await _readMessage(iterator);
    expect(first, {
      'jsonrpc': '2.0',
      'method': 'custom.progress',
      'params': {'percent': 25},
    });
    final second = await _readMessage(iterator);
    expect(second, {'jsonrpc': '2.0', 'id': 7, 'result': 'done'});
  });

  test('取消订阅后不再收到事件', () async {
    final socket = await WebSocket.connect(
      server.uri.toString(),
      headers: {'Authorization': 'Bearer ${server.token}'},
    );
    addTearDown(socket.close);
    final iterator = StreamIterator<dynamic>(socket);
    addTearDown(iterator.cancel);

    socket.add(
      jsonEncode({
        'jsonrpc': '2.0',
        'id': 1,
        'method': RpcWebSocketServer.subscribeMethod,
        'params': {'topic': 'queue.changed'},
      }),
    );
    expect((await _readMessage(iterator))['result'], {
      'topics': ['queue.changed'],
    });

    socket.add(
      jsonEncode({
        'jsonrpc': '2.0',
        'id': 2,
        'method': RpcWebSocketServer.unsubscribeMethod,
        'params': {
          'topics': ['queue.changed'],
        },
      }),
    );
    expect((await _readMessage(iterator))['result'], {'topics': []});

    server.emit('queue.changed', {'size': 1});
    socket.add(jsonEncode({'jsonrpc': '2.0', 'id': 3, 'method': 'echo'}));
    final response = await _readMessage(iterator);
    expect(response['id'], 3);
  });

  test('close 幂等且断开连接', () async {
    final socket = await WebSocket.connect(
      server.uri.toString(),
      headers: {'Authorization': 'Bearer ${server.token}'},
    );
    while (server.sessionCount == 0) {
      await Future<void>.delayed(const Duration(milliseconds: 5));
    }
    final closed = Completer<void>();
    socket.listen(
      (_) {},
      onDone: () {
        if (!closed.isCompleted) closed.complete();
      },
    );
    await server.close();
    await server.close();
    expect(server.isRunning, isFalse);
    await closed.future.timeout(const Duration(seconds: 5));
  });

  test('日志不包含 token', () async {
    final socket = await WebSocket.connect(
      server.uri.toString(),
      headers: {'Authorization': 'Bearer ${server.token}'},
    );
    await socket.close();
    await Future<void>.delayed(const Duration(milliseconds: 50));
    expect(logs.join('\n'), isNot(contains(server.token)));
  });
}
