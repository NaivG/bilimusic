import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import 'package:bilimusic/app/shells/logic/mini_player_auto_hide.dart';
import 'package:bilimusic/app/shells/shell_page_manager.dart';
import 'package:bilimusic/app/shells/shell_widgets.dart';
import 'package:bilimusic/app/shells/widgets/desktop_window_controls.dart';
import 'package:bilimusic/features/home/home_page.dart';
import 'package:bilimusic/features/player/widgets/mini_player_bar.dart';
import 'package:bilimusic/features/playlist/playlist_providers.dart';
import 'package:bilimusic/features/settings/settings_provider.dart';
import 'package:bilimusic/shared/motion/motion_tokens.dart';
import 'package:bilimusic/shared/ui/chrome/bm_chrome.dart';
import 'package:bilimusic/shared/ui/tokens/bm_tokens.dart';

/// 竖屏模式外壳：铺满的页面内容 + 浮在上面的迷你播放器与浮动 Dock。
class PortraitShell extends ConsumerStatefulWidget {
  final ShellPage currentPage;
  final ShellPageManager pageManager;
  final bool isPcPlatform;
  final VoidCallback onPlayList;

  const PortraitShell({
    super.key,
    required this.currentPage,
    required this.pageManager,
    required this.isPcPlatform,
    required this.onPlayList,
  });

  @override
  ConsumerState<PortraitShell> createState() => _PortraitShellState();
}

class _PortraitShellState extends ConsumerState<PortraitShell> {
  final MiniPlayerAutoHide _autoHide = MiniPlayerAutoHide();
  final ValueNotifier<bool> _miniPlayerHidden = ValueNotifier(false);

  /// 用于判断底层页面是否换了一帧（例如歌单 A → 歌单 B）。
  Key? _basePageKey;

  @override
  void initState() {
    super.initState();
    _basePageKey = widget.pageManager.basePageKey;
  }

  @override
  void didUpdateWidget(covariant PortraitShell oldWidget) {
    super.didUpdateWidget(oldWidget);
    final basePageKey = widget.pageManager.basePageKey;
    if (oldWidget.currentPage != widget.currentPage ||
        _basePageKey != basePageKey) {
      _autoHide.reset();
      _miniPlayerHidden.value = false;
    }
    _basePageKey = basePageKey;
  }

  @override
  void dispose() {
    _miniPlayerHidden.dispose();
    super.dispose();
  }

  bool _isMainTab(ShellPage page) {
    return page == ShellPage.home ||
        page == ShellPage.discover ||
        page == ShellPage.profile ||
        page == ShellPage.settings;
  }

  /// 是否显示底部导航栏
  bool get _showBottomBar => _isMainTab(widget.currentPage);

  /// 页面自己的底部让位高度。
  ///
  /// 页面栈会保留每一帧，因此这里按「该帧自己的页面类型」计算，而不是
  /// 统一用当前页的值。
  double _chromeInsetFor(ShellPage page, bool alwaysShowMiniPlayer) {
    if (_isMainTab(page)) return BmTokens.portraitBottomBudget;
    if (page == ShellPage.detail ||
        page == ShellPage.roamOnboarding ||
        page == ShellPage.login) {
      return 0;
    }
    return alwaysShowMiniPlayer ? BmTokens.miniPlayerOnlyBottomBudget : 0;
  }

  /// 是否显示悬浮迷你播放器。
  bool _showMiniPlayer(bool alwaysShowMiniPlayer) {
    if (widget.currentPage == ShellPage.detail ||
        widget.currentPage == ShellPage.roamOnboarding ||
        widget.currentPage == ShellPage.login) {
      return false;
    }
    return _showBottomBar || alwaysShowMiniPlayer;
  }

  /// 其他页面的迷你播放器随滚动方向收起/展开；顶部导航页保持常驻。
  bool _miniPlayerCanAutoHide(bool alwaysShowMiniPlayer) {
    return alwaysShowMiniPlayer &&
        widget.currentPage != ShellPage.detail &&
        !_showBottomBar;
  }

  Widget _buildPageContent(ShellPageEntry entry) {
    return buildShellPageContent(
      page: entry.page,
      args: entry.args,
      homePage: const HomePage(),
    );
  }

  @override
  Widget build(BuildContext context) {
    ref.watch(currentIndexProvider);
    final alwaysShowMiniPlayer = ref.watch(
      settingsProvider.select((settings) => settings.alwaysShowMiniPlayer),
    );
    final blurEffect = ref.watch(
      settingsProvider.select((settings) => settings.blurEffect),
    );
    return _buildPortraitLayout(context, alwaysShowMiniPlayer, blurEffect);
  }

