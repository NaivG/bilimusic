import 'package:flutter_test/flutter_test.dart';

import 'package:bilimusic/features/playlist_sync/crdt/playlist_crdt.dart';
import 'package:bilimusic/features/playlist_sync/models/playlist_conflict.dart';
import 'package:bilimusic/features/playlist_sync/models/playlist_op.dart';

import 'test_helpers.dart';

const _p = 'playlist_1';

PlaylistCrdtReplica _seedBase(String replicaId, List<String> ids) {
  final replica = PlaylistCrdtReplica(playlistId: _p, replicaId: replicaId);
  replica.setMeta(PlaylistMetaFields.name, '测试歌单');
  replica.setMeta(PlaylistMetaFields.description, '基础简介');
  for (final id in ids) {
    replica.addTrack(testMusic(id));
  }
  return replica;
}

PlaylistCrdtReplica _clone(PlaylistCrdtReplica source, String replicaId) {
  return PlaylistCrdtReplica(
    playlistId: source.playlistId,
    replicaId: replicaId,
    initialOps: source.ops,
  );
}

PlaylistConflict _conflict(PlaylistMergePreview preview, String id) {
  return preview.conflicts.firstWhere((c) => c.id == id);
}

void _expectConverged(PlaylistCrdtReplica a, PlaylistCrdtReplica b) {
  expect(a.state.fingerprint, b.state.fingerprint);
  expect(a.state.trackKeys, b.state.trackKeys);
  expect(a.state.name, b.state.name);
  expect(a.state.description, b.state.description);
}

