import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:bilimusic/features/lan_sync/models/sync_message.dart';
import 'package:bilimusic/features/playlist_sync/crdt/playlist_crdt.dart';
import 'package:bilimusic/features/playlist_sync/models/playlist_conflict.dart';
import 'package:bilimusic/features/playlist_sync/models/playlist_op.dart';
import 'package:bilimusic/features/playlist_sync/services/playlist_sync_service.dart';

import 'fake_sync_env.dart';
import 'test_helpers.dart';

const _p = 'playlist_1';
const _q = 'playlist_2';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late FakeSyncNetwork network;

  setUp(() {
    SharedPreferences.setMockInitialValues({});
    network = FakeSyncNetwork();
  });

  Future<FakeDevice> addDevice(
    String id, {
    FakePlaylistBackend? backend,
  }) async {
    final device = await buildFakeDevice(id: id, backend: backend);
    network.addNode(id, device.service);
    return device;
  }

  Future<void> seedSyncedPair(
    FakeDevice a,
    FakeDevice b, {
    String playlistId = _p,
    String name = '共享歌单',
    List<String> songIds = const ['BV1', 'BV2'],
  }) async {
    final songs = [for (final id in songIds) testMusic(id)];
    a.backend.putPlaylist(id: playlistId, name: name, songs: songs);
    b.backend.putPlaylist(id: playlistId, name: name, songs: songs);
    await a.service.enablePlaylist(playlistId);
    await b.service.enablePlaylist(playlistId);
    // 首次同步把两端日志对齐到同一份因果历史，后续编辑才是真正并发。
    final first = await a.service.syncNow();
    expect(first.conflicts, isEmpty);
    expect(first.fullySynced, isTrue);
  }

  group('基础同步流程', () {
    test('手动发起 -> 追踪交换 -> 对端返回 ops -> 自动合并 -> force push -> 对端 ACK', () async {
      final a = await addDevice('A');
      final b = await addDevice('B');
      await seedSyncedPair(a, b);

      // 两端在普通歌单 UI 里各自追加一首（未手动发起同步前不产生网络消息）。
      final m3 = testMusic('BV3');
      final m4 = testMusic('BV4');
      a.backend.setSongs(_p, [testMusic('BV1'), testMusic('BV2'), m3]);
      b.backend.setSongs(_p, [testMusic('BV1'), testMusic('BV2'), m4]);
      expect(b.backend.songsOf(_p), ['BV1_', 'BV2_', 'BV4_']);

      final prep = await a.service.prepareSync();
      expect(prep.respondedPeerIds, {'B'});
      expect(prep.pushPeerIds, ['B']);
      expect(prep.peerErrors, isEmpty);
      expect(prep.conflicts, isEmpty);
      expect(prep.incomingOpCount, greaterThan(0));
      final plan = prep.planFor(_p)!;
      expect(plan.localTracked, isTrue);
      expect(plan.trackingConflict, isNull);
      expect(plan.preview.mergedState.trackKeys, [
        'BV1_',
        'BV2_',
        'BV3_',
        'BV4_',
      ]);
      // 预演阶段不改本地也不推远端。
      expect(a.backend.songsOf(_p), ['BV1_', 'BV2_', 'BV3_']);
      expect(b.backend.songsOf(_p), ['BV1_', 'BV2_', 'BV4_']);

      final result = await a.service.completeSync(prep.sessionId);
      expect(result.succeeded, isTrue);
      expect(result.fullySynced, isTrue);
      expect(result.pushedPeerIds, ['B']);
      expect(result.failedPeers, isEmpty);
      expect(result.resolutionOps, isEmpty);
      expect(result.state.trackKeys, ['BV1_', 'BV2_', 'BV3_', 'BV4_']);
      expect(a.backend.songsOf(_p), result.state.trackKeys);
      expect(b.backend.songsOf(_p), result.state.trackKeys);
      expect(b.service.stateFor(_p)!.fingerprint, result.state.fingerprint);

      // 再无变更发起一次：对端日志已完全被本端包含，仍可成功强推。
      final again = await a.service.syncNow();
      expect(again.addedRemoteOps, 0);
      expect(again.fullySynced, isTrue);
    });

    test('同步后的歌单已落盘 op，对端日志与发起端最终一致', () async {
      final a = await addDevice('A');
      final b = await addDevice('B');
      await seedSyncedPair(a, b);

      final aOps = a.service.stateFor(_p)!.fingerprint;
      final bOps = b.service.stateFor(_p)!.fingerprint;
      expect(aOps, bOps);
      expect(a.service.opCountFor(_p), greaterThan(0));
      expect(a.service.opCountFor(_p), b.service.opCountFor(_p));
    });
  });

  group('冲突合并入口（合并 / 保留本机 / 丢弃本机）', () {
    test('并发改名 + 曲目增删：预演列出冲突，按选择生成补偿 op 并强推收敛', () async {
      final a = await addDevice('A');
      final b = await addDevice('B');
      await seedSyncedPair(a, b);

      // A：改名 + 删除 BV2。
      a.backend.setMeta(_p, name: 'A 名字');
      a.backend.setSongs(_p, [testMusic('BV1')]);

      // B：改名 + 删除 BV2 再重新加回（产生并发的新 add tag）。
      b.backend.setMeta(_p, name: 'B 名字');
      b.backend.setSongs(_p, [testMusic('BV1')]);
      await b.service.enablePlaylist(_p); // 手动触发一次本地 diff，等价于中途同步
      b.backend.setSongs(_p, [testMusic('BV1'), testMusic('BV2')]);
      await b.service.enablePlaylist(_p);

      final prep = await a.service.prepareSync();
      expect(prep.conflicts.map((c) => c.id), ['meta:name', 'track:BV2_']);
      final nameConflict = prep.conflicts[0];
      expect(nameConflict.type, PlaylistConflictType.meta);
      expect(nameConflict.localLabel, '「A 名字」');
      expect(nameConflict.remoteLabel, '「B 名字」');
      final trackConflict = prep.conflicts[1];
      expect(trackConflict.type, PlaylistConflictType.membership);
      expect(trackConflict.localLabel, '移除');
      expect(trackConflict.remoteLabel, '保留');
      // 自动合并：LWW 同 Lamport 时 B 的名字胜出；曲目新增优先保留 BV2。
      expect(prep.plans.single.preview.mergedState.name, 'B 名字');
      expect(prep.plans.single.preview.mergedState.trackKeys, ['BV1_', 'BV2_']);

      final result = await a.service.completeSync(
        prep.sessionId,
        choices: {
          'meta:name': ConflictChoice.keepLocal,
          'track:BV2_': ConflictChoice.discardLocal,
        },
      );
      expect(result.hadConflicts, isTrue);
      expect(result.choices['meta:name'], ConflictChoice.keepLocal);
      expect(result.choices['track:BV2_'], ConflictChoice.discardLocal);
      // 名称需要一条补偿 setMeta；曲目自动合并已是「保留」，无需补偿。
      expect(result.resolutionOps, hasLength(1));
      expect(result.resolutionOps.single.field, 'name');
      expect(result.state.name, 'A 名字');
      expect(result.state.trackKeys, ['BV1_', 'BV2_']);
      expect(result.pushedPeerIds, ['B']);
      expect(result.fullySynced, isTrue);

      expect(a.backend.songsOf(_p), ['BV1_', 'BV2_']);
      expect(b.backend.songsOf(_p), ['BV1_', 'BV2_']);
      expect((await b.backend.getPlaylistDetail(_p))!.name, 'A 名字');
      expect(b.service.stateFor(_p)!.fingerprint, result.state.fingerprint);
    });

    test('全部冲突都不指定选择时按合并处理', () async {
      final a = await addDevice('A');
      final b = await addDevice('B');
      await seedSyncedPair(a, b);

      a.backend.setMeta(_p, name: 'A 名字');
      b.backend.setMeta(_p, name: 'B 名字');
      final prep = await a.service.prepareSync();
      expect(prep.conflicts.map((c) => c.id), ['meta:name']);

      final result = await a.service.completeSync(prep.sessionId);
      expect(result.choices, {'meta:name': ConflictChoice.merge});
      expect(result.state.name, 'B 名字');
      expect(result.resolutionOps, isEmpty);
      expect(result.fullySynced, isTrue);
      expect((await b.backend.getPlaylistDetail(_p))!.name, 'B 名字');
    });

    test('取消会话 / 未知冲突 id / 重复提交的边界行为', () async {
      final a = await addDevice('A');
      final b = await addDevice('B');
      await seedSyncedPair(a, b);

      a.backend.setMeta(_p, name: 'A 名字');
      b.backend.setMeta(_p, name: 'B 名字');

      final cancelled = await a.service.prepareSync();
      expect(a.service.cancelSync(cancelled.sessionId), isTrue);
      expect(a.service.cancelSync(cancelled.sessionId), isFalse);
      await expectLater(
        a.service.completeSync(cancelled.sessionId),
        throwsA(isA<PlaylistSyncException>()),
      );
      // 取消不改本地。
      expect((await a.backend.getPlaylistDetail(_p))!.name, 'A 名字');

      final prep = await a.service.prepareSync();
      await expectLater(
        a.service.completeSync(
          prep.sessionId,
          choices: {'not:a:conflict': ConflictChoice.merge},
        ),
        throwsArgumentError,
      );
      // 未知冲突 id 校验失败时会话仍可继续使用。
      final result = await a.service.completeSync(prep.sessionId);
      expect(result.fullySynced, isTrue);
      await expectLater(
        a.service.completeSync(prep.sessionId),
        throwsA(isA<PlaylistSyncException>()),
      );
    });
  });

  group('追踪集合不对称（本地有/对端没有、本地没有/对端有）', () {
    test('本地有、对端没有：合并/保留本机都推送对端并自动加入追踪，丢弃本机不发 op 并删除本机歌单', () async {
      for (final choice in const [
        ConflictChoice.merge,
        ConflictChoice.keepLocal,
      ]) {
        network = FakeSyncNetwork();
        final a = await addDevice('A');
        final b = await addDevice('B');
        a.backend.putPlaylist(
          id: _p,
          name: '只在 A 追踪',
          songs: [testMusic('BV1'), testMusic('BV2')],
        );
        await a.service.enablePlaylist(_p);
        // B 存在同名 id 的未追踪本地副本，force push 会覆盖它。
        b.backend.putPlaylist(
          id: _p,
          name: 'B 本地旧歌单',
          songs: [testMusic('BV9')],
        );
        expect(b.service.isEnabled(_p), isFalse);

        final prep = await a.service.prepareSync();
        final plan = prep.plans.single;
        expect(plan.localTracked, isTrue);
        expect(plan.trackingPeerIds, isEmpty);
        expect(plan.nonTrackingPeerIds, ['B']);
        expect(prep.conflicts.single.id, 'tracking:$_p');
        expect(prep.conflicts.single.type, PlaylistConflictType.tracking);

        final result = await a.service.completeSync(
          prep.sessionId,
          choices: {'tracking:$_p': choice},
        );
        expect(result.pushedPeerIds, ['B']);
        expect(result.failedPeers, isEmpty);
        expect(result.fullySynced, isTrue);
        expect(a.backend.songsOf(_p), ['BV1_', 'BV2_']);
        expect(b.backend.songsOf(_p), ['BV1_', 'BV2_']);
        expect((await b.backend.getPlaylistDetail(_p))!.name, '只在 A 追踪');
        // 一旦发送 op，对端无论如何都会合并并自动追踪（无 no-op）。
        expect(b.service.isEnabled(_p), isTrue);
        expect(
          b.service.stateFor(_p)!.fingerprint,
          a.service.stateFor(_p)!.fingerprint,
        );
      }

      // 丢弃本机（不动）：不向对端发 op，本机丢弃歌单与追踪。
      network = FakeSyncNetwork();
      final a = await addDevice('A');
      final b = await addDevice('B');
      a.backend.putPlaylist(id: _p, name: '只在 A 追踪', songs: [testMusic('BV1')]);
      await a.service.enablePlaylist(_p);
      final prep = await a.service.prepareSync();
      expect(prep.conflicts.single.id, 'tracking:$_p');

      final result = await a.service.completeSync(
        prep.sessionId,
        choices: {'tracking:$_p': ConflictChoice.discardLocal},
      );
      expect(result.pushedPeerIds, isEmpty);
      expect(result.fullySynced, isTrue);
      expect(result.items.single.localDiscarded, isTrue);
      expect(await a.backend.getPlaylistDetail(_p), isNull);
      expect(a.service.isEnabled(_p), isFalse);
      expect(a.service.stateFor(_p), isNull);
      expect(await b.backend.getPlaylistDetail(_p), isNull);
      expect(b.service.isEnabled(_p), isFalse);
    });

    test('本地没有、对端有：保留本机不动；合并与丢弃本机拉到本地并追踪', () async {
      // 保留本机：不拉取、不发 op，对端保持原样。
      {
        network = FakeSyncNetwork();
        final a = await addDevice('A');
        final b = await addDevice('B');
        b.backend.putPlaylist(
          id: _q,
          name: '对端独有',
          songs: [testMusic('BV1'), testMusic('BV2')],
        );
        await b.service.enablePlaylist(_q);

        final prep = await a.service.prepareSync();
        final plan = prep.plans.single;
        expect(plan.localTracked, isFalse);
        expect(plan.isPeerOnly, isTrue);
        expect(prep.conflicts.single.id, 'tracking:$_q');

        final result = await a.service.completeSync(
          prep.sessionId,
          choices: {'tracking:$_q': ConflictChoice.keepLocal},
        );
        expect(result.pushedPeerIds, isEmpty);
        expect(result.succeeded, isTrue);
        expect(result.fullySynced, isFalse);
        expect(result.items.single.skippedRemotePull, isTrue);
        expect(await a.backend.getPlaylistDetail(_q), isNull);
        expect(a.service.isEnabled(_q), isFalse);
        expect(b.backend.songsOf(_q), ['BV1_', 'BV2_']);
        expect(b.service.isEnabled(_q), isTrue);
      }

      // 合并 / 丢弃本机：拉取并追踪对端歌单。
      for (final choice in const [
        ConflictChoice.merge,
        ConflictChoice.discardLocal,
      ]) {
        network = FakeSyncNetwork();
        final a = await addDevice('A');
        final b = await addDevice('B');
        b.backend.putPlaylist(
          id: _q,
          name: '对端独有',
          songs: [testMusic('BV1'), testMusic('BV2')],
        );
        await b.service.enablePlaylist(_q);

        final prep = await a.service.prepareSync();
        final result = await a.service.completeSync(
          prep.sessionId,
          choices: {'tracking:$_q': choice},
        );
        expect(result.items.single.pulledFromRemote, isTrue);
        expect(result.failedPeers, isEmpty);
        expect(result.fullySynced, isTrue);
        expect(a.service.isEnabled(_q), isTrue);
        final detail = await a.backend.getPlaylistDetail(_q);
        expect(detail, isNotNull);
        expect(detail!.name, '对端独有');
        expect(a.backend.songsOf(_q), ['BV1_', 'BV2_']);
        expect(b.backend.songsOf(_q), ['BV1_', 'BV2_']);
        expect(
          a.service.stateFor(_q)!.fingerprint,
          b.service.stateFor(_q)!.fingerprint,
        );
        // 丢弃本机直接采用对端 op 表，不需要回推；纯拉取（合并结果没有
        // 本地独有 op）同样不发 op。
        expect(result.pushedPeerIds, isEmpty);
      }
    });

    test('本地有未追踪副本时：合并融合双方内容并推送，丢弃本机用对端 op 表覆盖', () async {
      for (final choice in const [
        ConflictChoice.merge,
        ConflictChoice.discardLocal,
      ]) {
        network = FakeSyncNetwork();
        final a = await addDevice('A');
        final b = await addDevice('B');
        b.backend.putPlaylist(
          id: _q,
          name: '对端歌单',
          songs: [testMusic('BV1'), testMusic('BV2')],
        );
        await b.service.enablePlaylist(_q);
        // A 本地有同 id 的未追踪副本，含本地独有曲目 BV3。
        a.backend.putPlaylist(
          id: _q,
          name: '本地未追踪副本',
          songs: [testMusic('BV1'), testMusic('BV3')],
        );

        final prep = await a.service.prepareSync();
        final plan = prep.plans.single;
        expect(plan.localTracked, isFalse);
        expect(plan.localPlaylistExists, isTrue);
        // 追踪冲突 + 内容冲突（名称/曲目）。
        expect(
          prep.conflicts.where((c) => c.type == PlaylistConflictType.tracking),
          hasLength(1),
        );
        expect(
          prep.conflicts.where((c) => c.type != PlaylistConflictType.tracking),
          isNotEmpty,
        );

        final result = await a.service.completeSync(
          prep.sessionId,
          choices: {'tracking:$_q': choice},
        );
        expect(result.fullySynced, isTrue);
        expect(a.service.isEnabled(_q), isTrue);
        if (choice == ConflictChoice.merge) {
          expect(a.backend.songsOf(_q), containsAll(['BV1_', 'BV2_', 'BV3_']));
          expect(b.backend.songsOf(_q), containsAll(['BV1_', 'BV2_', 'BV3_']));
          expect(result.pushedPeerIds, ['B']);
        } else {
          expect(a.backend.songsOf(_q), ['BV1_', 'BV2_']);
          expect(b.backend.songsOf(_q), ['BV1_', 'BV2_']);
          expect(result.pushedPeerIds, isEmpty);
        }
        expect(
          a.service.stateFor(_q)!.fingerprint,
          b.service.stateFor(_q)!.fingerprint,
        );
      }
    });

    test('两边各有独立追踪歌单：一次同步同时处理两个追踪不对称冲突', () async {
      final a = await addDevice('A');
      final b = await addDevice('B');
      a.backend.putPlaylist(id: _p, name: 'A 独立歌单', songs: [testMusic('BV1')]);
      await a.service.enablePlaylist(_p);
      b.backend.putPlaylist(id: _q, name: 'B 独立歌单', songs: [testMusic('BV2')]);
      await b.service.enablePlaylist(_q);

      final prep = await a.service.prepareSync();
      expect(prep.conflicts.map((c) => c.id), ['tracking:$_p', 'tracking:$_q']);
      expect(
        prep.conflicts.every((c) => c.type == PlaylistConflictType.tracking),
        isTrue,
      );

      final result = await a.service.completeSync(
        prep.sessionId,
        choices: {
          'tracking:$_p': ConflictChoice.merge,
          'tracking:$_q': ConflictChoice.discardLocal,
        },
      );
      expect(result.succeeded, isTrue);
      expect(result.fullySynced, isTrue);
      expect(result.pushedPeerIds, ['B']);

      // A 推送 P 给 B；B 的 Q 被 A 拉取。最终两端都有且都追踪 P、Q。
      for (final device in [a, b]) {
        expect(device.service.isEnabled(_p), isTrue);
        expect(device.service.isEnabled(_q), isTrue);
        expect(device.backend.songsOf(_p), ['BV1_']);
        expect(device.backend.songsOf(_q), ['BV2_']);
      }
      expect((await a.backend.getPlaylistDetail(_p))!.name, 'A 独立歌单');
      expect((await a.backend.getPlaylistDetail(_q))!.name, 'B 独立歌单');
      expect(
        a.service.stateFor(_p)!.fingerprint,
        b.service.stateFor(_p)!.fingerprint,
      );
      expect(
        a.service.stateFor(_q)!.fingerprint,
        b.service.stateFor(_q)!.fingerprint,
      );
    });

    test('删除歌单表现为追踪不对称冲突：对端删除后会被推送重新创建并自动追踪；本机删除可拉回', () async {
      // 场景 1：B 删除歌单（退出追踪），A 仍追踪 → A 发起时本机有、对端没有。
      {
        network = FakeSyncNetwork();
        final a = await addDevice('A');
        final b = await addDevice('B');
        await seedSyncedPair(a, b);

        b.backend.deleteUserPlaylist(_p);
        await pumpEventQueue();
        expect(b.service.isEnabled(_p), isFalse);
        expect(b.service.stateFor(_p), isNull);
        expect(a.service.isEnabled(_p), isTrue);

        final prep = await a.service.prepareSync();
        expect(prep.conflicts.single.id, 'tracking:$_p');
        final result = await a.service.completeSync(
          prep.sessionId,
          choices: {'tracking:$_p': ConflictChoice.keepLocal},
        );
        final bDetail = await b.backend.getPlaylistDetail(_p);
        expect(bDetail, isNotNull);
        expect(bDetail!.songs.map((m) => m.key), ['BV1_', 'BV2_']);
        expect(b.service.isEnabled(_p), isTrue);
        expect(result.fullySynced, isTrue);
      }

      // 场景 2：A 删除歌单，B 仍追踪 → A 发起时本地没有、对端有。
      {
        network = FakeSyncNetwork();
        final a = await addDevice('A');
        final b = await addDevice('B');
        await seedSyncedPair(a, b);

        a.backend.deleteUserPlaylist(_p);
        await pumpEventQueue();
        expect(a.service.isEnabled(_p), isFalse);
        expect(a.service.stateFor(_p), isNull);
        expect(b.service.isEnabled(_p), isTrue);

        final prep = await a.service.prepareSync();
        expect(prep.conflicts.single.id, 'tracking:$_p');

        // 保留本机：A 保持删除且不拉取；B 保持原样。
        final result = await a.service.completeSync(
          prep.sessionId,
          choices: {'tracking:$_p': ConflictChoice.keepLocal},
        );
        expect(result.fullySynced, isFalse);
        expect(await a.backend.getPlaylistDetail(_p), isNull);
        expect(a.service.isEnabled(_p), isFalse);
        expect(b.backend.songsOf(_p), ['BV1_', 'BV2_']);

        // 再次同步选择合并：拉取并追踪对端，本机歌单重新出现。
        final prep2 = await a.service.prepareSync();
        final result2 = await a.service.completeSync(
          prep2.sessionId,
          choices: {'tracking:$_p': ConflictChoice.merge},
        );
        expect(result2.fullySynced, isTrue);
        expect(a.service.isEnabled(_p), isTrue);
        final detail = await a.backend.getPlaylistDetail(_p);
        expect(detail, isNotNull);
        expect(detail!.songs.map((m) => m.key), ['BV1_', 'BV2_']);
      }
    });

    test('force push 途中本机歌单被删除：仍按自动追踪重建，不再 no-op 忽略', () async {
      final a = await addDevice('A');
      final b = await addDevice('B');
      await seedSyncedPair(a, b);
      a.backend.setSongs(_p, [
        testMusic('BV1'),
        testMusic('BV2'),
        testMusic('BV3'),
      ]);

      final prep = await a.service.prepareSync();
      // B 在处理 force push、物化前一刻删除歌单。
      b.backend.beforeApply = () => b.backend.deleteUserPlaylist(_p);
      final result = await a.service.completeSync(prep.sessionId);

      expect(result.pushedPeerIds, ['B']);
      expect(result.failedPeers, isEmpty);
      expect(result.fullySynced, isTrue);
      expect(a.backend.songsOf(_p), ['BV1_', 'BV2_', 'BV3_']);
      final bDetail = await b.backend.getPlaylistDetail(_p);
      expect(bDetail, isNotNull);
      expect(bDetail!.songs.map((m) => m.key), ['BV1_', 'BV2_', 'BV3_']);
      expect(b.service.isEnabled(_p), isTrue);
      expect(b.service.stateFor(_p)!.fingerprint, result.state.fingerprint);
    });
  });

  group('系统歌单接入', () {
    test('我喜欢 / 最近播放可作为私有同步歌单，只同步曲目且落盘一致', () async {
      final a = await addDevice('A');
      final b = await addDevice('B');
      for (final playlistId in const ['favorites', 'history']) {
        final fixedName = playlistId == 'favorites' ? '我喜欢的音乐' : '最近播放';
        final base = [testMusic('BV1'), testMusic('BV2')];
        a.backend.putPlaylist(
          id: playlistId,
          name: fixedName,
          description: '系统固定简介',
          songs: base,
          system: true,
        );
        b.backend.putPlaylist(
          id: playlistId,
          name: fixedName,
          description: '系统固定简介',
          songs: base,
          system: true,
        );
        await a.service.enablePlaylist(playlistId);
        await b.service.enablePlaylist(playlistId);
        final first = await a.service.syncNow();
        expect(first.conflicts, isEmpty);
        expect(first.fullySynced, isTrue);
        // 系统歌单不生成元数据 op。
        expect(a.service.stateFor(playlistId)!.name, '');
        expect(a.service.stateFor(playlistId)!.trackKeys, ['BV1_', 'BV2_']);

        // 两端各自产生常见单向操作：再次“喜欢”/“播放”了新曲目。
        a.backend.setSongs(playlistId, [
          testMusic('BV1'),
          testMusic('BV2'),
          testMusic('BV3'),
        ]);
        b.backend.setSongs(playlistId, [
          testMusic('BV1'),
          testMusic('BV2'),
          testMusic('BV4'),
        ]);

        final prep = await a.service.prepareSync();
        expect(prep.conflicts, isEmpty);
        expect(prep.planFor(playlistId)!.preview.mergedState.trackKeys, [
          'BV1_',
          'BV2_',
          'BV3_',
          'BV4_',
        ]);
        final result = await a.service.completeSync(prep.sessionId);
        expect(result.fullySynced, isTrue);
        expect(a.backend.songsOf(playlistId), ['BV1_', 'BV2_', 'BV3_', 'BV4_']);
        expect(b.backend.songsOf(playlistId), ['BV1_', 'BV2_', 'BV3_', 'BV4_']);
        // 系统歌单名称/简介不被合并改写。
        final detailB = await b.backend.getPlaylistDetail(playlistId);
        expect(detailB!.name, fixedName);
        expect(detailB.description, '系统固定简介');
      }
    });

    test('播放队列不支持私有同步', () async {
      final a = await addDevice('A');
      a.backend.putPlaylist(
        id: 'queue',
        name: '播放队列',
        songs: [testMusic('BV1')],
      );
      await expectLater(
        a.service.enablePlaylist('queue'),
        throwsA(isA<PlaylistSyncException>()),
      );
    });
  });

  group('异常、部分失败与持久化', () {
    test('没有在线私有对端时发起同步直接失败', () async {
      final a = await addDevice('A');
      a.backend.putPlaylist(id: _p, name: '歌单', songs: [testMusic('BV1')]);
      await a.service.enablePlaylist(_p);
      await expectLater(
        a.service.prepareSync(),
        throwsA(
          isA<PlaylistSyncException>().having(
            (e) => e.message,
            'message',
            contains('没有已连接的私有设备'),
          ),
        ),
      );
    });

    test('部分设备未返回 ops：只强推有响应的设备，未返回设备不推送且记为失败', () async {
      final a = await addDevice('A');
      final b = await addDevice('B');
      final c = await addDevice('C');
      for (final device in [a, b, c]) {
        device.backend.putPlaylist(
          id: _p,
          name: '共享歌单',
          songs: [testMusic('BV1')],
        );
        await device.service.enablePlaylist(_p);
      }
      // C 仍在线、仍处于同步，但它的 ops 响应迟到/丢失。
      network.dropMessages.add('C->A:PlaylistOpsResponseMessage');
      a.backend.setSongs(_p, [testMusic('BV1'), testMusic('BV2')]);

      final prep = await a.service.prepareSync(
        peerIds: ['B', 'C'],
        timeout: const Duration(milliseconds: 30),
      );
      expect(prep.respondedPeerIds, {'B', 'C'});
      expect(prep.pushPeerIds, ['B', 'C']);
      expect(prep.peerErrors['C'], '等待对端返回歌单操作超时');

      final result = await a.service.completeSync(prep.sessionId);
      expect(result.pushedPeerIds, ['B']);
      expect(result.failedPeers, {'C': '等待对端返回歌单操作超时'});
      expect(result.succeeded, isFalse);
      expect(result.fullySynced, isFalse);
      expect(b.backend.songsOf(_p), ['BV1_', 'BV2_']);
      // C 没有被强推覆盖：仍保持未合并前的本地内容。
      expect(c.backend.songsOf(_p), ['BV1_']);
      expect(c.service.stateFor(_p)!.trackKeys, ['BV1_']);
    });

    test('追踪查询超时：未返回设备记为失败且不作为同步目标', () async {
      final a = await addDevice('A');
      final b = await addDevice('B');
      final c = await addDevice('C');
      for (final device in [a, b, c]) {
        device.backend.putPlaylist(
          id: _p,
          name: '共享歌单',
          songs: [testMusic('BV1')],
        );
        await device.service.enablePlaylist(_p);
      }
      network.dropMessages.add('C->A:PlaylistTrackingResponseMessage');
      a.backend.setSongs(_p, [testMusic('BV1'), testMusic('BV2')]);

      final prep = await a.service.prepareSync(
        peerIds: ['B', 'C'],
        timeout: const Duration(milliseconds: 30),
      );
      expect(prep.respondedPeerIds, {'B'});
      expect(prep.pushPeerIds, ['B']);
      expect(prep.peerErrors['C'], '等待对端返回歌单同步信息超时');
      final result = await a.service.completeSync(prep.sessionId);
      expect(result.pushedPeerIds, ['B']);
      expect(result.failedPeers.keys, contains('C'));
      expect(c.backend.songsOf(_p), ['BV1_']);
    });

    test('对端应用强推失败：发起端本地合并成功，但结果标记 failedPeers 且对端回滚', () async {
      final a = await addDevice('A');
      final b = await addDevice('B');
      await seedSyncedPair(a, b);
      a.backend.setSongs(_p, [
        testMusic('BV1'),
        testMusic('BV2'),
        testMusic('BV3'),
      ]);

      final prep = await a.service.prepareSync();
      b.backend.failApply = true;
      final result = await a.service.completeSync(prep.sessionId);
      expect(result.pushedPeerIds, isEmpty);
      expect(result.failedPeers.keys, ['B']);
      expect(result.failedPeers['B'], contains('injected apply failure'));
      expect(result.succeeded, isFalse);
      expect(result.fullySynced, isFalse);
      // 发起端本地已合并落盘。
      expect(a.backend.songsOf(_p), ['BV1_', 'BV2_', 'BV3_']);
      // 对端回滚，保持强推前的内容。
      expect(b.backend.songsOf(_p), ['BV1_', 'BV2_']);
      expect(b.service.stateFor(_p)!.trackKeys, ['BV1_', 'BV2_']);
    });

    test('同一歌单并发强推在对端串行应用：内部 replica、歌单表与持久化日志保持一致', () async {
      final a = await addDevice('A');
      final b = await addDevice('B');
      final c = await addDevice('C');
      for (final device in [a, b, c]) {
        device.backend.putPlaylist(
          id: _p,
          name: '共享歌单',
          songs: [testMusic('BV1')],
        );
        await device.service.enablePlaylist(_p);
      }
      final initial = await a.service.syncNow();
      expect(initial.fullySynced, isTrue);
      expect(initial.pushedPeerIds.toSet(), {'B', 'C'});

      // A、C 在同一份日志基础上各自新增不同曲目，并同时向 B 强推。
      a.backend.setSongs(_p, [testMusic('BV1'), testMusic('BV9')]);
      c.backend.setSongs(_p, [testMusic('BV1'), testMusic('BV8')]);
      final prepA = await a.service.prepareSync(peerIds: ['B']);
      final prepC = await c.service.prepareSync(peerIds: ['B']);
      final results = await Future.wait([
        a.service.completeSync(prepA.sessionId),
        c.service.completeSync(prepC.sessionId),
      ]);
      for (final result in results) {
        expect(result.pushedPeerIds, ['B']);
        expect(result.fullySynced, isTrue);
      }

      // B 最终只能稳定落在其中一次推送的完整状态上，且内存、歌单表、
      // 持久化日志三者一致（不会出现日志是 A、表是 C 的撕裂）。
      final bState = b.service.stateFor(_p)!;
      expect(b.backend.songsOf(_p), bState.trackKeys);
      expect(
        bState.fingerprint,
        anyOf(results[0].state.fingerprint, results[1].state.fingerprint),
      );
      final stored = await b.store.load();
      final replayed = PlaylistCrdtReplica(
        playlistId: _p,
        replicaId: 'B',
        initialOps: stored.opsByPlaylist[_p]!,
      );
      expect(replayed.state.fingerprint, bState.fingerprint);
    });

    test('对端响应超时：未收到任何追踪响应时失败，并带出失败原因', () async {
      final a = await addDevice('A');
      final b = await addDevice('B');
      await seedSyncedPair(a, b);
      network.dropMessages.add('B->A:PlaylistTrackingResponseMessage');

      await expectLater(
        a.service.prepareSync(timeout: const Duration(milliseconds: 30)),
        throwsA(
          isA<PlaylistSyncException>().having(
            (e) => e.message,
            'message',
            contains('未收到任何对端返回的歌单同步信息'),
          ),
        ),
      );
    });

    test('应用重启后从本地 store 恢复启用状态与 op 日志，对端可继续同步', () async {
      final a = await addDevice('A');
      final b = await addDevice('B');
      await seedSyncedPair(a, b);
      final sharedFingerprint = a.service.stateFor(_p)!.fingerprint;

      b.service.dispose();
      final b2 = await b.restart(network: network);
      expect(b2.service.isEnabled(_p), isTrue);
      expect(b2.service.stateFor(_p)!.fingerprint, sharedFingerprint);

      b2.backend.setSongs(_p, [
        testMusic('BV1'),
        testMusic('BV2'),
        testMusic('BV3'),
      ]);
      final result = await b2.service.syncNow();
      expect(result.fullySynced, isTrue);
      expect(result.pushedPeerIds, ['A']);
      expect(a.backend.songsOf(_p), ['BV1_', 'BV2_', 'BV3_']);
      expect(a.service.stateFor(_p)!.fingerprint, result.state.fingerprint);
    });

    test('传输层在 send 内同步回包时，仍能记录推送目标并完成强制推送', () async {
      final a = await buildFakeDevice(id: 'A');
      a.backend.putPlaylist(id: _p, name: '共享歌单', songs: [testMusic('BV1')]);
      await a.service.enablePlaylist(_p);
      a.backend.setSongs(_p, [testMusic('BV1'), testMusic('BV2')]);

      // 模拟一个极端同步的传输：在 send 内部立刻把响应/ACK 喂回本服务。
      final remote = PlaylistCrdtReplica(playlistId: _p, replicaId: 'B');
      remote.setMeta(PlaylistMetaFields.name, '共享歌单');
      remote.addTrack(testMusic('BV1'));
      final pushed = <String>[];
      a.service.attachTransport(
        peerIds: () => ['B'],
        send: (peerId, message) {
          switch (message) {
            case PlaylistTrackingRequestMessage m:
              a.service.handleMessage(
                peerId,
                PlaylistTrackingResponseMessage(
                  requestId: m.requestId,
                  playlists: [
                    TrackedPlaylistSummary(
                      playlistId: _p,
                      name: '共享歌单',
                      trackCount: 1,
                      opCount: remote.opCount,
                      fingerprint: remote.state.fingerprint,
                    ),
                  ],
                ),
              );
              return true;
            case PlaylistOpsRequestMessage m:
              a.service.handleMessage(
                peerId,
                PlaylistOpsResponseMessage(
                  requestId: m.requestId,
                  playlistId: m.playlistId,
                  ops: remote.ops,
                ),
              );
              return true;
            case PlaylistForcePushMessage m:
              pushed.add('${m.playlistId}:${m.mergeId}');
              a.service.handleMessage(
                peerId,
                PlaylistForcePushAckMessage(
                  mergeId: m.mergeId,
                  playlistId: m.playlistId,
                  ok: true,
                  stateFingerprint: m.stateFingerprint,
                ),
              );
              return true;
            default:
              return false;
          }
        },
      );

      final result = await a.service.syncNow();
      expect(result.pushedPeerIds, ['B']);
      expect(result.fullySynced, isTrue);
      expect(result.state.trackKeys, ['BV1_', 'BV2_']);
      expect(pushed, hasLength(1));
      expect(pushed.single, startsWith('$_p:merge-'));
    });

    test('持久化 store 两次加载等价（日志与启用列表落盘）', () async {
      final a = await addDevice('A');
      a.backend.putPlaylist(id: _p, name: '歌单', songs: [testMusic('BV1')]);
      await a.service.enablePlaylist(_p);
      final stored = await a.store.load();
      expect(stored.enabledPlaylistIds, [_p]);
      expect(stored.opsByPlaylist[_p], isNotNull);
      expect(stored.opsByPlaylist[_p]!.isNotEmpty, isTrue);

      await a.service.disablePlaylist(_p);
      expect((await a.store.load()).enabledPlaylistIds, isEmpty);
      // 退出同步保留 op 日志，后续重新启用可继续使用。
      expect((await a.store.load()).opsByPlaylist[_p], isNotNull);
    });
  });
}
