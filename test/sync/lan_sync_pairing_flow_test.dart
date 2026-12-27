import 'dart:async';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter_cache_manager/flutter_cache_manager.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:bilimusic/core/network/api_service.dart';
import 'package:bilimusic/core/network/bili_client.dart';
import 'package:bilimusic/domain/music.dart';
import 'package:bilimusic/domain/peer_device.dart';
import 'package:bilimusic/features/lan_sync/models/sync_message.dart';
import 'package:bilimusic/features/lan_sync/services/device_identity.dart';
import 'package:bilimusic/features/lan_sync/services/lan_sync_service.dart';
import 'package:bilimusic/features/lan_sync/services/pairing_service.dart';
import 'package:bilimusic/features/lan_sync/services/sync_protocol.dart';
import 'package:bilimusic/features/player/logic/audio_effects_service.dart';
import 'package:bilimusic/features/player/logic/dual_audio_service.dart';
import 'package:bilimusic/features/player/logic/notification_service.dart';
import 'package:bilimusic/features/player/logic/player_coordinator.dart';
import 'package:bilimusic/features/playlist/playlist_service.dart';
import 'package:bilimusic/features/roam/roaming_service.dart';
import 'package:bilimusic/features/settings/settings_manager.dart';

/// 只给 PlayerCoordinator 提供 LAN 同步会用到的只读字段，不建 libmpv。
class _FakeDualAudioService extends DualAudioService {
  @override
  dynamic noSuchMethod(Invocation invocation) => null;
}

class _FakePlaylistService extends PlaylistService {
  final ValueNotifier<List<Music>> _tracks = ValueNotifier(const []);
  final ValueNotifier<int?> _index = ValueNotifier(null);

  @override
  ValueListenable<List<Music>> get currentPlaylist => _tracks;

  @override
  ValueListenable<int?> get currentIndex => _index;

  @override
  Music? get currentMusic => null;

  @override
  int get playlistLength => 0;

  @override
  int? get currentIndexSync => null;

  @override
  dynamic noSuchMethod(Invocation invocation) => null;
}

class _FakeCacheManager implements CacheManager {
  @override
  dynamic noSuchMethod(Invocation invocation) => null;
}

class _FakeApiService extends ApiService {
  _FakeApiService() : super(musicCache: _FakeCacheManager());

  @override
  dynamic noSuchMethod(Invocation invocation) => null;
}

/// 直接说协议帧的原始对端，用来精确控制握手时序。
class _RawPeer {
  _RawPeer(this.socket) {
    socket.listen(
      _onData,
      onDone: () {
        if (!_done.isCompleted) _done.complete();
      },
    );
  }

  final Socket socket;
  final _done = Completer<void>();
  Uint8List _buffer = Uint8List(0);
  final _messages = StreamController<SyncMessage>.broadcast();

  void send(SyncMessage message) => socket.add(SyncProtocol.encode(message));

  void _onData(Uint8List data) {
    final combined = Uint8List(_buffer.length + data.length);
    combined.setRange(0, _buffer.length, _buffer);
    combined.setRange(_buffer.length, combined.length, data);
    _buffer = combined;
    while (true) {
      final (message, consumed) = SyncProtocol.tryDecode(_buffer);
      if (message == null) break;
      _buffer = _buffer.sublist(consumed);
      _messages.add(message);
    }
  }

  /// 必须在触发对端回包之前调用，避免广播流丢帧。
  Future<T> next<T extends SyncMessage>() =>
      _messages.stream.firstWhere((m) => m is T).then((m) => m as T);

  Future<void> get closed => _done.future;

  Future<void> dispose() async {
    await _messages.close();
    await socket.close();
  }
}

class _Harness {
  _Harness({required this.service, required this.pairing, required this.port});

  final LanSyncService service;
  final PairingService pairing;
  final int port;
  final List<PinRequest> pinRequests = [];
  final List<PairingResult> pairingResults = [];
  final List<List<PeerDevice>> peerSnapshots = [];
  final List<StreamSubscription<dynamic>> _subs = [];
  PlayerCoordinator? _coordinator;

  void listen() {
    _subs.add(service.pinRequests.listen(pinRequests.add));
    _subs.add(service.pairingResults.listen(pairingResults.add));
    _subs.add(service.peerList.listen(peerSnapshots.add));
  }

