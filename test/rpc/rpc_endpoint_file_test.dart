import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';

import 'package:bilimusic/core/rpc/rpc_endpoint_file.dart';

void main() {
  test('写入端点文件包含连接所需字段，且可重复删除', () async {
    final temp = await Directory.systemTemp.createTemp('rpc_endpoint_test');
    addTearDown(() async {
      if (await temp.exists()) await temp.delete(recursive: true);
    });

    final endpoint = RpcEndpointFile(
      '${temp.path}${Platform.pathSeparator}nested',
    );
    final uri = Uri.parse('ws://127.0.0.1:43210/rpc');
    await endpoint.write(uri: uri, token: 'secret-token');

    final file = File(endpoint.path);
    expect(await file.exists(), isTrue);
    final json = jsonDecode(await file.readAsString()) as Map<String, dynamic>;
    expect(json['protocol'], 'json-rpc-2.0');
    expect(json['transport'], 'websocket');
    expect(json['url'], uri.toString());
    expect(json['host'], '127.0.0.1');
    expect(json['port'], 43210);
    expect(json['path'], '/rpc');
    expect(json['token'], 'secret-token');
    expect(json['pid'], pid);
    expect(await File('${endpoint.path}.tmp').exists(), isFalse);

    await endpoint.remove();
    expect(await file.exists(), isFalse);
    await endpoint.remove();
  });

  test('覆盖已有端点文件', () async {
    final temp = await Directory.systemTemp.createTemp('rpc_endpoint_test');
    addTearDown(() async {
      if (await temp.exists()) await temp.delete(recursive: true);
    });

    final endpoint = RpcEndpointFile(temp.path);
    await endpoint.write(
      uri: Uri.parse('ws://127.0.0.1:1111/rpc'),
      token: 'first',
    );
    await endpoint.write(
      uri: Uri.parse('ws://127.0.0.1:2222/rpc'),
      token: 'second',
    );

    final json = jsonDecode(
      await File(endpoint.path).readAsString(),
    ) as Map<String, dynamic>;
    expect(json['port'], 2222);
    expect(json['token'], 'second');
  });
}
