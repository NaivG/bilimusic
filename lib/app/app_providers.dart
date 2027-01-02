import 'dart:async';

import 'package:desktop_lyrics/desktop_lyrics.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter_cache_manager/flutter_cache_manager.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:lyrics_now/lyrics_now.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:bilimusic/core/audio/automix/automix_service.dart';
import 'package:bilimusic/core/audio/automix/automix_service_impl.dart';
import 'package:bilimusic/core/audio/stream/audio_stream_cache.dart';
import 'package:bilimusic/core/audio/stream/audio_stream_config.dart';
import 'package:bilimusic/core/audio/stream/audio_stream_manager.dart';
import 'package:bilimusic/core/network/bili_client.dart';
import 'package:bilimusic/core/network/passport_store.dart';
import 'package:bilimusic/core/storage/cache_manager.dart';
import 'package:bilimusic/core/storage/database.dart';
import 'package:bilimusic/core/storage/size_lru_cache.dart';
import 'package:bilimusic/core/network/api_service.dart';
import 'package:bilimusic/features/player/logic/audio_focus_service.dart';
import 'package:bilimusic/features/player/logic/audio_effects_service.dart';
import 'package:bilimusic/features/player/logic/dual_audio_service.dart';
import 'package:bilimusic/features/player/logic/long_audio_store.dart';
import 'package:bilimusic/features/player/logic/sleep_timer_service.dart';
import 'package:bilimusic/app/home_widget_service.dart';
import 'package:bilimusic/features/lyrics/lyric_progress_source.dart';
import 'package:bilimusic/features/lyrics/lyrics_service.dart';
import 'package:bilimusic/features/lyrics/services/super_lyric_service.dart';
import 'package:bilimusic/features/player/logic/notification_service.dart';
import 'package:bilimusic/features/player/logic/playback_position_store.dart';
import 'package:bilimusic/features/player/logic/player_coordinator.dart';
import 'package:bilimusic/features/playlist/playlist_service.dart';
import 'package:bilimusic/features/player/pip/pip_service.dart';
import 'package:bilimusic/features/roam/roaming_service.dart';
import 'package:bilimusic/features/rpc/services/rpc_server_service.dart';
import 'package:bilimusic/features/taste/services/taste_profile_service.dart';
import 'package:bilimusic/features/taste/services/taste_worker.dart';
import 'package:bilimusic/features/lan_sync/services/device_identity.dart';
import 'package:bilimusic/features/lan_sync/services/lan_sync_service.dart';
import 'package:bilimusic/features/lan_sync/services/pairing_service.dart';
import 'package:bilimusic/features/playlist_sync/services/playlist_sync_backend.dart';
import 'package:bilimusic/features/playlist_sync/services/playlist_sync_service.dart';
import 'package:bilimusic/features/home/logic/recommendation_manager.dart';
import 'package:bilimusic/features/offline/services/offline_cache_service.dart';
import 'package:bilimusic/app/tray_menu.dart';
import 'package:bilimusic/features/settings/settings_manager.dart';
import 'package:bilimusic/features/auth/user_manager.dart';
import 'package:bilimusic/features/fav_sync/fav_sync_manager.dart';
import 'package:bilimusic/features/following/following_service.dart';
import 'package:bilimusic/features/artist/artist_service.dart';
import 'package:bilimusic/shared/utils/platform_helper.dart';

/// 应用级服务 / 管理器的依赖容器。
///
/// 这里只放"持有实例"的 Provider；UI 真正消费的状态面放在 `lib/providers/*` 下，
/// 由这些 Provider 提供底层服务。所有依赖关系用 `ref.watch` 声明，编译期即可
/// 推断初始化顺序；测试可通过 `ProviderContainer(overrides: [...])` 替换任意依赖。

// ==================== 基础无依赖服务 ====================

/// sqflite 单例的 Provider 形态。
///
/// 仓库里 [AppDatabase.instance] 是进程级单例（播放列表 / 长音频 / 离线缓存
/// 都直接读它）。这里包一层 Provider，是为了让需要 KV 的服务按既有
/// `ref.watch` 风格取用，并在测试里用 `ProviderContainer(overrides:)` 换掉。
final databaseServiceProvider = Provider<AppDatabase>(
  (ref) => AppDatabase.instance,
);

/// 离线缓存服务。
///
/// 是长生命周期服务，必须在这里创建：ApiService 依赖它做查表/落盘，
/// 设置页与详情页也直接消费它。放在 [apiServiceProvider] 之前声明，
/// 依赖顺序由 `ref.watch` 自动确定。
final offlineCacheServiceProvider = Provider<OfflineCacheService>((ref) {
  final svc = OfflineCacheService();
  svc.initialize();
  ref.onDispose(svc.dispose);
  return svc;
});

