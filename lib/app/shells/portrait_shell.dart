import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import 'package:bilimusic/app/shells/logic/detail_expand_gesture.dart';
import 'package:bilimusic/app/shells/logic/mini_player_auto_hide.dart';
import 'package:bilimusic/app/shells/shell_page_manager.dart';
import 'package:bilimusic/app/shells/shell_widgets.dart';
import 'package:bilimusic/app/shells/widgets/desktop_window_controls.dart';
import 'package:bilimusic/features/home/home_page.dart';
import 'package:bilimusic/features/player/now_playing/detail_cover_overlay.dart';
import 'package:bilimusic/features/player/now_playing/detail_expansion_frame.dart';
import 'package:bilimusic/features/player/now_playing/detail_expansion_scope.dart';
import 'package:bilimusic/features/player/now_playing/detail_page.dart';
import 'package:bilimusic/features/player/widgets/mini_player_bar.dart';
import 'package:bilimusic/features/playlist/playlist_providers.dart';
import 'package:bilimusic/features/settings/settings_provider.dart';
import 'package:bilimusic/shared/motion/motion_scope.dart';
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

class _PortraitShellState extends ConsumerState<PortraitShell>
    with TickerProviderStateMixin {
  final MiniPlayerAutoHide _autoHide = MiniPlayerAutoHide();
  final ValueNotifier<bool> _miniPlayerHidden = ValueNotifier(false);

  /// 外壳 root Stack 的坐标系。
  final GlobalKey _stackKey = GlobalKey();
  final GlobalKey _miniCoverKey = GlobalKey();
  final GlobalKey _miniFrameKey = GlobalKey();

  /// 详情页当前激活封面的锚点（专辑大封面 / 歌词顶部小封面）。
  final DetailCoverAnchor _detailCoverAnchor = DetailCoverAnchor();

  /// 详情页展开进度：0 = 迷你播放器，1 = 详情页完全展开。
  ///
  /// 上滑拖动时直接写 value 实时跟手；松手 / 点击时由 [_settleDetail] 收尾。
  late final AnimationController _detailController;

  /// 详情页是否由外壳预览挂载（route 尚未切到 detail，或正在退场）。
  bool _detailPreview = false;

  /// 详情页展开 / 收起过渡是否正在进行（控制入场动画与封面接管）。
  bool _detailTransitioning = false;

  /// 是否正在被手指纵向拖动。
  bool _detailDragging = false;

  DetailExpandGesture _expandGesture = const DetailExpandGesture(extent: 280);

  Rect? _miniCoverRect;
  Rect? _detailCoverRect;
  Rect? _miniFrameRect;
  Rect? _detailFrameRect;

  /// 递增序号：新的手势 / 过渡开始后，旧的异步收尾自动作废。
  int _detailAnimToken = 0;

  /// 用于判断底层页面是否换了一帧（例如歌单 A → 歌单 B）。
  Key? _basePageKey;

  @override
  void initState() {
    super.initState();
    _basePageKey = widget.pageManager.basePageKey;
    _detailController = AnimationController(
      vsync: this,
      duration: BmMotion.hero,
    );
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

    final oldPage = oldWidget.currentPage;
    final newPage = widget.currentPage;
    if (oldPage != ShellPage.detail && newPage == ShellPage.detail) {
      // 外部直接 push 详情。
      if (_detailController.value < 1 || _detailTransitioning) {
        _beginDetailOpenFromRoute();
      }
    } else if (oldPage == ShellPage.detail && newPage != ShellPage.detail) {
      _beginDetailClose();
    }
  }

  @override
  void dispose() {
    _detailController.dispose();
    _miniPlayerHidden.dispose();
    super.dispose();
  }

  bool _isMainTab(ShellPage page) {
    return page == ShellPage.home ||
        page == ShellPage.discover ||
        page == ShellPage.profile ||
        page == ShellPage.settings;
  }

  /// 是否显示底部导航栏（按底层页面判断）。
  bool get _showBottomBar => _isMainTab(widget.pageManager.basePage);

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

  /// 某个页面本身是否显示悬浮迷你播放器（不含详情层叠加时的淡出判断）。
  bool _showMiniPlayerFor(ShellPage page, bool alwaysShowMiniPlayer) {
    if (page == ShellPage.detail ||
        page == ShellPage.roamOnboarding ||
        page == ShellPage.login) {
      return false;
    }
    return _isMainTab(page) || alwaysShowMiniPlayer;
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
    final routeHasDetail = widget.currentPage == ShellPage.detail;
    final basePage = widget.pageManager.basePage;
    final detailSettled =
        routeHasDetail && !_detailTransitioning && !_detailPreview;
    final detailFrameActive =
        _detailTransitioning &&
        _miniFrameRect != null &&
        _detailFrameRect != null;
    final showBottomBar = _isMainTab(basePage) && !detailSettled;
    final showMiniPlayer =
        _showMiniPlayerFor(basePage, alwaysShowMiniPlayer) && !detailSettled;
    final miniPlayerCanAutoHide = _miniPlayerCanAutoHide(alwaysShowMiniPlayer);
    // 从迷你播放器的定位里扣掉键盘高度，让它保持屏幕上的原位，再由收缩后的 body 底边（键盘上沿）
    // 裁掉，呈现被键盘直接盖住的效果。
    // 你别管路子野不野，你就说有没有解决问题吧.jpg
    final keyboardInset = MediaQuery.viewInsetsOf(context).bottom;
    final safeBottom = MediaQuery.viewPaddingOf(context).bottom;
    // 有 Dock 时 Dock 自己吃 safe area；没有 Dock 时迷你条自己让出底部安全区。
    final dockBottom = BmTokens.dockBottom + safeBottom;
    final miniBottom = _isMainTab(basePage)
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
        key: _stackKey,
        fit: StackFit.expand,
        children: [
          KeyedSubtree(
            key: const ValueKey('portrait-pages'),
            child: IgnorePointer(
              ignoring: routeHasDetail || _detailPreview,
              child: NotificationListener<ScrollNotification>(
                onNotification: (notification) => _onScrollNotification(
                  notification,
                  enabled: miniPlayerCanAutoHide,
                ),
                child: shellPageStack(
                  pageManager: widget.pageManager,
                  buildPage: (entry) => applyShellChromeInset(
                    context,
                    bottom: _chromeInsetFor(entry.page, alwaysShowMiniPlayer),
                    // 让位包在页面内层，过渡期旧页保持自己的底距。
                    child: _buildPageContent(entry),
                  ),
                ),
              ),
            ),
          ),
          // 浮动 Dock
          if (showBottomBar)
            Positioned(
              key: const ValueKey('portrait-dock'),
              left: BmTokens.dockInset,
              right: BmTokens.dockInset,
              bottom: dockBottom,
              child: IgnorePointer(
                ignoring: routeHasDetail || _detailPreview,
                child: BmDock(
                  items: _dockItems,
                  selectedIndex: selectedIndex,
                  onSelected: (index) => widget.pageManager.goToTab(index),
                  blur: blurEffect,
                ),
              ),
            ),
          // 迷你播放器卡片整体展开边框：从浮块底板拉伸到详情页全屏。
          if (detailFrameActive)
            DetailExpansionFrame(
              key: const ValueKey('portrait-detail-frame'),
              progress: _detailController,
              from: _miniFrameRect!,
              to: _detailFrameRect!,
              blur: blurEffect,
            ),
          // 详情页独立动画层（与底层切换完全解耦）
          _buildDetailLayer(routeHasDetail, detailFrameActive),
          // 展开时内容随进度淡出，卡片底板由 [DetailExpansionFrame] 接管并一起放大。
          if (showMiniPlayer)
            Positioned(
              key: const ValueKey('portrait-mini-player'),
              left: BmTokens.miniPlayerInset,
              right: BmTokens.miniPlayerInset,
              bottom: miniBottom - keyboardInset,
              child: AnimatedBuilder(
                animation: _detailController,
                child: ValueListenableBuilder<bool>(
                  valueListenable: _miniPlayerHidden,
                  builder: (context, hidden, _) => _buildMiniPlayer(
                    context,
                    hidden: miniPlayerCanAutoHide && hidden,
                    showChromeSurface: !detailFrameActive,
                  ),
                ),
                builder: (context, child) {
                  final opacity = (1 - _detailController.value * 2.2).clamp(
                    0.0,
                    1.0,
                  );
                  return ExcludeSemantics(
                    excluding: opacity < 0.999,
                    child: IgnorePointer(
                      ignoring: opacity < 0.999 && !_detailDragging,
                      child: Opacity(opacity: opacity, child: child),
                    ),
                  );
                },
              ),
            ),
          // cover → cover 形变层：压在详情页与展开边框之上，独立于页面透明度。
          if (_detailTransitioning &&
              _miniCoverRect != null &&
              _detailCoverRect != null)
            DetailCoverOverlay(
              key: const ValueKey('portrait-detail-cover'),
              progress: _detailController,
              from: _miniCoverRect!,
              to: _detailCoverRect!,
            ),
        ],
      ),
    );
  }

  Widget _buildDetailLayer(bool routeHasDetail, bool frameActive) {
    final shouldMount = routeHasDetail || _detailPreview;
    if (!shouldMount) {
      return const SizedBox.shrink(key: ValueKey('portrait-detail-layer-slot'));
    }
    final coverOverlayReady =
        _miniCoverRect != null && _detailCoverRect != null;
    final detailPage = DetailExpansionScope(
      active: _detailTransitioning,
      coverHidden: _detailTransitioning && coverOverlayReady,
      child: DetailPage(
        key: const ValueKey('portrait-detail-page'),
        coverAnchor: _detailCoverAnchor,
      ),
    );
    final settled = routeHasDetail && !_detailTransitioning && !_detailPreview;
    return Positioned.fill(
      key: const ValueKey('portrait-detail-layer-slot'),
      child: AnimatedBuilder(
        animation: _detailController,
        child: detailPage,
        builder: (context, child) {
          final progress = _detailController.value.clamp(0.0, 1.0);
          final rrect = !settled && frameActive
              ? detailExpansionRRect(
                  _miniFrameRect!,
                  _detailFrameRect!,
                  progress,
                )
              : null;
          // 裁剪层始终保留同一棵子树结构。
          return IgnorePointer(
            ignoring: !settled,
            child: ClipRRect(
              clipper: rrect == null
                  ? null
                  : DetailExpansionFrameClipper(rrect),
              borderRadius: BorderRadius.zero,
              clipBehavior: rrect == null ? Clip.none : Clip.antiAlias,
              child: Opacity(opacity: settled ? 1.0 : progress, child: child),
            ),
          );
        },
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

  Widget _buildMiniPlayer(
    BuildContext context, {
    required bool hidden,
    required bool showChromeSurface,
  }) {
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
              coverKey: _miniCoverKey,
              frameKey: _miniFrameKey,
              showChromeSurface: showChromeSurface,
              onExpand: _expandDetailFromTap,
              onExpandDragStart: _onMiniExpandDragStart,
              onExpandDragUpdate: _onMiniExpandDragUpdate,
              onExpandDragEnd: _onMiniExpandDragEnd,
              onExpandDragCancel: _onMiniExpandDragCancel,
              onPlayList: widget.onPlayList,
            ),
          ),
        ),
      ),
    );
  }

  // ---------------------------------------------------------------- 详情展开过渡

  /// 测量 mini / detail 的封面与卡片矩形（相对外壳 Stack）。
  bool _measureCoverRects() {
    final stack = _stackKey.currentContext?.findRenderObject() as RenderBox?;
    if (stack == null || !stack.hasSize) return false;
    final origin = stack.localToGlobal(Offset.zero);

    Rect? rectOf(GlobalKey? key) {
      final box = key?.currentContext?.findRenderObject() as RenderBox?;
      if (box == null || !box.attached || !box.hasSize) return null;
      final topLeft = box.localToGlobal(Offset.zero) - origin;
      return topLeft & box.size;
    }

    final miniRect = rectOf(_miniCoverKey);
    final detailRect = rectOf(_detailCoverAnchor.currentKey);
    final miniFrame = rectOf(_miniFrameKey);
    final detailFrame = Offset.zero & stack.size;
    if (miniRect == _miniCoverRect &&
        detailRect == _detailCoverRect &&
        miniFrame == _miniFrameRect &&
        detailFrame == _detailFrameRect) {
      return false;
    }
    _miniCoverRect = miniRect;
    _detailCoverRect = detailRect;
    _miniFrameRect = miniFrame;
    _detailFrameRect = detailFrame;
    return true;
  }

  void _scheduleMeasureCoverRects({VoidCallback? onReady}) {
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      final changed = _measureCoverRects();
      if (changed) setState(() {});
      onReady?.call();
    });
  }

  void _resetDetailCoverRects() {
    _miniCoverRect = null;
    _detailCoverRect = null;
    _miniFrameRect = null;
    _detailFrameRect = null;
  }

  /// 外部入口 push 详情页时，仍然走 cover→cover 展开过渡。
  void _beginDetailOpenFromRoute() {
    _detailAnimToken++;
    _detailController.stop();
    _detailController.value = 0;
    _detailPreview = false;
    _detailTransitioning = true;
    _detailDragging = false;
    _resetDetailCoverRects();
    _scheduleMeasureCoverRects(
      onReady: () {
        if (!mounted) return;
        if (widget.currentPage != ShellPage.detail) return;
        _settleDetail(true);
      },
    );
  }

  /// 详情页 pop 时反向收起，结束后再卸载详情层。
  void _beginDetailClose() {
    _detailAnimToken++;
    _detailController.stop();
    _detailPreview = true;
    _detailTransitioning = true;
    _detailDragging = false;
    _resetDetailCoverRects();
    _scheduleMeasureCoverRects(
      onReady: () {
        if (!mounted) return;
        if (widget.currentPage == ShellPage.detail) return;
        _settleDetail(false);
      },
    );
  }

  void _expandDetailFromTap() {
    if (widget.currentPage == ShellPage.detail) return;
    if (_detailTransitioning) {
      if (!_detailDragging &&
          _detailController.status == AnimationStatus.reverse) {
        _settleDetail(true);
      }
      return;
    }
    _detailAnimToken++;
    _detailController.stop();
    _detailController.value = 0;
    _detailPreview = true;
    _detailTransitioning = true;
    _detailDragging = false;
    _resetDetailCoverRects();
    setState(() {});
    _scheduleMeasureCoverRects(
      onReady: () {
        if (!mounted) return;
        if (widget.currentPage == ShellPage.detail) return;
        _settleDetail(true);
      },
    );
  }

  void _onMiniExpandDragStart() {
    if (widget.currentPage == ShellPage.detail || _detailTransitioning) return;
    _detailAnimToken++;
    _detailController.stop();
    _detailController.value = 0;
    _detailPreview = true;
    _detailTransitioning = true;
    _detailDragging = true;
    _resetDetailCoverRects();
    _expandGesture = DetailExpandGesture.forHeight(
      MediaQuery.sizeOf(context).height,
    );
    setState(() {});
    _scheduleMeasureCoverRects();
  }

  void _onMiniExpandDragUpdate(double dragY) {
    if (!_detailDragging) return;
    final next = _expandGesture.progressFor(dragY);
    if ((next - _detailController.value).abs() < 0.0001) return;
    _detailController.value = next;
  }

  void _onMiniExpandDragEnd(double velocity, double dragY) {
    if (!_detailDragging) return;
    _detailDragging = false;
    final open = _expandGesture.shouldOpen(
      progress: _detailController.value,
      velocity: velocity,
    );
    _settleDetail(open);
  }

  void _onMiniExpandDragCancel() {
    if (!_detailDragging) return;
    _detailDragging = false;
    _settleDetail(false);
  }

  Future<void> _settleDetail(bool open) async {
    if (!mounted) return;
    final token = ++_detailAnimToken;
    final target = open ? 1.0 : 0.0;
    final distance = (target - _detailController.value).abs();
    if (distance < 0.001) {
      _handleDetailSettled(open, token);
      return;
    }
    final reduceMotion = reduceMotionOf(context);
    final baseMs = open
        ? BmMotion.hero.inMilliseconds
        : BmMotion.xlarge.inMilliseconds;
    final ms = reduceMotion ? 0 : (baseMs * (0.45 + 0.55 * distance)).round();
    if (ms <= 0) {
      _detailController.value = target;
      _handleDetailSettled(open, token);
      return;
    }
    try {
      await _detailController
          .animateTo(
            target,
            duration: Duration(milliseconds: ms),
            curve: open ? BmMotion.detailCurve : BmMotion.exit,
          )
          .orCancel;
    } catch (_) {
      // 被新的手势或反向过渡打断：状态由打断者接管。
      return;
    }
    if (!mounted || token != _detailAnimToken) return;
    _handleDetailSettled(open, token);
  }

  void _handleDetailSettled(bool open, int token) {
    if (!mounted || token != _detailAnimToken) return;
    if (open) {
      if (widget.currentPage != ShellPage.detail) {
        widget.pageManager.push(ShellPage.detail);
      }
      setState(() {
        _detailPreview = false;
        _detailTransitioning = false;
        _detailDragging = false;
        _resetDetailCoverRects();
      });
    } else {
      _detailController.value = 0;
      setState(() {
        _detailPreview = false;
        _detailTransitioning = false;
        _detailDragging = false;
        _resetDetailCoverRects();
      });
    }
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
