import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';

import 'package:bilimusic/app/app_providers.dart';
import 'package:bilimusic/domain/artist.dart';
import 'package:bilimusic/domain/music.dart';
import 'package:bilimusic/features/lan_sync/lan_sync_providers.dart';
import 'package:bilimusic/features/lyrics/widgets/lyric_section.dart';
import 'package:bilimusic/features/player/logic/dual_audio_service.dart';
import 'package:bilimusic/features/player/models/player_state.dart';
import 'package:bilimusic/features/player/now_playing/album_section.dart';
import 'package:bilimusic/features/player/now_playing/apple_cover.dart';
import 'package:bilimusic/features/player/now_playing/cover_artwork.dart';
import 'package:bilimusic/features/player/now_playing/detail_expansion_scope.dart';
import 'package:bilimusic/features/player/now_playing/landscape_detail_page.dart';
import 'package:bilimusic/features/player/now_playing/now_playing_action_bar.dart';
import 'package:bilimusic/features/player/now_playing/now_playing_playlist_panel.dart';
import 'package:bilimusic/features/player/now_playing/portrait_detail_page.dart';
import 'package:bilimusic/features/player/now_playing/square_detail_page.dart';
import 'package:bilimusic/features/playlist/playlist_service.dart';
import 'package:bilimusic/features/settings/settings_provider.dart';
import 'package:bilimusic/shared/motion/motion_scope.dart';
import 'package:bilimusic/shared/motion/motion_tokens.dart';
import 'package:bilimusic/shared/theme/theme_registry.dart';

