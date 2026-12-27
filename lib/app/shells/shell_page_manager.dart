import 'package:flutter/material.dart';
import 'package:bilimusic/domain/music.dart';
import 'package:bilimusic/domain/up_profile.dart';
import 'package:bilimusic/shared/motion/bm_page_switcher.dart';

enum ShellPage {
  home,
  discover,
  searchEntry,
  searchResults,
  profile,
  settings,
  offline,
  detail,
  playlist,
  changelog,
  cookie,
  dataManagement,
  dataMigration,
  audioBackend,
  audioDsp,
  audioOutput,
  login,
  favImport,
  following,
  artist,
  roamOnboarding,
  lanSync,
  tasteProfile,
  titleFilterRules,
  about,
  license,
  openSourceLibraries,
  openSourceLicense,
}

/// 页面栈中的一帧：页面 + 该帧自己的导航参数。
///
/// 参数随帧入栈/出栈：push 时携带、pop 后自动恢复上一帧自己的参数。
/// 修复旧实现（全局扁平 args map）中「歌单 B 压在歌单 A 上再返回，
/// 页面内容与侧边栏高亮仍停留在 B」的串参问题；多层搜索结果同理。
class ShellPageEntry {
  final ShellPage page;

  /// 本帧页面自己的参数（playlistId / songs / query 等），不可变。
  final Map<String, dynamic> args;

  /// playlist 页专属的导航代数：[ShellPageManager.goToPlaylist] 每次自增
  /// （含同页重复点击），用于区分不同的 push 实例；返回上一帧时复用
  /// 上一帧自己的代数，歌单 A / B 各自保留独立状态。
  final int navGen;

  /// 非根帧的唯一序号。页面栈按它区分同一页面类型的多次 push
  /// （搜索结果、UP 主、设置子页……），从而让每一帧各自保留 State。
  final int id;

  /// 根 Tab 帧（初始页与 [ShellPageManager.goToTab] 创建）。根帧使用
  /// 页面名做稳定 key：重复点击同一个 tab 不重建；从二级页面点 tab
  /// 回来时，仍留在栈里的根页面也能复用原来的滚动位置与状态。
  final bool isRootTab;

  ShellPageEntry(
    this.page, {
    Map<String, dynamic>? args,
    this.navGen = 0,
    this.id = 0,
    this.isRootTab = false,
  }) : args = args == null ? const {} : Map.unmodifiable(args);

  /// 页面在壳层页面栈中的稳定身份。
  Key get pageKey {
    if (isRootTab) return ValueKey('tab-${page.name}');
    if (page == ShellPage.playlist) return ValueKey('playlist-$navGen');
    return ValueKey('${page.name}-$id');
  }
}

class ShellPageManager extends ChangeNotifier {
  ShellPageManager._();

  static final ShellPageManager instance = ShellPageManager._();

  final List<ShellPageEntry> _stack = [
    ShellPageEntry(ShellPage.home, isRootTab: true),
  ];

  /// 每次 [goToPlaylist] 自增，写入对应帧的 [ShellPageEntry.navGen]。
  int _playlistNavGen = 0;

  /// 非根帧的序号来源，保证同一页面类型的多次 push 各有独立 key。
  int _nextEntryId = 0;

  BmPageTransitionKind _lastTransitionKind = BmPageTransitionKind.tab;
  int _lastTransitionDirection = 1;

  /// 最近一次栈变化的类型，供壳层的 [BmPageStack] 选择过渡几何。
  BmPageTransitionKind get lastTransitionKind => _lastTransitionKind;

  /// 最近一次栈变化的方向：+1 进入更深一层，-1 返回。
  int get lastTransitionDirection => _lastTransitionDirection;

  ShellPage get currentPage => _stack.last.page;
  bool get canPop => _stack.length > 1;

  /// 栈中最后一个非 detail 的帧（含它自己的 args），作为 PortraitShell
  /// 底层主内容的目标。当栈顶是 detail 时，详情页作为独立动画层叠在上面，
  /// 底层继续显示 basePage，这样 detail 的进入/离开不会和底层横滑过渡相互打架。
  ShellPageEntry get baseEntry {
    for (var i = _stack.length - 1; i >= 0; i--) {
      if (_stack[i].page != ShellPage.detail) return _stack[i];
    }
    return _stack.first;
  }

  ShellPage get basePage => baseEntry.page;

