import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';

import 'package:bilimusic/core/rpc/json_rpc.dart';
import 'package:bilimusic/core/rpc/rpc_method_registry.dart';
import 'package:bilimusic/core/rpc/rpc_session.dart';

class _FakeSession implements RpcSession {
  @override
  String id = 'test';

  @override
  bool isOpen = true;

  final List<({String method, Object? params})> notifications = [];
  final Set<String> _topics = {};

  @override
  void notify(String method, [Object? params]) {
    notifications.add((method: method, params: params));
  }

  @override
  void subscribe(String topic) => _topics.add(topic);

  @override
  void unsubscribe(String topic) => _topics.remove(topic);

  @override
  Set<String> get topics => Set.unmodifiable(_topics);
}

void main() {
  late RpcMethodRegistry registry;
  late List<String> logs;

  setUp(() {
    logs = [];
    registry = RpcMethodRegistry(onLog: logs.add);
    registry.register(
      'add',
      (call) => call.requireInt('a') + call.requireInt('b'),
    );
    registry.register('ping', (call) => 'pong');
    registry.register('boom', (call) => throw StateError('kaboom'));
    registry.register(
      'rpcError',
      (call) => throw JsonRpcException(
        JsonRpcErrorCode.notFound,
        'missing',
        data: {'id': 7},
      ),
    );
    registry.register('badResult', (call) => Object());
    registry.register('notifyProgress', (call) {
      call.session?.notify('custom.progress', {'percent': 50});
      return 'ok';
    });
  });

  Map<String, Object?> request(
    String method, {
    Object? params,
    Object? id = 1,
  }) {
    final message = <String, Object?>{
      'jsonrpc': '2.0',
      'id': id,
      'method': method,
    };
    if (params != null) message['params'] = params;
    return message;
  }

  group('dispatch', () {
    test('单个请求返回结果并保留 id', () async {
      final response = await registry.dispatch(
        request('add', params: {'a': 2, 'b': 3}, id: 'req-1'),
      );
      expect(response, {'jsonrpc': '2.0', 'id': 'req-1', 'result': 5});
    });

    test('省略 params 的处理器可正常调用', () async {
      final response = await registry.dispatch(request('ping', id: 9));
      expect(response, {'jsonrpc': '2.0', 'id': 9, 'result': 'pong'});
    });

    test('方法不存在返回 -32601', () async {
      final response = await registry.dispatch(request('nope', id: 2)) as Map;
      expect(response['id'], 2);
      expect(response['error'], {
        'code': JsonRpcErrorCode.methodNotFound,
        'message': 'Method not found: nope',
      });
    });

    test('缺少 jsonrpc / method 或 id 类型非法返回 -32600', () async {
      for (final message in <Object?>[
        {'id': 1, 'method': 'ping'},
        {'jsonrpc': '1.0', 'id': 1, 'method': 'ping'},
        {'jsonrpc': '2.0', 'id': 1},
        {
          'jsonrpc': '2.0',
          'id': {'x': 1},
          'method': 'ping',
        },
        'not-a-map',
      ]) {
        final response = await registry.dispatch(message) as Map;
        expect(response['id'], isNull);
        expect(
          (response['error'] as Map)['code'],
          JsonRpcErrorCode.invalidRequest,
          reason: '$message',
        );
      }
    });

    test('params 不是对象/数组返回 -32602', () async {
      final response = await registry.dispatch(
        request('ping', params: 'oops', id: 3),
      ) as Map;
      expect(response['id'], 3);
      expect(
        (response['error'] as Map)['code'],
        JsonRpcErrorCode.invalidParams,
      );
    });

    test('处理器抛出 JsonRpcException 时保留 code / message / data', () async {
      final response = await registry.dispatch(request('rpcError')) as Map;
      expect(response['error'], {
        'code': JsonRpcErrorCode.notFound,
        'message': 'missing',
        'data': {'id': 7},
      });
    });

    test('未预期异常转成 -32603 并写日志', () async {
      final response = await registry.dispatch(request('boom')) as Map;
      expect(response['error'], {
        'code': JsonRpcErrorCode.internalError,
        'message': 'Internal error',
      });
      expect(logs.join('\n'), contains('kaboom'));
    });

    test('处理器返回不可编码对象时转成 -32603', () async {
      final response = await registry.dispatch(request('badResult')) as Map;
      expect(
        (response['error'] as Map)['code'],
        JsonRpcErrorCode.internalError,
      );
    });

    test('通知不产生响应但仍执行处理器', () async {
      var called = 0;
      registry.register('count', (call) {
        called++;
        return null;
      });
      final response = await registry.dispatch({
        'jsonrpc': '2.0',
        'method': 'count',
      });
      expect(response, isNull);
      expect(called, 1);
    });

    test('通知里的方法不存在 / 异常也不产生响应', () async {
      for (final method in ['nope', 'boom', 'rpcError']) {
        final response = await registry.dispatch({
          'jsonrpc': '2.0',
          'method': method,
        });
        expect(response, isNull, reason: method);
      }
    });

    test('数组 params 原样交给处理器', () async {
      registry.register('first', (call) {
        final params = call.params;
        expect(params, isA<List>());
        return (params as List).first;
      });
      final response = await registry.dispatch(request('first', params: [42]));
      expect((response as Map)['result'], 42);
    });

    test('参数辅助函数校验类型', () async {
      registry.register('typed', (call) {
        expect(call.requireString('s'), 'x');
        expect(call.optionalString('missing'), isNull);
        expect(call.requireInt('i'), 3);
        expect(call.requireDouble('d'), 1.5);
        expect(call.requireBool('b'), true);
        expect(call.requireMap('m'), {'k': 1});
        expect(call.requireList('l'), [1, 2]);
        return null;
      });
      final response = await registry.dispatch(
        request(
          'typed',
          params: {
            's': 'x',
            'i': 3.0,
            'd': 1.5,
            'b': true,
            'm': {'k': 1},
            'l': [1, 2],
          },
        ),
      );
      expect((response as Map)['result'], isNull);
    });

    test('参数类型错误时抛 -32602', () async {
      registry.register('needString', (call) => call.requireString('s'));
      final response = await registry.dispatch(
        request('needString', params: {'s': 5}),
      ) as Map;
      expect(
        (response['error'] as Map)['code'],
        JsonRpcErrorCode.invalidParams,
      );
    });

    test('处理器可以通过会话回推通知', () async {
      final session = _FakeSession();
      final response = await registry.dispatch(
        request('notifyProgress'),
        session: session,
      );
      expect((response as Map)['result'], 'ok');
      expect(session.notifications, hasLength(1));
      expect(session.notifications.single.method, 'custom.progress');
      expect(session.notifications.single.params, {'percent': 50});
    });
  });

  group('batch', () {
    test('混合批次跳过通知并保留顺序', () async {
      final response = await registry.dispatch([
        request('add', params: {'a': 1, 'b': 2}, id: 1),
        {'jsonrpc': '2.0', 'method': 'ping'},
        request('nope', id: 3),
        42,
      ]) as List;
      expect(response, hasLength(3));
      expect((response[0] as Map)['result'], 3);
      expect(
        ((response[1] as Map)['error'] as Map)['code'],
        JsonRpcErrorCode.methodNotFound,
      );
      expect((response[2] as Map)['id'], isNull);
      expect(
        ((response[2] as Map)['error'] as Map)['code'],
        JsonRpcErrorCode.invalidRequest,
      );
    });

    test('全通知批次返回 null', () async {
      final response = await registry.dispatch([
        {'jsonrpc': '2.0', 'method': 'ping'},
      ]);
      expect(response, isNull);
    });

    test('空批次返回 -32600', () async {
      final response = await registry.dispatch(<Object?>[]) as Map;
      expect(response['id'], isNull);
      expect(
        (response['error'] as Map)['code'],
        JsonRpcErrorCode.invalidRequest,
      );
    });

    test('超过 maxBatchSize 返回 -32600', () async {
      final limited = RpcMethodRegistry(maxBatchSize: 2);
      limited.register('ping', (call) => 'pong');
      final response = await limited.dispatch([
        request('ping', id: 1),
        request('ping', id: 2),
        request('ping', id: 3),
      ]) as Map;
      expect(
        (response['error'] as Map)['code'],
        JsonRpcErrorCode.invalidRequest,
      );
    });
  });

  group('handleText', () {
    test('解析非法 JSON 返回 -32700', () async {
      final text = await registry.handleText('{not json');
      expect(text, isNotNull);
      final response = jsonDecode(text!) as Map<String, dynamic>;
      expect(response['id'], isNull);
      expect((response['error'] as Map)['code'], JsonRpcErrorCode.parseError);
    });

    test('正常请求返回可解码 JSON，通知返回 null', () async {
      final text = await registry.handleText(
        jsonEncode(request('add', params: {'a': 4, 'b': 5})),
      );
      expect(text, isNotNull);
      expect(jsonDecode(text!), {'jsonrpc': '2.0', 'id': 1, 'result': 9});

      final notification = await registry.handleText(
        jsonEncode({'jsonrpc': '2.0', 'method': 'ping'}),
      );
      expect(notification, isNull);
    });
  });

  group('注册表', () {
    test('重复注册抛 StateError，注销后可用', () {
      expect(
        () => registry.register('ping', (call) => 'again'),
        throwsStateError,
      );
      expect(registry.contains('ping'), isTrue);
      expect(registry.unregister('ping'), isTrue);
      expect(registry.contains('ping'), isFalse);
    });

    test('describe 返回方法名与描述', () {
      final described = registry.describe();
      expect(described, contains(containsPair('name', 'add')));
    });
  });
}
