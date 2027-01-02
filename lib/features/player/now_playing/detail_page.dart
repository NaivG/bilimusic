import 'package:flutter/material.dart';
import 'package:flutter_lyric/flutter_lyric.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:bilimusic/features/lyrics/lyric_source.dart';
import 'package:bilimusic/app/app_providers.dart';
import 'package:bilimusic/domain/artist.dart';
import 'package:bilimusic/domain/music.dart' as model;
import 'package:bilimusic/features/player/models/player_state.dart';
import 'package:bilimusic/features/lyrics/lyrics_providers.dart';
import 'package:bilimusic/features/player/playback_providers.dart';
import 'package:bilimusic/features/playlist/playlist_providers.dart';
import 'package:bilimusic/features/roam/roam_providers.dart';
import 'package:bilimusic/features/roam/ui/roam_info_dialog.dart';
import 'package:bilimusic/features/lyrics/lyrics_service.dart';
import 'package:bilimusic/features/player/now_playing/color_extractor.dart';
import 'package:bilimusic/shared/utils/play_mode_icon.dart';
import 'package:bilimusic/shared/utils/responsive.dart';
import 'package:bilimusic/shared/utils/share_helpers.dart';
import 'package:bilimusic/features/player/now_playing/detail_expansion_scope.dart';
import 'package:bilimusic/features/player/now_playing/portrait_detail_page.dart';
import 'package:bilimusic/features/player/now_playing/landscape_detail_page.dart';
import 'package:bilimusic/features/player/now_playing/square_detail_page.dart';

/// 详情页面
/// 根据屏幕方向路由到竖屏或横屏布局
class DetailPage extends ConsumerStatefulWidget {
  /// 当前封面的测量锚点：外壳布局后按它测量目标封面位置，驱动 cover→cover 形变。
  final DetailCoverAnchor? coverAnchor;

  const DetailPage({super.key, this.coverAnchor});

  @override
  ConsumerState<DetailPage> createState() => _DetailPageState();
}

class _DetailPageState extends ConsumerState<DetailPage> {
  late model.Music _music;
  Duration? _duration;
  bool _isFavorite = false;

  // 歌词渲染状态 (来自 LyricsService,本地只做驱动)
  final LyricController _lyricController = LyricController();
  bool _showLyrics = false;

  /// 方屏布局只有一张封面，key 在详情页生命周期内保持稳定。
  final GlobalKey _squareCoverKey = GlobalKey();

  /// 横屏布局的专辑封面锚点（普通歌曲与长音频共用）。
  final GlobalKey _landscapeCoverKey = GlobalKey();

  // 当前播放列表：竖屏 / 方屏替换内容区，横屏替换右栏歌词区。
  bool _showPlaylist = false;

  // 背景颜色
  Color? _dominantColor;

  @override
  void dispose() {
    _lyricController.dispose();
    super.dispose();
  }

  @override
  void initState() {
    super.initState();

    final coordinator = ref.read(playerCoordinatorProvider);
    final currentMusic =
        coordinator.currentMusic ??
        model.Music(
          id: '',
          title: '未知标题',
          artist: const Artist(),
          album: '未知专辑',
          coverUrl: '',
          duration: Duration.zero,
          audioUrl: '',
          pages: [],
        );
    _music = currentMusic;
    _duration = currentMusic.duration;
    _isFavorite = ref
        .read(playlistCommandsProvider.notifier)
        .isFavorite(_music);

    _dominantColor = ColorExtractor.cachedColorOf(_music.coverUrl);
    _loadDominantColor(_music.coverUrl);
    // 播放进度交给 Controller 按帧采样（4.x 的 LyricProgressSource），
    // 组件层不再逐 tick 调 setPosition。
    _lyricController.progressSource = ref.read(lyricProgressSourceProvider);
    _lyricController.loadDocument(_placeholderModel(_music.title));
  }

  static LyricDocument _placeholderModel(String title) {
    return LyricDocument(
      tags: {'ti': title},
      lines: [
        LyricLine(
          start: Duration.zero,
          end: const Duration(seconds: 3),
          text: '暂无本地歌词',
        ),
        LyricLine(
          start: const Duration(seconds: 3),
          end: const Duration(seconds: 6),
          text: '请从歌词来源选择歌词',
        ),
      ],
    );
  }

  /// 取封面主色；切歌后旧的请求结果作废。
  ///
  /// 失败（或没有封面）时把颜色置空，避免下一首继续沿用上一首的背景色。
  void _loadDominantColor(String coverUrl) async {
    final color = await ColorExtractor.extractColorFromUrl(coverUrl);
    if (!mounted || _music.coverUrl != coverUrl) return;
    if (color == _dominantColor) return;
    setState(() => _dominantColor = color);
  }