  Future<_RawPeer> connectPeer(String id, {String? token}) async {
    final socket = await Socket.connect(InternetAddress.loopbackIPv4, port);
    final peer = _RawPeer(socket);
    peer.send(
      HelloMessage(
        id: id,
        name: 'Device-$id',
        platform: 'windows',
        mode: 'private',
        token: token,
      ),
    );
    return peer;
  }

  /// 完成一次完整配对：raw peer 发起 hello → 本地验证对方输入的 PIN →
  /// 本地用户输入对端 PIN → 双方交换 token 进入 syncing。
  Future<_RawPeer> pairWithRawPeer({
    required String peerId,
    required String peerToken,
  }) async {
    final peer = await connectPeer(peerId);
    final helloAck = await peer.next<HelloAckMessage>();
    expect(helloAck.ok, isFalse);
    expect(helloAck.reason, 'need_pin');

    peer.send(const PinMessage(code: '123456'));
    await _waitFor(() => pinRequests.any((r) => r.peerId == peerId));

    final pinAckFuture = peer.next<PinAckMessage>();
    await service.acceptPeerPairing(peerId, 'pin-$peerId');
    final pinAck = await pinAckFuture;
    expect(pinAck.ok, isTrue);
    expect(pinAck.token, 'token-local');

    peer.send(PinAckMessage(ok: true, token: peerToken));
    await _waitFor(() => pairing.expectedTokenFor(peerId) == peerToken);
    return peer;
  }

  Future<void> dispose() async {
    for (final sub in _subs) {
      await sub.cancel();
    }
    await service.dispose();
    await _coordinator?.dispose();
  }
}

Future<int> _freePort() async {
  final server = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
  final port = server.port;
  await server.close();
  return port;
}

Future<void> _waitFor(bool Function() predicate) async {
  final deadline = DateTime.now().add(const Duration(seconds: 5));
  while (!predicate()) {
    if (DateTime.now().isAfter(deadline)) {
      fail('condition not met before timeout');
    }
    await Future<void>.delayed(const Duration(milliseconds: 10));
  }
}

