import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import 'package:bilimusic/app/shells/landscape/landscape_bottom_control.dart';
import 'package:bilimusic/app/shells/landscape/landscape_content_stage.dart';
import 'package:bilimusic/app/shells/landscape/landscape_library_drawer.dart';
import 'package:bilimusic/app/shells/landscape/landscape_queue_panel.dart';
import 'package:bilimusic/app/shells/landscape/landscape_rail.dart';
import 'package:bilimusic/app/shells/landscape/landscape_title_bar.dart';
import 'package:bilimusic/app/shells/shell_page_manager.dart';
import 'package:bilimusic/app/shells/shell_widgets.dart';
import 'package:bilimusic/features/home/home_content.dart';
import 'package:bilimusic/features/player/now_playing/detail_cover_overlay.dart';
import 'package:bilimusic/features/player/now_playing/detail_expansion_frame.dart';
import 'package:bilimusic/features/player/now_playing/detail_expansion_scope.dart';
import 'package:bilimusic/features/player/now_playing/detail_page.dart';
import 'package:bilimusic/features/search/search_providers.dart';
import 'package:bilimusic/features/search/ui/search_suggest_panel.dart';
import 'package:bilimusic/features/settings/logic/open_source_libraries.dart';
import 'package:bilimusic/features/settings/settings_provider.dart';
import 'package:bilimusic/shared/motion/motion_scope.dart';
import 'package:bilimusic/shared/motion/motion_tokens.dart';
import 'package:bilimusic/shared/ui/menu/bm_menu_surface.dart';
import 'package:bilimusic/shared/ui/tokens/bm_colors.dart';
import 'package:bilimusic/shared/ui/tokens/bm_tokens.dart';
import 'package:bilimusic/shared/utils/responsive.dart';

/// 横屏外壳：76 图标轨 + 58 标题栏 + 内容区 Stack + 90 播放底栏。
///
/// 三块 chrome（轨 / 标题栏 / 底栏）各自是安全区；资料库抽屉只从内容区
/// 左缘滑出，队列面板只从内容区右缘滑出，都不压 chrome。
class LandscapeShell extends ConsumerStatefulWidget {
  final ShellPage currentPage;
  final ShellPageManager pageManager;

  const LandscapeShell({
    super.key,
    required this.currentPage,
    required this.pageManager,
  });

  @override
  ConsumerState<LandscapeShell> createState() => _LandscapeShellState();
}