  void _toggleFavorite() async {
    final commands = ref.read(playlistCommandsProvider.notifier);
    if (commands.isFavorite(_music)) {
      await commands.removeFromFavorites(_music);
    } else {
      await commands.addToFavorites(_music);
    }
    if (!mounted) return;
    setState(() {
      _isFavorite = commands.isFavorite(_music);
    });
  }

  void _togglePlay() {
    final commands = ref.read(playbackCommandsProvider.notifier);
    final ps = ref.read(playerStateProvider);
    if (ps is PlayerPlaying) {
      commands.pause();
    } else if (ps is PlayerPaused || ps is PlayerCompleted) {
      commands.resume();
    }
  }

  void _toggleShowLyrics() {
    setState(() => _showLyrics = !_showLyrics);
  }

  void _openPlaylist() {
    if (_showPlaylist) return;
    setState(() => _showPlaylist = true);
  }

  void _closePlaylist() {
    if (!_showPlaylist) return;
    setState(() => _showPlaylist = false);
  }

  void _togglePlaylist() {
    setState(() => _showPlaylist = !_showPlaylist);
  }

  void _seek(Duration duration) {
    ref.read(playbackCommandsProvider.notifier).seek(duration);
  }

  void _loadLyric(String id) {
    // 切源 —— 由 currentMusicLyricsProvider 监听选择自动重取。
    // 选择绑定到「选中它的那首曲子」：切歌后自动失效，不会漏到下一首。
    final music = ref.read(playerCoordinatorProvider).currentMusic ?? _music;
    ref.read(selectedLyricSourceProvider.notifier).select(music, id);
  }

  /// 根据当前 music + lyrics 状态推导出 (sources, selected, loading)。
  ({List<LyricSource> sources, String? selected, bool loading}) _resolveLyrics(
    AsyncValue<LyricsPayload?> lyricsAsync,
    List<LyricSource> sources,
  ) {
    // 手动来源要按曲目过滤（属于上一首的会被当作没选），载荷自带的 sourceId
    // 是自动选源的结果，作为兜底。
    final selected = ref.watch(currentMusicSelectedLyricSourceProvider);
    return (
      sources: sources,
      selected: selected ?? lyricsAsync.value?.sourceId,
      loading:
          lyricsAsync.isLoading || (sources.isEmpty && lyricsAsync.isLoading),
    );
  }

