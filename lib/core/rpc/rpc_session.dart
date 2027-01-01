/// 传输层连接在方法处理器里的投影。
///
/// 传输层连接的抽象；需要向对端回推消息或管理事件订阅时，只通过这个接口。
abstract interface class RpcSession {
  /// 连接标识，仅用于日志与诊断。
  String get id;

  /// 连接是否仍可写。
  bool get isOpen;

  /// 向本连接发送一条 JSON-RPC 通知（没有 `id`，不需要对端回复）。
  void notify(String method, [Object? params]);

  /// 订阅一个服务端事件主题；`RpcWebSocketServer.emit` 只推给订阅者。
  void subscribe(String topic);

  /// 取消订阅。
  void unsubscribe(String topic);

  /// 当前已订阅主题的快照。
  Set<String> get topics;
}
