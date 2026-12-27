import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import 'package:bilimusic/features/lan_sync/ui/playlist_merge_dialog.dart';
import 'package:bilimusic/features/playlist_sync/crdt/playlist_crdt.dart';
import 'package:bilimusic/features/playlist_sync/models/playlist_conflict.dart';
import 'package:bilimusic/features/playlist_sync/models/playlist_op.dart';
import 'package:bilimusic/features/playlist_sync/services/playlist_sync_service.dart';
import 'package:bilimusic/shared/ui/controls/bm_chip.dart';

import '../playlist_sync/test_helpers.dart';

const _p = 'playlist_1';

PlaylistSyncPlan _plan({
  required String playlistId,
  required String displayName,
  required PlaylistMergePreview preview,
  bool localTracked = true,
  bool localPlaylistExists = true,
  List<String> trackingPeerIds = const ['B'],
  List<String> nonTrackingPeerIds = const [],
  PlaylistConflict? trackingConflict,
}) {
  return PlaylistSyncPlan(
    playlistId: playlistId,
    displayName: displayName,
    localTracked: localTracked,
    localPlaylistExists: localPlaylistExists,
    trackingPeerIds: trackingPeerIds,
    nonTrackingPeerIds: nonTrackingPeerIds,
    preview: preview,
    trackingConflict: trackingConflict,
  );
}

PlaylistSyncPreparation _preparation(List<PlaylistSyncPlan> plans) {
  return PlaylistSyncPreparation(
    sessionId: 'sync-1',
    plans: plans,
    peerErrors: const {},
    respondedPeerIds: const {'B'},
    pushPeerIds: const ['B'],
  );
}

/// 构造一个包含「名称冲突 + 曲目 BV2 增删冲突」的合并预演。
PlaylistSyncPreparation _twoConflictPreparation() {
  final a = PlaylistCrdtReplica(playlistId: _p, replicaId: 'A');
  a.setMeta(PlaylistMetaFields.name, '共享歌单');
  a.addTrack(testMusic('BV1'));
  a.addTrack(testMusic('BV2'));
  final b = PlaylistCrdtReplica(
    playlistId: _p,
    replicaId: 'B',
    initialOps: a.ops,
  );

  a.setMeta(PlaylistMetaFields.name, 'A 名字');
  a.removeTrack('BV2_');
  b.setMeta(PlaylistMetaFields.name, 'B 名字');
  b.removeTrack('BV2_');
  b.addTrack(testMusic('BV2'));

  final preview = a.previewMerge(b.ops);
  expect(preview.conflicts.map((c) => c.id), ['meta:name', 'track:BV2_']);
  return _preparation([
    _plan(playlistId: _p, displayName: '共享歌单', preview: preview),
  ]);
}