  /// 页面栈里所有需要常驻的帧（从底到顶，排除独立渲染的 detail 层）。
  ///
  /// [BmPageStack] 按这张列表把每一帧都留在 Element 树上：被压住的页面
  /// 只是 offstage 冻结，返回时原样恢复 State / 滚动位置，不再重建。
  List<ShellPageEntry> get baseEntries => [
    for (final entry in _stack)
      if (entry.page != ShellPage.detail) entry,
  ];

  /// 底层页面在页面栈容器中使用的 key。
  Key get basePageKey => baseEntry.pageKey;

  /// 侧边栏歌单项的高亮依据：栈顶是 playlist 页时返回其 playlistId
  /// （'favorites' / 'history' / 用户歌单 id 与侧边栏条目一一对应）；
  /// 每日推荐、搜索/主页进来的远程歌单等不在侧边栏中的 id 不匹配任何条目，
  /// 自然不高亮。
  String? get activePlaylistId =>
      currentPage == ShellPage.playlist ? getArgs<String>('playlistId') : null;

  /// 顶层导航（首页/发现/我的/设置）的下标；搜索是压栈的中间态，
  /// 压栈时沿用入口所在分区的下标，避免导航高亮跳到不存在的搜索 Tab。
  int get selectedTabIndex {
    for (var i = _stack.length - 1; i >= 0; i--) {
      final index = _tabIndexFor(_stack[i].page);
      if (index != null) return index;
    }
    return 0;
  }

  static int? _tabIndexFor(ShellPage page) {
    switch (page) {
      case ShellPage.home:
        return 0;
      case ShellPage.discover:
        return 1;
      case ShellPage.profile:
        return 2;
      case ShellPage.settings:
        return 3;
      default:
        return null;
    }
  }

  void push(ShellPage page, {Map<String, dynamic>? args}) {
    _stack.add(ShellPageEntry(page, args: args, id: ++_nextEntryId));
    _record(BmPageTransitionKind.push, 1);
    notifyListeners();
  }

  void pop() {
    if (_stack.length > 1) {
      _stack.removeLast();
      _record(BmPageTransitionKind.pop, -1);
      notifyListeners();
    }
  }

  void popUntil(ShellPage page) {
    var popped = false;
    while (_stack.length > 1 && _stack.last.page != page) {
      _stack.removeLast();
      popped = true;
    }
    if (popped) _record(BmPageTransitionKind.pop, -1);
    notifyListeners();
  }

  void replace(ShellPage page, {Map<String, dynamic>? args}) {
    if (_stack.isNotEmpty) {
      _stack.removeLast();
    }
    _stack.add(ShellPageEntry(page, args: args, id: ++_nextEntryId));
    _record(BmPageTransitionKind.replace, 0);
    notifyListeners();
  }

  /// 切换顶层 tab：tab 是根页面，直接把栈重置为单一页面。
  /// 旧实现用 replace，会在栈中间留下残留页（如 [home, playlist, home]），
  /// 之后按返回键会「复活」被压住的旧页面。
  void goToTab(int index) {
    final page = switch (index) {
      0 => ShellPage.home,
      1 => ShellPage.discover,
      2 => ShellPage.profile,
      3 => ShellPage.settings,
      _ => ShellPage.home,
    };
    final oldIndex = selectedTabIndex;
    _stack
      ..clear()
      ..add(ShellPageEntry(page, isRootTab: true));
    // 同一 tab 重按时根帧 key 不变，页面栈不会播动画、也不会重建；
    // 方向仍记录为 +1，保持「最近动作」可解释。
    _record(BmPageTransitionKind.tab, index >= oldIndex ? 1 : -1);
    notifyListeners();
  }

  void goToPlaylist({
    required String playlistId,
    List<Music>? songs,
    String? playlistName,
  }) {
    _playlistNavGen++;
    _stack.add(
      ShellPageEntry(
        ShellPage.playlist,
        args: {
          'playlistId': playlistId,
          'songs': songs,
          'playlistName': playlistName,
        },
        navGen: _playlistNavGen,
        id: ++_nextEntryId,
      ),
    );
    _record(BmPageTransitionKind.push, 1);
    notifyListeners();
  }

  void goToDetail() {
    push(ShellPage.detail);
  }

  /// 打开歌手页（UP 页）：展示 [up] 的投稿。
  void goToArtist({required UpProfile up}) {
    push(ShellPage.artist, args: {'up': up});
  }

  /// 栈顶帧的参数。渲染 basePage 时不要用它（栈顶可能是 detail 等无参页面），
  /// 应使用 [baseEntry].args。
  T? getArgs<T>(String key) => _stack.last.args[key] as T?;

  void _record(BmPageTransitionKind kind, int direction) {
    _lastTransitionKind = kind;
    _lastTransitionDirection = direction;
  }
}