final apiServiceProvider = Provider<ApiService>((ref) {
  final offline = ref.watch(offlineCacheServiceProvider);
  return ApiService(
    // 播放链路：先查离线表（命中则断网也能播），未命中再走临时缓存/联网。
    // 这里**不注入落盘钩子**：播放只借用可回收的临时缓存，只有"下载到离线缓存"
    // 才写永久目录（由 OfflineTracksNotifier.download 显式落盘）。
    offlineResolver: (music, qualityId, allowLowerQuality) =>
        offline.resolveLocalForPlayback(
          music,
          requestedQualityId: qualityId,
          allowLowerQuality: allowLowerQuality,
        ),
  );
});

// ==================== 音频流 ====================

/// 音频分段缓冲管理器：持有 loopback HTTP 端点与分片任务表。
///
/// 在线音频（含短音频）统一走这里。
final audioStreamManagerProvider = Provider<AudioStreamManager?>((ref) {
  if (!kAudioStreamPlaybackEnabled) {
    debugPrint('[app_providers] 本地流播放已由编译开关关闭');
    return null;
  }

  final api = ref.watch(apiServiceProvider);
  // 先建设置管理器，让 CacheBudget / AudioStreamCacheBudget 在启动清理前
  // 就按用户的缓存上限初始化好，避免用默认预算误删分片。
  ref.watch(settingsManagerProvider);
  final manager = AudioStreamManager(
    urlResolver: (music, qualityId, cid) async {
      final resolved = await api.resolveRemoteStream(
        music,
        qualityId: qualityId,
        cid: cid,
      );
      if (!resolved.isRemote) {
        throw StateError('无法刷新音频流 URL');
      }
      return resolved.url;
    },
  );
  // 启动后台清理 / 转正上次留下的分片；不阻塞 UI，失败只记日志。
  unawaited(manager.initialize());
  ref.onDispose(manager.dispose);
  return manager;
});

final notificationServiceProvider = Provider<NotificationService>((ref) {
  final svc = NotificationService();
  ref.onDispose(svc.dispose);
  return svc;
});

final pipServiceProvider = Provider<PipService>((ref) {
  return PipService();
});

// ==================== 双播放器服务 ====================

final dualAudioServiceProvider = Provider<DualAudioService>((ref) {
  final svc = DualAudioService();
  svc.initialize();
  ref.onDispose(svc.dispose);
  return svc;
});

// ==================== AutoMix ====================

/// AutoMix 运行时：解码（第 3 个 mpv.Player + `ao=pcm`）→ isolate 分析 → 规划
/// → 可选的 EQ 过渡片段渲染。
///
/// 服务本身常驻、无副作用；真正的开关是设置里的「AutoMix（Beta）」：
/// PlayerCoordinator 只在 `SettingsManager.automixEnabled` 为 true 时调用
/// `warmCurrent` / `prepareTransition` / `prepareSegment`，并在片段不可用时
/// 回退固定 crossfade。关闭时不会创建第三播放器，也不会有任何分析 / 渲染。
final automixServiceProvider = Provider<AutomixService?>((ref) {
  final db = ref.watch(databaseServiceProvider);
  final service = createAutomixService(kvGet: db.kvGet, kvSet: db.kvSet);
  ref.onDispose(service.dispose);
  return service;
});

// ==================== 音频效果 ====================

/// 音频效果（DSP af 链）的独立状态与持久化仓库。
///
/// 效果包是嵌套 JSON、配置项多，与扁平设置不同源，单独落盘
/// （键见 [AudioEffectsService.prefsKey]）。
/// 引擎应用链路在 PlayerCoordinator：
/// 调用方 → PlayerCoordinator.setAudioEffects → DualAudioService（两路）。
final audioEffectsServiceProvider = Provider<AudioEffectsService>((ref) {
  final svc = AudioEffectsService();
  // 幂等；PlayerCoordinator.initialize 也会 await 一次，提前触发读盘
  // 只是收窄「UI 先于恢复读到默认值」的窗口。
  svc.initialize();
  ref.onDispose(svc.dispose);
  return svc;
});

// ==================== 播放位置记忆 ====================

/// 退出时保存 / 启动时恢复的播放位置快照（落在 AppDatabase 的 kv 表）。
final playbackPositionStoreProvider = Provider<PlaybackPositionStore>((ref) {
  final db = ref.watch(databaseServiceProvider);
  return PlaybackPositionStore(kvGet: db.kvGet, kvSet: db.kvSet);
});

