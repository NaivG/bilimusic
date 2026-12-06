import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import 'package:bilimusic/domain/music.dart';
import 'package:bilimusic/domain/up_profile.dart';
import 'package:bilimusic/features/playlist/playlist_providers.dart';
import 'package:bilimusic/features/settings/settings_provider.dart';
import 'package:bilimusic/shared/motion/bm_page_switcher.dart';
import 'package:bilimusic/shared/motion/motion_tokens.dart';
import 'package:bilimusic/shared/utils/animations.dart';
import 'package:bilimusic/shared/widgets/background_blur_widget.dart';
import 'package:bilimusic/app/shells/shell_page_manager.dart';
import 'package:bilimusic/features/discover/ui/discover_page.dart';
import 'package:bilimusic/features/playlist/playlist_page.dart';
import 'package:bilimusic/features/search/ui/search_entry_page.dart';
import 'package:bilimusic/features/search/ui/search_results_overlay.dart';
import 'package:bilimusic/features/profile/profile_page.dart';
import 'package:bilimusic/features/settings/ui/settings_page.dart';
import 'package:bilimusic/features/offline/ui/offline_page.dart';
import 'package:bilimusic/features/player/now_playing/detail_page.dart';
import 'package:bilimusic/features/update/ui/changelog_page.dart';
import 'package:bilimusic/features/auth/ui/cookie_page.dart';
import 'package:bilimusic/features/settings/ui/data_management_page.dart';
import 'package:bilimusic/features/settings/ui/data_migration_page.dart';
import 'package:bilimusic/features/settings/ui/title_filter_rules_page.dart';
import 'package:bilimusic/features/diagnostics/ui/audio_backend_page.dart';
import 'package:bilimusic/features/settings/ui/audio_dsp_page.dart';
import 'package:bilimusic/features/settings/ui/audio_output_page.dart';
import 'package:bilimusic/features/auth/ui/login_page.dart';
import 'package:bilimusic/features/fav_sync/ui/fav_import_page.dart';
import 'package:bilimusic/features/following/ui/following_page.dart';
import 'package:bilimusic/features/artist/ui/artist_page.dart';
import 'package:bilimusic/features/roam/ui/roam_onboarding_page.dart';
import 'package:bilimusic/features/lan_sync/ui/sync_page.dart';
import 'package:bilimusic/features/taste/ui/taste_profile_page.dart';

/// 竖屏与横屏两个壳共享的页面渲染逻辑。
///
/// 两个壳的差异点（home 是包不包 AppBar）通过
/// 参数注入；其余的 ShellPage 走完全相同的渲染管线，
/// 新加页面只需在这里加一行。
///
/// [args] 必须传页面自己那一帧的参数（横竖屏壳均传
/// `pageManager.baseEntry.args`），不要传栈顶帧——栈顶可能是
/// detail 等无参页面，会导致底层页面拿到空参数。
Widget buildShellPageContent({
  required ShellPage page,
  required Map<String, dynamic> args,
  required Widget homePage,
}) {
  switch (page) {
    case ShellPage.home:
      return homePage;
    case ShellPage.discover:
      return const DiscoverPage();
    case ShellPage.searchEntry:
      return const SearchEntryPage();
    case ShellPage.searchResults:
      final query = args['query'] as String? ?? '';
      return SearchResultsOverlay(query: query);
    case ShellPage.profile:
      return const ProfilePage();
    case ShellPage.settings:
      return const SettingsPage();
    case ShellPage.offline:
      return const OfflinePage();
    case ShellPage.detail:
      return const DetailPage();
    case ShellPage.playlist:
      final playlistId = args['playlistId'] as String?;
      final songs = args['songs'] as List<Music>?;
      final playlistName = args['playlistName'] as String?;
      return PlaylistPage(
        playlistId: playlistId,
        songs: songs,
        playlistName: playlistName,
      );
    case ShellPage.changelog:
      return const ChangelogPage();
    case ShellPage.cookie:
      return const CookiePage();
    case ShellPage.dataManagement:
      return const DataManagementPage();
    case ShellPage.dataMigration:
      return const DataMigrationPage();
    case ShellPage.audioBackend:
      return const AudioBackendPage();
    case ShellPage.audioDsp:
      return const AudioDspPage();
    case ShellPage.audioOutput:
      return const AudioOutputPage();
    case ShellPage.favImport:
      return const FavImportPage();
    case ShellPage.following:
      return const FollowingPage();
    case ShellPage.artist:
      final up = args['up'] as UpProfile?;
      // 没带资料就没有可展示的对象（正常入口只有关注页的 goToArtist）
      return up == null ? const SizedBox.shrink() : ArtistPage(up: up);
    case ShellPage.login:
      return LoginPage();
    case ShellPage.roamOnboarding:
      return const RoamOnboardingPage();
    case ShellPage.lanSync:
      return const LanSyncPage();
    case ShellPage.tasteProfile:
      return const TasteProfilePage();
    case ShellPage.titleFilterRules:
      return const TitleFilterRulesPage();
  }
}

