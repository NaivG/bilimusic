import 'dart:async';
import 'dart:math';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:bilimusic/domain/music.dart';
import 'package:bilimusic/domain/playlist.dart';
import 'package:bilimusic/app/app_providers.dart';
import 'package:bilimusic/shared/utils/responsive.dart';
import 'package:bilimusic/features/lan_sync/ui/playlist_sync_dialog.dart';
import 'package:bilimusic/features/playlist/ui/portrait_playlist_page.dart';
import 'package:bilimusic/features/playlist/ui/landscape_playlist_page.dart';
import 'package:bilimusic/features/player/playback_providers.dart';
import 'package:bilimusic/features/playlist/playlist_providers.dart';
import 'package:bilimusic/features/playlist/playlist_entries_io.dart';
import 'package:bilimusic/features/offline/ui/offline_batch_download_dialog.dart';
import 'package:bilimusic/features/playlist_sync/playlist_sync_providers.dart';
import 'package:bilimusic/shared/ui/controls/bm_field.dart';
import 'package:bilimusic/shared/ui/menu/bm_menu_row.dart';
import 'package:bilimusic/shared/ui/overlay/bm_dialog.dart';
import 'package:bilimusic/shared/ui/tokens/bm_tokens.dart';

/// 播放列表页面
/// 根据屏幕方向路由到竖屏或横屏布局
class PlaylistPage extends ConsumerStatefulWidget {
  final String? playlistId;
  final List<Music>? songs;
  final String? playlistName;

  const PlaylistPage({
    super.key,
    this.playlistId,
    this.songs,
    this.playlistName,
  });

  @override
  ConsumerState<PlaylistPage> createState() => _PlaylistPageState();
}

class _PlaylistPageState extends ConsumerState<PlaylistPage> {
  // 状态
  List<Music> _songs = [];
  bool _isLoading = true;
  Playlist? _currentPlaylist;

