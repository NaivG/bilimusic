import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';

import 'package:bilimusic/app/app_providers.dart';
import 'package:bilimusic/domain/artist.dart';
import 'package:bilimusic/domain/music.dart';
import 'package:bilimusic/features/lan_sync/lan_sync_providers.dart';
import 'package:bilimusic/features/player/logic/dual_audio_service.dart';
import 'package:bilimusic/features/player/logic/sleep_timer_service.dart';
import 'package:bilimusic/features/player/models/player_state.dart';
import 'package:bilimusic/features/player/now_playing/landscape_detail_page.dart';
import 'package:bilimusic/features/settings/settings_provider.dart';
import 'package:bilimusic/shared/theme/theme_registry.dart';
import 'package:bilimusic/shared/ui/menu/bm_menu_surface.dart';
import 'package:bilimusic/shared/ui/overlay/bm_overlays.dart';

/// 横屏详情页「更多」：点顶部按钮打开锚定弹出菜单，而不是底部操作单。
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  testWidgets('横屏详情页：更多按钮弹出菜单，不出现底部单', (tester) async {
    tester.view.devicePixelRatio = 1.0;
    tester.view.physicalSize = const Size(900, 500);
    addTearDown(tester.view.reset);

    var favorited = false;
    final audio = _StubDualAudioService();
    addTearDown(audio.dispose);

    await tester.pumpWidget(
      ProviderScope(
        overrides: [
          settingsProvider.overrideWith(_StubSettingsNotifier.new),
          dualAudioServiceProvider.overrideWithValue(audio),
          connectedPeersProvider.overrideWithValue(const []),
          sleepTimerServiceProvider.overrideWithValue(_FakeSleepTimerService()),
        ],
        child: MaterialApp(
          theme: ThemeRegistry.defaultTheme.dark(),
          home: LandscapeDetailPage(
            music: Music(
              id: 'BV1TEST',
              title: '测试歌曲',
              artist: const Artist(name: '测试歌手'),
              album: '测试专辑',
              coverUrl: '',
              duration: const Duration(minutes: 3),
              audioUrl: '',
            ),
            duration: const Duration(minutes: 3),
            isPlaying: false,
            isFavorite: false,
            lyricSources: const [],
            selectedLyricId: null,
            lyricController: null,
            isLoadingLyrics: false,
            dominantColor: Colors.blueGrey,
            playModeIcon: Icons.repeat_rounded,
            onToggleFavorite: () => favorited = true,
            onShare: () {},
            onTogglePlay: () {},
            onPlaylist: () {},
            onLoadLyric: (_) {},
            onSeek: (_) {},
            onTogglePlayMode: () {},
          ),
        ),
      ),
    );
    // 等左栏入场动画与延时的 200ms 启动计时器落地。
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 700));

    final moreButton = find.byIcon(Icons.more_horiz);
    expect(moreButton, findsOneWidget);

    await tester.tap(moreButton);
    await tester.pumpAndSettle();

    expect(find.byType(BmMenuSurface), findsOneWidget);
    expect(find.byType(BmSheet), findsNothing);
    expect(find.byType(BottomSheet), findsNothing);
    expect(find.text('收藏'), findsOneWidget);
    expect(find.text('歌曲信息'), findsOneWidget);

    final buttonRect = tester.getRect(
      find.ancestor(of: moreButton, matching: find.byType(IconButton)),
    );
    final panelRect = tester.getRect(find.byType(BmMenuSurface));
    expect(panelRect.right, closeTo(buttonRect.right, 0.01));
    expect(panelRect.top, greaterThan(buttonRect.bottom));

    await tester.tap(find.text('收藏'));
    await tester.pumpAndSettle();

    expect(favorited, isTrue);
    expect(find.byType(BmMenuSurface), findsNothing);

    await tester.tap(moreButton);
    await tester.pumpAndSettle();
    await tester.tap(find.text('定时关闭'));
    await tester.pumpAndSettle();

    expect(find.byType(BmDialog), findsOneWidget);
    expect(find.byType(BmSheet), findsNothing);
    expect(find.text('快捷定时'), findsOneWidget);
  });
}

class _StubSettingsNotifier extends SettingsNotifier {
  @override
  SettingsState build() => const SettingsState();
}

/// 只暴露菜单文案与空闲状态的定时服务替身，不建 StopWatchTimer 或播放器。
class _FakeSleepTimerService implements SleepTimerService {
  final ValueNotifier<String> _menuLabel = ValueNotifier<String>('定时关闭');

  @override
  final ValueNotifier<SleepTimerUiState> state = ValueNotifier(
    const SleepTimerUiState(phase: SleepTimerPhase.idle),
  );

  @override
  ValueNotifier<String> get menuLabel => _menuLabel;

  @override
  SleepTimerUiState get uiState => state.value;

  @override
  bool get isActive => state.value.isActive;

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

/// 只提供状态通知器、不创建 libmpv 播放器的双播放器服务。
class _StubDualAudioService extends DualAudioService {
  final ValueNotifier<PlayerState> _playerState = ValueNotifier<PlayerState>(
    const PlayerPaused(),
  );
  final ValueNotifier<Duration> _position = ValueNotifier<Duration>(
    Duration.zero,
  );
  final ValueNotifier<Duration> _duration = ValueNotifier<Duration>(
    const Duration(minutes: 3),
  );
  final ValueNotifier<double> _volume = ValueNotifier<double>(0.5);
  final ValueNotifier<String> _qualityId = ValueNotifier<String>('30280');

  @override
  ValueNotifier<PlayerState> get playerState => _playerState;

  @override
  ValueNotifier<Duration> get position => _position;

  @override
  ValueNotifier<Duration> get duration => _duration;

  @override
  ValueNotifier<double> get volume => _volume;

  @override
  ValueNotifier<String> get actualQualityId => _qualityId;

  @override
  void initialize() {}

  @override
  Future<void> dispose() async {
    _playerState.dispose();
    _position.dispose();
    _duration.dispose();
    _volume.dispose();
    _qualityId.dispose();
  }
}