/// 详情页内联播放列表：独立区域，不是浮动菜单；横屏直接替换歌词区且不渲染歌词。
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  testWidgets('NowPlayingPlaylistPanel：展示队列、当前项与关闭按钮', (tester) async {
    tester.view.devicePixelRatio = 1.0;
    tester.view.physicalSize = const Size(400, 700);
    addTearDown(tester.view.reset);

    var closed = false;
    final audio = _StubDualAudioService();
    addTearDown(audio.dispose);
    final tracks = _tracks(3);

    await _pumpPanel(
      tester,
      width: 400,
      height: 700,
      tracks: tracks,
      currentIndex: 1,
      audio: audio,
      onClose: () => closed = true,
    );

    expect(find.text('当前播放列表'), findsOneWidget);
    expect(find.textContaining('3 首歌曲'), findsOneWidget);
    expect(find.text('歌曲 1'), findsOneWidget);
    expect(find.text('歌曲 2'), findsOneWidget);
    expect(find.textContaining('正在播放'), findsOneWidget);
    expect(tester.takeException(), isNull);

    await tester.tap(find.byTooltip('关闭播放列表'));
    await tester.pump();
    expect(closed, isTrue);
  });

  testWidgets('NowPlayingPlaylistPanel：竖屏 / 方屏 / 横屏尺寸都不溢出', (tester) async {
    final audio = _StubDualAudioService();
    addTearDown(audio.dispose);
    final tracks = _tracks(6);

    for (final size in const [
      Size(343, 700),
      Size(280, 560),
      Size(200, 200),
      Size(300, 300),
      Size(600, 360),
      Size(900, 500),
    ]) {
      await _pumpPanel(
        tester,
        width: size.width,
        height: size.height,
        tracks: tracks,
        currentIndex: 2,
        audio: audio,
        onClose: () {},
      );
      expect(
        tester.takeException(),
        isNull,
        reason: '${size.width}x${size.height} 下播放列表不应溢出',
      );
      expect(find.text('当前播放列表'), findsOneWidget);
    }
  });

  testWidgets('NowPlayingPlaylistPanel：切歌时列表平滑滚动到新的当前项并居中', (tester) async {
    tester.view.devicePixelRatio = 1.0;
    tester.view.physicalSize = const Size(400, 700);
    addTearDown(tester.view.reset);

    final audio = _StubDualAudioService();
    addTearDown(audio.dispose);
    final service = await _pumpPanel(
      tester,
      width: 400,
      height: 700,
      tracks: _tracks(24),
      currentIndex: 0,
      audio: audio,
      onClose: () {},
    );
    final controller = _listController(tester);
    // 首次显示直接定位：当前项在队首时 offset 为 0。
    expect(controller.offset, 0);
    final target = _centeredOffset(controller, 15, 56);
    expect(target, greaterThan(0));

    service.emitCurrentIndex(15);
    await tester.pump();
    // 重建帧里不能瞬移，滚动由后续帧推进。
    expect(controller.offset, 0);

    await tester.pump(const Duration(milliseconds: 16));
    await tester.pump(const Duration(milliseconds: 100));
    expect(controller.offset, greaterThan(0));
    expect(controller.offset, lessThan(target));

    await tester.pumpAndSettle();
    expect(controller.offset, closeTo(target, 0.5));
    // 新当前项被滚进视口并带上「正在播放」标记。
    expect(find.text('歌曲 15'), findsOneWidget);
    expect(find.text('测试歌手 · 正在播放'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('NowPlayingPlaylistPanel：连续切歌时滚动动画改道到最新当前项', (tester) async {
    tester.view.devicePixelRatio = 1.0;
    tester.view.physicalSize = const Size(400, 700);
    addTearDown(tester.view.reset);

    final audio = _StubDualAudioService();
    addTearDown(audio.dispose);
    final service = await _pumpPanel(
      tester,
      width: 400,
      height: 700,
      tracks: _tracks(24),
      currentIndex: 0,
      audio: audio,
      onClose: () {},
    );
    final controller = _listController(tester);

    service.emitCurrentIndex(20);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 16));
    await tester.pump(const Duration(milliseconds: 80));
    final towardFar = controller.offset;
    expect(towardFar, greaterThan(0));

    service.emitCurrentIndex(6);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 16));
    await tester.pumpAndSettle();
    final target = _centeredOffset(controller, 6, 56);
    expect(controller.offset, closeTo(target, 0.5));
    expect(find.text('歌曲 6'), findsOneWidget);
    expect(find.text('测试歌手 · 正在播放'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('NowPlayingPlaylistPanel：reduce motion 下切歌直接跳到当前项', (
    tester,
  ) async {
    tester.view.devicePixelRatio = 1.0;
    tester.view.physicalSize = const Size(400, 700);
    addTearDown(tester.view.reset);

    final audio = _StubDualAudioService();
    addTearDown(audio.dispose);
    final service = await _pumpPanel(
      tester,
      width: 400,
      height: 700,
      tracks: _tracks(24),
      currentIndex: 0,
      audio: audio,
      onClose: () {},
      reduceMotion: true,
    );
    final controller = _listController(tester);
    final target = _centeredOffset(controller, 15, 56);

    service.emitCurrentIndex(15);
    await tester.pump();
    expect(controller.offset, closeTo(target, 0.5));
    expect(tester.takeException(), isNull);
  });

  testWidgets('NowPlayingPlaylistPanel：删除前序曲目只改 index 时不抢走滚动位置', (
    tester,
  ) async {
    tester.view.devicePixelRatio = 1.0;
    tester.view.physicalSize = const Size(400, 700);
    addTearDown(tester.view.reset);

    final audio = _StubDualAudioService();
    addTearDown(audio.dispose);
    final tracks = _tracks(24);
    final service = await _pumpPanel(
      tester,
      width: 400,
      height: 700,
      tracks: tracks,
      currentIndex: 15,
      audio: audio,
      onClose: () {},
    );
    final controller = _listController(tester);
    final before = controller.offset;
    expect(before, greaterThan(0));

    // 删除当前项之前的一首：当前仍是「歌曲 15」，只是 index 从 15 变成 14。
    service.emitPlaylist([...tracks]..removeAt(0));
    service.emitCurrentIndex(14);
    await tester.pumpAndSettle();
    expect(controller.offset, closeTo(before, 0.01));
    expect(find.text('测试歌手 · 正在播放'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('NowPlayingPlaylistPanel：当前项底色、文字与跳动条随切歌平滑过渡', (tester) async {
    tester.view.devicePixelRatio = 1.0;
    tester.view.physicalSize = const Size(400, 700);
    addTearDown(tester.view.reset);

    final audio = _StubDualAudioService();
    addTearDown(audio.dispose);
    final service = await _pumpPanel(
      tester,
      width: 400,
      height: 700,
      tracks: _tracks(6),
      currentIndex: 0,
      audio: audio,
      onClose: () {},
    );
    final row0 = find.byKey(const ValueKey('BV1TEST0_1000-0'));
    final row1 = find.byKey(const ValueKey('BV1TEST1_1001-0'));

    double subtitleAlpha(Finder row, String subtitle) {
      final rich = tester.widget<RichText>(
        find.descendant(
          of: find.descendant(of: row, matching: find.text(subtitle)),
          matching: find.byType(RichText),
        ),
      );
      return rich.text.style!.color!.a;
    }

    // 行内还有 BmPressable 自己的状态层动画，按 240ms 时长挑出本行的
    // 选中底色 / 跳动条动画。
    double barsTargetOpacity(Finder row) {
      return tester
          .widgetList<AnimatedOpacity>(
            find.descendant(of: row, matching: find.byType(AnimatedOpacity)),
          )
          .singleWhere((widget) => widget.duration == BmMotion.large)
          .opacity;
    }

    expect(
      tester
          .widgetList<AnimatedContainer>(
            find.descendant(of: row0, matching: find.byType(AnimatedContainer)),
          )
          .any((widget) => widget.duration == BmMotion.large),
      isTrue,
    );
    expect(barsTargetOpacity(row0), 1);
    expect(barsTargetOpacity(row1), 0);
    expect(subtitleAlpha(row0, '测试歌手 · 正在播放'), closeTo(0.78, 0.001));
    expect(subtitleAlpha(row1, '测试歌手'), closeTo(0.52, 0.001));

    service.emitCurrentIndex(1);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 16));
    await tester.pump(const Duration(milliseconds: 120));

    // 半程：旧当前项在淡出、新当前项在淡入，而不是瞬间切换。
    final row0Mid = subtitleAlpha(row0, '测试歌手');
    final row1Mid = subtitleAlpha(row1, '测试歌手 · 正在播放');
    expect(row0Mid, greaterThan(0.52));
    expect(row0Mid, lessThan(0.78));
    expect(row1Mid, greaterThan(0.52));
    expect(row1Mid, lessThan(0.78));
    expect(barsTargetOpacity(row0), 0);
    expect(barsTargetOpacity(row1), 1);

    await tester.pumpAndSettle();
    expect(subtitleAlpha(row0, '测试歌手'), closeTo(0.52, 0.001));
    expect(subtitleAlpha(row1, '测试歌手 · 正在播放'), closeTo(0.78, 0.001));
    expect(tester.takeException(), isNull);
  });

  testWidgets('横屏详情页：点歌单按钮，播放列表直接替换歌词区（歌词不渲染）', (tester) async {
    tester.view.devicePixelRatio = 1.0;
    tester.view.physicalSize = const Size(900, 500);
    addTearDown(tester.view.reset);

    final audio = _StubDualAudioService();
    addTearDown(audio.dispose);
    final fakeService = _FakePlaylistService(_tracks(3), 0);
    final music = fakeService.currentPlaylist.value.first;
    late StateSetter setHarnessState;
    var showPlaylist = false;

    await tester.pumpWidget(
      ProviderScope(
        overrides: [
          settingsProvider.overrideWith(_StubSettingsNotifier.new),
          dualAudioServiceProvider.overrideWithValue(audio),
          playlistServiceProvider.overrideWithValue(fakeService),
          connectedPeersProvider.overrideWithValue(const []),
        ],
        child: MaterialApp(
          theme: ThemeRegistry.defaultTheme.light(),
          home: StatefulBuilder(
            builder: (context, setState) {
              setHarnessState = setState;
              return LandscapeDetailPage(
                music: music,
                duration: const Duration(minutes: 3),
                isPlaying: false,
                isFavorite: false,
                lyricSources: const [],
                selectedLyricId: null,
                lyricController: null,
                isLoadingLyrics: false,
                dominantColor: Colors.blueGrey,
                playModeIcon: Icons.repeat_rounded,
                onToggleFavorite: () {},
                onShare: () {},
                onTogglePlay: () {},
                onPlaylist: () =>
                    setHarnessState(() => showPlaylist = !showPlaylist),
                showPlaylist: showPlaylist,
                onClosePlaylist: () =>
                    setHarnessState(() => showPlaylist = false),
                onLoadLyric: (_) {},
                onSeek: (_) {},
                onTogglePlayMode: () {},
              );
            },
          ),
        ),
      ),
    );
    // 等左栏入场动画与延时的 200ms 启动计时器落地。
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 700));

    expect(find.byType(NowPlayingPlaylistPanel), findsNothing);
    expect(find.byType(LyricSection), findsOneWidget);
    expect(find.text('选择歌词来源后显示歌词'), findsOneWidget);

    final queueButton = find.byIcon(Icons.queue_music);
    expect(queueButton, findsOneWidget);
    // 横屏矮视口下左栏可滚动，先把队列键滚进视口再点。
    await tester.ensureVisible(queueButton);
    await tester.pumpAndSettle();
    await tester.tap(queueButton);
    await tester.pumpAndSettle();

    expect(find.byType(NowPlayingPlaylistPanel), findsOneWidget);
    expect(find.text('当前播放列表'), findsOneWidget);
    expect(
      find.descendant(
        of: find.byType(NowPlayingPlaylistPanel),
        matching: find.text('歌曲 0'),
      ),
      findsOneWidget,
    );
    // 右栏直接替换：歌词组件不构建、不渲染。
    expect(find.byType(LyricSection), findsNothing);
    expect(find.text('选择歌词来源后显示歌词'), findsNothing);
    // 面板不自己画背景 / 毛玻璃，复用页面已有的舞台背景。
    expect(
      find.descendant(
        of: find.byType(NowPlayingPlaylistPanel),
        matching: find.byType(BackdropFilter),
      ),
      findsNothing,
    );

    final panelRect = tester.getRect(find.byType(NowPlayingPlaylistPanel));
    expect(panelRect.left, closeTo(900 * 0.34, 0.01));
    expect(panelRect.right, closeTo(900, 0.01));
    expect(panelRect.top, closeTo(56, 0.01));
    expect(tester.takeException(), isNull);

    // 面板里的关闭键回到歌词区：先进入退场（歌词回到下层），结束才卸载。
    await tester.tap(find.byTooltip('关闭播放列表'));
    await tester.pump();
    expect(find.byType(NowPlayingPlaylistPanel), findsOneWidget);
    expect(find.byType(LyricSection), findsOneWidget);
    await tester.pumpAndSettle();
    expect(find.byType(NowPlayingPlaylistPanel), findsNothing);
    expect(find.byType(LyricSection), findsOneWidget);
    expect(find.text('选择歌词来源后显示歌词'), findsOneWidget);
  });

  testWidgets('竖屏详情页：播放列表替换 AppBar 以下整块内容区（含底部操作条）', (tester) async {
    tester.view.devicePixelRatio = 1.0;
    tester.view.physicalSize = const Size(400, 700);
    addTearDown(tester.view.reset);

    final audio = _StubDualAudioService();
    addTearDown(audio.dispose);
    final fakeService = _FakePlaylistService(_tracks(3), 0);
    final music = fakeService.currentPlaylist.value.first;
    late StateSetter setHarnessState;
    var showPlaylist = true;

    await tester.pumpWidget(
      ProviderScope(
        overrides: [
          settingsProvider.overrideWith(_StubSettingsNotifier.new),
          dualAudioServiceProvider.overrideWithValue(audio),
          playlistServiceProvider.overrideWithValue(fakeService),
        ],
        child: MaterialApp(
          theme: ThemeRegistry.defaultTheme.light(),
          home: StatefulBuilder(
            builder: (context, setState) {
              setHarnessState = setState;
              return PortraitDetailPage(
                music: music,
                duration: const Duration(minutes: 3),
                isPlaying: false,
                isFavorite: false,
                showLyrics: true,
                lyricSources: const [],
                selectedLyricId: null,
                lyricController: null,
                isLoadingLyrics: false,
                dominantColor: Colors.blueGrey,
                playModeIcon: Icons.repeat_rounded,
                onToggleFavorite: () {},
                onShare: () {},
                onTogglePlay: () {},
                onToggleShowLyrics: () {},
                onPlaylist: () =>
                    setHarnessState(() => showPlaylist = !showPlaylist),
                showPlaylist: showPlaylist,
                onClosePlaylist: () =>
                    setHarnessState(() => showPlaylist = false),
                onLoadLyric: (_) {},
                onSeek: (_) {},
                onTogglePlayMode: () {},
              );
            },
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();

    expect(find.byType(NowPlayingPlaylistPanel), findsOneWidget);
    expect(find.byType(AlbumSection), findsNothing);
    expect(find.byType(LyricSection), findsNothing);
    // AppBar 仍在；底部操作条也属于被替换的内容区。
    expect(find.byIcon(Icons.more_horiz), findsOneWidget);
    expect(find.byType(NowPlayingActionBar), findsNothing);
    expect(find.byIcon(Icons.timer_outlined), findsNothing);
    expect(
      find.descendant(
        of: find.byType(NowPlayingPlaylistPanel),
        matching: find.byType(BackdropFilter),
      ),
      findsNothing,
    );
    final panelRect = tester.getRect(find.byType(NowPlayingPlaylistPanel));
    expect(panelRect.left, closeTo(0, 0.01));
    expect(panelRect.top, closeTo(kToolbarHeight, 0.01));
    expect(panelRect.right, closeTo(400, 0.01));
    expect(panelRect.bottom, closeTo(700, 0.01));
    // 标题紧跟在 AppBar 下面，不与顶部按钮重叠。
    expect(
      tester.getRect(find.text('当前播放列表')).top,
      greaterThanOrEqualTo(kToolbarHeight),
    );
    expect(tester.takeException(), isNull);

    await tester.tap(find.byTooltip('关闭播放列表'));
    await tester.pump();
    // 关闭先走卷出动画，面板不会当帧消失。
    expect(find.byType(NowPlayingPlaylistPanel), findsOneWidget);
    // 关掉播放列表后专辑区重新挂载：等它 200ms 后触发的入场动画落地。
    await tester.pump(const Duration(milliseconds: 700));
    expect(find.byType(NowPlayingPlaylistPanel), findsNothing);
    expect(find.byType(LyricSection), findsOneWidget);
    expect(find.text('选择歌词来源后显示歌词'), findsOneWidget);
    // 底部操作条随原内容一起回来。
    expect(find.byType(NowPlayingActionBar), findsOneWidget);
    expect(find.byIcon(Icons.timer_outlined), findsOneWidget);
  });

  testWidgets('方屏详情页：播放列表替换 AppBar 以下整块内容区（优先于歌词视图）', (tester) async {
    tester.view.devicePixelRatio = 1.0;
    tester.view.physicalSize = const Size(300, 300);
    addTearDown(tester.view.reset);

    final audio = _StubDualAudioService();
    addTearDown(audio.dispose);
    final fakeService = _FakePlaylistService(_tracks(3), 0);
    final music = fakeService.currentPlaylist.value.first;
    var closed = false;

    await tester.pumpWidget(
      ProviderScope(
        overrides: [
          settingsProvider.overrideWith(_StubSettingsNotifier.new),
          dualAudioServiceProvider.overrideWithValue(audio),
          playlistServiceProvider.overrideWithValue(fakeService),
        ],
        child: MaterialApp(
          theme: ThemeRegistry.defaultTheme.light(),
          home: SquareDetailPage(
            music: music,
            position: Duration.zero,
            duration: const Duration(minutes: 3),
            isPlaying: false,
            isFavorite: false,
            showLyrics: true,
            lyricSources: const [],
            selectedLyricId: null,
            lyricController: null,
            isLoadingLyrics: false,
            dominantColor: Colors.blueGrey,
            playModeIcon: Icons.repeat_rounded,
            onToggleFavorite: () {},
            onShare: () {},
            onTogglePlay: () {},
            onToggleShowLyrics: () {},
            onLoadLyric: (_) {},
            onSeek: (_) {},
            onTogglePlayMode: () {},
            onPlaylist: () {},
            showPlaylist: true,
            onClosePlaylist: () => closed = true,
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();

    expect(find.byType(NowPlayingPlaylistPanel), findsOneWidget);
    expect(find.byType(LyricSection), findsNothing);
    // AppBar 保留，面板透明复用背景；底部播放按钮也属于被替换的内容区。
    expect(find.byIcon(Icons.more_horiz), findsOneWidget);
    expect(find.byIcon(Icons.skip_next_rounded), findsNothing);
    expect(
      find.descendant(
        of: find.byType(NowPlayingPlaylistPanel),
        matching: find.byType(BackdropFilter),
      ),
      findsNothing,
    );
    final panelRect = tester.getRect(find.byType(NowPlayingPlaylistPanel));
    expect(panelRect.left, closeTo(0, 0.01));
    expect(panelRect.top, closeTo(48, 0.01));
    expect(panelRect.right, closeTo(300, 0.01));
    expect(panelRect.bottom, closeTo(300, 0.01));
    // 标题紧跟在 AppBar（48）下面。
    expect(tester.getRect(find.text('当前播放列表')).top, greaterThanOrEqualTo(48));
    expect(tester.takeException(), isNull);

    await tester.tap(find.byTooltip('关闭播放列表'));
    await tester.pump();
    expect(closed, isTrue);
  });

  testWidgets('方屏详情页：在歌词视图上关闭播放列表，先卷出再回到歌词', (tester) async {
    tester.view.devicePixelRatio = 1.0;
    tester.view.physicalSize = const Size(300, 300);
    addTearDown(tester.view.reset);

    final audio = _StubDualAudioService();
    addTearDown(audio.dispose);
    final fakeService = _FakePlaylistService(_tracks(3), 0);
    final music = fakeService.currentPlaylist.value.first;
    var showPlaylist = true;
    late StateSetter setHarnessState;

    await tester.pumpWidget(
      ProviderScope(
        overrides: [
          settingsProvider.overrideWith(_StubSettingsNotifier.new),
          dualAudioServiceProvider.overrideWithValue(audio),
          playlistServiceProvider.overrideWithValue(fakeService),
        ],
        child: MaterialApp(
          theme: ThemeRegistry.defaultTheme.light(),
          home: StatefulBuilder(
            builder: (context, setState) {
              setHarnessState = setState;
              return SquareDetailPage(
                music: music,
                position: Duration.zero,
                duration: const Duration(minutes: 3),
                isPlaying: false,
                isFavorite: false,
                showLyrics: true,
                lyricSources: const [],
                selectedLyricId: null,
                lyricController: null,
                isLoadingLyrics: false,
                dominantColor: Colors.blueGrey,
                playModeIcon: Icons.repeat_rounded,
                onToggleFavorite: () {},
                onShare: () {},
                onTogglePlay: () {},
                onToggleShowLyrics: () {},
                onLoadLyric: (_) {},
                onSeek: (_) {},
                onTogglePlayMode: () {},
                onPlaylist: () {},
                showPlaylist: showPlaylist,
                onClosePlaylist: () =>
                    setHarnessState(() => showPlaylist = false),
              );
            },
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
    expect(find.byType(NowPlayingPlaylistPanel), findsOneWidget);
    expect(find.byType(LyricSection), findsNothing);

    await tester.tap(find.byTooltip('关闭播放列表'));
    await tester.pump();
    // 退场开始：歌词已经回到下层，面板仍在上层完成卷出。
    expect(find.byType(LyricSection), findsOneWidget);
    expect(find.byType(NowPlayingPlaylistPanel), findsOneWidget);

    await tester.pump(const Duration(milliseconds: 16));
    await tester.pump(const Duration(milliseconds: 120));
    expect(find.byType(NowPlayingPlaylistPanel), findsOneWidget);

    await tester.pumpAndSettle();
    expect(find.byType(NowPlayingPlaylistPanel), findsNothing);
    expect(find.byType(LyricSection), findsOneWidget);
    expect(find.text('选择歌词来源后显示歌词'), findsOneWidget);
    // AppBar 保留，面板退场没有换掉整个 Scaffold。
    expect(find.byIcon(Icons.more_horiz), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('NowPlayingPlaylistPanel：进场时队列行按 stagger 依次滚入', (tester) async {
    tester.view.devicePixelRatio = 1.0;
    tester.view.physicalSize = const Size(400, 700);
    addTearDown(tester.view.reset);

    final audio = _StubDualAudioService();
    addTearDown(audio.dispose);
    await _pumpPanel(
      tester,
      width: 400,
      height: 700,
      tracks: _tracks(8),
      currentIndex: 0,
      audio: audio,
      onClose: () {},
      settle: false,
    );

    double rowOpacity(int index) {
      final row = find.byKey(ValueKey('BV1TEST${index}_${1000 + index}-0'));
      return tester
          .widget<Opacity>(
            find.descendant(of: row, matching: find.byType(Opacity)).first,
          )
          .opacity;
    }

    // 进场起点：所有行都还没开始。
    expect(rowOpacity(0), 0);
    expect(rowOpacity(6), 0);

    // 推进到 320ms 进场窗口的约 1/3：前几行已滚入且彼此错开，靠后的行还没动。
    await tester.pump(const Duration(milliseconds: 100));
    final first = rowOpacity(0);
    final second = rowOpacity(1);
    expect(first, greaterThan(0.8));
    expect(second, greaterThan(0));
    expect(second, lessThan(first));
    expect(rowOpacity(6), 0);

    await tester.pumpAndSettle();
    expect(rowOpacity(0), closeTo(1, 0.001));
    expect(rowOpacity(6), closeTo(1, 0.001));
    expect(tester.takeException(), isNull);
  });

  testWidgets('NowPlayingPlaylistSwitcher：进入自上而下展开，退出卷回并恢复原内容', (tester) async {
    tester.view.devicePixelRatio = 1.0;
    tester.view.physicalSize = const Size(400, 700);
    addTearDown(tester.view.reset);

    final audio = _StubDualAudioService();
    addTearDown(audio.dispose);
    var showPlaylist = false;
    late StateSetter setHarnessState;

    await tester.pumpWidget(
      ProviderScope(
        overrides: [
          settingsProvider.overrideWith(_StubSettingsNotifier.new),
          dualAudioServiceProvider.overrideWithValue(audio),
          playlistServiceProvider.overrideWithValue(
            _FakePlaylistService(_tracks(6), 0),
          ),
        ],
        child: MaterialApp(
          theme: ThemeRegistry.defaultTheme.light(),
          home: Scaffold(
            backgroundColor: Colors.black,
            body: StatefulBuilder(
              builder: (context, setState) {
                setHarnessState = setState;
                return NowPlayingPlaylistSwitcher(
                  showPlaylist: showPlaylist,
                  panel: NowPlayingPlaylistPanel(
                    onClose: () => setState(() => showPlaylist = false),
                  ),
                  child: const Center(child: Text('底下的内容')),
                );
              },
            ),
          ),
        ),
      ),
    );
    await tester.pump();
    expect(find.text('底下的内容'), findsOneWidget);
    expect(find.byType(NowPlayingPlaylistPanel), findsNothing);

    const panelSize = Size(400, 700);
    double rollHeight() {
      final clip = tester
          .widgetList<ClipRect>(
            find.descendant(
              of: find.byType(NowPlayingPlaylistSwitcher),
              matching: find.byType(ClipRect),
            ),
          )
          .first;
      return clip.clipper!.getClip(panelSize).height;
    }

    setHarnessState(() => showPlaylist = true);
    await tester.pump();
    expect(find.byType(NowPlayingPlaylistPanel), findsOneWidget);
    // 展开期间原内容不挂载，面板从顶部 0 高度开始展开。
    expect(find.text('底下的内容'), findsNothing);
    expect(rollHeight(), 0);

    await tester.pump(const Duration(milliseconds: 16));
    await tester.pump(const Duration(milliseconds: 100));
    final entering = rollHeight();
    expect(entering, greaterThan(0));
    expect(entering, lessThan(panelSize.height));

    await tester.pumpAndSettle();
    expect(rollHeight(), closeTo(panelSize.height, 0.01));
    expect(find.text('底下的内容'), findsNothing);

    // 关闭：原内容先回来，面板留在上层卷出，退场结束才卸载。
    setHarnessState(() => showPlaylist = false);
    await tester.pump();
    expect(find.text('底下的内容'), findsOneWidget);
    expect(find.byType(NowPlayingPlaylistPanel), findsOneWidget);

    await tester.pump(const Duration(milliseconds: 16));
    await tester.pump(const Duration(milliseconds: 120));
    final exiting = rollHeight();
    expect(exiting, greaterThan(0));
    expect(exiting, lessThan(panelSize.height));

    await tester.pumpAndSettle();
    expect(find.byType(NowPlayingPlaylistPanel), findsNothing);
    expect(find.text('底下的内容'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('NowPlayingPlaylistSwitcher：reduce motion 去位移，只保留短淡入淡出', (
    tester,
  ) async {
    tester.view.devicePixelRatio = 1.0;
    tester.view.physicalSize = const Size(400, 700);
    addTearDown(tester.view.reset);

    final audio = _StubDualAudioService();
    addTearDown(audio.dispose);
    var showPlaylist = false;
    late StateSetter setHarnessState;

    await tester.pumpWidget(
      BmMotionScope(
        reduceMotion: true,
        child: ProviderScope(
          overrides: [
            settingsProvider.overrideWith(_StubSettingsNotifier.new),
            dualAudioServiceProvider.overrideWithValue(audio),
            playlistServiceProvider.overrideWithValue(
              _FakePlaylistService(_tracks(6), 0),
            ),
          ],
          child: MaterialApp(
            theme: ThemeRegistry.defaultTheme.light(),
            home: Scaffold(
              backgroundColor: Colors.black,
              body: StatefulBuilder(
                builder: (context, setState) {
                  setHarnessState = setState;
                  return NowPlayingPlaylistSwitcher(
                    showPlaylist: showPlaylist,
                    panel: NowPlayingPlaylistPanel(
                      onClose: () => setState(() => showPlaylist = false),
                    ),
                    child: const Center(child: Text('底下的内容')),
                  );
                },
              ),
            ),
          ),
        ),
      ),
    );

    setHarnessState(() => showPlaylist = true);
    await tester.pump();
    final panel = find.byType(NowPlayingPlaylistPanel);
    expect(panel, findsOneWidget);
    // 不做卷轴裁切，也不做位移。
    expect(
      find.ancestor(of: panel, matching: find.byType(ClipRect)),
      findsNothing,
    );
    final fadeFinder = find
        .descendant(
          of: find.byType(NowPlayingPlaylistSwitcher),
          matching: find.byType(FadeTransition),
        )
        .first;
    final fade = tester.widget<FadeTransition>(fadeFinder);
    expect(fade.opacity, isA<AnimationController>());
    // 行内 stagger 也关闭：不再包一层进场 Opacity。
    expect(
      find.descendant(of: panel, matching: find.byType(Opacity)),
      findsNothing,
    );

    await tester.pump();
    await tester.pump(const Duration(milliseconds: 60));
    expect(fade.opacity.value, greaterThan(0));
    expect(fade.opacity.value, lessThan(1));

    await tester.pumpAndSettle();
    await tester.pump();
    expect(fade.opacity.value, 1);

    setHarnessState(() => showPlaylist = false);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 16));
    await tester.pump(const Duration(milliseconds: 60));
    expect(fade.opacity.value, lessThan(1));
    await tester.pumpAndSettle();
    expect(find.byType(NowPlayingPlaylistPanel), findsNothing);
    expect(find.text('底下的内容'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('从迷你播放器展开：外壳接管封面时隐藏详情封面并跳过入场延迟', (tester) async {
    tester.view.devicePixelRatio = 1.0;
    tester.view.physicalSize = const Size(400, 700);
    addTearDown(tester.view.reset);

    final audio = _StubDualAudioService();
    addTearDown(audio.dispose);
    final tracks = _tracks(2);
    final service = _FakePlaylistService(tracks, 0);
    final coverAnchor = DetailCoverAnchor();
    var active = true;
    var coverHidden = true;
    late StateSetter setHarnessState;

    await tester.pumpWidget(
      ProviderScope(
        overrides: [
          settingsProvider.overrideWith(_StubSettingsNotifier.new),
          dualAudioServiceProvider.overrideWithValue(audio),
          playlistServiceProvider.overrideWithValue(service),
        ],
        child: MaterialApp(
          theme: ThemeRegistry.defaultTheme.light(),
          home: StatefulBuilder(
            builder: (context, setState) {
              setHarnessState = setState;
              return DetailExpansionScope(
                active: active,
                coverHidden: coverHidden,
                child: PortraitDetailPage(
                  music: tracks.first,
                  duration: const Duration(minutes: 3),
                  isPlaying: false,
                  isFavorite: false,
                  showLyrics: false,
                  lyricSources: const [],
                  selectedLyricId: null,
                  lyricController: null,
                  isLoadingLyrics: false,
                  dominantColor: Colors.blueGrey,
                  playModeIcon: Icons.repeat_rounded,
                  coverAnchor: coverAnchor,
                  onToggleFavorite: () {},
                  onShare: () {},
                  onTogglePlay: () {},
                  onToggleShowLyrics: () {},
                  onPlaylist: () {},
                  onLoadLyric: (_) {},
                  onSeek: (_) {},
                  onTogglePlayMode: () {},
                ),
              );
            },
          ),
        ),
      ),
    );
    await tester.pump();

    final cover = find.byType(AppleMusicCover);
    expect(cover, findsOneWidget);
    expect(
      coverAnchor.currentKey?.currentContext?.findRenderObject(),
      isNotNull,
      reason: '外壳需要能通过锚点测量目标封面位置',
    );
    final hidden = tester.widget<Opacity>(
      find.ancestor(of: cover, matching: find.byType(Opacity)).first,
    );
    expect(hidden.opacity, 0, reason: '外壳形变层接管封面时详情封面应隐藏');
    final fade = tester.widget<FadeTransition>(
      find.ancestor(of: cover, matching: find.byType(FadeTransition)).first,
    );
    expect(fade.opacity.value, 1, reason: '展开过渡中跳过自己的延迟入场，由外壳进度统一驱动');

    active = false;
    coverHidden = false;
    setHarnessState(() {});
    await tester.pump();

    final shown = tester.widget<Opacity>(
      find.ancestor(of: cover, matching: find.byType(Opacity)).first,
    );
    expect(shown.opacity, 1);
    expect(tester.takeException(), isNull);
  });

  testWidgets('横屏详情页：外壳展开过渡接管封面并跳过入场延迟', (tester) async {
    tester.view.devicePixelRatio = 1.0;
    tester.view.physicalSize = const Size(900, 500);
    addTearDown(tester.view.reset);

    final audio = _StubDualAudioService();
    addTearDown(audio.dispose);
    final tracks = _tracks(2);
    final service = _FakePlaylistService(tracks, 0);
    final coverKey = GlobalKey();
    var active = true;
    var coverHidden = true;
    late StateSetter setHarnessState;

    await tester.pumpWidget(
      ProviderScope(
        overrides: [
          settingsProvider.overrideWith(_StubSettingsNotifier.new),
          dualAudioServiceProvider.overrideWithValue(audio),
          playlistServiceProvider.overrideWithValue(service),
          connectedPeersProvider.overrideWithValue(const []),
        ],
        child: MaterialApp(
          theme: ThemeRegistry.defaultTheme.light(),
          home: StatefulBuilder(
            builder: (context, setState) {
              setHarnessState = setState;
              return DetailExpansionScope(
                active: active,
                coverHidden: coverHidden,
                child: LandscapeDetailPage(
                  music: tracks.first,
                  duration: const Duration(minutes: 3),
                  isPlaying: false,
                  isFavorite: false,
                  lyricSources: const [],
                  selectedLyricId: null,
                  lyricController: null,
                  isLoadingLyrics: false,
                  dominantColor: Colors.blueGrey,
                  playModeIcon: Icons.repeat_rounded,
                  coverKey: coverKey,
                  onToggleFavorite: () {},
                  onShare: () {},
                  onTogglePlay: () {},
                  onPlaylist: () {},
                  onLoadLyric: (_) {},
                  onSeek: (_) {},
                  onTogglePlayMode: () {},
                ),
              );
            },
          ),
        ),
      ),
    );
    await tester.pump();

    final cover = find.byType(AppleMusicCover);
    expect(cover, findsOneWidget);
    expect(
      coverKey.currentContext?.findRenderObject(),
      isNotNull,
      reason: '外壳需要能通过封面 key 测量横屏详情页目标封面位置',
    );
    final hidden = tester.widget<Opacity>(
      find.ancestor(of: cover, matching: find.byType(Opacity)).first,
    );
    expect(hidden.opacity, 0, reason: '外壳形变层接管封面时横屏封面应隐藏');
    final fade = tester.widget<FadeTransition>(
      find.ancestor(of: cover, matching: find.byType(FadeTransition)).first,
    );
    expect(fade.opacity.value, 1, reason: '展开过渡中跳过自己的延迟入场，由外壳进度统一驱动');

    active = false;
    coverHidden = false;
    setHarnessState(() {});
    await tester.pump();

    final shown = tester.widget<Opacity>(
      find.ancestor(of: cover, matching: find.byType(Opacity)).first,
    );
    expect(shown.opacity, 1);
    expect(tester.takeException(), isNull);
  });

  testWidgets('切到歌词视图后封面锚点从专辑大封面切到顶部小封面', (tester) async {
    tester.view.devicePixelRatio = 1.0;
    tester.view.physicalSize = const Size(400, 700);
    addTearDown(tester.view.reset);

    final audio = _StubDualAudioService();
    addTearDown(audio.dispose);
    final tracks = _tracks(2);
    final service = _FakePlaylistService(tracks, 0);
    final coverAnchor = DetailCoverAnchor();
    var showLyrics = false;
    var coverHidden = false;
    late StateSetter setHarnessState;

    await tester.pumpWidget(
      ProviderScope(
        overrides: [
          settingsProvider.overrideWith(_StubSettingsNotifier.new),
          dualAudioServiceProvider.overrideWithValue(audio),
          playlistServiceProvider.overrideWithValue(service),
        ],
        child: MaterialApp(
          theme: ThemeRegistry.defaultTheme.light(),
          home: StatefulBuilder(
            builder: (context, setState) {
              setHarnessState = setState;
              return DetailExpansionScope(
                active: false,
                coverHidden: coverHidden,
                child: PortraitDetailPage(
                  music: tracks.first,
                  duration: const Duration(minutes: 3),
                  isPlaying: false,
                  isFavorite: false,
                  showLyrics: showLyrics,
                  lyricSources: const [],
                  selectedLyricId: null,
                  lyricController: null,
                  isLoadingLyrics: false,
                  dominantColor: Colors.blueGrey,
                  playModeIcon: Icons.repeat_rounded,
                  coverAnchor: coverAnchor,
                  onToggleFavorite: () {},
                  onShare: () {},
                  onTogglePlay: () {},
                  onToggleShowLyrics: () {},
                  onPlaylist: () {},
                  onLoadLyric: (_) {},
                  onSeek: (_) {},
                  onTogglePlayMode: () {},
                ),
              );
            },
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();

    Rect anchorRect() {
      final key = coverAnchor.currentKey;
      expect(key, isNotNull);
      return tester.getRect(find.byKey(key!));
    }

    final albumCover = find.byType(AppleMusicCover);
    final heroCover = find.byType(NowPlayingCoverArtwork);
    expect(albumCover, findsOneWidget);
    expect(heroCover, findsOneWidget);

    // 专辑视图：追踪中间的专辑大封面。
    expect(anchorRect(), tester.getRect(albumCover));
    final albumHeight = tester.getRect(albumCover).height;
    expect(albumHeight, greaterThan(200));

    // 切到歌词视图：追踪收到顶部的小封面，而不是已淡出的专辑大封面。
    showLyrics = true;
    setHarnessState(() {});
    await tester.pumpAndSettle();

    final heroRect = tester.getRect(heroCover);
    expect(anchorRect(), heroRect);
    expect(anchorRect().height, lessThan(100));
    expect(anchorRect(), isNot(tester.getRect(albumCover)));

    // 外壳形变层接管封面时，歌词页的小封面也要隐藏。
    coverHidden = true;
    setHarnessState(() {});
    await tester.pump();
    final hidden = tester.widget<Opacity>(
      find.ancestor(of: heroCover, matching: find.byType(Opacity)).first,
    );
    expect(hidden.opacity, 0);
    expect(tester.takeException(), isNull);
  });
}

Future<_FakePlaylistService> _pumpPanel(
  WidgetTester tester, {
  required double width,
  required double height,
  required List<Music> tracks,
  required int? currentIndex,
  required DualAudioService audio,
  required VoidCallback onClose,
  bool reduceMotion = false,
  bool settle = true,
}) async {
  final service = _FakePlaylistService(tracks, currentIndex);
  Widget app = MaterialApp(
    theme: ThemeRegistry.defaultTheme.light(),
    home: Scaffold(
      backgroundColor: Colors.black,
      body: Align(
        alignment: Alignment.topLeft,
        child: SizedBox(
          width: width,
          height: height,
          child: NowPlayingPlaylistPanel(onClose: onClose),
        ),
      ),
    ),
  );
  if (reduceMotion) {
    app = BmMotionScope(reduceMotion: true, child: app);
  }
  await tester.pumpWidget(
    ProviderScope(
      overrides: [
        settingsProvider.overrideWith(_StubSettingsNotifier.new),
        dualAudioServiceProvider.overrideWithValue(audio),
        playlistServiceProvider.overrideWithValue(service),
      ],
      child: app,
    ),
  );
  if (settle) {
    await tester.pumpAndSettle();
  } else {
    // 起跳第一帧：让进场控制器拿到 ticker 起点，测试再自行推进时间。
    await tester.pump();
  }
  return service;
}

ScrollController _listController(WidgetTester tester) {
  return tester
      .widget<ReorderableListView>(find.byType(ReorderableListView))
      .scrollController!;
}

/// 列表把第 [index] 项居中后的目标 offset（行高 56、顶部留白 4）。
double _centeredOffset(
  ScrollController controller,
  int index,
  double rowHeight,
) {
  final position = controller.position;
  return (4 + index * rowHeight - (position.viewportDimension - rowHeight) / 2)
      .clamp(0.0, position.maxScrollExtent)
      .toDouble();
}

List<Music> _tracks(int count) {
  return List<Music>.generate(
    count,
    (i) => Music(
      id: 'BV1TEST$i',
      cid: '${1000 + i}',
      title: '歌曲 $i',
      artist: const Artist(name: '测试歌手'),
      album: '测试专辑',
      coverUrl: '',
      duration: const Duration(minutes: 3),
      audioUrl: '',
    ),
  );
}

class _FakePlaylistService extends PlaylistService {
  _FakePlaylistService(List<Music> tracks, int? index)
    : _tracks = ValueNotifier(List.of(tracks)),
      _index = ValueNotifier(index);

  final ValueNotifier<List<Music>> _tracks;
  final ValueNotifier<int?> _index;

  @override
  ValueListenable<List<Music>> get currentPlaylist => _tracks;

  @override
  ValueListenable<int?> get currentIndex => _index;

  void emitPlaylist(List<Music> tracks) {
    _tracks.value = List.of(tracks);
  }

  void emitCurrentIndex(int? index) {
    _index.value = index;
  }

  @override
  Future<void> initialize() async {}

  @override
  Future<void> dispose() async {}
}

class _StubSettingsNotifier extends SettingsNotifier {
  @override
  SettingsState build() => const SettingsState();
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
