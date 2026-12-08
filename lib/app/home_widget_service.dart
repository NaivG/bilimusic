import 'dart:async';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter/widgets.dart';
import 'package:home_widget/home_widget.dart';
import 'package:path_provider/path_provider.dart';

import 'package:bilimusic/app/shells/shell_page_manager.dart';
import 'package:bilimusic/core/network/network_config.dart';
import 'package:bilimusic/core/storage/cache_manager.dart';
import 'package:bilimusic/domain/bili_image.dart';
import 'package:bilimusic/domain/music.dart';
import 'package:bilimusic/features/player/logic/player_coordinator.dart';
import 'package:bilimusic/features/player/models/player_state.dart';
import 'package:bilimusic/features/player/now_playing/color_extractor.dart';
import 'package:bilimusic/features/playlist/playlist_service.dart';
import 'package:bilimusic/shared/utils/platform_helper.dart';

/// Android 桌面播放器小组件的数据桥（`home_widget`）。
///
/// 原生侧有四个尺寸的 provider，共用同一份`HomeWidgetPreferences` 数据；
/// 这里只负责**把播放状态写进去**并触发刷新。
///
/// 小组件上的上一首 / 播放暂停 / 下一首由原生通过 audio_service 的
/// `MediaBrowserServiceCompat` 直接控制，不依赖 Flutter 后台回调。
///
/// 数据键名必须与 `android/.../widget/WidgetData.kt` 保持一致。
class HomeWidgetService {
  HomeWidgetService(this._coordinator, this._playlistService);

  static const String coverKey = 'widget_cover';
  static const String coverTrackKey = 'widget_cover_key';

  /// 原生四个 provider 的完整类名（`HomeWidget.updateWidget` 用）。
  static const List<String> _androidProviders = <String>[
    'github.naivg.bilimusic.widget.PlayerWidget2x2',
    'github.naivg.bilimusic.widget.PlayerWidget3x3',
    'github.naivg.bilimusic.widget.PlayerWidget4x4',
    'github.naivg.bilimusic.widget.PlayerWidget4x2',
  ];

  static const int _accentFallback = 0xFFFB7299;
  static const int _coverSize = 1024;
  static const String _coverDirName = 'home_widget';

  final PlayerCoordinator _coordinator;
  final PlaylistService _playlistService;

  bool _initialized = false;
  bool _disposed = false;
  bool _playlistReady = false;

  StreamSubscription<Uri?>? _widgetClickSubscription;

  String? _lastTrackKey;
  String? _coverTrackKey;
  String? _coverPath;
  String? _coverFetchKey;
  int _accent = _accentFallback;
  bool _openNowPlayingPending = false;
  Timer? _openNowPlayingTimer;

  /// 已写入原生 SharedPreferences 的值，避免重复 commit。
  final Map<String, Object?> _savedValues = <String, Object?>{};

  /// 同步请求的世代号：状态变化可能在封面下载期间继续到来，
  /// 用「请求代数 + 单飞循环」合并，保证最后落盘的是最新状态。
  int _syncRequested = 0;
  int _syncCompleted = 0;
  Future<void>? _syncLoop;

  bool get _isAndroid => !kIsWeb && PlatformHelper.isAndroid;

  /// 启动监听并写入首帧数据。仅 Android 生效；其它平台直接返回。
  Future<void> initialize() async {
    if (_initialized || !_isAndroid) return;
    _initialized = true;

    // 冷启动复用上次的封面，避免每次开 App 都重新下载同一张图。
    try {
      _coverTrackKey = await HomeWidget.getWidgetData<String>(coverTrackKey);
      _coverPath = await HomeWidget.getWidgetData<String>(coverKey);
      _accent =
          await HomeWidget.getWidgetData<int>('widget_accent') ??
          _accentFallback;
      // 上次异常退出可能留下半成品 / 旧封面文件，只保留当前引用的那份。
      await _cleanupCovers(keep: _coverPath);
    } catch (error) {
      debugPrint('[HomeWidget] 读取封面缓存失败: $error');
    }
    if (_disposed) return;

    _coordinator.currentIndexNotifier.addListener(_onTrackChanged);
    _coordinator.playlist.addListener(_onPlaylistChanged);
    _coordinator.playerState.addListener(_onPlayerStateChanged);

    _watchWidgetClicks();
    _openNowPlayingIfLaunchedFromWidget();

    // 等播放列表恢复后再写第一笔数据：否则启动瞬间 currentMusic 还是 null，
    // 会把上一次小组件留下的曲目和封面文件误清空。
    try {
      await _playlistService.initialize();
    } catch (error) {
      debugPrint('[HomeWidget] 等待播放列表初始化失败: $error');
    }
    if (_disposed) return;
    _playlistReady = true;
    _tryOpenNowPlaying();
    _requestSync();
  }

