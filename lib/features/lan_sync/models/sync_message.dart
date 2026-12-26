import 'package:bilimusic/domain/music.dart';
import 'package:bilimusic/features/playlist_sync/models/playlist_op.dart';

/// LAN 同步协议消息密封类。
///
/// 所有变体通过 `SyncProtocol.encode` 序列化为 `4 字节大端长度 + UTF-8 JSON`。
sealed class SyncMessage {
  const SyncMessage();

  /// 序列化为 JSON Map。`'t'` 字段是消息类型标识。
  Map<String, dynamic> toJson();
}

/// 客户端握手：声明身份 + 模式 + 本端 token。
///
/// 首次连接 `token = null`；已配对过的连接 `token = 配对时生成的 hex 字符串`。
final class HelloMessage extends SyncMessage {
  final String id;
  final String name;
  final String platform;
  final String mode; // 'private' | 'public'
  final String? token;
  final int version;

  const HelloMessage({
    required this.id,
    required this.name,
    required this.platform,
    required this.mode,
    this.token,
    this.version = 2,
  });

  @override
  Map<String, dynamic> toJson() => {
    't': 'hello',
    'id': id,
    'name': name,
    'platform': platform,
    'mode': mode,
    'ver': version,
    if (token != null) 'token': token,
  };
}

/// 服务端对 hello 的回应。
///
/// `ok = true` → 直接进入 syncing；`ok = false` 且 `reason = 'need_pin'` → 对端需发送 `PinMessage`。
/// `token` 字段在 `ok = true` 时携带本端 token，对端用它做未来的 hello 验证。
final class HelloAckMessage extends SyncMessage {
  final bool ok;
  final String? reason;
  final String? peerId;
  final String? peerName;
  final String? token;
  final int version;

  const HelloAckMessage({
    required this.ok,
    this.reason,
    this.peerId,
    this.peerName,
    this.token,
    this.version = 1,
  });

  @override
  Map<String, dynamic> toJson() => {
    't': 'hello-ack',
    'ok': ok,
    if (reason != null) 'reason': reason,
    if (peerId != null) 'id': peerId,
    if (peerName != null) 'name': peerName,
    'ver': version,
    if (token != null) 'token': token,
  };
}

/// 私有模式配对：发起方提交对端的 6 位 PIN。
///
/// 本机 token 不在此消息中交换，由 [PinAckMessage] 在双方 PIN 校验通过后回带。
final class PinMessage extends SyncMessage {
  final String code;

  /// 旧协议遗留字段；当前收发双方都不使用。
  final String? token;

  const PinMessage({required this.code, this.token});

  @override
  Map<String, dynamic> toJson() => {
    't': 'pin',
    'code': code,
    if (token != null) 'token': token,
  };
}

/// 配对结果。
///
/// - `ok = false`：对端拒绝 / PIN 错误。
/// - `ok = true` 时：
///   - `code` 携带被动方（B）用户输入的"对端（A）的 PIN"，由 A 端 verifyPin 校验。
///   - `token` 携带发送方的 selfToken，对端用它做未来的 hello 验证。
///   - A 端校验通过后会再发一次 `PinAckMessage(ok=true, token=A.selfToken)`（无 code）
///     作为最终回执，B 端收到后才进入 syncing——双方 PIN 都通过才会成功握手。
final class PinAckMessage extends SyncMessage {
  final bool ok;
  final String? code;
  final String? token;

  const PinAckMessage({required this.ok, this.code, this.token});

  @override
  Map<String, dynamic> toJson() => {
    't': 'pin-ack',
    'ok': ok,
    if (code != null) 'code': code,
    if (token != null) 'token': token,
  };
}

/// 现在播放状态广播。
///
/// 私有模式：携带 `music + position + isPlaying + queue + currentIndex`。
/// 公共模式：仅携带 `music + position + isPlaying`（`queue` 字段被省略）。
final class StateMessage extends SyncMessage {
  final Music? music;
  final int positionMs;
  final bool isPlaying;
  final List<Music> queue;
  final int currentIndex;

  const StateMessage({
    this.music,
    this.positionMs = 0,
    this.isPlaying = false,
    this.queue = const [],
    this.currentIndex = 0,
  });

  @override
  Map<String, dynamic> toJson() {
    final m = {
      't': 'state',
      'music': music?.toJson(),
      'positionMs': positionMs,
      'isPlaying': isPlaying,
      'currentIndex': currentIndex,
    };
    if (queue.isNotEmpty) {
      m['queue'] = queue.map((e) => e.toJson()).toList();
    }
    return m;
  }
}