  /// 只装载一次：歌单整份进内存，之后滚动、缩放都不再回库。
  bool _loadStarted = false;

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    if (_loadStarted) return;
    _loadStarted = true;
    _loadData();
  }

  @override
  void didUpdateWidget(covariant PlaylistPage oldWidget) {
    super.didUpdateWidget(oldWidget);
    // 壳层换一个歌单/一组条目复用了同一个 State 时才重新装载。
    final changed =
        oldWidget.playlistId != widget.playlistId ||
        oldWidget.playlistName != widget.playlistName ||
        !identical(oldWidget.songs, widget.songs);
    if (changed) _loadData();
  }

  /// 加载数据：整份歌单一次读进内存，滚动时不再回库。
  Future<void> _loadData() async {
    setState(() => _isLoading = true);

    try {
      final service = ref.read(playlistServiceProvider);
      // 启动期库是异步打开的（`playlistService.initialize()` 刻意不 await），
      // 这里等它就位再读，免得抢在初始化前拿到空歌单。
      await service.initialize();

      final systemDefault = widget.playlistId != null
          ? DefaultPlaylists.getById(widget.playlistId!)
          : null;

      if (widget.songs != null) {
        _songs = List.from(widget.songs!);
        if (systemDefault != null) {
          _currentPlaylist = systemDefault.copyWith(
            songs: _songs,
            songCount: _songs.length,
          );
        } else {
          _currentPlaylist = _createTempPlaylist(
            _songs,
            name: widget.playlistName,
          );
        }
      } else if (widget.playlistId != null) {
        // 从服务加载歌单详情
        final detail = await service.getPlaylistDetail(widget.playlistId!);
        if (detail != null) {
          _currentPlaylist = detail;
          _songs = detail.songs;
        }
      }
    } catch (e) {
      debugPrint('Failed to load playlist data: $e');
    } finally {
      setState(() => _isLoading = false);
    }
  }

  /// 为特殊播放列表创建临时歌单对象
  Playlist _createTempPlaylist(List<Music> songs, {String? name}) {
    // 尝试根据 songs 内容推断歌单类型
    String displayName = name ?? '播放列表';
    PlaylistSource source = PlaylistSource.user;

    final favorites = ref.read(favoritesProvider);
    final history = ref.read(playHistoryProvider);

    if (displayName == '播放列表') {
      if (favorites.isNotEmpty && _isSameList(songs, favorites)) {
        displayName = '我的收藏';
        source = PlaylistSource.system;
      } else if (history.isNotEmpty && _isSameList(songs, history)) {
        displayName = '播放历史';
        source = PlaylistSource.system;
      }
    }

    return Playlist(
      id: 'temp_${DateTime.now().millisecondsSinceEpoch}',
      name: displayName,
      source: source,
      createdAt: DateTime.now(),
      updatedAt: DateTime.now(),
      songs: songs,
    );
  }

  /// 比较两个歌曲列表是否相同（按 (bvid, cid) 判等前几首曲目）
  bool _isSameList(List<Music> a, List<Music> b) {
    if (a.length != b.length) return false;
    if (a.isEmpty) return true;
    // 比较前几个歌曲
    final compareCount = a.length < 5 ? a.length : 5;
    for (int i = 0; i < compareCount; i++) {
      if (!a[i].sameTrackAs(b[i])) return false;
    }
    return true;
  }

  /// 播放全部
  Future<void> _playAll() async {
    if (_songs.isEmpty) return;

    await ref.read(playbackCommandsProvider.notifier).clearPlaylist();
    await ref.read(playlistCommandsProvider.notifier).addAllToPlaylist(_songs);

    if (_songs.isNotEmpty) {
      await ref.read(playbackCommandsProvider.notifier).playMusic(_songs.first);
    }
  }

  /// 随机播放
  Future<void> _shufflePlay() async {
    if (_songs.isEmpty) return;

    final shuffledSongs = List<Music>.from(_songs)..shuffle(Random());

    await ref.read(playbackCommandsProvider.notifier).clearPlaylist();
    await ref
        .read(playlistCommandsProvider.notifier)
        .addAllToPlaylist(shuffledSongs);

    if (shuffledSongs.isNotEmpty) {
      await ref
          .read(playbackCommandsProvider.notifier)
          .playMusic(shuffledSongs.first);
    }
  }

  /// 将当前歌单的全部歌曲去重后追加到播放列表末尾
  Future<void> _addAllToPlaylist() async {
    if (_songs.isEmpty) return;

    final beforeCount = ref.read(currentPlaylistProvider).length;
    await ref.read(playlistCommandsProvider.notifier).addAllToPlaylist(_songs);
    final addedCount = ref.read(currentPlaylistProvider).length - beforeCount;

    if (!mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(
        content: Text(addedCount > 0 ? '已添加 $addedCount 首到播放列表' : '歌曲已在播放列表中'),
        duration: const Duration(seconds: 1),
      ),
    );
  }

  /// 是否可打开私有同步面板：用户歌单与系统歌单（我喜欢 / 最近播放 /
  /// 每日推荐）均可；播放队列与搜索/多 P 临时列表不行。
  bool get _canSyncPlaylist {
    final id = widget.playlistId;
    if (id == null || id == 'queue') return false;
    final service = ref.read(playlistServiceProvider);
    if (service.isSystemPlaylist(id)) return true;
    return service.getPlaylistInfo(id) != null;
  }

  /// 打开当前歌单的同步弹窗（只有「加入同步」开关）；关闭后重新拉取内容。
  Future<void> _openPlaylistSync() async {
    final id = widget.playlistId;
    if (id == null) return;
    final name = _currentPlaylist?.displayName ?? widget.playlistName ?? '歌单';
    await showPlaylistSyncDialog(context, playlistId: id, playlistName: name);
    if (!mounted) return;
    await _reloadFromService();
  }

  /// 其他端强推落盘后静默重载当前页，不显示整页加载态。
  Future<void> _reloadFromService() async {
    final id = widget.playlistId;
    if (id == null) return;
    try {
      final detail = await ref
          .read(playlistServiceProvider)
          .getPlaylistDetail(id);
      if (!mounted || detail == null) return;
      setState(() {
        _currentPlaylist = detail;
        _songs = detail.songs;
      });
    } catch (e) {
      debugPrint('Failed to reload playlist after sync: $e');
    }
  }

  /// 临时曲目列表添加「另存为歌单」落库出口。
  ///
  /// 真正的歌单页面本身已经持久化，不需要再把整张歌单复制一份。
  bool get _canSaveAsPlaylist {
    if (widget.songs == null) return false;
    final playlistId = widget.playlistId;
    if (playlistId == null) return true;
    if (DefaultPlaylists.getById(playlistId) != null) return false;
    return ref.read(playlistServiceProvider).getPlaylistInfo(playlistId) ==
        null;
  }

  /// 把当前列表另存为一个新的本地歌单。
  Future<void> _saveAsPlaylist() async {
    if (!_canSaveAsPlaylist || _songs.isEmpty) {
      _showSnack('当前列表没有可保存的歌曲');
      return;
    }

    final sourceName =
        _currentPlaylist?.displayName ?? widget.playlistName ?? '播放列表';
    final defaultName = '$sourceName 副本';
    final controller = TextEditingController(text: defaultName)
      ..selection = TextSelection(
        baseOffset: 0,
        extentOffset: defaultName.length,
      );

    final name = await showBmDialog<String>(
      context: context,
      builder: (dialogContext) => BmDialog(
        title: '另存为歌单',
        hasFields: true,
        content: BmField(
          controller: controller,
          label: '歌单名称',
          hintText: '请输入歌单名称',
          autofocus: true,
          textInputAction: TextInputAction.done,
          onSubmitted: (value) {
            final trimmed = value.trim();
            if (trimmed.isNotEmpty) {
              Navigator.of(dialogContext).pop(trimmed);
            }
          },
        ),
        actions: [
          BmDialogAction(
            label: '取消',
            onPressed: () => Navigator.of(dialogContext).pop(),
          ),
          BmDialogAction(
            label: '保存',
            onPressed: () {
              final trimmed = controller.text.trim();
              if (trimmed.isNotEmpty) {
                Navigator.of(dialogContext).pop(trimmed);
              }
            },
          ),
        ],
      ),
    );
    controller.dispose();

    if (name == null || !mounted) return;

    try {
      final service = ref.read(playlistServiceProvider);
      final playlist = await service.createPlaylist(name: name);
      await service.addSongsToPlaylist(playlist.id, _songs);
      if (!mounted) return;
      _showSnack('已另存为歌单「$name」');
    } catch (e) {
      _showSnack('另存失败：$e');
    }
  }

  /// 把当前列表插入到一个已有本地歌单（当前列表本身不变）。
  Future<void> _insertPlaylist() async {
    if (_songs.isEmpty) {
      _showSnack('当前列表没有可插入的歌曲');
      return;
    }

    // 当前页已经是一张本地歌单时，插进自己没有意义。
    final targets = ref
        .read(userPlaylistsProvider)
        .where((playlist) => playlist.id != widget.playlistId)
        .toList();
    if (targets.isEmpty) {
      _showSnack('还没有可插入的本地歌单，请先新建一个');
      return;
    }

    final target = await showBmDialog<Playlist>(
      context: context,
      builder: (dialogContext) => BmDialog(
        title: '插入歌单',
        content: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            for (final playlist in targets)
              BmMenuRow(
                title: playlist.name,
                leading: const Icon(Icons.queue_music_rounded),
                shortcut: '${playlist.songCount} 首',
                height: BmTokens.touchScreen,
                onTap: () => Navigator.of(dialogContext).pop(playlist),
              ),
          ],
        ),
        actions: [
          BmDialogAction(
            label: '取消',
            onPressed: () => Navigator.of(dialogContext).pop(),
          ),
        ],
      ),
    );
    if (target == null || !mounted) return;

    try {
      final service = ref.read(playlistServiceProvider);
      final before = (await service.loadPlaylistSongs(target.id)).length;
      await service.addSongsToPlaylist(target.id, _songs);
      final after = (await service.loadPlaylistSongs(target.id)).length;
      if (!mounted) return;

      final added = after - before;
      _showSnack(
        added > 0
            ? '已插入 $added 首到歌单「${target.name}」'
            : '歌曲都已在「${target.name}」中',
      );
    } catch (e) {
      _showSnack('插入失败：$e');
    }
  }

  bool get _canImportEntries => widget.playlistId != 'history';

  /// 整张歌单是否已收藏：全部曲目都在「我喜欢的音乐」里。
  bool _isLiked(Set<String> favoriteKeys) =>
      _songs.isNotEmpty &&
      _songs.every((music) => favoriteKeys.contains(music.key));

  /// 收藏 / 取消收藏整张歌单（逐首切换收藏态）。
  Future<void> _toggleLike() async {
    if (_songs.isEmpty) return;

    final commands = ref.read(playlistCommandsProvider.notifier);
    final favoriteKeys = ref
        .read(favoritesProvider)
        .map((music) => music.key)
        .toSet();
    final liked = _isLiked(favoriteKeys);
    final count = _songs.length;

    try {
      // 逐首收藏会把每首都提到最前，整张歌单进收藏后顺序会倒过来。
      // 未收藏的那部分一次性批量写入，收藏顺序与歌单顺序一致。
      if (liked) {
        for (final music in _songs) {
          if (favoriteKeys.contains(music.key)) {
            await commands.removeFromFavorites(music);
          }
        }
      } else {
        final missing = _songs
            .where((music) => !favoriteKeys.contains(music.key))
            .toList();
        await ref.read(playlistServiceProvider).addAllToFavorites(missing);
      }
    } catch (e) {
      _showSnack('收藏操作失败：$e');
      return;
    }

    if (!mounted) return;
    // 「我喜欢的音乐」本身就是收藏列表，收藏态变了要同步回页面数据。
    if (widget.playlistId == 'favorites') {
      _syncSongs(List<Music>.from(ref.read(favoritesProvider)));
    }
    _showSnack(liked ? '已取消收藏 $count 首' : '已收藏 $count 首');
  }

  /// 把当前歌单的全部歌曲加入离线缓存（已缓存的自动跳过）。
  ///
  /// 批量下载放到 [OfflineBatchDownloadDialog] 里串行执行，
  /// 这里只负责确认与打开进度对话框。
  Future<void> _offlineCacheAll() async {
    if (_songs.isEmpty) {
      _showSnack('当前歌单没有可缓存的歌曲');
      return;
    }

    final name = _currentPlaylist?.displayName ?? widget.playlistName ?? '播放列表';
    final confirmed = await showBmDialog<bool>(
      context: context,
      builder: (dialogContext) => BmDialog(
        title: '离线缓存',
        message:
            '将把「$name」中的 ${_songs.length} 首歌曲下载到离线缓存，'
            '已缓存的会自动跳过。\n\n是否继续？',
        actions: [
          BmDialogAction(
            label: '取消',
            onPressed: () => Navigator.of(dialogContext).pop(false),
          ),
          BmDialogAction(
            label: '开始缓存',
            onPressed: () => Navigator.of(dialogContext).pop(true),
          ),
        ],
      ),
    );

    if (confirmed != true || !mounted) return;

    await _showBatchCacheDialog(_songs, name);
  }

  /// 把多选中的曲目加入离线缓存（已缓存/音质足够的会自动跳过）。
  Future<void> _offlineCacheSelected(List<Music> songs) async {
    if (songs.isEmpty || !mounted) return;

    final name = _currentPlaylist?.displayName ?? widget.playlistName ?? '播放列表';
    await _showBatchCacheDialog(songs, '$name · 已选 ${songs.length} 首');
  }

  /// 打开批量缓存进度对话框（运行期间不可关闭，可取消剩余曲目）。
  Future<void> _showBatchCacheDialog(List<Music> songs, String label) {
    return showBmDialog<void>(
      context: context,
      barrierDismissible: false,
      builder: (_) => OfflineBatchDownloadDialog(
        songs: List<Music>.unmodifiable(songs),
        playlistName: label,
      ),
    );
  }

  /// 导出当前歌单的条目（只含歌曲，不含歌单元信息）。
  Future<void> _exportEntries() async {
    if (_songs.isEmpty) {
      _showSnack('当前歌单没有可导出的条目');
      return;
    }

    final name = _currentPlaylist?.displayName ?? widget.playlistName ?? '播放列表';
    try {
      final path = await PlaylistEntriesIo.exportToFile(
        songs: _songs,
        playlistName: name,
      );
      if (path == null || !mounted) return;
      _showSnack('已导出 ${_songs.length} 首条目');
    } catch (e) {
      _showSnack('导出失败：$e');
    }
  }

  /// 导入条目并追加到当前歌单，已存在的条目不重复添加。
  Future<void> _importEntries() async {
    if (!_canImportEntries) {
      _showSnack('最近播放不支持导入条目');
      return;
    }

    try {
      final imported = await PlaylistEntriesIo.importFromFile();
      if (imported == null || !mounted) return;

      final added = await _appendImportedEntries(imported);
      if (!mounted) return;
      _showSnack(added > 0 ? '已导入 $added 首条目' : '条目都已在当前歌单中');
    } on PlaylistEntriesFormatException catch (e) {
      _showSnack('无法导入：${e.message}');
    } catch (e) {
      _showSnack('导入失败：$e');
    }
  }

  Future<int> _appendImportedEntries(List<Music> imported) async {
    final service = ref.read(playlistServiceProvider);
    final playlistId = widget.playlistId;

    if (playlistId == 'favorites') {
      // 一次性写入：逐首收藏会把每首都提到最前，导入顺序被翻过来。
      final fresh = <Music>[];
      final seen = <String>{};
      for (final music in imported) {
        if (service.isFavorite(music) || !seen.add(music.key)) continue;
        fresh.add(music);
      }
      await service.addAllToFavorites(fresh);
      _syncSongs(service.favoritesSnapshot);
      return fresh.length;
    }

    if (playlistId == 'recommended') {
      final id = playlistId!;
      final before = (await service.loadPlaylistSongs(id)).length;
      await service.addSongsToPlaylist(id, imported);
      final songs = await service.loadPlaylistSongs(id);
      _syncSongs(songs);
      return songs.length - before;
    }

    if (playlistId != null && service.getPlaylistInfo(playlistId) != null) {
      final before = _songs.length;
      await service.addSongsToPlaylist(playlistId, imported);
      final songs = await service.loadPlaylistSongs(playlistId);
      _syncSongs(songs);
      return songs.length - before;
    }

    if (playlistId == 'queue') {
      final before = ref.read(currentPlaylistProvider).length;
      await ref
          .read(playlistCommandsProvider.notifier)
          .addAllToPlaylist(imported);
      final songs = List<Music>.from(ref.read(currentPlaylistProvider));
      _syncSongs(songs);
      return songs.length - before;
    }

    // 搜索结果等临时页面只有本地条目，直接补进当前列表。
    final existing = _songs.map((music) => music.key).toSet();
    final fresh = imported.where((music) => existing.add(music.key)).toList();
    if (fresh.isNotEmpty) _syncSongs([..._songs, ...fresh]);
    return fresh.length;
  }

  void _syncSongs(List<Music> songs) {
    if (!mounted) return;
    setState(() {
      _songs = songs;
      _currentPlaylist = _currentPlaylist?.copyWith(
        songs: _songs,
        songCount: _songs.length,
      );
    });
  }

  void _showSnack(String message) {
    if (!mounted) return;
    ScaffoldMessenger.of(context)
      ..clearSnackBars()
      ..showSnackBar(
        SnackBar(content: Text(message), duration: const Duration(seconds: 2)),
      );
  }

  /// 播放歌曲
  Future<void> _playSong(Music music) async {
    await ref.read(playlistCommandsProvider.notifier).addToPlaylist(music);
    await ref.read(playbackCommandsProvider.notifier).playMusic(music);
  }

  /// 从歌单移除单首歌曲
  Future<void> _removeSong(Music music) async {
    await _removeSongs([music]);
  }

  /// 批量删除歌曲；返回是否实际删除了内容。
  Future<bool> _removeSongs(List<Music> songs) async {
    final playlistId = widget.playlistId;
    if (playlistId == null || songs.isEmpty) return false;

    final confirm = await showBmDialog<bool>(
      context: context,
      builder: (dialogContext) => BmDialog(
        title: '确认删除',
        message: songs.length == 1
            ? '确定要从歌单中移除"${songs.single.title}"吗？'
            : '确定要从歌单中删除选中的 ${songs.length} 首歌曲吗？',
        destructive: true,
        actions: [
          BmDialogAction(
            label: '取消',
            onPressed: () => Navigator.of(dialogContext).pop(false),
          ),
          BmDialogAction(
            label: '删除',
            onPressed: () => Navigator.of(dialogContext).pop(true),
          ),
        ],
      ),
    );

    if (confirm != true || !mounted) return false;

    try {
      await _applyRemoval(playlistId, songs);
    } catch (e) {
      _showSnack('删除失败：$e');
      return false;
    }
    if (!mounted) return false;

    final removedKeys = songs.map((music) => music.key).toSet();
    _syncSongs(
      _songs.where((music) => !removedKeys.contains(music.key)).toList(),
    );
    _showSnack(
      songs.length == 1
          ? '已从歌单中移除"${songs.single.title}"'
          : '已删除 ${songs.length} 首歌曲',
    );
    return true;
  }

  /// 按歌单类型分派删除：收藏 / 历史 / 播放队列走各自的数据源，
  /// 推荐与用户歌单走 playlist_song 表，其余临时歌单只改本地列表。
  Future<void> _applyRemoval(String playlistId, List<Music> songs) async {
    final service = ref.read(playlistServiceProvider);

    if (playlistId == 'favorites') {
      for (final music in songs) {
        await service.removeFromFavorites(music);
      }
      return;
    }

    if (playlistId == 'history') {
      for (final music in songs) {
        await service.removeFromPlayHistory(music);
      }
      return;
    }

    if (playlistId == 'queue') {
      final commands = ref.read(playbackCommandsProvider.notifier);
      for (final music in songs) {
        await commands.removeFromPlaylist(music);
      }
      return;
    }

    if (playlistId == 'recommended' ||
        service.getPlaylistInfo(playlistId) != null) {
      await service.removeSongsFromPlaylist(playlistId, songs);
    }
  }

  @override
  Widget build(BuildContext context) {
    // 其他端 force push 落盘或本页发起合并后刷新歌单内容。
    ref.listen<int>(playlistSyncRevisionProvider, (previous, next) {
      if (previous == next || _isLoading) return;
      unawaited(_reloadFromService());
    });

    if (_isLoading) {
      return const Scaffold(
        backgroundColor: Colors.transparent,
        body: Center(child: CircularProgressIndicator()),
      );
    }

    // 检测是否为横屏模式
    final isLandscape = LandscapeBreakpoints.isLandscapeMode(context);
    final favoriteKeys = ref
        .watch(favoritesProvider)
        .map((music) => music.key)
        .toSet();
    final liked = _isLiked(favoriteKeys);

    // 横屏模式：使用横屏布局
    if (isLandscape) {
      return LandscapePlaylistPage(
        playlistId: widget.playlistId,
        songs: _songs,
        currentPlaylist: _currentPlaylist,
        isLiked: liked,
        onSongTap: _playSong,
        onRemoveSong: _removeSong,
        onRemoveMany: _removeSongs,
        onCacheMany: _offlineCacheSelected,
        onPlayAll: _playAll,
        onShufflePlay: _shufflePlay,
        onToggleLike: _toggleLike,
        onAddToPlaylist: _addAllToPlaylist,
        onSaveAsPlaylist: _canSaveAsPlaylist ? _saveAsPlaylist : null,
        onInsertPlaylist: _insertPlaylist,
        onExportEntries: _exportEntries,
        onImportEntries: _importEntries,
        onOfflineCacheAll: _offlineCacheAll,
        onLanSync: _canSyncPlaylist ? _openPlaylistSync : null,
        canImportEntries: _canImportEntries,
      );
    }

    // 竖屏模式：使用竖屏布局
    return PortraitPlaylistPage(
      playlistId: widget.playlistId,
      songs: _songs,
      currentPlaylist: _currentPlaylist,
      isLiked: liked,
      onSongTap: _playSong,
      onRemoveSong: _removeSong,
      onRemoveMany: _removeSongs,
      onCacheMany: _offlineCacheSelected,
      onPlayAll: _playAll,
      onShufflePlay: _shufflePlay,
      onToggleLike: _toggleLike,
      onAddToPlaylist: _addAllToPlaylist,
      onSaveAsPlaylist: _canSaveAsPlaylist ? _saveAsPlaylist : null,
      onInsertPlaylist: _insertPlaylist,
      onExportEntries: _exportEntries,
      onImportEntries: _importEntries,
      onOfflineCacheAll: _offlineCacheAll,
      onLanSync: _canSyncPlaylist ? _openPlaylistSync : null,
      canImportEntries: _canImportEntries,
    );
  }
}
