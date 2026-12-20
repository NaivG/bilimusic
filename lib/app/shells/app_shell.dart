import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:bilimusic/features/lyrics/lyrics_providers.dart';
import 'package:bilimusic/features/player/playback_providers.dart';
import 'package:bilimusic/features/settings/app_background_provider.dart';
import 'package:bilimusic/shared/ui/overlay/bm_toast.dart';
import 'package:bilimusic/shared/ui/theme/bm_app_backdrop.dart';
import 'package:bilimusic/shared/utils/responsive.dart';
import 'package:bilimusic/shared/utils/platform_helper.dart';
import 'package:bilimusic/features/playlist/widgets/playlist_sheet.dart';
import 'package:bilimusic/features/player/pip/pip_overlay.dart';
import 'package:bilimusic/features/player/pip/pip_service.dart';
import 'package:bilimusic/app/shells/landscape_shell.dart';
import 'package:bilimusic/app/shells/player_shortcuts.dart';
import 'package:bilimusic/app/shells/portrait_shell.dart';
import 'package:bilimusic/app/shells/shell_page_manager.dart';

/// 应用级背景宿主，铺在整个壳层之外。
class AppBackgroundHost extends ConsumerWidget {
  const AppBackgroundHost({super.key, required this.child});

  final Widget child;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final background = ref.watch(appBackgroundProvider).image;
    return Stack(
      fit: StackFit.expand,
      children: <Widget>[
        BmAppBackdrop(image: background),
        child,
      ],
    );
  }
}

/// 统一入口Shell - 根据屏幕方向路由到对应的Shell
class AppShell extends ConsumerStatefulWidget {
  const AppShell({super.key});

  @override
  ConsumerState<AppShell> createState() => _AppShellState();
}

class _AppShellState extends ConsumerState<AppShell> {
  final ShellPageManager _pageManager = ShellPageManager.instance;
  final PipService _pipService = PipService();
  final bool _isPcPlatform = PlatformHelper.isDesktop;

  @override
  void initState() {
    super.initState();
    _pageManager.addListener(_onPageChanged);
    _pipService.addListener(_onPipChanged);
  }

  @override
  void dispose() {
    _pageManager.removeListener(_onPageChanged);
    _pipService.removeListener(_onPipChanged);
    super.dispose();
  }

  void _onPageChanged() {
    if (mounted) setState(() {});
  }

  void _onPipChanged() {
    if (mounted) setState(() {});
  }

  void _openPlayList() {
    showModalBottomSheet(
      context: context,
      isScrollControlled: true,
      backgroundColor: Colors.transparent,
      builder: (context) => PlaylistSheet(
        onTrackSelect: (index) {
          ref.read(playbackCommandsProvider.notifier).playAtIndex(index);
          Navigator.pop(context);
        },
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    // 桌面歌词同步器无 UI，但需要常驻：在壳层 watch 一次，确保容器不会在
    // 设置页未打开时把它回收。
    ref.watch(desktopLyricsSyncProvider);

    // 试看曲开始播放时提示一次；计数器保证连续两首试看也各提示一次。
    ref.listen<int>(chargePreviewNoticeProvider, (previous, next) {
      if (next == 0) return;
      showBmToast(context, '该视频为充电专属，当前仅可试听片段；充电后可收听完整版');
    });

    // 桌面端 PiP 模式优先渲染
    if (_pipService.isPipMode) {
      return const PlayerShortcuts(child: PipOverlay());
    }

    final useLandscapeLayout = LandscapeBreakpoints.shouldUseLandscapeLayout(
      context,
    );
    // 竖屏搜索中间态是独立页面；转成横屏后改由标题栏驱动联想，退出这一页。
    if (useLandscapeLayout && _pageManager.basePage == ShellPage.searchEntry) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (!mounted) return;
        final stillLandscape = LandscapeBreakpoints.shouldUseLandscapeLayout(
          context,
        );
        if (stillLandscape && _pageManager.basePage == ShellPage.searchEntry) {
          _pageManager.pop();
        }
      });
    }

    return PlayerShortcuts(
      child: PopScope(
        canPop: false,
        onPopInvokedWithResult: (didPop, result) {
          if (!didPop && _pageManager.canPop) {
            _pageManager.pop();
          }
        },
        child: ListenableBuilder(
          listenable: _pageManager,
          builder: (context, child) {
            final currentPage = _pageManager.currentPage;

            // 横屏布局优先判断
            if (useLandscapeLayout) {
              return _buildLandscapeShell(currentPage);
            }

            // 竖屏布局
            return _buildPortraitShell(currentPage);
          },
        ),
      ),
    );
  }

  Widget _buildLandscapeShell(ShellPage currentPage) {
    return LandscapeShell(currentPage: currentPage, pageManager: _pageManager);
  }

  Widget _buildPortraitShell(ShellPage currentPage) {
    return PortraitShell(
      currentPage: currentPage,
      pageManager: _pageManager,
      isPcPlatform: _isPcPlatform,
      onPlayList: _openPlayList,
    );
  }
}