// ==================== 长音频位置数据 ====================

/// 长音频的续听 / 已听区间 / 标记仓库。
///
/// 启动时提前开库，避免第一首长音频进来卡磁盘 I/O。
final longAudioStoreProvider = Provider<LongAudioStore>((ref) {
  final store = LongAudioStore();
  unawaited(store.initialize());
  ref.onDispose(store.dispose);
  return store;
});

// ==================== 持久化播放列表 ====================

final playlistServiceProvider = Provider<PlaylistService>((ref) {
  final svc = PlaylistService();
  // 异步初始化 DB；UI 通过 playlist providers 订阅初始化后的数据。
  svc.initialize();
  ref.onDispose(svc.dispose);
  return svc;
});

// ==================== 登录凭据 ====================

/// 登录凭据仓库：refresh_token 这类非 Cookie 的登录凭据（SESSDATA 续期要用）。
///
/// Cookie 由 `NetworkConfig.cookieJar` 负责（main.dart 注入落盘钩子）；
/// refresh_token 是 passport 登录成功时随响应体下发的，单独走这里。
/// TUI 只共享 Cookie 登录态，refresh_token 目前只有 App 侧消费。
final passportStoreProvider = Provider<PassportStore>((ref) {
  Future<SharedPreferences> prefs() => SharedPreferences.getInstance();
  return PassportStore(
    loader: () async => (await prefs()).getString(PassportStore.prefsKey),
    saver: (json) async =>
        (await prefs()).setString(PassportStore.prefsKey, json),
  );
});

// ==================== 设置 / 用户 / 收藏同步 ====================

final settingsManagerProvider = Provider<SettingsManager>((ref) {
  final mgr = SettingsManager();

  // 缓存预算跟着设置走：SettingsManager 只负责持久化「MB」这个用户单位，
  // 字节预算落到 core 的 CacheBudget。
  void syncCacheBudget() {
    CacheBudget.musicLimitBytes = CacheBudget.clamp(
      CacheBudget.mbToBytes(mgr.musicCacheLimitMb),
    );
    CacheBudget.imageLimitBytes = CacheBudget.clamp(
      CacheBudget.mbToBytes(mgr.imageCacheLimitMb),
    );
    // 分片目录独立于 musicCacheManager，预算按音乐缓存的一半推导，
    // 避免用户把音乐缓存调小后长音频连一个 seek 窗口都放不下。
    AudioStreamCacheBudget.limitBytes =
        AudioStreamCacheBudget.limitForMusicBudget(CacheBudget.musicLimitBytes);
    AudioStreamCacheBudget.perTrackLimitBytes =
        AudioStreamCacheBudget.trackLimitForGlobal(
          AudioStreamCacheBudget.limitBytes,
        );
  }

  syncCacheBudget();
  mgr.addListener(syncCacheBudget);
  ref.onDispose(() => mgr.removeListener(syncCacheBudget));
  // init() 读 shared_preferences 是异步的，读完再同步一次。
  // 读盘完成前 getter 返回默认值（512 / 256 MB），与 CacheBudget 的初始值一致。
  unawaited(mgr.init().then((_) => syncCacheBudget()));
  return mgr;
});

final userManagerProvider = Provider<UserManager>((ref) {
  final mgr = UserManager();
  mgr.restoreFromPrefs();
  return mgr;
});

final favSyncManagerProvider = Provider<FavSyncManager>((ref) {
  final mgr = FavSyncManager(
    api: ref.watch(apiServiceProvider),
    playlistService: ref.watch(playlistServiceProvider),
  );
  unawaited(mgr.initialize());
  ref.onDispose(mgr.dispose);
  return mgr;
});

/// 「查看关注」的数据编排（关注列表分页）。
final followingServiceProvider = Provider<FollowingService>((ref) {
  return FollowingService(api: ref.watch(apiServiceProvider));
});

/// 歌手页（UP 页）的数据编排（投稿分页 / 攒队列聚合）。
final artistServiceProvider = Provider<ArtistService>((ref) {
  return ArtistService(api: ref.watch(apiServiceProvider));
});

// ==================== 推荐 ====================

final recommendationManagerProvider = Provider<RecommendationManager>((ref) {
  return RecommendationManager(
    tasteScorer: ref.watch(tasteWorkerProvider).scoreTracks,
  );
});

// ==================== 音乐画像 ====================

