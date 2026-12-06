import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:bilimusic/app/app_providers.dart';
import 'package:bilimusic/features/settings/settings_manager.dart';
import 'package:bilimusic/features/settings/settings_provider.dart';
import 'package:bilimusic/features/settings/ui/settings_page.dart';
import 'package:bilimusic/shared/theme/theme_registry.dart';

/// AutoMix（Beta）开关与交叉淡入淡出互斥的回归测试。
///
/// 两者默认都关、开启任一即关闭另一个、持久化键值正确；并断言任何一次
/// notify 都不会出现两者同时为 true 的中间状态（播放侧就是按这两个 getter
/// 分流）。
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  /// SettingsManager 是单例：每个用例重新 setMockInitialValues 再 init，
  /// 让内存缓存从 mock 值重载。
  Future<SettingsManager> bootManager([
    Map<String, Object> initial = const <String, Object>{},
  ]) async {
    SharedPreferences.setMockInitialValues(initial);
    final manager = SettingsManager();
    await manager.init();
    return manager;
  }

  test('键名与默认值：automix_enabled / crossfade_enabled 默认都关', () async {
    final manager = await bootManager();

    expect(SettingsManager.KEY_AUTOMIX_ENABLED, 'automix_enabled');
    expect(SettingsManager.KEY_CROSSFADE_ENABLED, 'crossfade_enabled');
    expect(SettingsManager.DEFAULT_AUTOMIX_ENABLED, isFalse);
    expect(manager.automixEnabled, isFalse);
    expect(manager.crossfadeEnabled, isFalse);
  });

  test('开启 AutoMix 时强制关闭 crossfade（getter 与磁盘同时生效）', () async {
    final manager = await bootManager(<String, Object>{
      SettingsManager.KEY_CROSSFADE_ENABLED: true,
    });
    expect(manager.crossfadeEnabled, isTrue);

    await manager.setAutomixEnabled(true);

    expect(manager.automixEnabled, isTrue);
    expect(
      manager.crossfadeEnabled,
      isFalse,
      reason: '两者互斥：开启 AutoMix 必须让交叉淡入淡出让位',
    );

    final prefs = await SharedPreferences.getInstance();
    expect(prefs.getBool(SettingsManager.KEY_AUTOMIX_ENABLED), isTrue);
    expect(prefs.getBool(SettingsManager.KEY_CROSSFADE_ENABLED), isFalse);
  });

  test('开启 crossfade 时强制关闭 AutoMix（getter 与磁盘同时生效）', () async {
    final manager = await bootManager(<String, Object>{
      SettingsManager.KEY_AUTOMIX_ENABLED: true,
    });
    expect(manager.automixEnabled, isTrue);

    await manager.setCrossfadeEnabled(true);

    expect(manager.crossfadeEnabled, isTrue);
    expect(
      manager.automixEnabled,
      isFalse,
      reason: '两者互斥：开启交叉淡入淡出必须关掉 AutoMix',
    );

    final prefs = await SharedPreferences.getInstance();
    expect(prefs.getBool(SettingsManager.KEY_AUTOMIX_ENABLED), isFalse);
    expect(prefs.getBool(SettingsManager.KEY_CROSSFADE_ENABLED), isTrue);
  });

  test('关闭开关只写自己的键，不误触对方的键', () async {
    final manager = await bootManager();

    await manager.setAutomixEnabled(true);
    await manager.setAutomixEnabled(false);

    final prefs = await SharedPreferences.getInstance();
    expect(manager.automixEnabled, isFalse);
    expect(prefs.getBool(SettingsManager.KEY_AUTOMIX_ENABLED), isFalse);
    expect(
      prefs.containsKey(SettingsManager.KEY_CROSSFADE_ENABLED),
      isFalse,
      reason: 'AutoMix 关闭时本就没开 crossfade，不应写对方的键',
    );
  });

  test('连续交替开关：任何一次 notify 都不会出现两者同时为 true', () async {
    final manager = await bootManager();
    final offending = <String>[];
    var notifies = 0;

    void listener() {
      notifies++;
      if (manager.automixEnabled && manager.crossfadeEnabled) {
        offending.add(
          '第 $notifies 次 notify：automix=${manager.automixEnabled} '
          'crossfade=${manager.crossfadeEnabled}',
        );
      }
    }

    manager.addListener(listener);
    addTearDown(() => manager.removeListener(listener));

    // 交替、重复开关，覆盖「先关对方再开自己」的两条路径。
    await manager.setAutomixEnabled(true);
    await manager.setAutomixEnabled(true);
    await manager.setCrossfadeEnabled(true);
    await manager.setAutomixEnabled(true);
    await manager.setCrossfadeEnabled(false);
    await manager.setAutomixEnabled(false);
    await manager.setCrossfadeEnabled(true);

    expect(offending, isEmpty, reason: '监听者看到了两者同时为 true 的中间状态');
    expect(notifies, greaterThan(0));
    expect(manager.crossfadeEnabled, isTrue);
    expect(manager.automixEnabled, isFalse);
  });

  test('读盘兜底：偏好文件里两者同时为 true 时 AutoMix 让位给 crossfade', () async {
    final manager = await bootManager(<String, Object>{
      SettingsManager.KEY_AUTOMIX_ENABLED: true,
      SettingsManager.KEY_CROSSFADE_ENABLED: true,
    });

    expect(manager.crossfadeEnabled, isTrue);
    expect(manager.automixEnabled, isFalse, reason: '损坏的偏好文件也不允许互斥的两项同时生效');
  });

  test('SettingsState.fromManager / copyWith 带出 automixEnabled', () async {
    final manager = await bootManager(<String, Object>{
      SettingsManager.KEY_AUTOMIX_ENABLED: true,
    });

    final state = SettingsState.fromManager(manager);
    expect(state.automixEnabled, isTrue);
    expect(state.crossfadeEnabled, isFalse);

    final copied = state.copyWith(automixEnabled: false);
    expect(copied.automixEnabled, isFalse);
    expect(state.automixEnabled, isTrue, reason: 'copyWith 不修改原对象');
  });

  test(
    'SettingsNotifier.setAutomixEnabled 委托 manager 并实时刷新 provider',
    () async {
      SharedPreferences.setMockInitialValues(<String, Object>{});
      final container = ProviderContainer();
      addTearDown(container.dispose);
      // 单例重新 init，让缓存从 mock 值重载。
      await container.read(settingsManagerProvider).init();
      // 触发 settingsProvider 构建并挂上 manager 监听。
      container.read(settingsProvider);

      await container.read(settingsProvider.notifier).setCrossfadeEnabled(true);
      expect(container.read(settingsProvider).crossfadeEnabled, isTrue);

      await container.read(settingsProvider.notifier).setAutomixEnabled(true);

      expect(container.read(settingsManagerProvider).automixEnabled, isTrue);
      expect(container.read(settingsProvider).automixEnabled, isTrue);
      // 互斥要能穿过 provider 立刻反映出来（UI 只镜像 manager）。
      expect(container.read(settingsManagerProvider).crossfadeEnabled, isFalse);
      expect(container.read(settingsProvider).crossfadeEnabled, isFalse);
    },
  );

  group('设置页「播放」组', () {
    Future<void> pumpSettingsPage(
      WidgetTester tester,
      Map<String, Object> initial,
    ) async {
      SharedPreferences.setMockInitialValues(initial);
      // 单例重新 init，让页面首帧就读到 mock 值。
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
    }

    testWidgets('默认：显示 AutoMix（Beta）开关，不显示过渡说明', (tester) async {
      await pumpSettingsPage(tester, <String, Object>{});

      expect(find.text('AutoMix（Beta）'), findsOneWidget);
      expect(find.text('交叉淡入淡出'), findsOneWidget);
      expect(find.text('过渡方式'), findsNothing);
      // 两个开关默认都关：footer 仍是交叉淡入淡出的说明。
      expect(find.text('交叉淡入淡出仅对自动切歌生效；手动切歌不会触发。'), findsOneWidget);
      // crossfade 子项本来就不显示。
      expect(find.text('淡入淡出时长'), findsNothing);
      expect(tester.takeException(), isNull);
    });

    testWidgets('AutoMix 开启：显示 EQ 片段说明，隐藏 crossfade 子项', (tester) async {
      await pumpSettingsPage(tester, <String, Object>{
        SettingsManager.KEY_AUTOMIX_ENABLED: true,
      });

      expect(find.text('AutoMix（Beta）'), findsOneWidget);
      expect(find.text('过渡方式'), findsOneWidget);
      expect(
        find.text('过渡由 AutoMix 生成的 EQ 片段承担；不可用时回退交叉淡入淡出。'),
        findsOneWidget,
      );
      expect(find.text('淡入淡出时长'), findsNothing);
      expect(find.text('提前加载时间'), findsNothing);
      // footer 跟着切到 AutoMix，不再提「交叉淡入淡出」。
      expect(find.text('AutoMix 仅对自动切歌生效；手动切歌不会触发。'), findsOneWidget);
      expect(find.text('交叉淡入淡出仅对自动切歌生效；手动切歌不会触发。'), findsNothing);
      expect(tester.takeException(), isNull);
    });

    testWidgets('开启 AutoMix 先弹 Beta 警告，取消则保持关闭', (tester) async {
      await pumpSettingsPage(tester, <String, Object>{});

      await tester.tap(find.text('AutoMix（Beta）'));
      await tester.pumpAndSettle();

      expect(find.text('开启 AutoMix（Beta）'), findsOneWidget);
      expect(find.textContaining('Beta 功能'), findsOneWidget);
      expect(find.textContaining('占用 CPU'), findsOneWidget);

      await tester.tap(find.text('取消'));
      await tester.pumpAndSettle();

      expect(find.text('开启 AutoMix（Beta）'), findsNothing);
      expect(SettingsManager().automixEnabled, isFalse);
      expect(find.text('过渡方式'), findsNothing);
      expect(tester.takeException(), isNull);
    });

    testWidgets('确认后才开启；再次开启会重新弹窗（确认不持久化）', (tester) async {
      await pumpSettingsPage(tester, <String, Object>{});

      await tester.tap(find.text('AutoMix（Beta）'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('仍要开启'));
      await tester.pumpAndSettle();

      expect(SettingsManager().automixEnabled, isTrue);
      expect(find.text('过渡方式'), findsOneWidget);

      // 关闭不需要弹窗；重新开启必须再确认一次。
      await tester.tap(find.text('AutoMix（Beta）'));
      await tester.pumpAndSettle();
      expect(SettingsManager().automixEnabled, isFalse);
      expect(find.text('开启 AutoMix（Beta）'), findsNothing);

      await tester.tap(find.text('AutoMix（Beta）'));
      await tester.pumpAndSettle();
      expect(find.text('开启 AutoMix（Beta）'), findsOneWidget);

      await tester.tap(find.text('仍要开启'));
      await tester.pumpAndSettle();
      expect(SettingsManager().automixEnabled, isTrue);
      expect(tester.takeException(), isNull);
    });

    testWidgets('crossfade 开启：显示时长子项，不显示 AutoMix 过渡说明', (tester) async {
      await pumpSettingsPage(tester, <String, Object>{
        SettingsManager.KEY_CROSSFADE_ENABLED: true,
      });

      expect(find.text('淡入淡出时长'), findsOneWidget);
      expect(find.text('提前加载时间'), findsOneWidget);
      expect(find.text('过渡方式'), findsNothing);
      expect(find.text('交叉淡入淡出仅对自动切歌生效；手动切歌不会触发。'), findsOneWidget);
      expect(tester.takeException(), isNull);
    });
  });
}
