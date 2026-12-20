import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';

import 'package:bilimusic/app/app_providers.dart';
import 'package:bilimusic/features/player/logic/sleep_timer_service.dart';
import 'package:bilimusic/features/player/widgets/sleep_timer_sheet.dart';
import 'package:bilimusic/shared/theme/theme_registry.dart';
import 'package:bilimusic/shared/ui/overlay/bm_overlays.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  testWidgets('以 Lucent 底部单打开：默认展示快捷时长与停止时机', (tester) async {
    tester.view.devicePixelRatio = 1.0;
    tester.view.physicalSize = const Size(390, 844);
    addTearDown(tester.view.reset);

    final service = _FakeSleepTimerService();
    await _pumpHost(tester, service);
    await tester.tap(find.text('open'));
    await tester.pumpAndSettle();

    expect(find.byType(BmSheet), findsOneWidget);
    expect(find.byType(BottomSheet), findsNothing);
    expect(find.text('定时关闭'), findsOneWidget);
    expect(find.text('未开启定时关闭'), findsOneWidget);
    expect(find.text('快捷定时'), findsOneWidget);
    expect(find.text('点按即开始'), findsOneWidget);
    expect(find.text('15'), findsOneWidget);
    expect(find.text('30'), findsOneWidget);
    expect(find.text('120'), findsOneWidget);
    expect(find.text('25 分钟'), findsOneWidget);
    expect(find.text('到点立即暂停'), findsOneWidget);
    expect(find.text('播完本曲再停'), findsOneWidget);
  });

  testWidgets('点快捷时长立即开始，可延长与取消', (tester) async {
    tester.view.devicePixelRatio = 1.0;
    tester.view.physicalSize = const Size(390, 844);
    addTearDown(tester.view.reset);

    final service = _FakeSleepTimerService();
    await _pumpHost(tester, service);
    await tester.tap(find.text('open'));
    await tester.pumpAndSettle();

    await tester.tap(find.text('30'));
    await tester.pumpAndSettle();

    expect(service.started, [(const Duration(minutes: 30), false)]);
    expect(find.text('30:00'), findsOneWidget);
    expect(find.textContaining('自动暂停播放'), findsOneWidget);
    expect(find.text('延长 5 分钟'), findsOneWidget);
    expect(find.text('取消定时'), findsOneWidget);

    await tester.tap(find.text('延长 5 分钟'));
    await tester.pumpAndSettle();
    expect(service.extended, [const Duration(minutes: 5)]);
    expect(find.text('35:00'), findsOneWidget);

    await tester.tap(find.text('取消定时'));
    await tester.pumpAndSettle();
    expect(service.cancelCalls, 1);
    expect(find.text('未开启定时关闭'), findsOneWidget);
    expect(find.text('取消定时'), findsNothing);
  });

  testWidgets('切换停止时机后，快捷时长与自定义开始都沿用该时机', (tester) async {
    tester.view.devicePixelRatio = 1.0;
    tester.view.physicalSize = const Size(390, 844);
    addTearDown(tester.view.reset);

    final service = _FakeSleepTimerService();
    await _pumpHost(tester, service);
    await tester.tap(find.text('open'));
    await tester.pumpAndSettle();

    await tester.tap(find.text('播完本曲再停'));
    await tester.pumpAndSettle();
    expect(service.finishChanges, [true]);
    expect(find.text('选一个时长，到点后播完本曲再停'), findsOneWidget);

    await tester.tap(find.text('45'));
    await tester.pumpAndSettle();
    expect(service.started.last, (const Duration(minutes: 45), true));
    expect(find.textContaining('播完当前歌曲后暂停'), findsOneWidget);

    await tester.tap(find.text('取消定时'));
    await tester.pumpAndSettle();

    await tester.tap(find.text('播完本曲再停'));
    await tester.pumpAndSettle();
    await tester.tap(find.byIcon(Icons.add_rounded));
    await tester.pump();
    expect(find.text('30 分钟'), findsOneWidget);
    await tester.tap(find.text('开始'));
    await tester.pumpAndSettle();
    expect(service.started.last, (const Duration(minutes: 30), true));
  });

  testWidgets('自定义步进：减少到下限后按钮禁用', (tester) async {
    tester.view.devicePixelRatio = 1.0;
    tester.view.physicalSize = const Size(390, 844);
    addTearDown(tester.view.reset);

    final service = _FakeSleepTimerService();
    await _pumpHost(tester, service);
    await tester.tap(find.text('open'));
    await tester.pumpAndSettle();

    for (var i = 0; i < 4; i++) {
      await tester.tap(find.byIcon(Icons.remove_rounded));
      await tester.pump();
    }
    expect(find.text('5 分钟'), findsOneWidget);

    await tester.tap(find.byIcon(Icons.remove_rounded));
    await tester.pump();
    expect(find.text('5 分钟'), findsOneWidget);
  });

  testWidgets('等待本曲播完：隐藏停止时机，提供立即暂停与取消定时', (tester) async {
    tester.view.devicePixelRatio = 1.0;
    tester.view.physicalSize = const Size(390, 844);
    addTearDown(tester.view.reset);

    final service = _FakeSleepTimerService();
    await _pumpHost(tester, service);
    await tester.tap(find.text('open'));
    await tester.pumpAndSettle();

    service.state.value = const SleepTimerUiState(
      phase: SleepTimerPhase.waitingTrackEnd,
      totalMs: 30 * 60 * 1000,
      finishCurrentTrack: true,
    );
    await tester.pumpAndSettle();

    expect(find.text('等待本曲播完'), findsOneWidget);
    expect(find.text('到点立即暂停'), findsNothing);
    expect(find.text('播完本曲再停'), findsNothing);
    expect(find.text('立即暂停'), findsOneWidget);

    await tester.tap(find.text('立即暂停'));
    await tester.pumpAndSettle();
    expect(service.finishChanges, [false]);
    expect(find.text('未开启定时关闭'), findsOneWidget);

    service.state.value = const SleepTimerUiState(
      phase: SleepTimerPhase.waitingTrackEnd,
      totalMs: 30 * 60 * 1000,
      finishCurrentTrack: true,
    );
    await tester.pumpAndSettle();
    await tester.tap(find.text('取消定时'));
    await tester.pumpAndSettle();
    expect(service.cancelCalls, 1);
    expect(find.text('未开启定时关闭'), findsOneWidget);
  });

  testWidgets('横屏以弹窗式打开：展示在 BmDialog 中且可操作、关闭', (tester) async {
    tester.view.devicePixelRatio = 1.0;
    tester.view.physicalSize = const Size(844, 390);
    addTearDown(tester.view.reset);

    final service = _FakeSleepTimerService();
    await _pumpHost(tester, service, dialog: true);
    await tester.tap(find.text('open'));
    await tester.pumpAndSettle();

    expect(find.byType(BmDialog), findsOneWidget);
    expect(find.byType(BmSheet), findsNothing);
    expect(find.byType(BottomSheet), findsNothing);
    expect(find.text('定时关闭'), findsOneWidget);
    expect(find.text('快捷定时'), findsOneWidget);
    expect(find.byIcon(Icons.close_rounded), findsNothing);

    await tester.ensureVisible(find.text('30'));
    await tester.tap(find.text('30'));
    await tester.pumpAndSettle();
    expect(service.started, [(const Duration(minutes: 30), false)]);
    expect(find.text('30:00'), findsOneWidget);
    expect(tester.takeException(), isNull);

    await tester.tap(find.text('关闭'));
    await tester.pumpAndSettle();
    expect(find.byType(BmDialog), findsNothing);
  });

  testWidgets('窄屏 + 倒计时状态不溢出', (tester) async {
    tester.view.devicePixelRatio = 1.0;
    tester.view.physicalSize = const Size(320, 568);
    addTearDown(tester.view.reset);

    final service = _FakeSleepTimerService();
    await _pumpHost(tester, service);
    await tester.tap(find.text('open'));
    await tester.pumpAndSettle();

    await tester.ensureVisible(find.text('15'));
    await tester.tap(find.text('15'));
    await tester.pumpAndSettle();

    expect(tester.takeException(), isNull);
    expect(find.text('15:00'), findsOneWidget);
  });
}