void main() {
  group('基础 CRDT 语义', () {
    test('本地增删移与重新添加：旧 remove 不会误删新 add', () {
      final r = PlaylistCrdtReplica(playlistId: _p, replicaId: 'A');
      final m1 = testMusic('BV1', cid: '1');
      final m2 = testMusic('BV2', cid: '2');
      r.setMeta(PlaylistMetaFields.name, '我的歌单');
      r.addTrack(m1);
      r.addTrack(m2);
      expect(r.state.name, '我的歌单');
      expect(r.state.trackKeys, [m1.key, m2.key]);

      final removeOp = r.removeTrack(m1.key)!;
      expect(removeOp.removes, [
        r.ops.firstWhere((o) => o.type == PlaylistOpType.addTrack).id,
      ]);
      expect(r.state.trackKeys, [m2.key]);
      expect(r.removeTrack(m1.key), isNull);

      final readd = r.addTrack(m1);
      expect(r.state.trackKeys, [m2.key, m1.key]);
      expect(r.state.track(m1.key)!.activeAddIds, [readd.id]);

      r.moveTrack(m2.key, 1);
      expect(r.state.trackKeys, [m1.key, m2.key]);
    });

    test('并发 add / remove 同一曲目：新增优先，且被识别为成员冲突', () {
      final a = _seedBase('A', ['BV1', 'BV2']);
      final b = _clone(a, 'B');
      final m1 = testMusic('BV1');

      // B 先删除再重新添加 BV1；A 并发删除 BV1（只看到基础 add tag）。
      b.removeTrack(m1.key);
      b.addTrack(m1);
      a.removeTrack(m1.key);

      // A 视角：本机移除，对端重新添加。
      final preview = a.previewMerge(b.ops);
      expect(preview.localState.containsTrack(m1.key), isFalse);
      expect(preview.remoteState.containsTrack(m1.key), isTrue);
      expect(preview.mergedState.containsTrack(m1.key), isTrue);
      final conflict = _conflict(preview, 'track:${m1.key}');
      expect(conflict.type, PlaylistConflictType.membership);
      expect(conflict.localLabel, '移除');
      expect(conflict.remoteLabel, '保留');

      final auto = a.commitMerge(preview);
      expect(auto.state.containsTrack(m1.key), isTrue);
      expect(auto.resolutionOps, isEmpty);

      final c = _clone(_seedBase('A', ['BV1', 'BV2']), 'C');
      final d = _clone(c, 'D');
      d.removeTrack(m1.key);
      d.addTrack(m1);
      c.removeTrack(m1.key);
      final localWins = c.commitMerge(
        c.previewMerge(d.ops),
        choices: {'track:${m1.key}': ConflictChoice.keepLocal},
      );
      expect(localWins.state.containsTrack(m1.key), isFalse);
      expect(localWins.resolutionOps, hasLength(1));
      d.addRemoteOps(c.ops);
      _expectConverged(c, d);
    });

    test('并发 local add vs remote remove：丢弃本机后曲目被移除并收敛', () {
      final a = _seedBase('A', ['BV1', 'BV2']);
      final b = _clone(a, 'B');
      final m1 = testMusic('BV1');

      // A 删除后重新添加；B 只看到基础 add 并删除。
      a.removeTrack(m1.key);
      a.addTrack(m1);
      b.removeTrack(m1.key);

      final preview = a.previewMerge(b.ops);
      final conflict = _conflict(preview, 'track:${m1.key}');
      expect(conflict.localLabel, '保留');
      expect(conflict.remoteLabel, '移除');
      expect(preview.mergedState.containsTrack(m1.key), isTrue);

      final result = a.commitMerge(
        preview,
        choices: {'track:${m1.key}': ConflictChoice.discardLocal},
      );
      expect(result.state.containsTrack(m1.key), isFalse);
      expect(result.resolutionOps, hasLength(1));
      b.addRemoteOps(a.ops);
      _expectConverged(a, b);
    });

    test('已观察到的删除不算冲突：add 先于 remove 时移除直接生效', () {
      final a = _seedBase('A', ['BV1']);
      final m1 = testMusic('BV1');
      final b = _clone(a, 'B');
      b.removeTrack(m1.key);
      a.addRemoteOps(b.ops);
      // A 再添加新曲目，B 的旧 remove 已包含在 A 的日志里。
      final later = a.addTrack(testMusic('BV9'));
      b.addRemoteOps([later]);
      _expectConverged(a, b);
      expect(b.state.containsTrack(m1.key), isFalse);
      expect(b.state.containsTrack('BV9_'), isTrue);
    });

    test('并发修改元数据：检测名称/简介冲突，三种策略结果与收敛', () {
      final a = _seedBase('A', <String>[]);
      final b = _clone(a, 'B');
      a.setMeta(PlaylistMetaFields.name, 'A 的名字');
      a.setMeta(PlaylistMetaFields.description, 'A 的简介');
      b.setMeta(PlaylistMetaFields.name, 'B 的名字');
      b.setMeta(PlaylistMetaFields.description, 'B 的简介');

      final preview = a.previewMerge(b.ops);
      expect(preview.conflicts.map((c) => c.id), [
        'meta:name',
        'meta:description',
      ]);
      final nameConflict = _conflict(preview, 'meta:name');
      expect(nameConflict.localLabel, '「A 的名字」');
      expect(nameConflict.remoteLabel, '「B 的名字」');
      // 并发同 Lamport，replicaId 更大的 B 在 LWW 中胜出。
      expect(nameConflict.mergedLabel, '「B 的名字」');

      // 1) 自动合并（全部 merge）
      final autoA = _seedBase('A', <String>[]);
      final autoB = _clone(autoA, 'B');
      autoA.setMeta(PlaylistMetaFields.name, 'A 的名字');
      autoB.setMeta(PlaylistMetaFields.name, 'B 的名字');
      final auto = autoA.commitMerge(autoA.previewMerge(autoB.ops));
      expect(auto.state.name, 'B 的名字');
      expect(auto.resolutionOps, isEmpty);
      autoB.addRemoteOps(autoA.ops);
      _expectConverged(autoA, autoB);

      // 2) 保留本机
      final keepA = _seedBase('A', <String>[]);
      final keepB = _clone(keepA, 'B');
      keepA.setMeta(PlaylistMetaFields.name, 'A 的名字');
      keepA.setMeta(PlaylistMetaFields.description, 'A 的简介');
      keepB.setMeta(PlaylistMetaFields.name, 'B 的名字');
      keepB.setMeta(PlaylistMetaFields.description, 'B 的简介');
      final keep = keepA.commitMerge(
        keepA.previewMerge(keepB.ops),
        choices: {
          'meta:name': ConflictChoice.keepLocal,
          'meta:description': ConflictChoice.keepLocal,
        },
      );
      expect(keep.state.name, 'A 的名字');
      expect(keep.state.description, 'A 的简介');
      expect(keep.resolutionOps, hasLength(2));
      keepB.addRemoteOps(keepA.ops);
      _expectConverged(keepA, keepB);

      // 3) 丢弃本机（采用对端）
      final dropA = _seedBase('A', <String>[]);
      final dropB = _clone(dropA, 'B');
      dropA.setMeta(PlaylistMetaFields.name, 'A 的名字');
      dropA.setMeta(PlaylistMetaFields.description, 'A 的简介');
      dropB.setMeta(PlaylistMetaFields.name, 'B 的名字');
      dropB.setMeta(PlaylistMetaFields.description, 'B 的简介');
      final drop = dropA.commitMerge(
        dropA.previewMerge(dropB.ops),
        choices: {
          'meta:name': ConflictChoice.discardLocal,
          'meta:description': ConflictChoice.discardLocal,
        },
      );
      expect(drop.state.name, 'B 的名字');
      expect(drop.state.description, 'B 的简介');
      // 自动合并结果本来就等于对端（B 的 LWW 胜出），因此无需补偿 op。
      expect(drop.resolutionOps, isEmpty);
      dropB.addRemoteOps(dropA.ops);
      _expectConverged(dropA, dropB);

      expect(preview.conflicts, hasLength(2));
    });

    test('并发改成相同元数据不算冲突；改不同字段也不算冲突', () {
      final a = _seedBase('A', <String>[]);
      final b = _clone(a, 'B');
      a.setMeta(PlaylistMetaFields.name, '同名');
      b.setMeta(PlaylistMetaFields.name, '同名');
      expect(a.previewMerge(b.ops).conflicts, isEmpty);

      final c = _seedBase('A', <String>[]);
      final d = _clone(c, 'B');
      c.setMeta(PlaylistMetaFields.name, '新名字');
      d.setMeta(PlaylistMetaFields.description, '新简介');
      expect(c.previewMerge(d.ops).conflicts, isEmpty);
      final merged = c.commitMerge(c.previewMerge(d.ops));
      expect(merged.state.name, '新名字');
      expect(merged.state.description, '新简介');
    });

    test('并发移动同一曲目：顺序冲突与三种策略', () {
      final a = _seedBase('A', ['BV1', 'BV2', 'BV3']);
      final b = _clone(a, 'B');
      final target = testMusic('BV3').key;

      a.moveTrack(target, 0); // [BV3, BV1, BV2]
      b.moveTrack(target, 1); // [BV1, BV3, BV2]

      final preview = a.previewMerge(b.ops);
      final conflict = _conflict(preview, 'order:$target');
      expect(conflict.type, PlaylistConflictType.order);
      expect(conflict.localLabel, '第 1 位');
      expect(conflict.remoteLabel, '第 2 位');
      // 并发同 Lamport，B 的 orderKey 胜出。
      expect(preview.mergedState.trackKeys, [
        testMusic('BV1').key,
        target,
        testMusic('BV2').key,
      ]);

      // keepLocal：补偿 move op 把顺序固定回本机版本。
      final keepA = _seedBase('A', ['BV1', 'BV2', 'BV3']);
      final keepB = _clone(keepA, 'B');
      keepA.moveTrack(target, 0);
      keepB.moveTrack(target, 1);
      final keep = keepA.commitMerge(
        keepA.previewMerge(keepB.ops),
        choices: {'order:$target': ConflictChoice.keepLocal},
      );
      expect(keep.state.trackKeys, [
        target,
        testMusic('BV1').key,
        testMusic('BV2').key,
      ]);
      expect(keep.resolutionOps, hasLength(1));
      keepB.addRemoteOps(keepA.ops);
      _expectConverged(keepA, keepB);

      // discardLocal：采用对端顺序，自动合并已是对端，无需补偿 op。
      final dropA = _seedBase('A', ['BV1', 'BV2', 'BV3']);
      final dropB = _clone(dropA, 'B');
      dropA.moveTrack(target, 0);
      dropB.moveTrack(target, 1);
      final drop = dropA.commitMerge(
        dropA.previewMerge(dropB.ops),
        choices: {'order:$target': ConflictChoice.discardLocal},
      );
      expect(drop.state.trackKeys, [
        testMusic('BV1').key,
        target,
        testMusic('BV2').key,
      ]);
      expect(drop.resolutionOps, isEmpty);
      dropB.addRemoteOps(dropA.ops);
      _expectConverged(dropA, dropB);
    });

    test('并发添加产生相同 orderKey 后，仍可在相等键邻居之间插入并收敛', () {
      final a = PlaylistCrdtReplica(playlistId: _p, replicaId: 'A');
      final b = PlaylistCrdtReplica(playlistId: _p, replicaId: 'B');
      final t1 = testMusic('BV1');
      final t2 = testMusic('BV2');
      final t3 = testMusic('BV3');
      a.addTrack(t1);
      b.addTrack(t2);
      a.addRemoteOps(b.ops);
      // 两首并发添加的曲目共享同一个初始 orderKey（V），按 trackKey 排序。
      expect(a.state.tracks.map((t) => t.orderKey).toSet(), {'V'});
      expect(a.state.trackKeys, [t1.key, t2.key]);

      a.addTrack(t3); // 追加到末尾
      // 把 t3 移到两首同键曲目之间：不能抛 ArgumentError，且顺序正确。
      final move = a.moveTrack(t3.key, 1);
      expect(move, isNotNull);
      expect(a.state.trackKeys, [t1.key, t3.key, t2.key]);
      final keys = a.state.tracks.map((t) => t.orderKey).toList();
      expect(keys[0].compareTo(keys[1]) < 0, isTrue);
      expect(keys[1].compareTo(keys[2]) < 0, isTrue);

      b.addRemoteOps(a.ops);
      _expectConverged(a, b);
    });

    test('reconcile 在重复 orderKey 状态下重排不会抛错，且返回全部新增 op', () {
      final a = PlaylistCrdtReplica(playlistId: _p, replicaId: 'A');
      final b = PlaylistCrdtReplica(playlistId: _p, replicaId: 'B');
      final t1 = testMusic('BV1');
      final t2 = testMusic('BV2');
      final t3 = testMusic('BV3');
      a.addTrack(t1);
      b.addTrack(t2);
      a.addRemoteOps(b.ops);
      expect(a.state.tracks.map((t) => t.orderKey).toSet(), {'V'});

      // 新曲目 t3 需插入到同键相邻的 t1、t2 之间：先追加再重排。
      final emitted = reconcileReplicaWithPlaylist(
        a,
        name: '',
        description: null,
        songs: [t1, t3, t2],
      );
      expect(emitted, isNotEmpty);
      expect(a.state.trackKeys, [t1.key, t3.key, t2.key]);
      // 返回列表包含内部为拆分重复键而生成的改键 op（追加 + 改键 + 移动）。
      expect(emitted.length, greaterThan(2));
      expect(emitted.every((op) => a.ops.any((o) => o.id == op.id)), isTrue);
      expect(
        reconcileReplicaWithPlaylist(
          a,
          name: '',
          description: null,
          songs: [t1, t3, t2],
        ),
        isEmpty,
      );
    });

    test('不同曲目的并发添加/移动自动合并，不产生冲突', () {
      final a = _seedBase('A', ['BV1', 'BV2']);
      final b = _clone(a, 'B');
      a.addTrack(testMusic('BV3'));
      b.addTrack(testMusic('BV4'));
      a.moveTrack(testMusic('BV1').key, 1);
      b.moveTrack(testMusic('BV2').key, 0);

      final preview = a.previewMerge(b.ops);
      expect(preview.conflicts, isEmpty);
      final left = a.commitMerge(preview);
      b.addRemoteOps(a.ops);
      expect(left.state.trackKeys.toSet(), {
        testMusic('BV1').key,
        testMusic('BV2').key,
        testMusic('BV3').key,
        testMusic('BV4').key,
      });
      _expectConverged(a, b);
    });

    test('forceReplace 以推送日志为准，丢弃本地未包含的 op', () {
      final a = _seedBase('A', ['BV1']);
      final b = _clone(a, 'B');
      final extra = b.addTrack(testMusic('LOCAL_ONLY'));
      expect(b.state.containsTrack(extra.trackKey!), isTrue);

      b.forceReplace(a.ops);
      expect(b.hasOp(extra.id), isFalse);
      _expectConverged(a, b);
      // 强推后 B 的旧日志已被丢弃，新本地 op 从 B 自己的空序号重新起算，
      // Lamport 则接着推送日志的最大值继续递增。
      final next = b.addTrack(testMusic('BV2'));
      expect(next.id, 'B:1');
      expect(next.lamport, 4);
      expect(b.ops.where((o) => o.id == next.id), hasLength(1));
    });
  });

  group('reconcileReplicaWithPlaylist', () {
    test('空 replica 由当前歌单 seed，第二次调用无新 op', () {
      final replica = PlaylistCrdtReplica(playlistId: _p, replicaId: 'A');
      final songs = [testMusic('BV1'), testMusic('BV2'), testMusic('BV3')];
      final ops = reconcileReplicaWithPlaylist(
        replica,
        name: '我的歌单',
        description: '简介',
        songs: songs,
      );
      expect(ops, isNotEmpty);
      expect(replica.state.name, '我的歌单');
      expect(replica.state.description, '简介');
      expect(replica.state.trackKeys, songs.map((m) => m.key).toList());

      final again = reconcileReplicaWithPlaylist(
        replica,
        name: '我的歌单',
        description: '简介',
        songs: songs,
      );
      expect(again, isEmpty);
    });

    test('本地重排、删除、新增与改名都 diff 成 op 且顺序一致', () {
      final replica = PlaylistCrdtReplica(playlistId: _p, replicaId: 'A');
      final s1 = testMusic('BV1');
      final s2 = testMusic('BV2');
      final s3 = testMusic('BV3');
      reconcileReplicaWithPlaylist(
        replica,
        name: '旧名字',
        description: null,
        songs: [s1, s2, s3],
      );

      final s4 = testMusic('BV4');
      final emitted = reconcileReplicaWithPlaylist(
        replica,
        name: '新名字',
        description: '新简介',
        songs: [s3, s1, s4],
      );
      expect(emitted, isNotEmpty);
      expect(replica.state.name, '新名字');
      expect(replica.state.description, '新简介');
      expect(replica.state.trackKeys, [s3.key, s1.key, s4.key]);
      expect(
        reconcileReplicaWithPlaylist(
          replica,
          name: '新名字',
          description: '新简介',
          songs: [s3, s1, s4],
        ),
        isEmpty,
      );
    });

    test('系统歌单只对齐曲目，不生成元数据 op', () {
      final replica = PlaylistCrdtReplica(
        playlistId: 'favorites',
        replicaId: 'A',
      );
      final ops = reconcileReplicaWithPlaylist(
        replica,
        name: '我喜欢的音乐',
        description: '固定描述',
        songs: [testMusic('BV1'), testMusic('BV2')],
        syncMetadata: false,
      );
      expect(ops.every((o) => o.type == PlaylistOpType.addTrack), isTrue);
      expect(replica.state.name, '');
      expect(replica.state.description, isNull);
      expect(replica.state.trackKeys, ['BV1_', 'BV2_']);
    });

    test('payload 保真：序列化再反序列化后的 Music 可继续参与 CRDT', () {
      final replica = PlaylistCrdtReplica(playlistId: _p, replicaId: 'A');
      final m = testMusic('BV9', cid: '99', title: '带标题');
      replica.addTrack(m);
      final restored = PlaylistCrdtReplica(
        playlistId: _p,
        replicaId: 'B',
        initialOps: replica.ops.map((o) => PlaylistOp.fromJson(o.toJson())),
      );
      expect(restored.state.track(m.key)!.music.cid, '99');
      expect(restored.state.fingerprint, replica.state.fingerprint);
    });
  });

  group('状态指纹 / 日志', () {
    test('指纹随逻辑内容变化，op 日志按 id 去重幂等', () {
      final a = _seedBase('A', ['BV1']);
      final b = _clone(a, 'B');
      expect(a.state.fingerprint, b.state.fingerprint);
      b.addTrack(testMusic('BV2'));
      expect(a.state.fingerprint, isNot(b.state.fingerprint));

      final before = b.opCount;
      expect(b.addRemoteOps(b.ops), 0);
      expect(b.opCount, before);
    });
  });
}