class _LandscapeShellState extends ConsumerState<LandscapeShell>
    with TickerProviderStateMixin {
  final TextEditingController _searchController = TextEditingController();
  final FocusNode _searchFocusNode = FocusNode();
  bool _searchFocused = false;

  /// 资料库抽屉 / 播放队列面板的本地开关，两者互斥。
  bool _libraryOpen = false;
  bool _queueOpen = false;

  /// 外壳 root Stack 的坐标系。
  final GlobalKey _stackKey = GlobalKey();
  final GlobalKey _miniCoverKey = GlobalKey();
  final GlobalKey _miniFrameKey = GlobalKey();

  /// 详情页当前激活封面的锚点（横屏左侧专辑大封面）。
  final DetailCoverAnchor _detailCoverAnchor = DetailCoverAnchor();

  /// 详情页展开进度：0 = 底栏 info 卡片，1 = 详情页完全展开。
  late final AnimationController _detailController;

  /// 详情页是否由外壳预览挂载。
  bool _detailPreview = false;

  /// 详情页展开 / 收起过渡是否正在进行。
  bool _detailTransitioning = false;

  Rect? _miniCoverRect;
  Rect? _detailCoverRect;
  Rect? _miniFrameRect;
  Rect? _detailFrameRect;

  /// 递增序号：新的手势 / 过渡开始后，旧的异步收尾自动作废。
  int _detailAnimToken = 0;

  static const double _searchPanelMaxWidth = 360;

  /// 同一份回调用于注册 / 反注册 [HardwareKeyboard]。
  late final bool Function(KeyEvent) _keyHandler = _handleKeyEvent;

  @override
  void initState() {
    super.initState();
    _searchFocusNode.addListener(_onSearchFocusChanged);
    HardwareKeyboard.instance.addHandler(_keyHandler);
    _detailController = AnimationController(
      vsync: this,
      duration: BmMotion.hero,
    );
  }

  @override
  void dispose() {
    _detailController.dispose();
    HardwareKeyboard.instance.removeHandler(_keyHandler);
    _searchFocusNode.removeListener(_onSearchFocusChanged);
    _searchFocusNode.dispose();
    _searchController.dispose();
    super.dispose();
  }

  @override
  void didUpdateWidget(covariant LandscapeShell oldWidget) {
    super.didUpdateWidget(oldWidget);
    // 详情页会收起标题栏，输入框随之消失；别把焦点和面板留在看不见的地方。
    if (widget.currentPage == ShellPage.detail &&
        oldWidget.currentPage != ShellPage.detail) {
      _searchFocusNode.unfocus();
      _libraryOpen = false;
      _queueOpen = false;
    }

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

  bool _handleKeyEvent(KeyEvent event) {
    if (event is! KeyDownEvent ||
        event.logicalKey != LogicalKeyboardKey.escape) {
      return false;
    }
    if (!_libraryOpen && !_queueOpen) return false;
    _closeDrawers();
    return true;
  }

  void _onSearchFocusChanged() {
    final focused = _searchFocusNode.hasFocus;
    if (!mounted || focused == _searchFocused) return;
    setState(() => _searchFocused = focused);
    if (focused) {
      ref.read(searchSuggestProvider.notifier).update(_searchController.text);
    }
  }

  void _submitSearch(String raw) {
    final query = raw.trim();
    if (query.isEmpty) return;

    if (_searchController.text != query) {
      _searchController.value = TextEditingValue(
        text: query,
        selection: TextSelection.collapsed(offset: query.length),
      );
    }

    _searchFocusNode.unfocus();
    ref.read(searchSuggestProvider.notifier).remember(query);
    ref.read(searchResultsProvider.notifier).search(query);
    widget.pageManager.push(ShellPage.searchResults, args: {'query': query});
  }

  /// 详情页是否已完全展开并稳定。
  bool get _detailSettled {
    return widget.currentPage == ShellPage.detail &&
        !_detailTransitioning &&
        !_detailPreview;
  }

  /// 是否显示 Shell 的导航 chrome ；详情页全窗显示。
  bool get _showShellChrome {
    return !_detailSettled;
  }

  @override
  Widget build(BuildContext context) {
    final blurEnabled = ref.watch(
      settingsProvider.select((settings) => settings.blurEffect),
    );
    return Scaffold(
      // 透明让最外层的应用背景从标题栏 / 侧边轨 / 内容区连续透出。
      backgroundColor: Colors.transparent,
      body: LayoutBuilder(
        builder: (context, constraints) {
          final railWidth = LandscapeBreakpoints.railWidth(context);
          final titleBarHeight = LandscapeTitleBar.heightOf(context);
          final playbarHeight = BmTokens.playbarHeight;
          final showChrome = _showShellChrome;
          final routeHasDetail = widget.currentPage == ShellPage.detail;
          final detailFrameActive =
              _detailTransitioning &&
              _miniFrameRect != null &&
              _detailFrameRect != null;
          final searchSuggestActive =
              showChrome &&
              _searchFocused &&
              !routeHasDetail &&
              !_detailPreview &&
              !_detailTransitioning;

          return Stack(
            key: _stackKey,
            fit: StackFit.expand,
            children: [
              // 轨 + workspace（标题栏 / 内容 / 底栏占位）。
              //
              // 三块 chrome 的槽位常驻，只切换尺寸与可见性。
              // 底栏本体拆到上层独立叠放，过渡时才能盖在展开中的详情层之上淡出。
              IgnorePointer(
                ignoring:
                    routeHasDetail || _detailPreview || _detailTransitioning,
                child: Row(
                  children: [
                    SizedBox(
                      width: showChrome ? railWidth : 0,
                      child: showChrome
                          ? LandscapeRail(
                              selected: _railSelection,
                              settingsSelected:
                                  widget.pageManager.currentPage ==
                                      ShellPage.settings &&
                                  !_libraryOpen,
                              onSelected: _onRailSelected,
                              onSettings: () {
                                _searchFocusNode.unfocus();
                                widget.pageManager.goToTab(3);
                              },
                              onProfile: () {
                                _searchFocusNode.unfocus();
                                widget.pageManager.goToTab(2);
                              },
                              onSync: _openLanSync,
                            )
                          : null,
                    ),
                    Expanded(
                      child: Column(
                        children: [
                          SizedBox(
                            height: showChrome ? titleBarHeight : 0,
                            child: showChrome ? _buildTitleBar() : null,
                          ),
                          Expanded(child: _buildContentStage()),
                          SizedBox(height: showChrome ? playbarHeight : 0),
                        ],
                      ),
                    ),
                  ],
                ),
              ),
              // 标题栏搜索框驱动的联想面板。槽位常驻，避免聚焦状态改变
              // 下方详情层的下标。
              Positioned.fill(
                child: IgnorePointer(
                  ignoring: !searchSuggestActive,
                  child: searchSuggestActive
                      ? Stack(
                          children: _buildSearchSuggestLayer(
                            constraints.maxHeight,
                            railWidth,
                            titleBarHeight,
                            playbarHeight,
                          ),
                        )
                      : const SizedBox.shrink(),
                ),
              ),
              // 底栏 info 卡片展开边框：从信息卡片矩形拉伸到详情页全屏。
              if (detailFrameActive)
                DetailExpansionFrame(
                  key: const ValueKey('landscape-detail-frame'),
                  progress: _detailController,
                  from: _miniFrameRect!,
                  to: _detailFrameRect!,
                  blur: blurEnabled,
                  fromRadius: BmTokens.r10,
                ),
              // 详情页独立动画层（全窗，与底层切换完全解耦）
              _buildDetailLayer(routeHasDetail, detailFrameActive),
              // 底栏压在详情层之上：过渡时底栏整体淡出，info 卡片作为起点
              // 由展开边框与形变封面接管。
              if (showChrome)
                Positioned(
                  key: const ValueKey('landscape-bottom-control'),
                  left: railWidth,
                  right: 0,
                  bottom: 0,
                  height: playbarHeight,
                  child: AnimatedBuilder(
                    animation: _detailController,
                    child: LandscapeBottomControl(
                      coverKey: _miniCoverKey,
                      frameKey: _miniFrameKey,
                      onExpand: _expandDetailFromTap,
                      onPlayList: _toggleQueue,
                    ),
                    builder: (context, child) {
                      final opacity = (1 - _detailController.value * 2.2).clamp(
                        0.0,
                        1.0,
                      );
                      final inactive =
                          opacity < 0.999 ||
                          routeHasDetail ||
                          _detailPreview ||
                          _detailTransitioning;
                      return ExcludeSemantics(
                        excluding: inactive,
                        child: IgnorePointer(
                          ignoring: inactive,
                          child: Opacity(opacity: opacity, child: child),
                        ),
                      );
                    },
                  ),
                ),
              // cover → cover 形变层：压在详情页、底栏与展开边框之上。
              if (_detailTransitioning &&
                  _miniCoverRect != null &&
                  _detailCoverRect != null)
                DetailCoverOverlay(
                  key: const ValueKey('landscape-detail-cover'),
                  progress: _detailController,
                  from: _miniCoverRect!,
                  to: _detailCoverRect!,
                  fromRadius: BmTokens.r10,
                ),
            ],
          );
        },
      ),
    );
  }

  Widget _buildDetailLayer(bool routeHasDetail, bool frameActive) {
    final shouldMount = routeHasDetail || _detailPreview;
    if (!shouldMount) {
      return const SizedBox.shrink(
        key: ValueKey('landscape-detail-layer-slot'),
      );
    }
    final coverOverlayReady =
        _miniCoverRect != null && _detailCoverRect != null;
    final detailPage = DetailExpansionScope(
      active: _detailTransitioning,
      coverHidden: _detailTransitioning && coverOverlayReady,
      child: DetailPage(
        key: const ValueKey('landscape-detail-page'),
        coverAnchor: _detailCoverAnchor,
      ),
    );
    final settled = routeHasDetail && !_detailTransitioning && !_detailPreview;
    return Positioned.fill(
      key: const ValueKey('landscape-detail-layer-slot'),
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
                  fromRadius: BmTokens.r10,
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

  /// 内容区舞台：页面切换在最底，遮罩 / 资料库抽屉 / 播放队列由
  /// [LandscapeContentStage] 叠放，并裁在内容区之内。
  Widget _buildContentStage() {
    return LandscapeContentStage(
      libraryOpen: _libraryOpen,
      queueOpen: _queueOpen,
      onCloseDrawers: _closeDrawers,
      page: shellPageStack(
        pageManager: widget.pageManager,
        buildPage: (entry) => buildLandscapeShellPageContent(
          page: entry.page,
          args: entry.args,
          homePage: const HomeContent(showAppBar: false, wide: true),
        ),
      ),
      libraryDrawer: LandscapeLibraryDrawer(
        selectedPlaylistId: widget.pageManager.activePlaylistId,
        onClose: _closeDrawers,
        onOpenPlaylist: _openPlaylist,
        onManageSync: _openLanSync,
      ),
      queuePanel: LandscapeQueuePanel(onClose: _closeDrawers),
    );
  }

  /// 标题栏搜索的联想层：内容区一层可点击遮罩 + 面板。
  ///
  /// [titleBarHeight] 是含状态栏 / 刘海的标题栏总高，面板从它下沿展开。
  /// 面板用 [TextFieldTapRegion] 标记为「输入框的一部分」，否则点联想词会被
  /// TextField 的 TapRegion 当成外部点击先失焦，列表在抬手前就消失了。
  List<Widget> _buildSearchSuggestLayer(
    double bodyHeight,
    double railWidth,
    double titleBarHeight,
    double playbarHeight,
  ) {
    final size = MediaQuery.sizeOf(context);
    final panelLeft = railWidth + BmTokens.searchFieldLeft;
    final panelWidth = (size.width - panelLeft - BmTokens.s5)
        .clamp(240.0, _searchPanelMaxWidth)
        .toDouble();
    final panelHeight =
        (bodyHeight - titleBarHeight - playbarHeight - BmTokens.s5)
            .clamp(140.0, 420.0)
            .toDouble();

    return [
      Positioned(
        left: railWidth,
        top: titleBarHeight,
        right: 0,
        bottom: playbarHeight,
        child: GestureDetector(
          behavior: HitTestBehavior.opaque,
          onTap: _searchFocusNode.unfocus,
          child: ColoredBox(color: context.bmColors.stateHover),
        ),
      ),
      Positioned(
        top: titleBarHeight + BmTokens.s2,
        left: panelLeft,
        child: TextFieldTapRegion(
          child: BmMenuSurface(
            maxWidth: panelWidth,
            padding: EdgeInsets.zero,
            child: SizedBox(
              width: panelWidth,
              child: ConstrainedBox(
                constraints: BoxConstraints(maxHeight: panelHeight),
                child: SearchSuggestPanel(onSelected: _submitSearch),
              ),
            ),
          ),
        ),
      ),
    ];
  }

  Widget _buildTitleBar() {
    return LandscapeTitleBar(
      pageTitle: _pageTitle,
      searchController: _searchController,
      searchFocusNode: _searchFocusNode,
      onSearchChanged: (value) {
        ref.read(searchSuggestProvider.notifier).update(value);
      },
      onSearchSubmit: _submitSearch,
      onBack: widget.pageManager.pop,
    );
  }

  /// 图标轨的高亮项。
  LandscapeRailDestination? get _railSelection {
    if (!_showShellChrome) return null;
    if (_libraryOpen) return LandscapeRailDestination.library;
    switch (widget.pageManager.currentPage) {
      case ShellPage.home:
        return LandscapeRailDestination.home;
      case ShellPage.discover:
        return LandscapeRailDestination.discover;
      case ShellPage.offline:
        return LandscapeRailDestination.offline;
      case ShellPage.playlist:
        return switch (widget.pageManager.activePlaylistId) {
          'favorites' => LandscapeRailDestination.favorites,
          'history' => LandscapeRailDestination.recent,
          _ => null,
        };
      default:
        return null;
    }
  }

  void _onRailSelected(LandscapeRailDestination destination) {
    if (destination == LandscapeRailDestination.library) {
      _toggleLibrary();
      return;
    }
    _searchFocusNode.unfocus();
    _closeDrawers();
    switch (destination) {
      case LandscapeRailDestination.home:
        widget.pageManager.goToTab(0);
        break;
      case LandscapeRailDestination.discover:
        widget.pageManager.goToTab(1);
        break;
      case LandscapeRailDestination.recent:
        widget.pageManager.goToPlaylist(
          playlistId: 'history',
          playlistName: '最近播放',
        );
        break;
      case LandscapeRailDestination.offline:
        if (widget.pageManager.currentPage != ShellPage.offline) {
          widget.pageManager.push(ShellPage.offline);
        }
        break;
      case LandscapeRailDestination.favorites:
        widget.pageManager.goToPlaylist(
          playlistId: 'favorites',
          playlistName: '我喜欢的音乐',
        );
        break;
      case LandscapeRailDestination.library:
        break;
    }
  }

  void _openPlaylist(String playlistId, String playlistName) {
    _searchFocusNode.unfocus();
    _closeDrawers();
    widget.pageManager.goToPlaylist(
      playlistId: playlistId,
      playlistName: playlistName,
    );
  }

  void _openLanSync() {
    _searchFocusNode.unfocus();
    _closeDrawers();
    widget.pageManager.push(ShellPage.lanSync);
  }

  void _toggleLibrary() {
    _searchFocusNode.unfocus();
    setState(() {
      _libraryOpen = !_libraryOpen;
      if (_libraryOpen) _queueOpen = false;
    });
  }

  void _toggleQueue() {
    _searchFocusNode.unfocus();
    setState(() {
      _queueOpen = !_queueOpen;
      if (_queueOpen) _libraryOpen = false;
    });
  }

  void _closeDrawers() {
    if (!_libraryOpen && !_queueOpen) return;
    setState(() {
      _libraryOpen = false;
      _queueOpen = false;
    });
  }

  // ---------------------------------------------------------------- 详情展开过渡

  /// 测量底栏 info 卡片 / 详情页封面的矩形（相对外壳 Stack）。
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

  /// 外部入口 push 详情页时，仍然走 info 卡片 → 详情页展开过渡。
  void _beginDetailOpenFromRoute() {
    _detailAnimToken++;
    _detailController.stop();
    _detailController.value = 0;
    _detailPreview = false;
    _detailTransitioning = true;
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
      if (_detailController.status == AnimationStatus.reverse) {
        _settleDetail(true);
      }
      return;
    }
    _searchFocusNode.unfocus();
    _detailAnimToken++;
    _detailController.stop();
    _detailController.value = 0;
    _detailPreview = true;
    _detailTransitioning = true;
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
      // 被新的过渡打断：状态由打断者接管。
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
        _resetDetailCoverRects();
      });
    } else {
      _detailController.value = 0;
      setState(() {
        _detailPreview = false;
        _detailTransitioning = false;
        _resetDetailCoverRects();
      });
    }
  }

  /// 面包屑末段：当前页面名。
  String get _pageTitle {
    final entry = widget.pageManager.baseEntry;
    return switch (entry.page) {
      ShellPage.home => '首页',
      ShellPage.discover => '发现',
      ShellPage.searchEntry => '搜索',
      ShellPage.searchResults => '搜索结果',
      ShellPage.profile => '我的',
      ShellPage.settings => '设置',
      ShellPage.offline => '离线缓存',
      ShellPage.detail => '播放详情',
      ShellPage.playlist => _playlistTitle(entry),
      ShellPage.changelog => '更新日志',
      ShellPage.cookie => 'Cookie 管理',
      ShellPage.dataManagement => '数据管理',
      ShellPage.dataMigration => '数据迁移',
      ShellPage.audioBackend => '音频后端',
      ShellPage.audioDsp => '音频 DSP',
      ShellPage.audioOutput => '音频输出',
      ShellPage.login => '登录',
      ShellPage.favImport => '收藏导入',
      ShellPage.following => '关注',
      ShellPage.artist => 'UP 主',
      ShellPage.roamOnboarding => '漫游',
      ShellPage.lanSync => '局域网同步',
      ShellPage.tasteProfile => '品味画像',
      ShellPage.titleFilterRules => '标题过滤规则',
      ShellPage.about => '关于',
      ShellPage.license => '许可证',
      ShellPage.openSourceLibraries => '开源库',
      ShellPage.openSourceLicense =>
        (entry.args['library'] as OpenSourceLibrary?)?.name ?? '开源许可',
    };
  }

  String _playlistTitle(ShellPageEntry entry) {
    final name = (entry.args['playlistName'] as String?)?.trim();
    if (name != null && name.isNotEmpty) return name;
    return switch (entry.args['playlistId']) {
      'favorites' => '我喜欢的音乐',
      'history' => '最近播放',
      'recommended' => '每日推荐',
      _ => '歌单',
    };
  }
}