Future<void> _pumpHost(
  WidgetTester tester,
  _FakeSleepTimerService service, {
  bool dialog = false,
}) async {
  await tester.pumpWidget(
    ProviderScope(
      overrides: [sleepTimerServiceProvider.overrideWithValue(service)],
      child: MaterialApp(
        theme: ThemeRegistry.defaultTheme.light(),
        home: Scaffold(
          body: Builder(
            builder: (context) => Center(
              child: ElevatedButton(
                onPressed: () => dialog
                    ? showSleepTimerDialog(context)
                    : showSleepTimerSheet(context),
                child: const Text('open'),
              ),
            ),
          ),
        ),
      ),
    ),
  );
}

/// 只保存 UI 状态、不建 StopWatchTimer 的定时服务替身。
class _FakeSleepTimerService implements SleepTimerService {
  @override
  final ValueNotifier<SleepTimerUiState> state = ValueNotifier(
    const SleepTimerUiState(phase: SleepTimerPhase.idle),
  );

  final ValueNotifier<String> _menuLabel = ValueNotifier('定时关闭');

  @override
  ValueNotifier<String> get menuLabel => _menuLabel;

  final List<(Duration, bool)> started = [];
  final List<Duration> extended = [];
  final List<bool> finishChanges = [];
  int cancelCalls = 0;

  @override
  SleepTimerUiState get uiState => state.value;

  @override
  bool get isActive => state.value.isActive;

  @override
  void start(Duration duration, {bool? finishCurrentTrack}) {
    final finish = finishCurrentTrack ?? state.value.finishCurrentTrack;
    started.add((duration, finish));
    state.value = SleepTimerUiState(
      phase: SleepTimerPhase.counting,
      remainingMs: duration.inMilliseconds,
      totalMs: duration.inMilliseconds,
      finishCurrentTrack: finish,
    );
  }

  @override
  void cancel() {
    cancelCalls++;
    state.value = const SleepTimerUiState(phase: SleepTimerPhase.idle);
  }

  @override
  void extend(Duration extra) {
    extended.add(extra);
    final current = state.value;
    if (current.phase != SleepTimerPhase.counting) return;
    state.value = current.copyWith(
      remainingMs: current.remainingMs + extra.inMilliseconds,
      totalMs: current.totalMs + extra.inMilliseconds,
    );
  }

  @override
  void setFinishCurrentTrack(bool value) {
    finishChanges.add(value);
    final current = state.value;
    if (!value && current.phase == SleepTimerPhase.waitingTrackEnd) {
      state.value = const SleepTimerUiState(phase: SleepTimerPhase.idle);
      return;
    }
    state.value = current.copyWith(finishCurrentTrack: value);
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}