Future<_Harness> _startHarness() async {
  SharedPreferences.setMockInitialValues({
    'lan_device_id': 'local',
    'lan_device_name': 'Local',
    'lan_pairing_pin': '123456',
    'lan_pairing_self_token': 'token-local',
    'lan_sync_mode': 'private',
  });
  final pairing = PairingService();
  await pairing.load();
  final identity = DeviceIdentity();
  await identity.load();
  final settings = SettingsManager();
  await settings.init();
  final playlist = _FakePlaylistService();
  final coordinator = PlayerCoordinator(
    audioService: _FakeDualAudioService(),
    audioEffectsService: AudioEffectsService(),
    settingsManager: settings,
    playlistService: playlist,
    notificationService: NotificationService(),
    apiService: _FakeApiService(),
    roamingService: RoamingService(
      client: BiliClient(),
      playlistService: playlist,
    ),
  );
  final port = await _freePort();
  final service = LanSyncService(
    identity: identity,
    pairing: pairing,
    settings: settings,
    coordinator: coordinator,
    port: port,
  );
  await service.start();
  // 等 ServerSocket 绑定完成（mDNS 在测试环境会失败并回滚，不影响端口监听）。
  await Future<void>.delayed(const Duration(milliseconds: 100));
  final harness = _Harness(service: service, pairing: pairing, port: port)
    .._coordinator = coordinator;
  harness.listen();
  return harness;
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test('被动方只在收到并校验 PinMessage 后弹一次配对请求框', () async {
    final harness = await _startHarness();
    addTearDown(harness.dispose);

    final peer = await harness.connectPeer('peer-a');
    addTearDown(peer.dispose);

    final helloAck = await peer.next<HelloAckMessage>();
    expect(helloAck.ok, isFalse);
    expect(helloAck.reason, 'need_pin');

    // 仅收到 hello 时不能抢先弹窗，否则后续会与 PinMessage 触发的弹窗叠加。
    await Future<void>.delayed(const Duration(milliseconds: 100));
    expect(harness.pinRequests, isEmpty);

    final pinRequested = _waitFor(() => harness.pinRequests.isNotEmpty);
    peer.send(const PinMessage(code: '123456'));
    await pinRequested;
    expect(harness.pinRequests, hasLength(1));
    expect(harness.pinRequests.single.peerId, 'peer-a');

    // 重复的 PinMessage 不应重复弹窗。
    peer.send(const PinMessage(code: '123456'));
    await Future<void>.delayed(const Duration(milliseconds: 100));
    expect(harness.pinRequests, hasLength(1));
  });

  test('对端发送 unpair bye 后删除已存 token 与持久化记录，旧 token 不能强制重连', () async {
    final harness = await _startHarness();
    addTearDown(harness.dispose);

    final peer = await harness.pairWithRawPeer(
      peerId: 'peer-a',
      peerToken: 'token-a',
    );
    addTearDown(peer.dispose);
    expect(harness.pairing.expectedTokenFor('peer-a'), 'token-a');

    final closed = peer.closed;
    peer.send(const ByeMessage(reason: ByeReason.unpair));
    await _waitFor(() => harness.pairing.expectedTokenFor('peer-a') == null);
    await closed;

    final prefs = await SharedPreferences.getInstance();
    expect(
      prefs.getString('lan_pairing_peer_tokens'),
      isNot(contains('peer-a')),
    );
    expect(prefs.getString('lan_pairing_edges'), isNot(contains('peer-a')));

    // 用旧 token 强行重连：应回到 need_pin，而不是直接放行。
    final attacker = await harness.connectPeer('peer-a', token: 'token-a');
    addTearDown(attacker.dispose);
    final ack = await attacker.next<HelloAckMessage>();
    expect(ack.ok, isFalse);
    expect(ack.reason, 'need_pin');
  });

  test('本地取消配对即使用户仍可经第三方到达也删除 token，并通知对端 unpair', () async {
    final harness = await _startHarness();
    addTearDown(harness.dispose);

    final peer = await harness.pairWithRawPeer(
      peerId: 'peer-a',
      peerToken: 'token-a',
    );
    addTearDown(peer.dispose);

    // 模拟多设备群组：local 还配对了 peer-c，且通过 roster 知道 peer-a ↔ peer-c，
    // 取消与 peer-a 的直接配对后，peer-a 在图上仍可达。
    await harness.pairing.rememberDirectPeer('peer-c', 'token-c');
    await harness.pairing.mergeRoster([
      {'a': 'peer-a', 'aToken': 'token-a', 'b': 'peer-c', 'bToken': 'token-c'},
    ]);
    expect(harness.pairing.expectedTokenFor('peer-a'), 'token-a');

    final byeFuture = peer.next<ByeMessage>();
    await harness.service.unpair('peer-a');
    final bye = await byeFuture;
    expect(bye.reason, ByeReason.unpair);

    expect(harness.pairing.expectedTokenFor('peer-a'), isNull);
    expect(harness.pairing.expectedTokenFor('peer-c'), 'token-c');
    expect(
      harness.pairing.rosterEdges.any(
        (e) => e['a'] == 'peer-a' || e['b'] == 'peer-a',
      ),
      isFalse,
    );

    final prefs = await SharedPreferences.getInstance();
    expect(
      prefs.getString('lan_pairing_peer_tokens'),
      isNot(contains('peer-a')),
    );
    expect(prefs.getString('lan_pairing_edges'), isNot(contains('peer-a')));

    // 其它设备转发一份旧 roster 不能把已解除的对端重新带回来。
    await harness.pairing.mergeRoster([
      {'a': 'peer-a', 'aToken': 'token-a', 'b': 'peer-c', 'bToken': 'token-c'},
    ]);
    expect(harness.pairing.expectedTokenFor('peer-a'), isNull);

    // 本地 UI 收到的快照中该设备应变为未配对。
    await _waitFor(
      () =>
          harness.peerSnapshots.isNotEmpty &&
          harness.peerSnapshots.last
              .where((p) => p.id == 'peer-a')
              .every((p) => !p.isPaired),
    );

    // 旧 token 再连回来也必须重新走 PIN。
    final attacker = await harness.connectPeer('peer-a', token: 'token-a');
    addTearDown(attacker.dispose);
    final ack = await attacker.next<HelloAckMessage>();
    expect(ack.ok, isFalse);
    expect(ack.reason, 'need_pin');
  });
}
