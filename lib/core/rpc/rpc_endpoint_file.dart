import 'dart:convert';
import 'dart:io';

import 'package:path/path.dart' as p;

/// 本机客户端发现 JSON-RPC 端点用的描述文件（`rpc.json`）。
///
/// 文件内容：`{protocol, transport, url, host, port, path, token, pid}`。
/// token 只用于本机回环连接鉴权，文件放在应用数据目录里。
class RpcEndpointFile {
  RpcEndpointFile(this.directory, {this.fileName = 'rpc.json'});

  final String directory;
  final String fileName;

  String get path => p.join(directory, fileName);

  /// 写入当前端点信息（目录不存在时递归创建）。
  Future<void> write({required Uri uri, required String token}) async {
    final dir = Directory(directory);
    if (!await dir.exists()) {
      await dir.create(recursive: true);
    }
    final payload = jsonEncode(<String, Object?>{
      'protocol': 'json-rpc-2.0',
      'transport': 'websocket',
      'url': uri.toString(),
      'host': uri.host,
      'port': uri.port,
      'path': uri.path,
      'token': token,
      'pid': pid,
    });
    final temp = File('$path.tmp');
    await temp.writeAsString(payload, flush: true);
    final target = File(path);
    if (await target.exists()) {
      await target.delete();
    }
    await temp.rename(path);
  }

  /// 删除描述文件；不存在时忽略。
  Future<void> remove() async {
    final target = File(path);
    try {
      if (await target.exists()) {
        await target.delete();
      }
    } on FileSystemException {
      // 退出清理失败不影响流程；下次启动会覆盖。
    }
  }
}