  void _watchWidgetClicks() {
    _widgetClickSubscription = HomeWidget.widgetClicked.listen(
      (uri) {
        if (uri != null) _openNowPlaying();
      },
      onError: (Object error) {
        debugPrint('[HomeWidget] 小组件点击事件失败: $error');
      },
    );
  }

  /// 冷启动时由小组件拉起：等首帧后再把播放页推到壳层栈顶。
  void _openNowPlayingIfLaunchedFromWidget() {
    unawaited(() async {
      try {
        final uri = await HomeWidget.initiallyLaunchedFromHomeWidget();
        if (uri != null) _openNowPlaying();
      } catch (error) {
        debugPrint('[HomeWidget] 读取启动 Intent 失败: $error');
      }
    }());
  }

  void _openNowPlaying() {
    _openNowPlayingPending = true;
    _openNowPlayingTimer?.cancel();
    // 冷启动时播放列表还在异步恢复：等它到位再跳，最多等 5 秒。
    _openNowPlayingTimer = Timer(const Duration(seconds: 5), () {
      _openNowPlayingPending = false;
    });
    _tryOpenNowPlaying();
  }

  void _tryOpenNowPlaying() {
    if (!_openNowPlayingPending) return;
    if (_coordinator.currentMusic == null) return;

    _openNowPlayingPending = false;
    _openNowPlayingTimer?.cancel();
    _openNowPlayingTimer = null;

    // 启动早期页面栈可能还没挂载；推迟到当前帧之后，避免在 build 中改栈。
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (_disposed) return;
      final manager = ShellPageManager.instance;
      if (manager.currentPage != ShellPage.detail) {
        manager.push(ShellPage.detail);
      }
    });
  }

  void _onTrackChanged() {
    _tryOpenNowPlaying();
    _requestSync();
  }

  void _onPlaylistChanged() {
    _requestSync();
  }

  void _onPlayerStateChanged() {
    _requestSync();
  }

  void _requestSync() {
    if (!_initialized || _disposed || !_playlistReady) return;
    _syncRequested++;
    if (_syncLoop != null) return;
    // whenComplete 的回调一定异步执行，不会早于 _syncLoop 的赋值；
    // 因此这里用「单飞 Future + 收尾再检查」合并密集的状态变化。
    _syncLoop = _drainSync().whenComplete(() {
      _syncLoop = null;
      if (!_disposed && _syncCompleted < _syncRequested) {
        _requestSync();
      }
    });
  }

  Future<void> _drainSync() async {
    try {
      while (!_disposed && _syncCompleted < _syncRequested) {
        final target = _syncRequested;
        await _syncOnce();
        _syncCompleted = target;
      }
    } catch (error, stack) {
      debugPrint('[HomeWidget] 同步失败: $error\n$stack');
      // 平台异常时不要立即重试，否则会变成热循环；
      // 下一笔播放状态变化会自然触发新的同步。
      _syncCompleted = _syncRequested;
    }
  }

  Future<void> _syncOnce() async {
    final music = _coordinator.currentMusic;
    final trackKey = music?.key;
    final trackChanged = trackKey != _lastTrackKey;
    if (trackChanged) {
      _lastTrackKey = trackKey;
      // 切歌后旧封面立即失效：等新封面下载完再补一次刷新，避免挂错图。
      if (_coverTrackKey != trackKey) {
        _coverTrackKey = null;
        _coverPath = null;
      }
    }

    if (music == null) {
      // 队列被清空 / 还没播过：清掉封面缓存，让原生显示空态。
      _coverTrackKey = null;
      _coverPath = null;
    } else if (_coverPath != null && !File(_coverPath!).existsSync()) {
      // 被系统清理 / 用户清缓存：视为没有封面。
      _coverTrackKey = null;
      _coverPath = null;
    }

    final state = _coordinator.playerState.value;
    final isPlaying = state is PlayerPlaying;
    final isBuffering = state is PlayerBuffering;
    final playlist = _playlistService.currentPlaylist.value;
    final index = _playlistService.currentIndexSync;
    final cachedAccent = music == null
        ? null
        : ColorExtractor.cachedColorOf(music.coverUrl)?.toARGB32();
    final accent = music == null
        ? _accentFallback
        : (cachedAccent ??
              ((trackChanged && _coverTrackKey == null)
                  ? _accentFallback
                  : _accent));
    _accent = accent;

    final hasTrack = music != null;
    // 封面还属于上一首时先不挂旧图：等新封面下载完再补一次刷新。
    final currentCoverPath = hasTrack && _coverTrackKey == music.key
        ? _coverPath
        : null;

    await Future.wait(<Future<void>>[
      _save('widget_has_track', hasTrack),
      _save('widget_title', music?.title ?? ''),
      _save('widget_artist', music?.artist.displayName ?? ''),
      _save('widget_is_playing', isPlaying),
      _save('widget_is_buffering', isBuffering),
      _save(coverKey, currentCoverPath),
      _save(coverTrackKey, hasTrack ? _coverTrackKey : null),
      _save('widget_accent', accent),
      _save('widget_queue_index', index ?? -1),
      _save('widget_queue_length', playlist.length),
    ]);

    await _publishWidgets();

    if (hasTrack &&
        _coverTrackKey != music.key &&
        _coverFetchKey != music.key) {
      // 封面下载不能卡住播放状态同步：暂停 / 切歌可能在下载期间发生。
      _coverFetchKey = music.key;
      unawaited(
        _syncCover(music).whenComplete(() {
          if (_coverFetchKey == music.key) _coverFetchKey = null;
        }),
      );
    }
  }

  Future<void> _syncCover(Music music) async {
    final key = music.key;
    String? path;
    try {
      final file = await imageCacheManager.getSingleFile(
        biliSquareUrl(music.safeCoverUrl, _coverSize),
        headers: NetworkConfig.biliHeaders,
      );
      final bytes = await file.readAsBytes();
      final color = await ColorExtractor.extractColorFromBytes(bytes);
      final target = await _newCoverFile(music);
      path = target.path;
      await target.writeAsBytes(bytes, flush: true);

      // 下载 / 写盘期间用户可能已经切歌 / 退出：旧封面不能覆盖新曲目的状态。
      if (_disposed || _coordinator.currentMusic?.key != key) {
        await _deleteQuietly(target);
        return;
      }

      _coverTrackKey = key;
      _coverPath = path;

      await Future.wait(<Future<void>>[
        _save(coverKey, path),
        _save(coverTrackKey, key),
        if (color != null) _save('widget_accent', color.toARGB32()),
      ]);
      if (color != null) _accent = color.toARGB32();
      await _publishWidgets();
    } catch (error) {
      // 下载失败不阻塞后续同步；记住当前曲目，避免每次同步都重试一张坏图。
      debugPrint('[HomeWidget] 封面同步失败（${music.title}）: $error');
      if (path != null) await _deleteQuietly(File(path));
      if (_disposed || _coordinator.currentMusic?.key != key) return;
      // 让下一笔同步重新落一次“无封面”状态，避免 SharedPreferences 里
      // 还引用刚刚删掉的那份文件。
      _savedValues.remove(coverKey);
      _savedValues.remove(coverTrackKey);
      _coverTrackKey = key;
      _coverPath = null;
    }
  }

  Future<File> _newCoverFile(Music music) async {
    final supportDir = await getApplicationSupportDirectory();
    final coverDir = Directory(
      '${supportDir.path}${Platform.pathSeparator}$_coverDirName',
    );
    await coverDir.create(recursive: true);
    final safeKey = '${music.id}_${music.cid}'.replaceAll(
      RegExp(r'[^A-Za-z0-9_.-]'),
      '_',
    );
    return File(
      '${coverDir.path}${Platform.pathSeparator}'
      'widget_cover_${safeKey.isEmpty ? 'unknown' : safeKey}.img',
    );
  }

  Future<void> _cleanupCovers({String? keep}) async {
    try {
      final supportDir = await getApplicationSupportDirectory();
      final coverDir = Directory(
        '${supportDir.path}${Platform.pathSeparator}$_coverDirName',
      );
      if (!await coverDir.exists()) return;
      await for (final entity in coverDir.list()) {
        if (entity is! File) continue;
        if (keep != null && entity.path == keep) continue;
        final name = entity.path.split(Platform.pathSeparator).last;
        final isCoverFile =
            name == 'widget_cover.img' ||
            (name.startsWith('widget_cover_') && name.endsWith('.img'));
        if (!isCoverFile) continue;
        await _deleteQuietly(entity);
      }
    } catch (error) {
      debugPrint('[HomeWidget] 清理封面文件失败: $error');
    }
  }

  Future<void> _deleteQuietly(File file) async {
    try {
      if (await file.exists()) await file.delete();
    } catch (_) {
      // 文件被占用 / 已删除都不影响播放与小组件。
    }
  }

  Future<void> _save(String key, Object? value) async {
    if (_savedValues.containsKey(key) && _savedValues[key] == value) return;
    _savedValues[key] = value;
    await HomeWidget.saveWidgetData<Object?>(key, value);
  }

  Future<void> _publishWidgets() async {
    await Future.wait(<Future<void>>[
      for (final provider in _androidProviders)
        HomeWidget.updateWidget(qualifiedAndroidName: provider),
    ]);
  }

  void dispose() {
    if (_disposed) return;
    _disposed = true;
    _openNowPlayingTimer?.cancel();
    _widgetClickSubscription?.cancel();
    _coordinator.currentIndexNotifier.removeListener(_onTrackChanged);
    _coordinator.playlist.removeListener(_onPlaylistChanged);
    _coordinator.playerState.removeListener(_onPlayerStateChanged);
  }
}