  Widget _buildPortraitLayout(
    BuildContext context,
    bool alwaysShowMiniPlayer,
    bool blurEffect,
  ) {
    final selectedIndex = widget.pageManager.selectedTabIndex;
    final showMiniPlayer = _showMiniPlayer(alwaysShowMiniPlayer);
    final miniPlayerCanAutoHide = _miniPlayerCanAutoHide(alwaysShowMiniPlayer);
    // 从迷你播放器的定位里扣掉键盘高度，让它保持屏幕上的原位，再由收缩后的 body 底边（键盘上沿）
    // 裁掉，呈现被键盘直接盖住的效果。
    // 你别管路子野不野，你就说有没有解决问题吧.jpg
    final keyboardInset = MediaQuery.viewInsetsOf(context).bottom;
    final safeBottom = MediaQuery.viewPaddingOf(context).bottom;
    // 有 Dock 时 Dock 自己吃 safe area；没有 Dock 时迷你条自己让出底部安全区。
    final dockBottom = BmTokens.dockBottom + safeBottom;
    final miniBottom = _showBottomBar
        ? BmTokens.miniPlayerBottom + safeBottom
        : BmTokens.dockBottom + safeBottom;
    // 页面铺到屏幕底，由浮动 chrome 盖在上面；滚动内容按这段高度留白，
    // 这样内容能从 Dock / 迷你条下面滚过去，最后一项仍能滚到它们上方。
    // 每个页面帧按自己的类型取值，见 [_chromeInsetFor]。

    return Scaffold(
      // 透明让最外层的应用背景从顶部导航栏到页面连续透出。
      backgroundColor: Colors.transparent,
      appBar: widget.isPcPlatform
          ? PreferredSize(
              preferredSize: const Size.fromHeight(40),
              child: DesktopNavBar(
                selectedIndex: selectedIndex,
                onNavTap: (index) => widget.pageManager.goToTab(index),
              ),
            )
          : null,
      body: Stack(
        fit: StackFit.expand,
        children: [
          NotificationListener<ScrollNotification>(
            onNotification: (notification) => _onScrollNotification(
              notification,
              enabled: miniPlayerCanAutoHide,
            ),
            child: shellPageStack(
              pageManager: widget.pageManager,
              buildPage: (entry) => applyShellChromeInset(
                context,
                bottom: _chromeInsetFor(entry.page, alwaysShowMiniPlayer),
                // 让位包在页面内层：过渡期旧页保持自己的底距，两页互不干扰。
                child: _buildPageContent(entry),
              ),
            ),
          ),
          // 详情页独立动画层（与底层切换完全解耦）
          buildShellDetailLayer(currentPage: widget.currentPage),
          // 悬浮迷你播放器（Dock 上方）
          if (showMiniPlayer)
            Positioned(
              left: BmTokens.miniPlayerInset,
              right: BmTokens.miniPlayerInset,
              bottom: miniBottom - keyboardInset,
              child: ValueListenableBuilder<bool>(
                valueListenable: _miniPlayerHidden,
                builder: (context, hidden, _) => _buildMiniPlayer(
                  context,
                  hidden: miniPlayerCanAutoHide && hidden,
                ),
              ),
            ),
          // 浮动 Dock
          if (_showBottomBar)
            Positioned(
              left: BmTokens.dockInset,
              right: BmTokens.dockInset,
              bottom: dockBottom,
              child: BmDock(
                items: _dockItems,
                selectedIndex: selectedIndex,
                onSelected: (index) => widget.pageManager.goToTab(index),
                blur: blurEffect,
              ),
            ),
        ],
      ),
    );
  }

  static const List<BmDockItem> _dockItems = <BmDockItem>[
    BmDockItem(
      icon: Icons.home_outlined,
      activeIcon: Icons.home_rounded,
      label: '首页',
    ),
    BmDockItem(
      icon: Icons.explore_outlined,
      activeIcon: Icons.explore_rounded,
      label: '发现',
    ),
    BmDockItem(
      icon: Icons.person_outline_rounded,
      activeIcon: Icons.person_rounded,
      label: '我的',
    ),
    BmDockItem(
      icon: Icons.settings_outlined,
      activeIcon: Icons.settings_rounded,
      label: '设置',
    ),
  ];

  Widget _buildMiniPlayer(BuildContext context, {required bool hidden}) {
    return ExcludeSemantics(
      excluding: hidden,
      child: IgnorePointer(
        ignoring: hidden,
        child: AnimatedSlide(
          offset: hidden ? const Offset(0, 2) : Offset.zero,
          duration: BmMotion.medium,
          curve: BmMotion.standard,
          child: AnimatedOpacity(
            opacity: hidden ? 0 : 1,
            duration: BmMotion.medium,
            curve: BmMotion.standard,
            child: MiniPlayerBar(
              onExpand: () => widget.pageManager.push(ShellPage.detail),
              onPlayList: widget.onPlayList,
            ),
          ),
        ),
      ),
    );
  }

  bool _onScrollNotification(
    ScrollNotification notification, {
    required bool enabled,
  }) {
    if (!enabled || notification.metrics.axis != Axis.vertical) return false;

    if (notification is ScrollEndNotification) {
      _autoHide.reset();
      return false;
    }
    if (notification is! ScrollUpdateNotification) return false;

    final delta = notification.scrollDelta;
    if (delta == null || delta == 0) return false;

    final shouldHide = _autoHide.update(
      delta,
      atTop: notification.metrics.extentBefore <= 0,
    );
    if (shouldHide != null && shouldHide != _miniPlayerHidden.value) {
      _miniPlayerHidden.value = shouldHide;
    }
    return false;
  }
}