  @override
  Widget build(BuildContext context) {
    // 监听当前曲目对象本身。
    ref.watch(currentMusicProvider);
    final ps = ref.watch(playerStateProvider);
    final mode = ref.watch(playModeProvider);
    final isRoaming = ref.watch(isRoamingProvider);

    final liveMusic = ref.read(playerCoordinatorProvider).currentMusic;
    if (liveMusic != null) {
      // 用 (bvid, cid) 判断是否切歌。
      final musicChanged = !liveMusic.sameTrackAs(_music);
      // 同一首（含 ensureCid 回填 cid）也同步到最新对象。
      _music = liveMusic;
      if (musicChanged) {
        _duration = liveMusic.duration;
        _isFavorite = ref
            .read(playlistCommandsProvider.notifier)
            .isFavorite(liveMusic);
        // 同一张封面取过色就直接换过去；没取过则先留旧色，等新色出来再过渡。
        final cachedColor = ColorExtractor.cachedColorOf(liveMusic.coverUrl);
        if (cachedColor != null || liveMusic.coverUrl.isEmpty) {
          _dominantColor = cachedColor;
        }
        _lastAppliedModel = null;
        _placeholderTitle = _music.title;
        WidgetsBinding.instance.addPostFrameCallback((_) {
          if (!mounted) return;
          _loadDominantColor(liveMusic.coverUrl);
          _lyricController.loadDocument(_placeholderModel(_music.title));
        });
      }
    }

    final lyricsAsync = ref.watch(currentMusicLyricsProvider);
    final sources = ref.watch(currentMusicLyricSourcesProvider);
    final resolved = _resolveLyrics(lyricsAsync, sources);
    final payload = lyricsAsync.value;

    // 应用最新 payload 到 lyricController。
    // 切歌瞬间 currentMusicLyricsProvider 正在 rebuild，Riverpod 的
    // AsyncValue.value 在 loading 期间返回上一首的旧载荷；且本帧注册的
    // post-frame 回调晚于 musicChanged 的占位词回调，不校验归属就会把
    // 上一首的歌词覆盖掉占位词。
    // 因此：loading 中不应用；payload 必须属于当前曲目（songKey 校验）。
    // 用 liveMusic 而非 _music 取 key：liveMusic 始终是最新队列条目。
    final liveMusicKey = liveMusic == null
        ? null
        : LyricsService.songKeyOf(liveMusic);
    final payloadApplies =
        payload != null &&
        liveMusicKey != null &&
        payload.songKey == liveMusicKey;

    if (!lyricsAsync.isLoading &&
        payloadApplies &&
        payload.document != _lastAppliedModel) {
      _lastAppliedModel = payload.document;
      // 空文档（来源解析不出正文）直接换成占位词：否则 LyricSection 会渲染
      // 一个空的 LyricView，暂停时得等下一次重建才消失。
      final isEmpty = payload.document.lines.isEmpty;
      final document = isEmpty
          ? _placeholderModel(_music.title)
          : payload.document;
      _placeholderTitle = isEmpty ? _music.title : null;
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (!mounted) return;
        _lyricController.loadDocument(document);
      });
    } else if (!lyricsAsync.isLoading &&
        !payloadApplies &&
        _placeholderTitle != _music.title) {
      // 当前曲目确实没有能用的歌词（用户主动选「本地」，或候选来源都取不到）：
      // 换回占位词。不换的话 lyricController 会一直留着上一个模型。
      _lastAppliedModel = null;
      _placeholderTitle = _music.title;
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (!mounted) return;
        _lyricController.loadDocument(_placeholderModel(_music.title));
      });
    }

    final isPlaying = ps is PlayerPlaying;
    final icon = mode.iconFor(isRoaming: isRoaming);

    // 漫游时播放模式固定为顺序播放，按钮改为「漫游设置」快捷入口。
    void togglePlayMode() {
      if (isRoaming) {
        showRoamInfoDialog(context, ref);
        return;
      }
      ref.read(playbackCommandsProvider.notifier).togglePlayMode();
    }

    if (LandscapeBreakpoints.isLandscapeMode(context)) {
      widget.coverAnchor?.currentKey = _landscapeCoverKey;
      return LandscapeDetailPage(
        music: _music,
        duration: _duration,
        isPlaying: isPlaying,
        isFavorite: _isFavorite,
        lyricSources: resolved.sources,
        selectedLyricId: resolved.selected,
        lyricController: _lyricController,
        isLoadingLyrics: resolved.loading,
        dominantColor: _dominantColor,
        playModeIcon: icon,
        coverKey: _landscapeCoverKey,
        onToggleFavorite: _toggleFavorite,
        onShare: () => shareMusic(_music),
        onTogglePlay: _togglePlay,
        onPlaylist: _togglePlaylist,
        showPlaylist: _showPlaylist,
        onClosePlaylist: _closePlaylist,
        onLoadLyric: _loadLyric,
        onSeek: _seek,
        onTogglePlayMode: togglePlayMode,
      );
    }

    final isSquare = SquareBreakpoints.shouldUseSquareLayout(context);

    if (isSquare) {
      // 只有方屏页还需要播放位置（进度条 / 时间文本）。把订阅收在这一支里，
      // 竖屏与横屏不再因为进度每 200ms 整页重建。
      return Consumer(
        builder: (context, ref, _) {
          widget.coverAnchor?.currentKey = _squareCoverKey;
          return SquareDetailPage(
            music: _music,
            position: ref.watch(positionProvider),
            duration: _duration,
            isPlaying: isPlaying,
            isFavorite: _isFavorite,
            showLyrics: _showLyrics,
            lyricSources: resolved.sources,
            selectedLyricId: resolved.selected,
            lyricController: _lyricController,
            isLoadingLyrics: resolved.loading,
            dominantColor: _dominantColor,
            playModeIcon: icon,
            coverKey: _squareCoverKey,
            onToggleFavorite: _toggleFavorite,
            onShare: () => shareMusic(_music),
            onTogglePlay: _togglePlay,
            onToggleShowLyrics: _toggleShowLyrics,
            onLoadLyric: _loadLyric,
            onSeek: _seek,
            onTogglePlayMode: togglePlayMode,
            onPlaylist: _openPlaylist,
            showPlaylist: _showPlaylist,
            onClosePlaylist: _closePlaylist,
          );
        },
      );
    }

    return PortraitDetailPage(
      music: _music,
      duration: _duration,
      isPlaying: isPlaying,
      isFavorite: _isFavorite,
      showLyrics: _showLyrics,
      lyricSources: resolved.sources,
      selectedLyricId: resolved.selected,
      lyricController: _lyricController,
      isLoadingLyrics: resolved.loading,
      dominantColor: _dominantColor,
      playModeIcon: icon,
      coverAnchor: widget.coverAnchor,
      onToggleFavorite: _toggleFavorite,
      onShare: () => shareMusic(_music),
      onTogglePlay: _togglePlay,
      onToggleShowLyrics: _toggleShowLyrics,
      onPlaylist: _openPlaylist,
      showPlaylist: _showPlaylist,
      onClosePlaylist: _closePlaylist,
      onLoadLyric: _loadLyric,
      onSeek: _seek,
      onTogglePlayMode: togglePlayMode,
    );
  }

  LyricDocument? _lastAppliedModel;

  /// 当前屏幕上是不是占位词（值为此占位词所属曲名）。
  ///
  /// 占位词每次调用都新建 LyricDocument，不能像载荷那样靠对象比对去重：
  /// 位置每 tick 都会重建本 widget，没有这个标记就会每帧重载一次占位词。
  String? _placeholderTitle;
}