/// 横屏壳的页面内容。
///
/// 与 [buildShellPageContent] 走同一张页面映射；横屏壳已经有自己的标题栏，
/// 设置页不再叠一层它自己的 AppBar。竖屏仍用 [buildShellPageContent]。
Widget buildLandscapeShellPageContent({
  required ShellPage page,
  required Map<String, dynamic> args,
  required Widget homePage,
}) {
  if (page == ShellPage.settings) {
    return const SettingsPage();
  }
  return buildShellPageContent(page: page, args: args, homePage: homePage);
}

/// 共享的背景层：fluidBackground 关闭时退化为当前 surface 色块；
/// 开启时显示跟随当前播放曲目封面的模糊层。
///
/// 整层自带重绘边界，满窗模糊与页面内容分开重绘。
Widget buildShellBackground(BuildContext context, WidgetRef ref) {
  if (ref.watch(settingsProvider).fluidBackground == false) {
    return RepaintBoundary(
      child: Container(color: Theme.of(context).colorScheme.surface),
    );
  }
  final currentMusic = ref.watch(currentMusicProvider);
  return RepaintBoundary(
    child: AnimatedSwitcher(
      switchInCurve: Curves.linearToEaseOut,
      switchOutCurve: Curves.easeInToLinear,
      duration: BmMotion.backdrop,
      // coverUrl 在快速切歌时可能重复，防止过渡条目产生重复 key
      transitionBuilder: switcherFadeTransition,
      child: BackgroundBlurWidget(
        key: ValueKey(currentMusic?.coverUrl),
        coverUrl: currentMusic?.coverUrl,
      ),
    ),
  );
}

/// 详情页独立动画层。
///
/// 从外层 AnimatedSwitcher 抽出来作为一个独立层，跟底层常规页面切换完全解耦。
/// 入场：从底部上滑 + 缩放 + 淡入；离场：下滑 + 缩放 + 淡出（镜像入场）。
Widget buildShellDetailLayer({required ShellPage currentPage}) {
  final showDetail = currentPage == ShellPage.detail;
  return AnimatedSwitcher(
    duration: BmMotion.xlarge,
    switchInCurve: Curves.easeOutCubic,
    switchOutCurve: Curves.easeInCubic,
    transitionBuilder: (child, animation) {
      final isOutgoing = animation.status == AnimationStatus.reverse;
      if (isOutgoing) {
        return FadeTransition(
          opacity: animation,
          child: SlideTransition(
            position: Tween<Offset>(
              begin: Offset.zero,
              end: const Offset(0, 1),
            ).animate(animation),
            child: ScaleTransition(
              scale: Tween<double>(begin: 1.0, end: 0.92).animate(animation),
              child: child,
            ),
          ),
        );
      }
      return FadeTransition(
        opacity: animation,
        child: SlideTransition(
          position: Tween<Offset>(
            begin: const Offset(0, 1),
            end: Offset.zero,
          ).animate(animation),
          child: ScaleTransition(
            scale: Tween<double>(begin: 0.92, end: 1.0).animate(animation),
            child: child,
          ),
        ),
      );
    },
    child: KeyedSubtree(
      key: ValueKey(showDetail),
      child: showDetail ? const DetailPage() : const SizedBox.shrink(),
    ),
  );
}

/// 把浮动 chrome（Dock / 迷你播放器）占用的底部高度写进页面子树的
/// `MediaQuery.padding`：内容可以滚到它们下面，最后一项仍停在它们上方。
Widget applyShellChromeInset(
  BuildContext context, {
  required double bottom,
  required Widget child,
}) {
  final mediaQuery = MediaQuery.of(context);
  final double inset;
  if (bottom <= 0) {
    // 不需要让位：沿用父级底距，data 与父级等价，不产生额外的依赖重建。
    inset = mediaQuery.padding.bottom;
  } else if (mediaQuery.viewInsets.bottom > 0) {
    // 键盘弹起时 chrome 被顶到键盘下面，页面不再需要为它让位。
    inset = 0;
  } else {
    inset = bottom + mediaQuery.viewPadding.bottom;
  }
  return MediaQuery(
    data: mediaQuery.copyWith(
      padding: mediaQuery.padding.copyWith(bottom: inset),
    ),
    child: child,
  );
}

/// 共享的页面栈容器：把 [ShellPageManager] 的整个非 detail 栈交给
/// [BmPageStack]。
///
/// 每一帧都保留在自己的 Element 树里：从二级页面返回时，下层页面只是
/// 从 offstage 解冻，不会重建 State / 滚动位置 / 已加载数据。detail 仍由
/// [buildShellDetailLayer] 独立渲染，进出详情页不会触发底层过渡。
Widget shellPageStack({
  required ShellPageManager pageManager,
  required Widget Function(ShellPageEntry entry) buildPage,
}) {
  return BmPageStack(
    pages: <BmPageStackEntry>[
      for (final entry in pageManager.baseEntries)
        BmPageStackEntry(pageKey: entry.pageKey, child: buildPage(entry)),
    ],
    kind: pageManager.lastTransitionKind,
    direction: pageManager.lastTransitionDirection,
  );
}
