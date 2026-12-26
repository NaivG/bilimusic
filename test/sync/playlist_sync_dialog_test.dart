import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:bilimusic/app/app_providers.dart';
import 'package:bilimusic/features/lan_sync/ui/playlist_sync_dialog.dart';
import 'package:bilimusic/shared/ui/controls/bm_controls.dart';

import '../playlist_sync/fake_sync_env.dart';
import '../playlist_sync/test_helpers.dart';

const _p = 'playlist_1';

Future<void> _pumpDialog(
  WidgetTester tester,
  FakeDevice device, {
  String playlistName = '共享歌单',
}) async {
  await tester.pumpWidget(
    ProviderScope(
      overrides: [
        playlistSyncServiceProvider.overrideWithValue(device.service),
      ],
      child: MaterialApp(
        home: Builder(
          builder: (context) => Scaffold(
            body: Center(
              child: ElevatedButton(
                onPressed: () => showPlaylistSyncDialog(
                  context,
                  playlistId: _p,
                  playlistName: playlistName,
                ),
                child: const Text('打开同步弹窗'),
              ),
            ),
          ),
        ),
      ),
    ),
  );
  await tester.tap(find.text('打开同步弹窗'));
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

  testWidgets('歌单同步弹窗只有一个「加入同步」开关：开启 / 关闭', (tester) async {
    final a = await buildFakeDevice(id: 'A');
    a.backend.putPlaylist(id: _p, name: '共享歌单', songs: [testMusic('BV1')]);

    await _pumpDialog(tester, a);

    expect(find.text('歌单同步'), findsOneWidget);
    expect(find.text('「共享歌单」'), findsOneWidget);
    expect(find.text('加入同步'), findsOneWidget);
    expect(find.byType(BmSwitch), findsOneWidget);
    // 弹窗里不再有发起同步、设备列表或冲突结果等其他操作。
    expect(find.text('发起同步合并'), findsNothing);
    expect(find.text('在线私有设备'), findsNothing);

    await tester.tap(find.byType(BmSwitch));
    await tester.pumpAndSettle();
    expect(a.service.isEnabled(_p), isTrue);
    expect(find.textContaining('已加入私有同步'), findsOneWidget);

    await tester.tap(find.byType(BmSwitch));
    await tester.pumpAndSettle();
    expect(a.service.isEnabled(_p), isFalse);
    expect(find.textContaining('通过已配对的局域网私有连接'), findsOneWidget);

    await tester.tap(find.text('完成'));
    await tester.pumpAndSettle();
    expect(find.text('歌单同步'), findsNothing);
  });
}