/// 正在播放歌单变更广播（仅私有模式）。
///
/// 与 [StateMessage] 解耦：本消息仅在 `coordinator.playlist` 变化时触发，
/// 携带完整的 `queue + currentIndex`，用于对端镜像本端的"现在播放列表"。
/// 播放状态（曲目 / 进度 / 暂停）由独立的 [StateMessage] 同步。
final class PlaylistMessage extends SyncMessage {
  final List<Music> queue;
  final int currentIndex;

  const PlaylistMessage({this.queue = const [], this.currentIndex = 0});

  @override
  Map<String, dynamic> toJson() => {
    't': 'playlist',
    'currentIndex': currentIndex,
    if (queue.isNotEmpty) 'queue': queue.map((e) => e.toJson()).toList(),
  };
}

/// [CmdMessage.action] 的取值常量。
///
/// 收发两侧共用一份，避免服务层 switch 与 UI 各写一套字符串字面量。
abstract final class CmdActions {
  static const String play = 'play';
  static const String pause = 'pause';
  static const String resume = 'resume';
  static const String seek = 'seek';
  static const String next = 'next';
  static const String prev = 'prev';
  static const String playAt = 'playAt';
  static const String playMusic = 'playMusic';

  /// 请求对端立刻回推一次「正在播放」快照（同步面板打开时刷新用）。
  ///
  /// 不认识该动作的旧版本对端会直接忽略，属兼容降级：面板只是拿不到首帧，
  /// 仍会在对端下一次状态广播（播放/暂停/切歌）时补齐。
  static const String requestState = 'state';

  /// 被控端收到该动作时是否应先退出漫游（交出漫游会话，跟随主控端）。
  ///
  /// 遥控意味着主控端接管播放：被控端若留着漫游会话，续杯会往队列里追加
  /// 推荐曲、打乱主控端看到的队列，被控端就跟不住了。
  /// [requestState] 是只读索取快照（面板打开 / 切换设备时发送），
  /// 不改变播放状态，因此不触发退出。
  static bool exitsRoaming(String action) => action != requestState;
}

/// 远程控制指令（仅私有模式接收）。
///
/// `action` 取 [CmdActions] 中的常量。
final class CmdMessage extends SyncMessage {
  final String action;
  final Map<String, dynamic>? payload;

  const CmdMessage({required this.action, this.payload});

  @override
  Map<String, dynamic> toJson() => {
    't': 'cmd',
    'action': action,
    if (payload != null) 'payload': payload,
  };
}

/// 私有群组拓扑快照。
///
/// 每条边表示一次已验证的直接私有配对。该消息只允许在 private 会话中传播；
/// mDNS 发现本身不会触发群组加入。
final class RosterMessage extends SyncMessage {
  final List<Map<String, String>> edges;

  const RosterMessage({this.edges = const []});

  @override
  Map<String, dynamic> toJson() => {'t': 'roster', 'edges': edges};
}

/// 私有配对边撤销通知。
final class RevokeMessage extends SyncMessage {
  final String a;
  final String b;

  const RevokeMessage({required this.a, required this.b});

  @override
  Map<String, dynamic> toJson() => {'t': 'revoke', 'a': a, 'b': b};
}

/// 发起端向对端请求某个私有同步歌单的完整 op 日志。
///
/// 仅在 private 会话中处理；公共只读会话不参与用户歌单同步。
final class PlaylistOpsRequestMessage extends SyncMessage {
  final String requestId;
  final String playlistId;

  const PlaylistOpsRequestMessage({
    required this.requestId,
    required this.playlistId,
  });

  @override
  Map<String, dynamic> toJson() => {
    't': 'playlist-ops-req',
    'requestId': requestId,
    'playlistId': playlistId,
  };
}

/// 对端返回的 playlist op 日志（通常是该歌单的全部已知 op）。
final class PlaylistOpsResponseMessage extends SyncMessage {
  final String requestId;
  final String playlistId;
  final List<PlaylistOp> ops;
  final bool ok;
  final String? error;

  const PlaylistOpsResponseMessage({
    required this.requestId,
    required this.playlistId,
    this.ops = const [],
    this.ok = true,
    this.error,
  });

  @override
  Map<String, dynamic> toJson() => {
    't': 'playlist-ops-res',
    'requestId': requestId,
    'playlistId': playlistId,
    'ops': [for (final op in ops) op.toJson()],
    'ok': ok,
    if (error != null) 'error': error,
  };
}

/// 发起端合并成功后，把合并日志（含冲突补偿 op）强制推送给对端。
///
/// 对端收到后以该日志整体替换本地 replica 并物化到歌单表；属于 git
/// force push 语义。
final class PlaylistForcePushMessage extends SyncMessage {
  final String mergeId;
  final String playlistId;
  final List<PlaylistOp> ops;

  /// 发起端合并后状态的逻辑指纹，接收端重放后校验一致才 ACK。
  final String stateFingerprint;