/// snownlp 常驻 worker isolate：画像重建、猜你喜欢重排、漫游打分共用。
///
/// 放进独立 isolate 后空闲一段时间自动退出，模型内存随隔离堆一起回收。
final tasteWorkerProvider = Provider<TasteWorker>((ref) {
  final worker = TasteWorker();
  ref.onDispose(worker.dispose);
  return worker;
});

final tasteProfileServiceProvider = Provider<TasteProfileService>((ref) {
  return TasteProfileService(
    playlistService: ref.watch(playlistServiceProvider),
    worker: ref.watch(tasteWorkerProvider),
  );
});

// ==================== 漫游 ====================

final roamingServiceProvider = Provider<RoamingService>((ref) {
  return RoamingService(
    client: BiliClient(),
    playlistService: ref.watch(playlistServiceProvider),
    tasteService: ref.watch(tasteProfileServiceProvider),
    tasteScorer: ref.watch(tasteWorkerProvider).scoreTracks,
  );
});

// ==================== 顶层协调器 ====================

final playerCoordinatorProvider = Provider<PlayerCoordinator>((ref) {
  final pc = PlayerCoordinator(
    audioService: ref.watch(dualAudioServiceProvider),
    audioEffectsService: ref.watch(audioEffectsServiceProvider),
    settingsManager: ref.watch(settingsManagerProvider),
    playlistService: ref.watch(playlistServiceProvider),
    notificationService: ref.watch(notificationServiceProvider),
    apiService: ref.watch(apiServiceProvider),
    roamingService: ref.watch(roamingServiceProvider),
    // 音频分段缓冲；null 表示编译开关关闭，播放走整份下载。
    audioStreamManager: ref.watch(audioStreamManagerProvider),
    // 自动规划过渡点；服务内部算不出来时 PlayerCoordinator 回退固定 crossfade。
    automix: ref.watch(automixServiceProvider),
    playbackPositionStore: ref.watch(playbackPositionStoreProvider),
  );
  pc.initialize();
  ref.onDispose(pc.dispose);
  return pc;
});

// ==================== Android 桌面小组件 ====================

/// Android 桌面播放器小组件的数据桥。
///
/// 由 `main.dart` 在音频服务就绪后显式读取并 initialize：它只监听
/// PlayerCoordinator 的状态，不参与播放链路；非 Android 平台不会创建监听。
final homeWidgetServiceProvider = Provider<HomeWidgetService>((ref) {
  final svc = HomeWidgetService(
    ref.watch(playerCoordinatorProvider),
    ref.watch(playlistServiceProvider),
  );
  ref.onDispose(svc.dispose);
  return svc;
});

// ==================== 音频焦点 ====================

/// 音频焦点补偿：系统媒体会话由 audio_service 独占之后，来电 / 拔耳机等打断行为
/// 由 audio_session 在这里补齐（语义见服务注释）。main.dart 在启动期读取，
/// 保证任何播放开始前 configure 与监听都已就位。
final audioFocusServiceProvider = Provider<AudioFocusService>((ref) {
  final svc = AudioFocusService(
    coordinator: ref.watch(playerCoordinatorProvider),
  );
  ref.onDispose(svc.dispose);
  svc.initialize();
  return svc;
});

// ==================== 定时关闭 ====================

final sleepTimerServiceProvider = Provider<SleepTimerService>((ref) {
  final svc = SleepTimerService(
    coordinator: ref.watch(playerCoordinatorProvider),
  );
  ref.onDispose(svc.dispose);
  return svc;
});

// ==================== 歌词 ====================

final lyricsFinderProvider = Provider<LyricFinder>((ref) {
  final http = PackageHttpClient();
  final finder = LyricFinder(
    http: http,
    providers: [
      LrclibProvider(http),
      KgProvider(http),
      QmProvider(http),
      NeProvider(http),
    ],
    searchCacheTtl: const Duration(hours: 1),
    matcher: const SongMatcher(),
  );
  ref.onDispose(finder.close);
  return finder;
});

/// 歌词缓存管理器。
///
/// 包一层 provider 让测试可以 override 成内存实现。
final lyricsCacheManagerProvider = Provider<CacheManager>((ref) {
  return lyricsCacheManager;
});

final lyricsServiceProvider = Provider<LyricsService>((ref) {
  final svc = LyricsService(
    cache: ref.watch(lyricsCacheManagerProvider),
    finder: ref.watch(lyricsFinderProvider),
  );
  svc.bind(ref.watch(playerCoordinatorProvider));
  ref.onDispose(svc.dispose);
  return svc;
});

