import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:bilimusic/features/playlist_sync/crdt/playlist_crdt.dart';
import 'package:bilimusic/features/playlist_sync/models/playlist_op.dart';
import 'package:bilimusic/features/playlist_sync/services/playlist_sync_store.dart';

import 'test_helpers.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUp(() => SharedPreferences.setMockInitialValues({}));

  test('SharedPreferences store 保存并恢复启用列表与 op 日志', () async {
    const store = SharedPreferencesPlaylistSyncStore();
    final replica = PlaylistCrdtReplica(
      playlistId: 'playlist_1',
      replicaId: 'device-A',
    );
    replica.setMeta(PlaylistMetaFields.name, '共享歌单');
    replica.setMeta(PlaylistMetaFields.description, '简介');
    replica.addTrack(testMusic('BV1'));
    replica.addTrack(testMusic('BV2'));
    replica.removeTrack('BV1_');
    replica.moveTrack('BV2_', 0);

    await store.save(
      PlaylistSyncStoredState(
        enabledPlaylistIds: const ['playlist_1', 'favorites'],
        opsByPlaylist: {'playlist_1': replica.ops},
      ),
    );

    final restored = await store.load();
    expect(restored.enabledPlaylistIds, ['playlist_1', 'favorites']);
    final ops = restored.opsByPlaylist['playlist_1']!;
    expect(ops.map((o) => o.id), replica.ops.map((o) => o.id));
    expect(ops.map((o) => o.type), replica.ops.map((o) => o.type));
    final replayed = PlaylistCrdtReplica(
      playlistId: 'playlist_1',
      replicaId: 'device-B',
      initialOps: ops,
    );
    expect(replayed.state.fingerprint, replica.state.fingerprint);
    expect(replayed.state.trackKeys, ['BV2_']);
  });

  test('空存储 / 损坏 JSON 回退为空状态，损坏的单条 op 被丢弃', () async {
    const store = SharedPreferencesPlaylistSyncStore();
    expect((await store.load()).isEmpty, isTrue);

    await store.save(
      PlaylistSyncStoredState(
        enabledPlaylistIds: const ['p'],
        opsByPlaylist: {
          'p': [
            PlaylistCrdtReplica(
              playlistId: 'p',
              replicaId: 'A',
            ).addTrack(testMusic('BV1')),
          ],
        },
      ),
    );
    final prefs = await SharedPreferences.getInstance();
    final raw = prefs.getString(SharedPreferencesPlaylistSyncStore.prefsKey)!;
    // 破坏 replicas.p 中唯一一条 op 的 type 字段，模拟部分损坏。
    final broken = raw.replaceFirst('"type":"addTrack"', '"type":"unknown"');
    await prefs.setString(SharedPreferencesPlaylistSyncStore.prefsKey, broken);
    final partial = await store.load();
    expect(partial.enabledPlaylistIds, ['p']);
    expect(partial.opsByPlaylist['p'], isNull);

    await prefs.setString(SharedPreferencesPlaylistSyncStore.prefsKey, '{bad');
    expect((await store.load()).isEmpty, isTrue);
  });
}