  const PlaylistForcePushMessage({
    required this.mergeId,
    required this.playlistId,
    required this.ops,
    required this.stateFingerprint,
  });

  @override
  Map<String, dynamic> toJson() => {
    't': 'playlist-force-push',
    'mergeId': mergeId,
    'playlistId': playlistId,
    'ops': [for (final op in ops) op.toJson()],
    'stateFingerprint': stateFingerprint,
  };
}

/// 对端强制推送的回执。
///
/// force push 一旦发出即视为对端必须合并并自动加入追踪：
/// - 正常应用并落盘：`ok = true` 且携带重放后的 [stateFingerprint]；
/// - 校验 / 落盘失败：`ok = false`，`error` 说明原因。
final class PlaylistForcePushAckMessage extends SyncMessage {
  final String mergeId;
  final String playlistId;
  final bool ok;
  final String? error;
  final String? stateFingerprint;

  const PlaylistForcePushAckMessage({
    required this.mergeId,
    required this.playlistId,
    required this.ok,
    this.error,
    this.stateFingerprint,
  });

  @override
  Map<String, dynamic> toJson() => {
    't': 'playlist-force-push-ack',
    'mergeId': mergeId,
    'playlistId': playlistId,
    'ok': ok,
    if (error != null) 'error': error,
    if (stateFingerprint != null) 'stateFingerprint': stateFingerprint,
  };
}

/// 对端已追踪歌单的摘要（用于发现两边追踪集合的不对称）。
class TrackedPlaylistSummary {
  final String playlistId;
  final String name;
  final int trackCount;
  final int opCount;
  final String fingerprint;

  const TrackedPlaylistSummary({
    required this.playlistId,
    required this.name,
    required this.trackCount,
    required this.opCount,
    required this.fingerprint,
  });

  factory TrackedPlaylistSummary.fromJson(Map<String, dynamic> json) {
    return TrackedPlaylistSummary(
      playlistId: json['playlistId'] as String,
      name: json['name'] as String? ?? '',
      trackCount: (json['trackCount'] as num?)?.toInt() ?? 0,
      opCount: (json['opCount'] as num?)?.toInt() ?? 0,
      fingerprint: json['fingerprint'] as String? ?? '',
    );
  }

  Map<String, dynamic> toJson() => {
    'playlistId': playlistId,
    'name': name,
    'trackCount': trackCount,
    'opCount': opCount,
    'fingerprint': fingerprint,
  };
}

/// 发起端交换「本端已追踪歌单列表」。
///
/// 两边各自独立打开追踪的歌单无法靠 op 合并出存在性，必须先对比追踪集合，
/// 把不对称的歌单作为冲突交给用户选择。
final class PlaylistTrackingRequestMessage extends SyncMessage {
  final String requestId;

  /// 发起端当前已追踪的歌单 id（仅作信息参考，对端按自己的追踪列表回应）。
  final List<String> playlistIds;

  const PlaylistTrackingRequestMessage({
    required this.requestId,
    this.playlistIds = const [],
  });

  @override
  Map<String, dynamic> toJson() => {
    't': 'playlist-tracking-req',
    'requestId': requestId,
    'playlistIds': playlistIds,
  };
}

/// 对端已追踪歌单摘要列表。
final class PlaylistTrackingResponseMessage extends SyncMessage {
  final String requestId;
  final List<TrackedPlaylistSummary> playlists;
  final bool ok;
  final String? error;

  const PlaylistTrackingResponseMessage({
    required this.requestId,
    this.playlists = const [],
    this.ok = true,
    this.error,
  });

  @override
  Map<String, dynamic> toJson() => {
    't': 'playlist-tracking-res',
    'requestId': requestId,
    'playlists': [for (final p in playlists) p.toJson()],
    'ok': ok,
    if (error != null) 'error': error,
  };
}

/// 心跳。
final class PingMessage extends SyncMessage {
  const PingMessage();
  @override
  Map<String, dynamic> toJson() => {'t': 'ping'};
}

/// 心跳应答。
final class PongMessage extends SyncMessage {
  const PongMessage();
  @override
  Map<String, dynamic> toJson() => {'t': 'pong'};
}

/// 主动断开通知的语义。
enum ByeReason {
  /// 普通断开（心跳超时、用户关闭 LAN 同步等）。
  disconnect,

  /// 主动取消私有配对。接收方应同步清除本地持有的对端 token。
  unpair,
}

/// 主动断开通知。
final class ByeMessage extends SyncMessage {
  const ByeMessage({this.reason = ByeReason.disconnect});
  final ByeReason reason;
  @override
  Map<String, dynamic> toJson() => {'t': 'bye', 'reason': reason.name};
}
