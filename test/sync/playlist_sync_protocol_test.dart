import 'package:flutter_test/flutter_test.dart';

import 'package:bilimusic/features/lan_sync/models/sync_message.dart';
import 'package:bilimusic/features/lan_sync/services/sync_protocol.dart';
import 'package:bilimusic/features/playlist_sync/crdt/playlist_crdt.dart';
import 'package:bilimusic/features/playlist_sync/models/playlist_op.dart';

import '../playlist_sync/test_helpers.dart';

T _roundTrip<T extends SyncMessage>(T message) {
  final decoded = SyncProtocol.tryDecode(SyncProtocol.encode(message));
  expect(decoded.$2, greaterThan(0));
  expect(decoded.$1, isA<T>());
  return decoded.$1! as T;
}

void main() {
  test('playlist ops 请求 / 响应经协议帧往返保真', () {
    final replica = PlaylistCrdtReplica(
      playlistId: 'playlist_1',
      replicaId: 'device-A',
    );
    replica.setMeta(PlaylistMetaFields.name, '共享歌单');
    replica.setMeta(PlaylistMetaFields.description, null);
    final m1 = testMusic('BV1', cid: '111', title: '第一首');
    final m2 = testMusic('BV2', title: '第二首');
    replica.addTrack(m1);
    replica.addTrack(m2);
    final removed = replica.removeTrack(m1.key)!;
    final moved = replica.moveTrack(m2.key, 0)!;

    final request = _roundTrip(
      const PlaylistOpsRequestMessage(
        requestId: 'req-1',
        playlistId: 'playlist_1',
      ),
    );
    expect(request.requestId, 'req-1');
    expect(request.playlistId, 'playlist_1');

    final response = _roundTrip(
      PlaylistOpsResponseMessage(
        requestId: 'req-1',
        playlistId: 'playlist_1',
        ops: replica.ops,
      ),
    );
    expect(response.ok, isTrue);
    expect(response.error, isNull);
    expect(response.ops, hasLength(replica.ops.length));
    expect(response.ops.map((o) => o.id), replica.ops.map((o) => o.id));
    expect(response.ops.map((o) => o.type), replica.ops.map((o) => o.type));
    final restored = PlaylistCrdtReplica(
      playlistId: 'playlist_1',
      replicaId: 'device-B',
      initialOps: response.ops,
    );
    expect(restored.state.name, '共享歌单');
    expect(restored.state.description, isNull);
    expect(restored.state.trackKeys, [m2.key]);
    expect(restored.state.track(m2.key)!.music.title, '第二首');
    expect(removed.removes, hasLength(1));
    expect(moved.type, PlaylistOpType.moveTrack);
  });

  test('force push 与其 ACK（成功 / 失败）往返保真', () {
    final replica = PlaylistCrdtReplica(
      playlistId: 'favorites',
      replicaId: 'device-A',
    );
    final m = testMusic('BV9', cid: '99');
    replica.addTrack(m);

    final push = _roundTrip(
      PlaylistForcePushMessage(
        mergeId: 'merge-1',
        playlistId: 'favorites',
        ops: replica.ops,
        stateFingerprint: replica.state.fingerprint,
      ),
    );
    expect(push.mergeId, 'merge-1');
    expect(push.ops.single.trackKey, m.key);
    expect(push.stateFingerprint, replica.state.fingerprint);

    final ack = _roundTrip(
      PlaylistForcePushAckMessage(
        mergeId: 'merge-1',
        playlistId: 'favorites',
        ok: true,
        stateFingerprint: replica.state.fingerprint,
      ),
    );
    expect(ack.ok, isTrue);
    expect(ack.error, isNull);
    expect(ack.stateFingerprint, replica.state.fingerprint);

    final failed = _roundTrip(
      const PlaylistForcePushAckMessage(
        mergeId: 'merge-1',
        playlistId: 'favorites',
        ok: false,
        error: '校验失败',
      ),
    );
    expect(failed.ok, isFalse);
    expect(failed.error, '校验失败');
  });

  test('追踪查询 / 响应经协议帧往返保真', () {
    final request = _roundTrip(
      const PlaylistTrackingRequestMessage(
        requestId: 'tracking-1',
        playlistIds: ['playlist_1', 'favorites'],
      ),
    );
    expect(request.requestId, 'tracking-1');
    expect(request.playlistIds, ['playlist_1', 'favorites']);

    final response = _roundTrip(
      const PlaylistTrackingResponseMessage(
        requestId: 'tracking-1',
        playlists: [
          TrackedPlaylistSummary(
            playlistId: 'playlist_1',
            name: '共享歌单',
            trackCount: 3,
            opCount: 9,
            fingerprint: 'abc123',
          ),
        ],
      ),
    );
    expect(response.ok, isTrue);
    expect(response.error, isNull);
    expect(response.playlists.single.playlistId, 'playlist_1');
    expect(response.playlists.single.name, '共享歌单');
    expect(response.playlists.single.trackCount, 3);
    expect(response.playlists.single.opCount, 9);
    expect(response.playlists.single.fingerprint, 'abc123');

    final failure = _roundTrip(
      const PlaylistTrackingResponseMessage(
        requestId: 'tracking-2',
        ok: false,
        error: '读取失败',
      ),
    );
    expect(failure.ok, isFalse);
    expect(failure.error, '读取失败');
    expect(failure.playlists, isEmpty);
  });

  test('不同歌单 ops 的 playlistId 属于 op 自身且校验严格', () {
    final a = PlaylistCrdtReplica(playlistId: 'p1', replicaId: 'A');
    a.addTrack(testMusic('BV1'));
    final op = a.ops.single;
    expect(op.toJson()['playlistId'], 'p1');
    expect(
      () => PlaylistCrdtReplica(
        playlistId: 'p2',
        replicaId: 'B',
        initialOps: [op],
      ),
      throwsArgumentError,
    );
  });
}