/// 歌词播放进度源（flutter_lyric 4.x 的 `LyricProgressSource`）。
///
/// 详情页把它挂到自己的 `LyricController` 上：Controller 持有订阅、按帧采样，
/// 组件层不再逐 tick 手动 `setPosition`。做成长期服务是为了让「谁在采样」
/// 只有一处，而不是每个详情页各造一个时钟。
final lyricProgressSourceProvider = Provider<PlayerLyricProgressSource>((ref) {
  final audio = ref.watch(dualAudioServiceProvider);
  final source = PlayerLyricProgressSource(
    positionTicks: audio.position,
    playerState: audio.playerState,
    readPosition: () => audio.currentPosition,
  );
  ref.onDispose(source.dispose);
  return source;
});

/// Android 原生侧 SuperLyricApi 发布桥。
///
/// 只有 Android 有对应的原生 Binder 实现；其它平台返回 null，
/// `superLyricSyncProvider` 因此不会发起任何推送。
final superLyricServiceProvider = Provider<SuperLyricService?>((ref) {
  if (!PlatformHelper.isAndroid) return null;
  return SuperLyricService();
});

/// 桌面悬浮歌词的原生控制器（Windows/Linux/macOS）。
///
/// 原生窗口是长生命周期资源，按组合根约定在这里创建、在容器释放时 dispose；
/// 帧驱动与设置订阅放在 `features/lyrics/lyrics_providers.dart` 的
/// `desktopLyricsSyncProvider` 里，避免组合根依赖 UI provider。
final desktopLyricsControllerProvider = Provider<DesktopLyrics?>((ref) {
  if (!PlatformHelper.isDesktop) return null;
  final controller = DesktopLyrics();
  ref.onDispose(controller.dispose);
  return controller;
});

// ==================== 局域网同步 ====================

final deviceIdentityProvider = Provider<DeviceIdentity>((ref) {
  final id = DeviceIdentity();
  id.load();
  ref.onDispose(() {});
  return id;
});

final pairingServiceProvider = Provider<PairingService>((ref) {
  final svc = PairingService();
  svc.load();
  return svc;
});

// ==================== 桌面托盘 ====================

/// 托盘右键菜单：曲目信息 / 播放控制 / 收藏 / 播放模式 / 页面入口 / 退出。
///
/// 由 main.dart 在托盘图标建起来之后读取并挂到托盘上（托盘基础设施见
/// `desktop_tray.dart`）：没有托盘时创建它只是白白挂一串播放器监听。
final trayMenuProvider = Provider<TrayMenu>((ref) {
  final menu = TrayMenu(
    coordinator: ref.watch(playerCoordinatorProvider),
    playlistService: ref.watch(playlistServiceProvider),
  );
  ref.onDispose(menu.dispose);
  return menu;
});

/// 私有同步歌单（op-based CRDT）编排服务。
///
/// 与 LanSyncService 解耦：LanSyncService 启动后通过 attachTransport 注入
/// 在线私有会话的收发通道，避免两个长生命周期服务互相 watch 形成依赖环。
final playlistSyncServiceProvider = Provider<PlaylistSyncService>((ref) {
  final svc = PlaylistSyncService(
    playlists: PlaylistServiceSyncBackend(ref.watch(playlistServiceProvider)),
    identity: ref.watch(deviceIdentityProvider),
  );
  unawaited(svc.initialize());
  ref.onDispose(svc.dispose);
  return svc;
});

final lanSyncServiceProvider = Provider<LanSyncService>((ref) {
  final svc = LanSyncService(
    identity: ref.watch(deviceIdentityProvider),
    pairing: ref.watch(pairingServiceProvider),
    settings: ref.watch(settingsManagerProvider),
    coordinator: ref.watch(playerCoordinatorProvider),
    playlistSync: ref.watch(playlistSyncServiceProvider),
  );
  svc.start();
  ref.onDispose(svc.stop);
  return svc;
});

// ==================== 本机 JSON-RPC ====================

/// 本机 JSON-RPC 2.0 over WebSocket 服务器（仅桌面端，默认关闭）。
///
/// 只绑定 `127.0.0.1`，用一次性 token 鉴权；端点和 token 写进应用数据目录
/// 的 `rpc.json` 供本机客户端发现。
final rpcServerProvider = Provider<RpcServerService?>((ref) {
  if (!PlatformHelper.isDesktop) return null;
  final svc = RpcServerService(
    coordinator: ref.watch(playerCoordinatorProvider),
    audio: ref.watch(dualAudioServiceProvider),
    playlists: ref.watch(playlistServiceProvider),
    api: ref.watch(apiServiceProvider),
    settings: ref.watch(settingsManagerProvider),
  );
  unawaited(svc.start());
  ref.onDispose(svc.dispose);
  return svc;
});