void main() {
  setUp(() {
    final view =
        TestWidgetsFlutterBinding.instance.platformDispatcher.views.first;
    view.physicalSize = const Size(900, 1600);
    view.devicePixelRatio = 1;
    addTearDown(() {
      view.resetPhysicalSize();
      view.resetDevicePixelRatio();
    });
  });

  testWidgets('冲突合并入口：展示冲突与本机/对端/自动合并结果，逐项选择 保留本机 / 丢弃本机', (tester) async {
    final prep = _twoConflictPreparation();
    Map<String, ConflictChoice>? result;
    await tester.pumpWidget(
      MaterialApp(
        home: Builder(
          builder: (context) => Scaffold(
            body: Center(
              child: ElevatedButton(
                onPressed: () async {
                  result = await showPlaylistMergeDialog(
                    context: context,
                    preparation: prep,
                    playlistName: '共享歌单',
                  );
                },
                child: const Text('打开合并'),
              ),
            ),
          ),
        ),
      ),
    );

    await tester.tap(find.text('打开合并'));
    await tester.pumpAndSettle();

    expect(find.text('合并歌单'), findsOneWidget);
    expect(find.text('「共享歌单」'), findsOneWidget);
    expect(find.textContaining('发现 2 项冲突'), findsOneWidget);
    // 冲突标题与两侧内容。
    expect(find.text('歌单名称'), findsOneWidget);
    expect(find.text('「A 名字」'), findsWidgets);
    expect(find.text('「B 名字」'), findsWidgets);
    expect(find.text('曲目「歌 BV2」'), findsOneWidget);
    expect(find.text('自动合并'), findsNWidgets(2));
    // 快捷批量操作 + 每项三个选择（沿用既有 合并 / 保留本机 / 丢弃本机 按钮）。
    expect(find.widgetWithText(BmChip, '全部合并'), findsOneWidget);
    expect(find.widgetWithText(BmChip, '全部保留本机'), findsOneWidget);
    expect(find.widgetWithText(BmChip, '全部丢弃本机'), findsOneWidget);
    expect(find.widgetWithText(BmChip, '保留本机'), findsNWidgets(2));
    expect(find.widgetWithText(BmChip, '丢弃本机'), findsNWidgets(2));

    // 第一项（歌单名称）保留本机，第二项（曲目 BV2）丢弃本机。
    await tester.tap(find.widgetWithText(BmChip, '保留本机').first);
    await tester.pump();
    await tester.tap(find.widgetWithText(BmChip, '丢弃本机').last);
    await tester.pump();

    await tester.tap(find.text('合并并强制推送'));
    await tester.pumpAndSettle();

    expect(result, {
      'meta:name': ConflictChoice.keepLocal,
      'track:BV2_': ConflictChoice.discardLocal,
    });
  });

  testWidgets('快捷按钮「全部保留本机」统一设置所有冲突；取消返回 null', (tester) async {
    final prep = _twoConflictPreparation();
    Map<String, ConflictChoice>? result;
    await tester.pumpWidget(
      MaterialApp(
        home: Builder(
          builder: (context) => Scaffold(
            body: Center(
              child: ElevatedButton(
                onPressed: () async {
                  result = await showPlaylistMergeDialog(
                    context: context,
                    preparation: prep,
                    playlistName: '共享歌单',
                  );
                },
                child: const Text('打开合并'),
              ),
            ),
          ),
        ),
      ),
    );

    // 第一次：全选保留本机再确认。
    await tester.tap(find.text('打开合并'));
    await tester.pumpAndSettle();
    await tester.tap(find.widgetWithText(BmChip, '全部保留本机'));
    await tester.pump();
    await tester.tap(find.text('合并并强制推送'));
    await tester.pumpAndSettle();
    expect(result, {
      'meta:name': ConflictChoice.keepLocal,
      'track:BV2_': ConflictChoice.keepLocal,
    });

    // 第二次：取消。
    result = null;
    await tester.tap(find.text('打开合并'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('取消'));
    await tester.pumpAndSettle();
    expect(result, isNull);
  });

  testWidgets('无冲突时展示自动合并摘要，确认返回空选择（默认全部合并）', (tester) async {
    final a = PlaylistCrdtReplica(playlistId: _p, replicaId: 'A');
    a.setMeta(PlaylistMetaFields.name, '共享歌单');
    a.addTrack(testMusic('BV1'));
    final b = PlaylistCrdtReplica(
      playlistId: _p,
      replicaId: 'B',
      initialOps: a.ops,
    );
    b.addTrack(testMusic('BV2'));
    final prep = _preparation([
      _plan(
        playlistId: _p,
        displayName: '共享歌单',
        preview: a.previewMerge(b.ops),
      ),
    ]);

    Map<String, ConflictChoice>? result;
    await tester.pumpWidget(
      MaterialApp(
        home: Builder(
          builder: (context) => Scaffold(
            body: Center(
              child: ElevatedButton(
                onPressed: () async {
                  result = await showPlaylistMergeDialog(
                    context: context,
                    preparation: prep,
                    playlistName: '共享歌单',
                  );
                },
                child: const Text('打开合并'),
              ),
            ),
          ),
        ),
      ),
    );

    await tester.tap(find.text('打开合并'));
    await tester.pumpAndSettle();
    expect(find.textContaining('未发现冲突'), findsOneWidget);
    expect(find.textContaining('合并后：「共享歌单」· 2 首曲目'), findsOneWidget);
    expect(find.widgetWithText(BmChip, '全部合并'), findsNothing);
    await tester.tap(find.text('合并并强制推送'));
    await tester.pumpAndSettle();
    expect(result, isEmpty);
  });

  testWidgets('追踪不对称冲突：使用同一套 合并 / 保留本机 / 丢弃本机 按钮，多歌单按歌单分组', (tester) async {
    final a = PlaylistCrdtReplica(playlistId: _p, replicaId: 'A');
    a.setMeta(PlaylistMetaFields.name, '共享歌单');
    a.addTrack(testMusic('BV1'));
    final b = PlaylistCrdtReplica(
      playlistId: _p,
      replicaId: 'B',
      initialOps: a.ops,
    );
    final commonPreview = a.previewMerge(b.ops);
    final tracking = PlaylistConflict(
      id: 'tracking:playlist_2',
      type: PlaylistConflictType.tracking,
      title: '对端多出同步歌单「对端独有」',
      localLabel: '本机没有该歌单',
      remoteLabel: '对端已加入同步 · 2 首',
      mergedLabel: '拉取到本机并加入同步',
    );
    final prep = _preparation([
      _plan(playlistId: _p, displayName: '共享歌单', preview: commonPreview),
      _plan(
        playlistId: 'playlist_2',
        displayName: '对端独有',
        preview: commonPreview,
        localTracked: false,
        localPlaylistExists: false,
        trackingPeerIds: const ['B'],
        trackingConflict: tracking,
      ),
    ]);

    Map<String, ConflictChoice>? result;
    await tester.pumpWidget(
      MaterialApp(
        home: Builder(
          builder: (context) => Scaffold(
            body: Center(
              child: ElevatedButton(
                onPressed: () async {
                  result = await showPlaylistMergeDialog(
                    context: context,
                    preparation: prep,
                  );
                },
                child: const Text('打开合并'),
              ),
            ),
          ),
        ),
      ),
    );

    await tester.tap(find.text('打开合并'));
    await tester.pumpAndSettle();
    expect(find.text('对端多出同步歌单「对端独有」'), findsOneWidget);
    expect(find.text('本机没有该歌单'), findsOneWidget);
    expect(find.textContaining('对端多出同步歌单'), findsOneWidget);
    expect(find.widgetWithText(BmChip, '保留本机'), findsOneWidget);
    expect(find.widgetWithText(BmChip, '丢弃本机'), findsOneWidget);

    await tester.tap(find.widgetWithText(BmChip, '丢弃本机').first);
    await tester.pump();
    await tester.tap(find.text('合并并强制推送'));
    await tester.pumpAndSettle();
    expect(result, {'tracking:playlist_2': ConflictChoice.discardLocal});
  });
}
