import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:bilimusic/app/app_providers.dart';
import 'package:bilimusic/features/settings/settings_manager.dart';
import 'package:bilimusic/features/settings/settings_provider.dart';
import 'package:bilimusic/features/settings/ui/settings_page.dart';
import 'package:bilimusic/shared/theme/theme_registry.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  Future<SettingsManager> bootManager([
    Map<String, Object> initial = const <String, Object>{},
  ]) async {
    SharedPreferences.setMockInitialValues(initial);
    final manager = SettingsManager();
    await manager.init();
    return manager;
  }

  test('默认开启，键名为 remember_playback_position', () async {
    final manager = await bootManager();

    expect(
      SettingsManager.KEY_REMEMBER_PLAYBACK_POSITION,
      'remember_playback_position',
    );
    expect(SettingsManager.DEFAULT_REMEMBER_PLAYBACK_POSITION, isTrue);
    expect(manager.rememberPlaybackPosition, isTrue);
  });

  test('setter 落盘后重新 init 能读回，SettingsState 同步字段', () async {
    final manager = await bootManager();
    await manager.setRememberPlaybackPosition(false);

    final prefs = await SharedPreferences.getInstance();
    expect(
      prefs.getBool(SettingsManager.KEY_REMEMBER_PLAYBACK_POSITION),
      isFalse,
    );
    expect(
      SettingsState.fromManager(manager).rememberPlaybackPosition,
      isFalse,
    );

    await manager.init();
    expect(manager.rememberPlaybackPosition, isFalse);

    final copied = SettingsState.fromManager(manager)
        .copyWith(rememberPlaybackPosition: true);
    expect(copied.rememberPlaybackPosition, isTrue);
  });

  test('SettingsNotifier 委托并刷新 provider', () async {
    SharedPreferences.setMockInitialValues(<String, Object>{});
    final container = ProviderContainer();
    addTearDown(container.dispose);
    await container.read(settingsManagerProvider).init();
    container.read(settingsProvider);

    await container
        .read(settingsProvider.notifier)
        .setRememberPlaybackPosition(false);

    expect(
      container.read(settingsManagerProvider).rememberPlaybackPosition,
      isFalse,
    );
    expect(container.read(settingsProvider).rememberPlaybackPosition, isFalse);
  });

  testWidgets('设置页「播放」组显示并可切换播放位置记忆', (tester) async {
    SharedPreferences.setMockInitialValues(<String, Object>{});
    await SettingsManager().init();
    tester.view.devicePixelRatio = 1.0;
    tester.view.physicalSize = const Size(800, 1200);
    addTearDown(tester.view.reset);

    await tester.pumpWidget(
      ProviderScope(
        child: MaterialApp(
          theme: ThemeRegistry.defaultTheme.light(),
          home: const SettingsPage(),
        ),
      ),
    );
    await tester.pumpAndSettle();

    expect(find.text('播放位置记忆'), findsOneWidget);
    expect(find.text('退出时记住当前曲目与播放进度，启动时恢复'), findsOneWidget);

    await tester.tap(find.text('播放位置记忆'));
    await tester.pumpAndSettle();
    expect(SettingsManager().rememberPlaybackPosition, isFalse);

    await tester.tap(find.text('播放位置记忆'));
    await tester.pumpAndSettle();
    expect(SettingsManager().rememberPlaybackPosition, isTrue);
    expect(tester.takeException(), isNull);
  });
}
