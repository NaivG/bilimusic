import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:bilimusic/app/app_providers.dart';
import 'package:bilimusic/domain/lan_sync_mode.dart';
import 'package:bilimusic/domain/peer_device.dart';
import 'package:bilimusic/features/lan_sync/ui/playlist_sync_section.dart';
import 'package:bilimusic/features/playlist_sync/playlist_sync_providers.dart';
import 'package:bilimusic/features/settings/settings_provider.dart';
import 'package:bilimusic/shared/ui/controls/bm_controls.dart';

import '../playlist_sync/fake_sync_env.dart';
import '../playlist_sync/test_helpers.dart';

class _PrivateSettingsNotifier extends SettingsNotifier {
  @override
  SettingsState build() => const SettingsState(lanSyncMode: 'private');
}

const _p = 'playlist_1';

PeerDevice _peer() => PeerDevice(
  id: 'B',
  name: '设备 B',
  platform: 'windows',
  mode: LanSyncMode.private,
  host: InternetAddress.loopbackIPv4,
  port: 47890,
  lastSeen: DateTime(2026, 1, 1),
  isPaired: true,
  isConnected: true,
);

Future<void> _pumpSection(WidgetTester tester, FakeDevice device) async {
  await tester.pumpWidget(
    ProviderScope(
      overrides: [
        playlistSyncServiceProvider.overrideWithValue(device.service),
        syncablePrivatePeersProvider.overrideWithValue([_peer()]),
        syncablePlaylistsProvider.overrideWithValue(const [
          SyncablePlaylistEntry(id: _p, name: '共享歌单', isSystem: false),
        ]),
        settingsProvider.overrideWith(_PrivateSettingsNotifier.new),
      ],
      child: const MaterialApp(
        home: Scaffold(
          body: SingleChildScrollView(child: PlaylistSyncSection()),
        ),
      ),
    ),
  );
  await tester.pumpAndSettle();
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUp(() {
    SharedPreferences.setMockInitialValues({});
    final view =
        TestWidgetsFlutterBinding.instance.platformDispatcher.views.first;
    view.physicalSize = const Size(900, 1600);
    view.devicePixelRatio = 1;
    addTearDown(() {
      view.resetPhysicalSize();
      view.resetDevicePixelRatio();
    });
  });

  testWidgets('歌单同步区块：开关切换 + 全局发起同步 -> 冲突弹窗 -> 强推结果', (tester) async {
    final network = FakeSyncNetwork();
    final a = await buildFakeDevice(id: 'A');
    final b = await buildFakeDevice(id: 'B');
    network.addNode('A', a.service);
    network.addNode('B', b.service);
    a.backend.putPlaylist(id: _p, name: '共享歌单', songs: [testMusic('BV1')]);
    b.backend.putPlaylist(id: _p, name: '共享歌单', songs: [testMusic('BV1')]);
    await a.service.enablePlaylist(_p);
    await b.service.enablePlaylist(_p);
    a.backend.setMeta(_p, name: 'A 名字');
    b.backend.setMeta(_p, name: 'B 名字');

    await _pumpSection(tester, a);
    expect(find.text('歌单同步'), findsOneWidget);
    expect(find.text('共享歌单'), findsOneWidget);
    expect(find.textContaining('已加入同步'), findsOneWidget);
    expect(find.text('同步歌单'), findsOneWidget);

    // 开关可退出再重新加入同步。
    await tester.tap(find.byType(BmSwitch));
    await tester.pumpAndSettle();
    expect(a.service.isEnabled(_p), isFalse);
    await tester.tap(find.byType(BmSwitch));
    await tester.pumpAndSettle();
    expect(a.service.isEnabled(_p), isTrue);

    await tester.tap(find.text('同步歌单'));
    await tester.pumpAndSettle();

    expect(find.text('合并歌单'), findsOneWidget);
    expect(find.text('歌单名称'), findsOneWidget);
    await tester.tap(find.widgetWithText(BmChip, '保留本机'));
    await tester.pump();
    await tester.tap(find.text('合并并强制推送'));
    await tester.pumpAndSettle();

    expect(find.textContaining('已处理 1 项冲突'), findsOneWidget);
    expect(find.textContaining('已推送到 1 台设备'), findsOneWidget);
    expect((await a.backend.getPlaylistDetail(_p))!.name, 'A 名字');
    expect((await b.backend.getPlaylistDetail(_p))!.name, 'A 名字');
    expect(
      b.service.stateFor(_p)!.fingerprint,
      a.service.stateFor(_p)!.fingerprint,
    );
  });

  testWidgets('追踪不对称：对端多出追踪歌单时在合并弹窗中让用户选择', (tester) async {
    final network = FakeSyncNetwork();
    final a = await buildFakeDevice(id: 'A');
    final b = await buildFakeDevice(id: 'B');
    network.addNode('A', a.service);
    network.addNode('B', b.service);
    a.backend.putPlaylist(id: _p, name: '共享歌单', songs: [testMusic('BV1')]);
    await a.service.enablePlaylist(_p);
    b.backend.putPlaylist(id: _p, name: '共享歌单', songs: [testMusic('BV1')]);
    await b.service.enablePlaylist(_p);
    final extra = 'playlist_b_extra';
    b.backend.putPlaylist(id: extra, name: '对端独有', songs: [testMusic('BV9')]);
    await b.service.enablePlaylist(extra);

    await _pumpSection(tester, a);
    await tester.tap(find.text('同步歌单'));
    await tester.pumpAndSettle();

    expect(find.text('对端多出同步歌单「对端独有」'), findsOneWidget);
    // 仅对多出的歌单选择「丢弃本机」= 拉取并追踪对端。
    await tester.tap(find.widgetWithText(BmChip, '丢弃本机'));
    await tester.pump();
    await tester.tap(find.text('合并并强制推送'));
    await tester.pumpAndSettle();

    expect(a.service.isEnabled(extra), isTrue);
    expect(a.backend.songsOf(extra), ['BV9_']);
    expect(find.textContaining('从对端拉取 1 个歌单并加入同步'), findsOneWidget);
  });
}
