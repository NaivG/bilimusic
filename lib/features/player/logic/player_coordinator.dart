import 'dart:async';
import 'dart:math';

import 'package:bilimusic/domain/audio_quality.dart';
import 'package:bilimusic/domain/play_mode.dart';
import 'package:bilimusic/features/roam/models/roam_style.dart';
import 'package:flutter/foundation.dart';
import 'package:bilimusic/domain/music.dart';
import 'package:bilimusic/features/player/models/player_state.dart';
import 'package:bilimusic/features/player/logic/audio_effects_service.dart';
import 'package:bilimusic/features/player/logic/crossfade_auto.dart';
import 'package:bilimusic/features/player/logic/dual_audio_service.dart';
import 'package:bilimusic/features/playlist/playlist_service.dart';
import 'package:bilimusic/features/player/logic/notification_service.dart';
import 'package:bilimusic/core/audio/automix/automix_service.dart';
import 'package:bilimusic/core/audio/stream/audio_stream_config.dart';
import 'package:bilimusic/core/audio/stream/audio_stream_manager.dart';
import 'package:bilimusic/core/audio/stream/audio_stream_resolution.dart';
import 'package:bilimusic/domain/long_audio.dart';
import 'package:bilimusic/core/network/api_service.dart';
import 'package:bilimusic/features/roam/roaming_service.dart';
import 'package:bilimusic/features/settings/settings_manager.dart';
import 'package:mpv_audio_kit/mpv_audio_kit.dart' as mpv;

/// 漫游会话：进入 roam 时创建，退出 roam 时置 null。
///
/// 漫游期间 [PlayMode] 被固定为 [PlayMode.sequential] 且不可切换.
/// 退出 roam 后保持顺序播放，只清空本会话，队列保留。
class _RoamSession {
  final RoamStyle style;
  final int refillThreshold;
  final List<Music> seeds;

  const _RoamSession({
    required this.style,
    required this.refillThreshold,
    this.seeds = const [],
  });
}

/// 播放器协调器
/// 职责: 协调各个服务的工作,提供统一的播放器接口,管理双播放器的切换和预加载
class PlayerCoordinator {
  final DualAudioService _audioService;
  final AudioEffectsService _audioEffectsService;
  final SettingsManager _settingsManager;
  final PlaylistService _playlistService;
  final NotificationService _notificationService;
  final ApiService _apiService;
  final RoamingService _roamingService;

  // AutoMix 运行时（解码 + 分析 + 规划）。null 表示不可用（测试没传 /
  // 未注入服务），此时整条 AutoMix 链路完全不存在，行为与引入它之前一模一样。
  // 公开字段 + `this.automix` 形参：与上面几个 required 依赖不同，它是可选的，
  // 现有测试不传它也照常工作。
  final AutomixService? automix;

  final Random _random = Random();
  bool _isHandlingCompletion = false;
  Timer? _debounceTimer;
  // 自动续播（自然播完后自动切下一首）是否处于 100ms 防抖窗口，或对应
  //  intent 仍在取流 / 装载。
  bool _autoAdvanceScheduled = false;
  int? _autoAdvanceEpoch;
  Timer? _countdownTimer; // 倒计时定时器
  DateTime? _crossfadeStartTime; // crossfade开始时间戳
  int? _activeCrossfadeMs; // 本次 crossfade 实际采用的 fade 时长（倒计时展示用）
  bool _isCountdownActive = false; // 防止重复触发
  bool _isPreloading = false; // 预加载中（coordinator 侧）
  Music? _preloadedMusic; // 记录已预加载的音乐
  int? _preloadedIndex; // 记录已预加载的音乐索引
  String? _standbyQualityId; // 已预加载待命流的实际音质，crossfade 切换后生效

  // AutoMix：为「当前待命流」算好的过渡参数（B 的入口秒 / 过渡时长）。
  // 与 _preloadedMusic / _preloadedIndex 同生命周期：它们在 _clearPreloadState
  // 里一起清空。null 表示没有可用计划，此时完全走原有固定 crossfade。
  AutomixCue? _standbyCue;

  // 生成 _standbyCue 时 B 的播放路径。仅用于日志与一致性核对——待命流换了
  // 之后旧 cue 必须随之作废（见 _clearPreloadState）。
  String? _standbyAudioPath;

  // AutoMix 片段（EQ 过渡片段的本地 WAV）。与 _standbyCue 同生命周期：
  // 有 cue 才去渲染片段，_clearPreloadState 时一起释放。
  //
  // 只有「AutoMix 开启 + 片段已 preload 到第三播放器」时才会真正走片段
  // 过渡；否则 exit 处回退固定 crossfade。
  AutomixSegment? _standbySegment;

  /// AutoMix 是否可用且用户已开启。关闭时整条 AutoMix 链路（分析 / 预渲染 /
  /// 第三播放器）都不参与，行为与引入 AutoMix 之前一致。
  bool get _automixOn => automix != null && _settingsManager.automixEnabled;

  // 播放意图世代：每次「应该播哪首」变化时自增。
  // 取流 / 预加载都是异步的，回来时必须确认意图没变——否则慢一步的旧曲
  // 会落在新曲之后，出现「元数据是新曲、声音是旧曲」。
  int _playIntentEpoch = 0;

  // 最新一次切歌请求的世代；非 null 表示它还在取流 / 装载。
  // 这段时间里旧曲的 EOF 和预加载触发都要暂避，不能把索引再往前推。
  int? _pendingPlayIntent;

  // ── 音频流任务（在线播放统一入口）──────────────────────────────
  //
  // 在线音频一律走这里：active 的 session 在切歌 / 停止 / dispose 时 release；
  // 分片目录保留，下次打开同一首会直接续传。本地流端点不可用时，改拿一个
  // 不发布地址的 download 句柄，等整份缓存完成后再用本地文件播放。
  final AudioStreamManager? _audioStreamManager;
  AudioStreamSession? _activeStreamSession;
  AudioStreamDownload? _activeStreamDownload;

  // 当前播放曲目；引擎错误回退时用于重新取流 / 判断是否已经切歌。
  Music? _activeRemoteMusic;

  // 防止同一次引擎错误触发多轮回退（流任务 -> 整份缓存）。
  bool _engineFallbackInFlight = false;

  // 长音频不预加载（会整份下载并抢带宽）；按曲目去重，避免每个位置 tick
  // 都打一遍日志。
  Music? _preloadSkippedFor;

  // 定时关闭（播完整首再停止）：到点后不立即暂停，等当前曲目自然播完再暂停。
  // 由 SleepTimerService 经 armPauseAfterCurrentTrack 置位；
  // 手动切歌 / 恢复播放 / 取消定时都会清除。
  final ValueNotifier<bool> pauseAfterCurrentTrack = ValueNotifier(false);
  // 最近一次「播完暂停」生效时间 —— pause() 在 completed 状态下可能再次
  // 触发完成事件（media_kit 后端），用时间窗吞掉这类重复回调。
  DateTime? _sleepPauseAppliedAt;

  // 漫游状态机：与 PlayMode 正交，由 profile_page 单独控制进入/退出
  _RoamSession? _roamSession;
  bool _roamFetchInFlight = false;

  /// 漫游会话是否活跃（供漫游 UI 订阅，见 `isRoamingProvider`）。
  ///
  /// 漫游的启停不只来自漫游入口：被控端收到遥控指令、本机「跟随此设备」
  /// 都会退出漫游，UI 必须能被动跟随，而不是靠调用方手动 setState。
  final ValueNotifier<bool> roamingNotifier = ValueNotifier<bool>(false);

  /// 充电试看提示的世代号：每以试看流开始播放自增一次。
  ///
  /// 用计数器而不是消息字符串，连续两首试看曲也能各弹一次提示；
  /// UI 监听 `chargePreviewNoticeProvider` 后显示固定文案。
  final ValueNotifier<int> chargePreviewNotice = ValueNotifier<int>(0);

  PlayerCoordinator({
    required DualAudioService audioService,
    required AudioEffectsService audioEffectsService,
    required SettingsManager settingsManager,
    required PlaylistService playlistService,
    required NotificationService notificationService,
    required ApiService apiService,
    required RoamingService roamingService,
    AudioStreamManager? audioStreamManager,
    this.automix,
  }) : _audioService = audioService,
       _audioEffectsService = audioEffectsService,
       _settingsManager = settingsManager,
       _playlistService = playlistService,
       _notificationService = notificationService,
       _apiService = apiService,
       _roamingService = roamingService,
       // 命名参数不能是私有字段，无法写成 this._audioStreamManager。
       // ignore: prefer_initializing_formals
       _audioStreamManager = audioStreamManager {
    _setupEventHandlers();
  }

  /// 设置事件处理器
  void _setupEventHandlers() {
    // 设置DualAudioService的回调
    _audioService.onPlaybackCompleted = _handlePlaybackCompleted;
    _audioService.onPositionChanged = _onPositionChanged;
    _audioService.onStateChanged = _onAudioStateChanged;
    _audioService.onActiveSourceError = _handleActiveSourceError;

    // 监听播放模式变化
    _audioService.playMode.addListener(_onPlayModeChanged);

    // 监听播放列表变化
    _playlistService.currentPlaylist.addListener(_onPlaylistChanged);
    _playlistService.currentIndex.addListener(_onCurrentIndexChanged);
    // 监听收藏变化：收藏/取消收藏后刷新通知栏的收藏按钮状态
    //（收藏操作已收敛到 PlaylistCommands 直连 Service，副作用由本监听统一承担）
    _playlistService.favorites.addListener(_onFavoritesChanged);
  }

  /// 初始化协调器
  Future<void> initialize() async {
    await _playlistService.initialize();
    await _settingsManager.init();
    _audioService.initialize();
    // 音频效果链路的启动恢复：读盘（幂等）→ 首次整包下发。从这一笔起
    // typed bundle 接管两个播放器的 mpv af 链（首笔写入即使全默认也会
    // 覆盖 mpv.conf 可能残留的 af，包内 _afChainWritten 语义）。
    await _audioEffectsService.initialize();
    await _audioService.setAudioEffects(_audioEffectsService.effects.value);
    // 音频输出配置的启动重放（延迟 / 独占 / 采样率 / 设备）。此刻还没
    // loadfile，AO 尚未打开，属性写入会在首次开 AO 时生效，不会断音。
    await _replayAudioOutputSettings();
    debugPrint('[PlayerCoordinator] 初始化完成');
  }

  /// 把 SettingsManager 里的四项输出配置推给 A/B 两路播放器。
  ///
  /// **整体 try/catch 只记日志**：盘上一个坏值（手改 prefs 塞了个非法
  /// 采样率之类）不该让协调器的 initialize 抛出去，更不该挡住启动——
  /// 音频输出配错最坏是「不出声」，启动失败是「整个 App 白屏」。
  Future<void> _replayAudioOutputSettings() async {
    try {
      await _audioService.setAudioDelay(
        Duration(milliseconds: _settingsManager.audioDelayMs),
      );
      await _audioService.setAudioExclusive(_settingsManager.audioExclusive);
      await _audioService.setAudioSampleRate(_settingsManager.audioSampleRate);
      await _audioService.setAudioDevice(
        _deviceByName(_settingsManager.audioDeviceName),
      );
    } catch (e) {
      debugPrint('[PlayerCoordinator] 恢复音频输出配置失败（按当前值继续）: $e');
    }
  }

  /// 设置里存的设备名 → mpv 的 [mpv.Device]。空串表示跟随系统。
  ///
  /// `description` 由 mpv 在回读时从自己的 `audio-device-list` 里查出来
  /// （见 mpv_audio_kit 的 `_updateActiveAudioDevice`，传进去的会被忽略），
  /// 这里填 name 只是为了让 `toString` 不至于是个空串。
  mpv.Device _deviceByName(String name) => name.isEmpty
      ? mpv.Device.auto
      : mpv.Device(name: name, description: name);

  // ============ 音频输出的统一写入口 ============
  //
  // 链路与 [setAudioEffects] 完全一致：调用方 → 这里 → SettingsManager
  // （落盘，事实来源）→ DualAudioService（A/B 两路下发）。
  //
  // **先落服务再推引擎**：引擎写入失败时用户配置不丢，下次启动由
  // [_replayAudioOutputSettings] 重放。四项各自独立下发，不要合并成
  // 一个整包 apply——独占 / 采样率 / 设备任一变更都会重建 AO（短暂静音），
  // 改个延迟不该顺手把设备重开一遍。

  /// 音频延迟（毫秒，正数＝声音延后）。
  Future<void> setAudioDelayMs(int ms) async {
    await _settingsManager.setAudioDelayMs(ms);
    await _audioService.setAudioDelay(
      Duration(milliseconds: _settingsManager.audioDelayMs),
    );
  }

  /// 硬件直通 / 独占模式（仅 Windows / Linux / macOS）。
  Future<void> setAudioExclusive(bool value) async {
    await _settingsManager.setAudioExclusive(value);
    await _audioService.setAudioExclusive(value);
  }

  /// 强制 DAC 采样率，`0` 表示跟随音源。
  Future<void> setAudioSampleRate(int rate) async {
    await _settingsManager.setAudioSampleRate(rate);
    await _audioService.setAudioSampleRate(rate);
  }

  /// 输出设备的 mpv `Device.name`，空串表示跟随系统。
  Future<void> setAudioDeviceName(String name) async {
    await _settingsManager.setAudioDeviceName(name);
    await _audioService.setAudioDevice(_deviceByName(name));
  }

  /// 四项一起回默认。**不动免责闸门**——它是「是否看过风险提示」，
  /// 跟配置值是两件事，恢复默认不该把协议重新弹一遍。
  Future<void> resetAudioOutputDefaults() async {
    final m = _settingsManager;
    await m.setAudioDelayMs(SettingsManager.DEFAULT_AUDIO_DELAY_MS);
    await m.setAudioExclusive(SettingsManager.DEFAULT_AUDIO_EXCLUSIVE);
    await m.setAudioSampleRate(SettingsManager.DEFAULT_AUDIO_SAMPLERATE);
    await m.setAudioDeviceName(SettingsManager.DEFAULT_AUDIO_DEVICE);
    await _replayAudioOutputSettings();
  }

  /// 音频效果的统一写入口。
  ///
  /// 链路：调用方（UI / 遥控 / 预设）→ 这里 →
  /// [AudioEffectsService]（内存状态 + 独立持久化，不进 SettingsManager）
  /// → [DualAudioService]（A/B 两路播放器整包下发）。
  ///
  /// 先落服务再推引擎：效果包是事实来源，引擎写入失败（已被
  /// DualAudioService 吞掉只记日志）不丢用户配置，下次启动重放。
  Future<void> setAudioEffects(mpv.AudioEffects effects) async {
    await _audioEffectsService.update(effects);
    await _audioService.setAudioEffects(effects);
  }

  /// 播放音乐
  ///
  /// 唯一性流程：
  /// 1. 若 cid 缺失，调 [_apiService.ensureCid] 补齐（同时刷新元信息）。
  /// 2. 在当前播放列表里按 (bvid, cid) 查重：
  ///    - 命中 → 直接选中已有项播放。
  ///    - 未命中 → 先 addToPlaylist，再选中新增项播放。
  Future<void> playMusic(Music music) async {
    try {
      final candidate = music.cid.isEmpty
          ? await _apiService.ensureCid(music)
          : music;

      var idx = _playlistService.currentPlaylist.value.indexWhere(
        (m) => _sameTrack(m, candidate),
      );

      if (idx == -1) {
        await _playlistService.addToPlaylist(candidate);
        idx = _playlistService.currentPlaylist.value.indexWhere(
          (m) => _sameTrack(m, candidate),
        );
        if (idx == -1) return;
      } else if (_playlistService.currentPlaylist.value[idx].cid.isEmpty &&
          candidate.cid.isNotEmpty) {
        // 队列里是同 bvid 的 cid 未回填版本：原地补 cid，不要再插一份。
        await _playlistService.updateToPlaylist(candidate);
        idx = _playlistService.currentPlaylist.value.indexWhere(
          (m) => _sameTrack(m, candidate),
        );
        if (idx == -1) return;
      }

      _playlistService.setCurrentIndex(idx);
      await _playCurrentTrack();
    } catch (e) {
      debugPrint('[PlayerCoordinator] Error playing music: $e');
      rethrow;
    }
  }

  /// 暴露 [ApiService.ensureCid] 给 PlaylistService 在加载时回填缺失 cid。
  Future<Music> ensureCid(Music music) => _apiService.ensureCid(music);

  /// 播放当前索引处的曲目。
  ///
  /// `_playCurrentTrack` 的 public 转发，供 onboarding apply 步骤调用。
  Future<void> playCurrentTrack() => _playCurrentTrack();

  /// 开始一次新的播放意图，返回本次请求的世代号。
  ///
  /// 同步作废所有在途请求（取流中的 [_playCurrentTrack]、预加载中的
  /// [_triggerPreload]）以及 [DualAudioService] 里尚未落地的旧装载。
  int _beginPlayIntent() {
    final epoch = ++_playIntentEpoch;
    _pendingPlayIntent = epoch;
    _audioService.beginPlayRequest();
    return epoch;
  }

  /// 本次请求是否仍是最新意图。每个 await 之后都要问一次再产生副作用。
  bool _isCurrentIntent(int epoch) => epoch == _playIntentEpoch;

  /// 是否有切歌请求正在取流 / 装载。
  bool get _hasPendingPlayIntent => _pendingPlayIntent != null;

  /// 作废在途请求并结束「装载中」状态（停止 / 清空队列用）。
  void _cancelPendingPlayIntent() {
    _playIntentEpoch++;
    _pendingPlayIntent = null;
  }

  /// 取消尚未触发的下一首 / 上一首防抖，并清掉其中的自动续播标记。
  void _cancelDebouncedSwitch() {
    _debounceTimer?.cancel();
    _debounceTimer = null;
    _autoAdvanceScheduled = false;
  }

  void _clearPreloadState() {
    _preloadedMusic = null;
    _preloadedIndex = null;
    _standbyQualityId = null;
    // AutoMix 的过渡参数与待命流同生共死：流没了/换了，旧 cue 就不能再用，
    // 否则会把上一轮的出口/入口安到新的待命曲目上（B 从错误的秒数起播）。
    _standbyCue = null;
    _standbyAudioPath = null;
    // 片段同样只服务它对应的那一次过渡：cue 作废后片段文件立即释放，
    // 第三播放器上的片段也收起来（异步，失败只记日志）。
    //
    // 先停播放器再删文件：Windows 上删除仍被 mpv 打开的文件会失败，顺序反了
    // 会留下孤儿 WAV（只能等 7 天清理）。
    final segment = _standbySegment;
    _standbySegment = null;
    if (segment != null) {
      final service = automix;
      unawaited(
        _audioService.discardSegment().whenComplete(() {
          service?.releaseSegment(segment);
        }),
      );
    }
  }

  /// 同一首曲目。cid 允许一边为空：队列项先入列、详情后回填 cid 时，
  /// 不能因此把已经预加载好的流判成过期。
  bool _sameTrack(Music a, Music b) => a.sameTrackAs(b);

  /// 队列里 [index] 处是否仍是 [music]。索引可能因插入 / 删除而漂移，
  /// 预加载回来时要用它确认目标没变。
  bool _queueEntryMatches(int index, Music music) {
    final playlist = _playlistService.currentPlaylist.value;
    return index >= 0 &&
        index < playlist.length &&
        _sameTrack(playlist[index], music);
  }

  /// 待命流是否仍对应队列里的下一首。
  ///
  /// 仅凭 [DualAudioService.isStandbyReady] 不够：手动切歌会清掉预加载记录，
  /// 但待命播放器上的旧流还在（且仍是 ready）。不校验记录就 crossfade，
  /// 会把上一首预加载的音频当成新的下一首播出来。
  bool get _hasValidPreload {
    final index = _preloadedIndex;
    final music = _preloadedMusic;
    if (index == null || music == null) return false;
    return _queueEntryMatches(index, music);
  }

  bool get _standbyReady => _hasValidPreload && _audioService.isStandbyReady;

  /// 播放当前曲目。
  ///
  /// [autoAdvance] 表示这是自然播完后的自动续播（而非用户切歌）。
  Future<void> _playCurrentTrack({bool autoAdvance = false}) async {
    final intent = _beginPlayIntent();
    _autoAdvanceEpoch = autoAdvance ? intent : null;
    // 明确的切歌动作优先于还在防抖窗口里的「下一首」。
    _cancelDebouncedSwitch();

    // 任何一次实际切歌（手动/漫游等）都视为用户接管，
    // 清除定时关闭的「播完暂停」等待。
    pauseAfterCurrentTrack.value = false;

    // 预加载记录只对上一首的「下一首」有效，新切歌一开始就作废。
    _clearPreloadState();

    // 旧流任务立刻停止占带宽；已完成分片保留，切回来直接续传。
    _detachActiveStreamSession();
    _activeRemoteMusic = null;

    Music? music = _playlistService.currentMusic;
    if (music == null) {
      await _audioService.stop();
      if (_pendingPlayIntent == intent) _pendingPlayIntent = null;
      if (_autoAdvanceEpoch == intent) _autoAdvanceEpoch = null;
      return;
    }

    try {
      Music detailedMusic;

      // 仅在 cid 缺失时回填。已有 cid + 已有 audioUrl 的稳定 fast-path 不再走网络。
      if (music.cid.isEmpty) {
        detailedMusic = await _apiService.ensureCid(music);
        if (!_isCurrentIntent(intent)) {
          debugPrint('[PlayerCoordinator] 切歌请求已过期，丢弃 ${music.title}');
          return;
        }
        if (detailedMusic.cid.isNotEmpty) {
          await _playlistService.updateToPlaylist(detailedMusic);
        }
      } else {
        detailedMusic = music;
      }

      // 更新通知信息
      _notificationService.updateMediaInfo(detailedMusic);

      // 解析播放源：在线音频统一走本地流任务；端点失败时改走整份缓存。
      final source = await _resolvePlaybackSource(detailedMusic, intent);
      if (source.cancelled) {
        debugPrint('[PlayerCoordinator] 取流完成时已切歌，丢弃 ${detailedMusic.title}');
        return;
      }
      if (!_isCurrentIntent(intent)) {
        await source.releaseStream();
        debugPrint('[PlayerCoordinator] 取流完成时已切歌，丢弃 ${detailedMusic.title}');
        return;
      }
      if (source.path.isEmpty && !source.isDownload) {
        throw Exception('Failed to get audio URL');
      }

      // 使用 DualAudioService 播放；流任务失败时回退同一任务的整份缓存。
      final audio = await _playResolvedSource(source, detailedMusic, intent);
      if (!_isCurrentIntent(intent)) {
        _detachActiveStreamSession();
        debugPrint('[PlayerCoordinator] 播放请求已被新切歌取代 ${detailedMusic.title}');
        return;
      }

      // 播放已开始，后续记账不再阻塞完成事件 / 预加载。
      if (_pendingPlayIntent == intent) _pendingPlayIntent = null;
      if (_autoAdvanceEpoch == intent) _autoAdvanceEpoch = null;

      // AutoMix：当前曲目一开始播就后台分析它（结果进服务缓存），这样预载
      // 下一首时只剩一首要算，90 秒的预载窗口才够用。分析失败只记日志，
      // 不影响播放；AutoMix 关闭时 automix 为空，整段不存在。
      //
      // 流任务不做 AutoMix：分析器按本地文件解码，经 loopback 边下边分析会受
      // task 生命周期影响，而且长音频也不该整份分析。
      final currentPath = _audioService.currentAudioUrl ?? audio.path;
      if (_automixOn &&
          currentPath.isNotEmpty &&
          !DualAudioService.isRemoteSource(currentPath)) {
        automix?.warmCurrent(currentPath);
      }

      // 实时音质：记录实际命中的流音质（回退后可能与请求的不同）
      _markActualQuality(audio.qualityId);

      // 添加到播放历史
      await _playlistService.addToPlayHistory(detailedMusic);

      // 更新通知控制按钮
      _updateNotificationControls();
    } catch (e) {
      if (!_isCurrentIntent(intent)) {
        debugPrint('[PlayerCoordinator] 过期播放请求失败（已忽略）: $e');
        return;
      }
      debugPrint('[PlayerCoordinator] Error playing current track: $e');
      _detachActiveStreamSession();
      _activeRemoteMusic = null;
      // 播放器已经停掉，不会再有完成事件；别让「播完暂停」挂空。
      pauseAfterCurrentTrack.value = false;
      await _audioService.stop();
    } finally {
      if (_pendingPlayIntent == intent) {
        _pendingPlayIntent = null;
      }
      if (_autoAdvanceEpoch == intent) _autoAdvanceEpoch = null;
    }
  }

  /// 解析本次播放的源。
  ///
  /// 在线音频统一交给 [AudioStreamManager]：`resolveStream` 只取 URL 与长度，
  /// `open` 建立分片目录并返回 loopback 地址。端点起不来 / 任务启动失败时
  /// 不直连 CDN，改成同一个任务的整份缓存（见 [_materializeRemote]）。
  Future<_PlaybackSource> _resolvePlaybackSource(
    Music music,
    int intent,
  ) async {
    final manager = _audioStreamManager;
    if (manager != null && kAudioStreamPlaybackEnabled) {
      final resolution = await _apiService.resolveStream(
        music,
        qualityId: _settingsManager.audioQuality,
      );
      if (!_isCurrentIntent(intent)) return const _PlaybackSource.cancelled();

      if (resolution.isLocal) {
        debugPrint('[PlayerCoordinator] 命中本地文件 ${resolution.path}');
        return _PlaybackSource.local(resolution.path, resolution.qualityId);
      }

      if (resolution.isRemote) {
        try {
          final session = await manager.open(
            music: music,
            resolution: resolution,
          );
          if (!_isCurrentIntent(intent)) {
            await session.release();
            return const _PlaybackSource.cancelled();
          }
          _activeStreamSession = session;
          _activeRemoteMusic = music;
          debugPrint(
            '[PlayerCoordinator] 使用本地流任务 ${session.key} '
            '(${session.totalBytes} B)',
          );
          return _PlaybackSource.stream(
            session.url,
            resolution.qualityId,
            resolution: resolution,
            session: session,
          );
        } on Object catch (error) {
          debugPrint('[PlayerCoordinator] 本地流端点不可用，改走整份缓存: $error');
          return _PlaybackSource.download(resolution, resolution.qualityId);
        }
      }
      debugPrint('[PlayerCoordinator] 没有可用在线流，回退整份下载');
    }

    // 本地流管理器不可用（编译开关关闭）：只能走旧的整份下载。
    final audio = await _apiService.getAudioUrl(
      music,
      qualityId: _settingsManager.audioQuality,
    );
    return _PlaybackSource.local(audio.path, audio.qualityId);
  }

  /// 把解析结果交给播放器；流任务装载失败时改用整份缓存。
  Future<({String path, String qualityId})> _playResolvedSource(
    _PlaybackSource source,
    Music music,
    int intent,
  ) async {
    _activeRemoteMusic = source.isRemote ? music : null;

    try {
      if (source.isDownload) {
        final path = await _materializeRemote(
          music,
          resolution: source.resolution!,
          intent: intent,
        );
        if (path == null) {
          throw StateError('音频整份缓存失败');
        }
        await _audioService.playActive(path);
        return (path: path, qualityId: source.qualityId);
      }

      await _audioService.playActive(source.path);
      return (path: source.path, qualityId: source.qualityId);
    } on Object catch (error) {
      debugPrint('[PlayerCoordinator] 播放源装载失败，尝试回退: $error');
      if (!_isCurrentIntent(intent)) rethrow;
      if (!source.isStream) rethrow;

      // 流任务装载失败：释放 token / 下载，用同一份解析结果跑整份缓存。
      _detachActiveStreamSession();
      final path = await _materializeRemote(
        music,
        resolution: source.resolution!,
        intent: intent,
      );
      if (path == null) rethrow;
      if (!_isCurrentIntent(intent)) rethrow;

      _activeRemoteMusic = music;
      await _audioService.playActive(path);
      debugPrint('[PlayerCoordinator] 已回退整份缓存 $path');
      return (path: path, qualityId: source.qualityId);
    }
  }

  /// 用 [AudioStreamManager] 把整首拉到完成，返回音乐缓存里的本地路径。
  ///
  /// 与在线播放共享同一个 task：断点、URL 刷新、Cookie 与预算规则完全一致。
  /// 切歌时 [_detachActiveStreamSession] 会 release 这个句柄，下载随之中止。
  Future<String?> _materializeRemote(
    Music music, {
    required AudioStreamResolution resolution,
    required int intent,
  }) async {
    final manager = _audioStreamManager;
    if (manager == null || !kAudioStreamPlaybackEnabled) return null;

    AudioStreamDownload? download;
    try {
      download = await manager.acquireDownload(
        music: music,
        resolution: resolution,
      );
      if (!_isCurrentIntent(intent) || !_isActiveTrack(music)) {
        await download.release();
        return null;
      }
      _activeStreamDownload = download;
      final path = await download.materialize();
      if (path == null) {
        debugPrint('[PlayerCoordinator] 整份缓存没有产出本地文件 ${music.title}');
      }
      return path;
    } on Object catch (error) {
      debugPrint('[PlayerCoordinator] 整份缓存失败 ${music.title}: $error');
      return null;
    } finally {
      if (download != null) {
        if (identical(_activeStreamDownload, download)) {
          _activeStreamDownload = null;
        }
        await download.release();
      }
    }
  }

  /// 主动丢弃当前流 session / 整份缓存（切歌 / 停止 / 装载失败）。分片保留。
  void _detachActiveStreamSession() {
    final download = _activeStreamDownload;
    _activeStreamDownload = null;
    if (download != null) {
      unawaited(download.release());
      debugPrint('[PlayerCoordinator] 释放整份缓存任务 ${download.key}');
    }

    final session = _activeStreamSession;
    if (session == null) return;
    _activeStreamSession = null;
    unawaited(session.release());
    debugPrint('[PlayerCoordinator] 释放本地流任务 ${session.key}');
  }

  Future<void> _releaseActiveStreamSession() async {
    final download = _activeStreamDownload;
    _activeStreamDownload = null;
    if (download != null) {
      debugPrint('[PlayerCoordinator] 释放整份缓存任务 ${download.key}');
      await download.release();
    }

    final session = _activeStreamSession;
    _activeStreamSession = null;
    if (session != null) {
      debugPrint('[PlayerCoordinator] 释放本地流任务 ${session.key}');
      await session.release();
    }
  }

  /// 活跃流在 mpv 里装载失败：释放后改走同一任务的整份缓存。
  void _handleActiveSourceError(String source) {
    if (_engineFallbackInFlight) return;
    final music = _activeRemoteMusic;
    if (music == null || !_isActiveTrack(music)) return;

    final stream = _activeStreamSession;
    if (stream == null || source != stream.url) return;

    _engineFallbackInFlight = true;
    unawaited(_recoverActiveRemote(music, failedStream: stream));
  }

  Future<void> _recoverActiveRemote(
    Music music, {
    required AudioStreamSession failedStream,
  }) async {
    final intent = _playIntentEpoch;
    // 引擎报错后 active 的实时 position 可能已经被复位到 0；取最近一次
    // 200ms ticker 的值兜底，回退后尽量回到原来的位置。
    final livePosition = _audioService.currentPosition;
    final tickedPosition = _audioService.position.value;
    final position = livePosition > tickedPosition
        ? livePosition
        : tickedPosition;
    try {
      if (identical(_activeStreamSession, failedStream)) {
        _activeStreamSession = null;
      }
      await failedStream.release();
      if (!_isCurrentIntent(intent) || !_isActiveTrack(music)) return;

      // 不再重新取 direct URL：用失败会话的解析结果跑整份缓存。
      final path = await _materializeRemote(
        music,
        resolution: failedStream.resolution,
        intent: intent,
      );
      if (!_isCurrentIntent(intent) || !_isActiveTrack(music)) return;
      if (path == null) return;

      _activeRemoteMusic = music;
      await _audioService.playActive(path);
      _markActualQuality(failedStream.qualityId);
      debugPrint('[PlayerCoordinator] 流任务失败，已回退整份缓存 $path');
      await _seekAfterReload(position, intent);
    } on Object catch (error) {
      debugPrint('[PlayerCoordinator] 活跃流回退失败: $error');
    } finally {
      _engineFallbackInFlight = false;
    }
  }

  /// 回退装载后回到原位置。mpv 对加载中的 seek 会报错，先等它真正就绪。
  Future<void> _seekAfterReload(Duration position, int intent) async {
    if (position <= const Duration(seconds: 1)) return;
    for (var i = 0; i < 80; i++) {
      if (!_isCurrentIntent(intent)) return;
      final state = _audioService.playerState.value;
      if ((state is PlayerPlaying || state is PlayerPaused) &&
          _audioService.currentDuration > Duration.zero) {
        break;
      }
      await Future<void>.delayed(const Duration(milliseconds: 100));
    }
    if (!_isCurrentIntent(intent)) return;
    try {
      await _audioService.seek(position);
      debugPrint('[PlayerCoordinator] 回退后已 seek 到 $position');
    } on Object catch (error) {
      debugPrint('[PlayerCoordinator] 回退后 seek 失败: $error');
    }
  }

  bool _isActiveTrack(Music music) {
    final current = _playlistService.currentMusic;
    return current != null && _sameTrack(current, music);
  }

  /// 暂停播放
  Future<void> pause() async {
    await _audioService.pause();
    _updateNotificationControls();
  }

  /// 恢复播放
  Future<void> resume() async {
    // 手动恢复播放视为用户接管，清除定时关闭的「播完暂停」等待。
    pauseAfterCurrentTrack.value = false;
    await _audioService.resume();
    _updateNotificationControls();
  }

  /// 「播完本曲后暂停」此刻能否挂到当前曲目的完成事件上。
  ///
  /// 自动续播 / crossfade / AutoMix 过渡已在途、或当前曲目已经播完 / 处于
  /// 暂停、空闲时返回 false。
  bool get canWaitForCurrentTrackEnd {
    if (_isCountdownActive || _isHandlingCompletion) return false;
    if (_autoAdvanceScheduled) return false;
    final autoEpoch = _autoAdvanceEpoch;
    if (autoEpoch != null && _pendingPlayIntent == autoEpoch) return false;

    final state = _audioService.playerState.value;
    if (state is PlayerPaused || state is PlayerIdle) return false;
    if (state is PlayerCompleted && !_hasPendingPlayIntent) return false;
    return _audioService.isPlaying || _hasPendingPlayIntent;
  }

  /// 定时关闭到点：立即暂停。
  ///
  /// 暂停当前活跃播放器，并作废还在取流 / 装载 / 自动续播的旧请求。
  Future<void> pauseForSleepTimer() async {
    pauseAfterCurrentTrack.value = false;
    _cancelDebouncedSwitch();
    _cancelPendingPlayIntent();
    _audioService.invalidatePendingPlay();
    await _audioService.pause();
    _updateNotificationControls();
  }

  /// 定时关闭：等待当前歌曲播完后暂停（不打断正在播放的这首歌）。
  void armPauseAfterCurrentTrack() {
    debugPrint('[PlayerCoordinator] 定时关闭：等待当前歌曲播放完毕后暂停');
    pauseAfterCurrentTrack.value = true;
  }

  /// 取消「播完暂停」等待。
  void cancelPauseAfterCurrentTrack() {
    pauseAfterCurrentTrack.value = false;
  }

  /// 停止播放
  Future<void> stop() async {
    _cancelPendingPlayIntent();
    _cancelDebouncedSwitch();
    // 用户停播即接管：结束可能还挂着的「播完暂停」等待。
    pauseAfterCurrentTrack.value = false;
    // 先卸载播放器再取消流任务：反过来的话，loopback body 被掐断可能先触发
    // mpv 的 EOF/完成事件，把「用户停止」误当成自然播完而自动切下一首。
    await _audioService.stop();
    _detachActiveStreamSession();
    _activeRemoteMusic = null;
    _notificationService.stop();
    _clearPreloadState();
  }

  /// 跳转到指定位置
  Future<void> seek(Duration position) async {
    await _audioService.seek(position);
  }

  /// 切换播放模式。
  ///
  /// 漫游期间固定为 [PlayMode.sequential]，直接忽略切换请求。
  void togglePlayMode() {
    if (_roamSession != null) return;
    _audioService.togglePlayMode();
  }

  /// 显式设置播放模式（与 togglePlayMode 互不影响）。
  ///
  /// 仅接受 [PlayMode] 中的值；漫游期间只允许顺序播放，忽略所有切换请求。
  /// 漫游模式本身由 [startRoam]/[stopRoam] 控制，不通过 [setPlayMode] 进入或退出。
  void setPlayMode(PlayMode mode) {
    if (_roamSession != null) return;
    _audioService.setPlayMode(mode);
  }

  /// 播放下一首(手动触发,不使用crossfade)
  Future<void> playNext() => _playNextDebounced(auto: false);

  /// 播放下一首的共用编排。[auto] 为 true 表示自然播完后的自动续播。
  Future<void> _playNextDebounced({required bool auto}) async {
    // 如果正在crossfade或倒计时中,取消并立即切换
    if (_isCountdownActive || _audioService.isFading) {
      debugPrint('[PlayerCoordinator] 取消倒计时/crossfade，执行手动下一首');
      _stopCountdown();
      _cancelDebouncedSwitch();
      // 取消crossfade并播放当前曲目
      await _audioService.cancelAndPlay(null);
      await _playCurrentTrack(autoAdvance: auto);
      _notificationService.sendCustomEvent({'type': 'next'});
      return;
    }

    // 防抖: 100ms内的多次点击只执行最后一次
    _cancelDebouncedSwitch();
    _autoAdvanceScheduled = auto;
    _debounceTimer = Timer(const Duration(milliseconds: 100), () async {
      _debounceTimer = null;
      _autoAdvanceScheduled = false;
      final nextIndex = _playlistService.getNextIndex(
        _audioService.playMode.value,
        random: _random,
      );

      if (nextIndex != null) {
        _playlistService.setCurrentIndex(nextIndex);
        // 取消预加载
        _clearPreloadState();
        await _playCurrentTrack(autoAdvance: auto);
        _notificationService.sendCustomEvent({'type': 'next'});
      }
    });
  }

  /// 播放上一首(手动触发,不使用crossfade)
  Future<void> playPrevious() async {
    // 如果正在crossfade或倒计时中,取消并立即切换
    if (_isCountdownActive || _audioService.isFading) {
      debugPrint('[PlayerCoordinator] 取消倒计时/crossfade，执行手动上一首');
      _stopCountdown();
      // 取消crossfade并播放当前曲目
      await _audioService.cancelAndPlay(null);
      await _playCurrentTrack();
      _notificationService.sendCustomEvent({'type': 'previous'});
      return;
    }

    // 防抖
    _cancelDebouncedSwitch();
    _debounceTimer = Timer(const Duration(milliseconds: 100), () async {
      _debounceTimer = null;
      // 如果当前歌曲播放超过3秒,则重新播放当前歌曲
      if (_audioService.currentPosition > const Duration(seconds: 3)) {
        await _audioService.seek(Duration.zero);
        return;
      }

      final previousIndex = _playlistService.getPreviousIndex(
        _audioService.playMode.value,
        random: _random,
      );

      if (previousIndex != null) {
        _playlistService.setCurrentIndex(previousIndex);
        // 取消预加载
        _clearPreloadState();
        await _playCurrentTrack();
        _notificationService.sendCustomEvent({'type': 'previous'});
      }
    });
  }

  /// 播放指定索引处的音乐
  Future<void> playAtIndex(int index) async {
    if (index >= 0 && index < _playlistService.playlistLength) {
      _playlistService.setCurrentIndex(index);
      // 取消预加载
      _clearPreloadState();
      await _playCurrentTrack();
    }
  }

  /// 将音乐作为下一首放入播放列表
  /// - 若当前无正在播放歌曲：直接播放（复用 playMusic 的查重+播放逻辑）
  /// - 否则：将音乐插入/移至 currentIndex+1 位置，不自动播放
  Future<void> playNextFromIndex(Music music) async {
    final currentMusic = _playlistService.currentMusic;
    if (currentMusic == null) {
      await playMusic(music);
      return;
    }

    final currentIndex = _playlistService.currentIndexSync!;

    await _playlistService.addToPlaylist(music);

    final playlist = _playlistService.currentPlaylist.value;
    final newIndex = playlist.indexWhere((m) => _sameTrack(m, music));
    if (newIndex == -1) return;

    await _playlistService.moveInPlaylist(newIndex, currentIndex + 1);
  }

  /// 从当前播放队列删除一首曲目。
  ///
  /// 删的是播放器里装载着的那首时，数据层会把指针落到删除位置上的后继
  /// 曲目（删到队尾则环绕回队首），这里随即切过去播；队列被删空则停播。
  /// 删其他曲目只动数据，正在播放的音频不受影响。
  Future<void> removeFromPlaylist(Music music) async {
    final current = _playlistService.currentMusic;
    final removingCurrent = current != null && _sameTrack(current, music);

    // 先同步摘掉内存队列：Dismissible 的 onDismissed 返回后，父级必须在
    // 同一帧把该行移出控件树，不能等停播 / 切歌的异步流程。
    final removal = _playlistService.removeFromPlaylist(music);

    if (!removingCurrent) {
      await removal;
      return;
    }

    // 被删曲目的在途取流不得再落到播放器上（它已经不在队列里了）。
    _cancelPendingPlayIntent();
    _cancelDebouncedSwitch();
    _clearPreloadState();
    if (_isCountdownActive || _audioService.isFading) {
      // 与手动切歌一致：crossfade 进行中先取消过渡，再照常切下一首。
      _stopCountdown();
      await _audioService.cancelAndPlay(null);
    }
    await removal;

    if (_playlistService.currentMusic == null) {
      await stop();
    } else {
      await _playCurrentTrack();
    }
  }

  /// 清空播放列表（带停播放器副作用；纯数据操作由 UI 经 playlistCommands 直连 Service）
  Future<void> clearPlaylist() async {
    _cancelPendingPlayIntent();
    _cancelDebouncedSwitch();
    // 队列清空后当前等待中的「播完暂停」也失去意义。
    pauseAfterCurrentTrack.value = false;
    // 同 stop()：先卸载播放器，再取消流任务，避免 body 中断被误判为播完。
    await _playlistService.clearPlaylist();
    await _audioService.stop();
    _detachActiveStreamSession();
    _activeRemoteMusic = null;
    _clearPreloadState();
  }

  // ============ Crossfade相关方法 ============

  /// 本曲应使用的 fade 时长（毫秒）。每次触发时现算，实时反映设置与曲目：
  /// - 自动模式（[SettingsManager.crossfadeAuto]）：按当前曲目时长推导
  ///   （[CrossfadeAuto.fadeDurationMs]，短曲短过渡、长曲长过渡）；
  /// - 手动模式：设置里的固定值。
  int get _effectiveFadeMs {
    if (_settingsManager.crossfadeAuto) {
      return CrossfadeAuto.fadeDurationMs(_audioService.currentDuration);
    }
    return _settingsManager.crossfadeDuration;
  }

  /// 检查预加载触发条件
  void _checkPreloadTrigger() {
    // 定时关闭（播完整首）：不让过渡抢先切歌，等本曲自然播完
    if (pauseAfterCurrentTrack.value) return;

    // AutoMix 与交叉淡入淡出是两种过渡方式：都不开就完全不介入。
    final automixOn = _automixOn;
    if (!automixOn && !_settingsManager.crossfadeEnabled) return;
    if (_audioService.isFading) return;
    if (_isCountdownActive) return; // 防止重复触发
    // 切歌请求还在取流 / 装载：此刻的 position 属于上一首，不能据此预加载或
    // 过渡，否则会把「选中但还没开播」的那首再往前推一首。
    if (_hasPendingPlayIntent) return;
    // 新的预加载还在路上：待命流要么是旧曲（ready 是旧值），要么正在被替换，
    // 都不能拿来切。
    if (_isPreloading) return;

    // 检查是否有下一首（优先使用仍在队列里的预加载）
    final hasNext =
        _hasValidPreload ||
        _playlistService.getNextIndex(
              _audioService.playMode.value,
              random: _random,
            ) !=
            null;
    if (!hasNext) return;

    final currentDuration = _audioService.currentDuration;
    final currentPosition = _audioService.currentPosition;

    if (currentDuration.inMilliseconds == 0) return;

    final remaining = currentDuration - currentPosition;

    // 本曲的 fade 参数：自动模式按时长推导，手动模式用固定设置值。
    final fadeMs = _effectiveFadeMs;

    // 过渡位置：曲目结尾往前 fadeMs，fade-out 恰好覆盖本曲结尾。
    // 旧行为是「剩余时间 ≤ 预加载阈值就立刻开切」，会把提前加载窗口误当成
    // 过渡起点——默认设置下每首歌的最后 7 秒都被切掉。
    final fadeLead = Duration(milliseconds: fadeMs);

    // 预加载窗口：不晚于过渡位置前 2 秒（过渡一开始下一首必须已就绪），
    // 再保留原有的 5 秒网络余量。
    //
    // AutoMix 启用时把它放大到至少 90 秒：引擎要先解码 + 分析下一首（4 分钟
    // 的歌实测量级 10–40 秒，移动端更慢），还要跑一遍片段渲染（解码两段
    // 48k 立体声 + EQ 交叉 + limiter），并给装载 / 第三播放器就绪留时间。
    var preloadLead =
        Duration(
          seconds: max(
            _settingsManager.preloadSeconds,
            (fadeMs / 1000).ceil() + 2,
          ),
        ) +
        const Duration(seconds: 5);
    if (automixOn && preloadLead < const Duration(seconds: 90)) {
      preloadLead = const Duration(seconds: 90);
    }

    // ── AutoMix：过渡完全由引擎的出口 cue 驱动 ─────────────────────────
    if (automixOn) {
      final cue = _standbyCue;
      if (cue != null && _standbyReady && !_hasPendingPlayIntent) {
        // 自动切歌关掉时保持原语义：不自动切。
        if (!_settingsManager.autoPlayNext) return;
        if (currentPosition.inMilliseconds >= cue.exitMs) {
          final segment = _standbySegment;
          if (segment != null && _audioService.isSegmentReady) {
            debugPrint(
              '[PlayerCoordinator] AutoMix 片段过渡触发: '
              'pos=${currentPosition.inMilliseconds}ms exit=${cue.exitMs}ms '
              'overlap=${segment.overlapMs}ms B=${_standbyAudioPath ?? '?'}',
            );
            unawaited(_startAutomixSegment(cue, segment));
          } else {
            // 有 cue 但片段没赶上（渲染失败 / 装载超时）：退回固定 crossfade，
            // 出口和时长仍沿用引擎的结果，不改变时间轴。
            debugPrint('[PlayerCoordinator] AutoMix 片段未就绪，回退固定 crossfade');
            unawaited(_startTimeBasedCrossfade(cue.overlapMs));
          }
        }
        // cue 在时不再走「剩余 fadeMs」的旧触发：否则 overlap 比固定 fade
        // 短时，固定触发会在引擎选定的出口之前抢跑。
        return;
      }
      // 没有 cue（同曲循环 / 分析失败 / 还没算完）：只提前预载，不自行过渡，
      // 让既有的 loop / 自然播完路径接管。
      if (remaining <= preloadLead && !_standbyReady) {
        debugPrint('[PlayerCoordinator] 提前预加载下一首（AutoMix）');
        _triggerPreload();
      }
      return;
    }

    // ── 固定 crossfade（AutoMix 关闭时与改动前逐行一致）──────────────
    if (remaining <= fadeLead) {
      // 已到达过渡位置
      if (!_standbyReady) {
        // 窗口开了还没装好：立刻补装，就绪后 fade 会收紧到剩余时间
        debugPrint('[PlayerCoordinator] 过渡位置已到但standby未就绪，补触发预加载');
        _triggerPreload();
      } else {
        if (!_settingsManager.autoPlayNext) return;
        debugPrint('[PlayerCoordinator] 到达过渡位置，启动基于时间的Crossfade');
        _startTimeBasedCrossfade(fadeMs);
      }
    } else if (remaining <= preloadLead && !_standbyReady) {
      // 还没到过渡位置：提前预加载下一首
      debugPrint('[PlayerCoordinator] 提前预加载下一首');
      _triggerPreload();
    }
  }

  /// 启动 AutoMix 片段过渡。
  ///
  /// 与 [_startTimeBasedCrossfade] 的差别：时间轴（出口 / 片段时长 / B 的
  /// 接续点）全部来自引擎与已预渲染的片段，本方法只做「切索引 + 倒计时 +
  /// 调用播放器 + 失败回退」的编排。播放器返回 false 时（片段/待命流守卫
  /// 不满足、渲染段装载失败等）回退固定 crossfade，出口仍按 cue 的时长。
  Future<void> _startAutomixSegment(
    AutomixCue cue,
    AutomixSegment segment,
  ) async {
    if (pauseAfterCurrentTrack.value) return;
    if (_isCountdownActive) return;
    if (_hasPendingPlayIntent || !_standbyReady) return;
    // 暂停 / 停止边缘的位置事件会先到这里：此时切索引会把 UI 推到下一首而
    // 后端仍在 A（或已停），恢复播放后才自愈。直接不动。
    final state = _audioService.playerState.value;
    if (state is PlayerPaused ||
        state is PlayerIdle ||
        state is PlayerCompleted) {
      return;
    }

    // 触发严重迟到（系统挂起 / 卡顿）时片段已经对不上 A 的出声位置，甚至
    // 整个 overlap 都过完了：不走片段，交给固定 crossfade（它会把时长收紧到
    // 剩余时间）。
    final lateMs = _audioService.currentPosition.inMilliseconds - cue.exitMs;
    if (lateMs > segment.overlapMs - 500) {
      debugPrint(
        '[PlayerCoordinator] AutoMix 片段触发过晚（迟到 ${lateMs}ms），'
        '回退固定 crossfade',
      );
      await _startTimeBasedCrossfade(cue.overlapMs);
      return;
    }

    // 索引先切到待命曲目：UI / 通知 / 播放历史都以它为准（与 crossfade 一致）。
    // 过渡失败且回退也失败时要回滚，否则 EOF 会跳过下一首。
    final previousIndex = _playlistService.currentIndexSync;
    final previousMusic = _playlistService.currentMusic;
    final previousQuality = _audioService.actualQualityId.value;
    final nextIndex =
        _preloadedIndex ??
        _playlistService.getNextIndex(
          _audioService.playMode.value,
          random: _random,
        );
    if (nextIndex == null) return;
    _playlistService.setCurrentIndex(nextIndex);

    _crossfadeStartTime = DateTime.now();
    _activeCrossfadeMs = segment.overlapMs;
    _isCountdownActive = true;
    _countdownTimer?.cancel();
    _countdownTimer = Timer.periodic(const Duration(milliseconds: 100), (_) {
      _updateCountdownValue();
    });

    // 记下本次过渡开始时的播放意图：片段过渡是几秒级的长事务，期间用户
    // 切歌 / 暂停 / 停止都可能已把 active 换成别的东西，这里不能在看到一个
    // false 之后无脑回退 crossfade（会把新请求再打断一次）。
    final intent = _playIntentEpoch;

    var ok = false;
    try {
      // 服务层在第一个 await 之前就 swapPlayer，active 指向下一首，随后再静音
      // 预卷片段、对齐。这里紧接着把切歌对外上报。
      final transition = _audioService.executeAutomixSegment(
        overlapMs: segment.overlapMs,
        exitAt: Duration(milliseconds: cue.exitMs),
        continueAt: Duration(milliseconds: segment.continueMs),
      );
      _announceTransitionTrack();
      ok = await transition;
    } catch (e) {
      debugPrint('[PlayerCoordinator] AutoMix 片段过渡异常，回退固定 crossfade: $e');
      ok = false;
    }

    if (!ok) {
      final state = _audioService.playerState.value;
      final interrupted =
          intent != _playIntentEpoch ||
          _hasPendingPlayIntent ||
          state is PlayerIdle ||
          state is PlayerCompleted;
      if (interrupted) {
        // 被切歌 / 停止接管：不做回退，也不动已经交给新请求的状态。
        debugPrint('[PlayerCoordinator] AutoMix 片段过渡已被切歌/停止接管，放弃回退');
        _stopCountdown();
        return;
      }
      // 过渡一开始就 swap 了：失败若已回滚到旧曲，active 的 URL 会变回旧曲；
      // 若 active 仍是待命曲目（暂停停在接续点 / 收尾阶段报错），按成功收尾。
      final switched =
          _standbyAudioPath != null &&
          _audioService.currentAudioUrl == _standbyAudioPath;
      if (!switched) {
        if (state is PlayerPaused) {
          // 失败并回滚到旧曲后被暂停：保持停在旧曲，把提前上报的新曲信息
          // 恢复，不再启动回退过渡。
          debugPrint('[PlayerCoordinator] AutoMix 片段失败回滚后已暂停，保持旧曲');
          _stopCountdown();
          _restoreAnnouncedTrack(previousMusic, previousQuality);
          return;
        }
        debugPrint('[PlayerCoordinator] AutoMix 片段过渡未完成，回退固定 crossfade');
        try {
          await _audioService.executeCrossfade(cue.overlapMs);
        } catch (e) {
          // 两种过渡都失败：回滚索引后再收尾，避免 A 播到 EOF 时从已推进的
          // B 再前进一首（B 被整首跳过）。
          // 若 A 已经不在播从回滚后的索引显式切一次歌。
          debugPrint('[PlayerCoordinator] 回退固定 crossfade 失败，保持现状: $e');
          if (previousIndex != null &&
              _playlistService.currentIndexSync == nextIndex) {
            _playlistService.setCurrentIndex(previousIndex);
          }
          _clearPreloadState();
          _stopCountdown();
          _restoreAnnouncedTrack(previousMusic, previousQuality);
          if (!_audioService.isPlaying) {
            debugPrint('[PlayerCoordinator] 回退失败且无活动流，改走普通切歌');
            await _playCurrentTrack();
          }
          return;
        }
      } else if (state is PlayerPaused) {
        debugPrint('[PlayerCoordinator] AutoMix 片段过渡中暂停，已停在下一首接续点');
      } else {
        debugPrint('[PlayerCoordinator] AutoMix 片段过渡已切换完成（收尾报错），按成功收尾');
      }
    }

    debugPrint(
      '[PlayerCoordinator] AutoMix 片段过渡完成: '
      '${_playlistService.currentMusic?.title ?? '?'}',
    );

    // 听感已切到待命流；清预载状态时片段文件与第三播放器一并释放。
    _clearPreloadState();

    final currentMusic = _playlistService.currentMusic;
    if (currentMusic != null) {
      await _playlistService.addToPlayHistory(currentMusic);
    }

    _stopCountdown();
  }

  /// 过渡一开始（索引已推进、后端已 swapPlayer）就把切歌对外上报。
  void _announceTransitionTrack() {
    final music = _playlistService.currentMusic;
    if (music == null) return;
    final quality = _standbyQualityId;
    if (quality != null) _markActualQuality(quality);
    _notificationService.updateMediaInfo(music);
    _updateNotificationControls();
    _notificationService.sendCustomEvent({'type': 'trackChanged'});
  }

  /// 过渡失败回滚回旧曲后，把提前上报的新曲信息恢复成实际还在播的旧曲。
  void _restoreAnnouncedTrack(Music? previousMusic, String? previousQuality) {
    if (previousQuality != null) {
      _audioService.setActualQuality(previousQuality);
    }
    final music = previousMusic ?? _playlistService.currentMusic;
    if (music == null) return;
    _notificationService.updateMediaInfo(music);
    _updateNotificationControls();
    _notificationService.sendCustomEvent({'type': 'trackChanged'});
  }

  /// 启动基于时间的Crossfade切换
  ///
  /// [fadeMs] 为本次过渡的 fade 时长（毫秒），触发位置在「曲目结尾往前
  /// fadeMs」处（见 [_checkPreloadTrigger]）。若预加载比预期慢、真正开切时
  /// 剩余时间已不足 fadeMs，则收紧到剩余时间：fade-out 恰好落在曲目结尾，
  /// 既不吃掉结尾，也不会明显拖过 EOF（旧曲此时已切成 standby，其 EOF
  /// 会被状态机忽略，见 DualAudioService._recomputeAudioState）。
  Future<void> _startTimeBasedCrossfade(int fadeMs) async {
    // 定时关闭（播完整首）：抑制自动切换，等本曲自然播完
    if (pauseAfterCurrentTrack.value) return;

    if (_isCountdownActive) return;
    // 待命流必须仍对应队列里的下一首，否则宁可等 EOF 降级切歌。
    if (_hasPendingPlayIntent || !_standbyReady) return;

    // 剩余时间不足或已到结尾（预加载比预期慢）：放弃时间触发，交给
    // 播放完成路径在 EOF 处无缝切换
    final remainingMs =
        _audioService.currentDuration.inMilliseconds -
        _audioService.currentPosition.inMilliseconds;
    if (remainingMs <= 0) return;
    final actualMs = min(fadeMs, remainingMs);

    debugPrint('[PlayerCoordinator] 启动基于时间的Crossfade (${actualMs}ms)');

    final previousMusic = _playlistService.currentMusic;
    final previousQuality = _audioService.actualQualityId.value;
    final nextAudioPath = _audioService.standbyAudioUrl;

    try {
      // 使用预加载的索引，确保预加载和 crossfade 的歌曲一致
      final nextIndex =
          _preloadedIndex ??
          _playlistService.getNextIndex(
            _audioService.playMode.value,
            random: _random,
          );
      if (nextIndex != null) {
        _playlistService.setCurrentIndex(nextIndex);
      }

      // 记录开始时间与实际 fade 时长——倒计时展示认这份快照，
      // 过渡进行中改设置不影响本次过渡
      _crossfadeStartTime = DateTime.now();
      _activeCrossfadeMs = actualMs;
      _isCountdownActive = true;

      // 启动倒计时定时器（每100ms更新一次）
      _countdownTimer?.cancel();
      _countdownTimer = Timer.periodic(const Duration(milliseconds: 100), (_) {
        _updateCountdownValue();
      });

      // 立即执行crossfade：executeCrossfade 在第一个 await 前就 swapPlayer，
      // 随后立刻把切歌对外上报。
      final transition = _audioService.executeCrossfade(actualMs);
      _announceTransitionTrack();
      try {
        await transition;
      } catch (e) {
        // 过渡失败已由服务层回滚到旧曲时，把提前上报的信息恢复回去。
        final switched =
            nextAudioPath != null &&
            _audioService.currentAudioUrl == nextAudioPath;
        if (!switched) {
          _restoreAnnouncedTrack(previousMusic, previousQuality);
        }
        rethrow;
      }

      // crossfade完成后清理；听感已切换为预加载流。
      _clearPreloadState();
      final currentMusic = _playlistService.currentMusic;
      if (currentMusic != null) {
        await _playlistService.addToPlayHistory(currentMusic);
      }

      _stopCountdown();
    } catch (e) {
      debugPrint('[PlayerCoordinator] 时间触发Crossfade失败 $e');
      _stopCountdown();
    }
  }

  /// 更新倒计时值
  ///
  /// 认 [_activeCrossfadeMs] 这份启动时的快照，不现读设置：自动模式下
  /// fade 时长随曲目推导，中途改设置也不该让正在进行的过渡跳变。
  void _updateCountdownValue() {
    if (_crossfadeStartTime == null) return;
    final activeMs = _activeCrossfadeMs;
    if (activeMs == null) return;

    // 过渡窗口内用户可能已经暂停 / 停止：倒计时只能刷新 fade 子态，
    // 不能把状态机从 Paused / Idle / Buffering 拽回 Playing。
    if (_audioService.playerState.value is! PlayerPlaying) return;

    final elapsed = DateTime.now().difference(_crossfadeStartTime!);
    final remaining = Duration(milliseconds: activeMs) - elapsed;

    final secs = remaining.inSeconds <= 0 ? 0 : remaining.inSeconds;
    _audioService.setPlayerState(PlayerPlaying(fadeCountdown: secs));
  }

  /// 停止倒计时
  void _stopCountdown() {
    _countdownTimer?.cancel();
    _countdownTimer = null;
    _crossfadeStartTime = null;
    _activeCrossfadeMs = null;
    _isCountdownActive = false;
    // 清掉 fade 子态
    if (_audioService.playerState.value is PlayerPlaying) {
      _audioService.setPlayerState(PlayerPlaying());
    }
  }

  /// 触发预加载下一首
  Future<void> _triggerPreload() async {
    if (_isPreloading) return;
    _isPreloading = true;

    // 预加载跨多个网络 await，回来时要确认「下一首」还是同一首，
    // 否则会把旧队列的下一首装进待命播放器，等真到切歌时播错。
    final intent = _playIntentEpoch;
    final currentIndexAtStart = _playlistService.currentIndexSync;

    // AutoMix 配对分析里的 fromPath：必须在网络 await 之前取，回来时
    // active 可能已经换了（那时这条预载本身也要被上面的守卫丢掉）。
    final fromPath = _audioService.currentAudioUrl;

    try {
      // 获取下一首音乐
      final nextIndex = _playlistService.getNextIndex(
        _audioService.playMode.value,
        random: _random,
      );

      if (nextIndex == null) {
        return;
      }

      final playlist = _playlistService.currentPlaylist.value;
      final nextMusic = playlist[nextIndex];

      // 检查是否已经预加载过这首歌
      if (_hasValidPreload && _preloadedIndex == nextIndex) {
        return;
      }

      // 长音频走本地流任务起播；预加载会把整份文件下载进临时缓存，既慢又
      // 抢当前曲目的带宽。自然播完后仍会经由完成回调切到下一首（standby
      // 流任务留给后续阶段）。
      if (_audioStreamManager != null &&
          kAudioStreamPlaybackEnabled &&
          isLongAudioDuration(nextMusic.duration)) {
        if (_preloadSkippedFor == null ||
            !_sameTrack(_preloadSkippedFor!, nextMusic)) {
          _preloadSkippedFor = nextMusic;
          debugPrint('[PlayerCoordinator] 长音频不预加载，等待自然切换 ${nextMusic.title}');
        }
        return;
      }

      debugPrint('[PlayerCoordinator] 开始预加载下一首 ${nextMusic.title}');

      // 获取音频URL
      Music detailedMusic;
      if (nextMusic.cid.isNotEmpty) {
        detailedMusic = await _apiService.getVideoDetails(
          nextMusic.id,
          targetCid: nextMusic.cid,
        );
      } else {
        detailedMusic = await _apiService.getVideoDetails(nextMusic.id);
      }

      // 短音频保持整份下载到临时缓存；长音频已在上面跳过（standby 流任务
      // 只预取首块 / 前 N MB 的方案留到后续阶段）。
      final audio = await _apiService.getAudioUrl(
        detailedMusic,
        qualityId: _settingsManager.audioQuality,
      );
      if (!_isCurrentIntent(intent) ||
          currentIndexAtStart != _playlistService.currentIndexSync ||
          !_queueEntryMatches(nextIndex, nextMusic)) {
        debugPrint('[PlayerCoordinator] 预加载期间已切歌，丢弃 ${nextMusic.title}');
        return;
      }
      if (audio.path.isEmpty) {
        throw Exception('Failed to get audio URL');
      }

      // 新流开始装载，旧待命流的 ready 立即作废（就绪信号只认这一次装载）。
      _clearPreloadState();

      // 预加载到待命播放器
      await _audioService.preloadToStandby(audio.path);

      if (!_isCurrentIntent(intent) ||
          currentIndexAtStart != _playlistService.currentIndexSync ||
          !_queueEntryMatches(nextIndex, nextMusic)) {
        debugPrint('[PlayerCoordinator] 预加载完成时已切歌，丢弃 ${nextMusic.title}');
        // 只清刚装进去的那条流；不碰已经换角色的播放器。
        await _audioService.discardStandby(audio.path);
        return;
      }

      _preloadedMusic = detailedMusic;
      _preloadedIndex = nextIndex;
      _standbyQualityId = audio.qualityId;

      debugPrint('[PlayerCoordinator] 预加载成功');

      // 预载本身已就绪，AutoMix 的分析在后台跑（不 await，不让它阻塞预载
      // 就绪的时间点）。结果回来时整条链路可能已经换了，_prepareAutomixCue
      // 会重新校验意图；算不出 cue 就保持 _standbyCue 为 null，回退固定
      // crossfade。AutoMix 关闭时这一步整个不存在（零行为变化）。
      if (_automixOn) {
        unawaited(
          _prepareAutomixCue(
            intent,
            nextIndex,
            fromPath,
            audio.path,
            nextMusic,
          ),
        );
      }
    } catch (e) {
      debugPrint('[PlayerCoordinator] 预加载失败 $e');
      _clearPreloadState();
    } finally {
      _isPreloading = false;
    }
  }

  /// 后台为「当前曲 → 下一首」准备 AutoMix 过渡参数。
  ///
  /// 调用方不 await：分析与预载互不阻塞。这里的进度比 [_triggerPreload] 慢
  /// 得多（解码 + isolate 分析，秒级到几十秒），回来时整条链路可能早就换了
  /// ——必须重新校验意图 / 索引 / 队列项，过期就整段丢弃。否则上一轮的 cue
  /// 会被安到新的待命流上，B 从错误的入口秒起播。
  ///
  /// 拿不到 cue（服务自身失败 / 超时）时什么都不写：_standbyCue 保持 null，
  /// [_checkPreloadTrigger] 自然回退到原有固定 crossfade。
  Future<void> _prepareAutomixCue(
    int intent,
    int nextIndex,
    String? fromPath,
    String toPath,
    Music nextMusic,
  ) async {
    final automix = this.automix;
    // 没有当前曲路径就配对不了（例如刚启动、active 还没装载完成）。
    if (automix == null || fromPath == null || fromPath.isEmpty) return;
    // 分析期间用户可能把 AutoMix 关掉了：关掉后不再写 cue / 片段状态。
    if (!_settingsManager.automixEnabled) return;
    // 同一首（单曲循环时预载的就是当前曲）没有「A → B」可对齐：跳过 AutoMix，
    // 让原有 loop / 固定 crossfade 语义原样接管，不去猜一个入口点。
    if (fromPath == toPath) return;

    // 校验基准：await 之前取一次，回来对比。意图世代已经覆盖大部分切换，
    // 索引再挡一层「同一世代内队列被编辑 / 指针漂移」。
    final currentIndexAtStart = _playlistService.currentIndexSync;

    AutomixCue? cue;
    try {
      cue = await automix.prepareTransition(fromPath: fromPath, toPath: toPath);
    } catch (e) {
      // 接口约定失败返回 null；这里再兜一层，引擎的任何异常都不许冒到播放链路。
      debugPrint('[PlayerCoordinator] AutoMix 规划失败（回退固定 crossfade）: $e');
      return;
    }

    if (!_isCurrentIntent(intent) ||
        currentIndexAtStart != _playlistService.currentIndexSync ||
        !_queueEntryMatches(nextIndex, nextMusic)) {
      debugPrint('[PlayerCoordinator] AutoMix 计划已过期，丢弃 ${nextMusic.title}');
      return;
    }

    if (cue == null) {
      debugPrint('[PlayerCoordinator] AutoMix 无可用计划，使用固定 crossfade');
      return;
    }

    // 防御性校验：出口 / 入口 / 重叠必须落在合理范围。引擎侧已经夹过
    // 1.5–12 s，这里只挡明显非法的计划（例如 exit=0 会在任意位置立刻触发
    // 切歌）——宁可回退固定 crossfade，也不能让坏计划改变播放语义。
    if (cue.exitMs <= 0 || cue.entryMs < 0 || cue.overlapMs <= 0) {
      debugPrint('[PlayerCoordinator] AutoMix 计划参数非法，回退固定 crossfade: $cue');
      return;
    }

    // 与 _preloadedIndex / _preloadedMusic 成对写入：_clearPreloadState 会
    // 把它们一起清掉，保证 cue 永远只作用于它对应的那条待命流。
    _standbyAudioPath = toPath;
    _standbyCue = cue;
    // B 的入口点交给播放器：待命流若已就绪会立刻 seek，否则留到过渡开始
    // （_primeActive / _prerollActiveForHandoff）再统一处理。
    _audioService.setStandbyStart(Duration(milliseconds: cue.entryMs));
    debugPrint('[PlayerCoordinator] AutoMix 计划: $cue');

    // 计划已生效，接着后台渲染「A 尾 + B 头」的 EQ 片段。片段回来之前
    // 过渡仍然可以走固定 crossfade（cue 已就位），不会因为渲染慢而卡住切歌。
    unawaited(
      _prepareAutomixSegment(
        intent,
        nextIndex,
        fromPath,
        toPath,
        nextMusic,
        cue,
      ),
    );
  }

  /// 后台预渲染并装载 AutoMix 的 EQ 过渡片段。
  ///
  /// 片段是「A 的出口 + B 的入口」两段 48 kHz 立体声解码 → EQ 交叉 →
  /// limiter → 临时 WAV。它比分析轻，但仍然要 1–5 秒（桌面），所以放在
  /// 预载窗口里提前做，绝不阻塞 exit 触发。
  ///
  /// 任一环失败都只清掉片段（保留 cue，exit 处回退固定 crossfade）：
  /// 片段是增强项，不是过渡的必要条件。
  Future<void> _prepareAutomixSegment(
    int intent,
    int nextIndex,
    String fromPath,
    String toPath,
    Music nextMusic,
    AutomixCue cue,
  ) async {
    final service = automix;
    if (service == null || !_settingsManager.automixEnabled) return;
    final currentIndexAtStart = _playlistService.currentIndexSync;

    AutomixSegment? segment;
    try {
      segment = await service.prepareSegment(
        fromPath: fromPath,
        toPath: toPath,
        cue: cue,
      );
    } catch (e) {
      debugPrint('[PlayerCoordinator] AutoMix 片段预渲染失败（回退固定 crossfade）: $e');
      return;
    }
    if (segment == null) {
      debugPrint('[PlayerCoordinator] AutoMix 片段不可用，使用固定 crossfade');
      return;
    }

    // 渲染跨数秒：回来时意图 / 索引 / 队列项 / cue / AutoMix 开关任一变了，
    // 这份片段就作废（关掉开关的瞬间不应该再建第三播放器）。
    if (!_settingsManager.automixEnabled ||
        !_isCurrentIntent(intent) ||
        currentIndexAtStart != _playlistService.currentIndexSync ||
        !_queueEntryMatches(nextIndex, nextMusic) ||
        !identical(_standbyCue, cue)) {
      debugPrint('[PlayerCoordinator] AutoMix 片段已过期，丢弃 ${nextMusic.title}');
      service.releaseSegment(segment);
      return;
    }

    try {
      await _audioService.preloadSegment(segment.path);
    } catch (e) {
      debugPrint('[PlayerCoordinator] AutoMix 片段装载失败（回退固定 crossfade）: $e');
      service.releaseSegment(segment);
      return;
    }

    // 装载也是 await：期间用户可能已经切歌 / 关了 AutoMix。
    if (!_settingsManager.automixEnabled ||
        !_isCurrentIntent(intent) ||
        !identical(_standbyCue, cue)) {
      debugPrint('[PlayerCoordinator] AutoMix 片段装载完成时已过期，丢弃');
      unawaited(
        _audioService.discardSegment().whenComplete(() {
          service.releaseSegment(segment!);
        }),
      );
      return;
    }

    _standbySegment = segment;
    debugPrint(
      '[PlayerCoordinator] AutoMix 片段就绪: '
      '${segment.overlapMs}ms, 接续点 ${segment.continueMs}ms, mode=${segment.mode}',
    );
  }

  /// 处理播放完成事件
  Future<void> _handlePlaybackCompleted() async {
    if (_isHandlingCompletion) return;
    _isHandlingCompletion = true;

    // 如果正在倒计时中，说明已由时间触发处理完成事件，忽略此回调
    if (_isCountdownActive) {
      debugPrint('[PlayerCoordinator] 忽略完成事件（已由时间触发处理）');
      _isHandlingCompletion = false;
      return;
    }

    // 用户刚选了新歌、新流还在取 / 装载：此刻的 EOF 来自上一首，
    // 不能据此再把索引推到下下首。
    if (_hasPendingPlayIntent) {
      debugPrint('[PlayerCoordinator] 忽略完成事件（切歌请求仍在装载）');
      _isHandlingCompletion = false;
      return;
    }

    try {
      // 吞掉「播完暂停」后 pause() 在 completed 状态下触发的重复完成事件
      final appliedAt = _sleepPauseAppliedAt;
      if (appliedAt != null &&
          DateTime.now().difference(appliedAt) <
              const Duration(milliseconds: 800)) {
        debugPrint('[PlayerCoordinator] 忽略定时暂停后的重复完成事件');
        return;
      }

      // 定时关闭（播完本曲）：当前曲目播完即暂停，不再自动切歌
      if (pauseAfterCurrentTrack.value) {
        debugPrint('[PlayerCoordinator] 定时关闭：当前歌曲播放完毕，暂停播放');
        pauseAfterCurrentTrack.value = false;
        _sleepPauseAppliedAt = DateTime.now();
        await _audioService.pause();
        _updateNotificationControls();
        return;
      }

      // 检查播放列表是否为空
      final playlist = _playlistService.currentPlaylist.value;
      if (playlist.isEmpty) {
        return;
      }

      final playMode = _audioService.playMode.value;
      // 定时关闭可能在本回调的 await 期间到点接管（pauseForSleepTimer 会
      // 递增意图世代）：loop 分支 seek 完先确认没被接管，再决定是否 resume。
      final completionIntent = _playIntentEpoch;

      var trackEventSent = false;
      if (playMode == PlayMode.loop) {
        // 单曲循环:直接重播
        await _audioService.seek(Duration.zero);
        if (!_isCurrentIntent(completionIntent)) return;
        await _audioService.resume();
      } else if (!_automixOn &&
          _settingsManager.crossfadeEnabled &&
          _standbyReady) {
        // 启用crossfade且standby就绪:执行无缝切换
        // （AutoMix 开启时不在 EOF 处补 crossfade：正常过渡已在 exit 处
        // 完成；走到这里说明片段链路失败，交给普通切歌，不混用两种过渡。）
        if (!_settingsManager.autoPlayNext) return;
        debugPrint('[PlayerCoordinator] 执行Crossfade切换');

        final previousMusic = _playlistService.currentMusic;
        final previousQuality = _audioService.actualQualityId.value;
        final nextAudioPath = _audioService.standbyAudioUrl;

        // 使用预加载的索引，确保预加载和 crossfade 的歌曲一致
        final nextIndex =
            _preloadedIndex ??
            _playlistService.getNextIndex(playMode, random: _random);
        if (nextIndex != null) {
          _playlistService.setCurrentIndex(nextIndex);
        }

        // 执行crossfade（fade 时长实时结算：自动模式按刚播完的曲目时长推导）。
        final transition = _audioService.executeCrossfade(_effectiveFadeMs);
        _announceTransitionTrack();
        trackEventSent = true;
        try {
          await transition;
        } catch (e) {
          final switched =
              nextAudioPath != null &&
              _audioService.currentAudioUrl == nextAudioPath;
          if (!switched) {
            _restoreAnnouncedTrack(previousMusic, previousQuality);
          }
          rethrow;
        }

        // 更新预加载状态；听感已切换为预加载流。
        _clearPreloadState();
        final currentMusic = _playlistService.currentMusic;
        if (currentMusic != null) {
          await _playlistService.addToPlayHistory(currentMusic);
        }
      } else {
        // 降级:普通切换
        if (!_settingsManager.autoPlayNext) return;
        debugPrint('[PlayerCoordinator] 降级为普通切换');
        await _playNextDebounced(auto: true);
      }

      if (!trackEventSent) {
        _notificationService.sendCustomEvent({'type': 'trackChanged'});
      }
    } catch (e) {
      debugPrint('[PlayerCoordinator] 处理播放完成失败 $e');
    } finally {
      _isHandlingCompletion = false;
    }
  }

  // ============ Roam 相关方法 ============

  /// 进入漫游模式：以 [playlistId] 歌单为种子，清空当前队列后从首曲开始播放，
  /// 后续按 [_checkRoamRefill] 懒加载相关歌曲。
  ///
  /// 行为：
  /// - 清空当前播放列表（接受丢失当前进度，符合 网易云/Spotify RF 的 UX）
  /// - 加载歌单所有歌曲（系统 favorites / 用户自建歌单）
  /// - 从 currentIndex = 0 开始播放
  /// - 创建 [_RoamSession] 激活懒加载，并把播放模式固定为顺序播放
  ///
  /// 空歌单保护：歌单为空时直接 return，不创建 session、不抛错。
  Future<void> startRoam(String playlistId, RoamStyle style) async {
    // 先停掉当前播放（防 crossfade 残留状态污染新队列）
    _cancelPendingPlayIntent();
    await _audioService.stop();
    _clearPreloadState();
    await clearPlaylist();

    // 加载种子歌曲
    final List<Music> seeds;
    if (playlistId == 'favorites') {
      seeds = await _playlistService.getSystemPlaylistSongs('favorites');
    } else {
      seeds = await _playlistService.loadPlaylistSongs(playlistId);
    }
    if (seeds.isEmpty) {
      debugPrint('[PlayerCoordinator] startRoam: empty playlist $playlistId');
      return;
    }

    await _playlistService.addAllToPlaylist(seeds);
    _playlistService.setCurrentIndex(0);

    _setRoamSession(
      _RoamSession(
        style: style,
        refillThreshold: _settingsManager.roamRefillThreshold,
        seeds: seeds,
      ),
    );

    await _playCurrentTrack();
    debugPrint(
      '[PlayerCoordinator] roam started from $playlistId, style=$style',
    );
  }

  /// 应用漫游播放列表（供 onboarding 完成步骤使用）。
  ///
  /// 与 [startRoam] 的区别：
  /// - 不再从歌单加载种子，调用方已准备好完整播放列表 [songs]（种子 + 推荐 shuffle 后）。
  /// - 显式传入用户挑选的 [seeds]（数量 = 1 或 3），用于续杯时的多种子拉取。
  Future<void> applyRoamPlaylist({
    required List<Music> songs,
    required RoamStyle style,
    required List<Music> seeds,
  }) async {
    // 先停掉当前播放（防 crossfade 残留状态污染新队列）
    _cancelPendingPlayIntent();
    await _audioService.stop();
    _clearPreloadState();
    await clearPlaylist();

    if (songs.isEmpty) {
      debugPrint('[PlayerCoordinator] applyRoamPlaylist: empty songs');
      return;
    }

    await _playlistService.addAllToPlaylist(songs);
    _playlistService.setCurrentIndex(0);

    _setRoamSession(
      _RoamSession(
        style: style,
        refillThreshold: _settingsManager.roamRefillThreshold,
        seeds: seeds,
      ),
    );

    await _playCurrentTrack();
    debugPrint(
      '[PlayerCoordinator] roam applied: ${songs.length} songs, ${seeds.length} seeds, style=$style',
    );
  }

  /// 退出漫游模式：停用 session，播放模式切回顺序播放，队列保留。
  void stopRoam() {
    if (_roamSession == null) return;
    _setRoamSession(null);
    debugPrint('[PlayerCoordinator] roam stopped');
  }

  /// 统一的漫游会话写入点：切换会话并同步 [roamingNotifier]。
  ///
  /// 所有漫游会话变更都必须走这里，否则漫游 UI 会与实际状态脱节。
  /// 进入与退出都强制回到 [PlayMode.sequential]。
  void _setRoamSession(_RoamSession? session) {
    if (identical(_roamSession, session)) return;
    _roamSession = session;
    roamingNotifier.value = session != null;
    _audioService.setPlayMode(PlayMode.sequential);
  }

  /// 采用远端对端推送的队列到本机播放（同步面板的「跟随此设备」）。
  ///
  /// 语义：本机在此动作里是**被控端**，跟随主控端（对端）播放。
  ///
  /// 与 [applyRoamPlaylist] 的区别：
  /// - 不建立漫游会话，并先走 [stopRoam] 退出正在进行的漫游：否则续杯会往
  ///   跟随队列里追加推荐曲，本机就跟不住主控端的队列了（漫游 UI 也会因为
  ///   [roamingNotifier] 自动刷新）。
  /// - 从 [index] 开始播（远端当前播到第几首），越界回落到第 0 首。
  /// - [songs] 为空（公共只读会话不推送队列）时不做任何事，由调用方提示。
  Future<void> adoptRemotePlaylist({
    required List<Music> songs,
    int index = 0,
  }) async {
    if (songs.isEmpty) return;
    stopRoam();
    await clearPlaylist();
    await _playlistService.addAllToPlaylist(songs);
    _playlistService.setCurrentIndex(
      index >= 0 && index < songs.length ? index : 0,
    );
    await _playCurrentTrack();
    debugPrint(
      '[PlayerCoordinator] adopted remote playlist: ${songs.length} songs, index=$index',
    );
  }

  /// 检查队列余量，触发 roam 懒加载。
  ///
  /// 由 [_onCurrentIndexChanged] 在每次曲目切换时调用。
  /// 也可在 startRoam 后立即调一次（用户切换歌单后立刻预填）。
  void _checkRoamRefill() {
    final session = _roamSession;
    if (session == null || _roamFetchInFlight) return;
    final idx = _playlistService.currentIndexSync;
    if (idx == null) return;

    final playlist = _playlistService.currentPlaylist.value;
    final remaining = playlist.length - idx - 1;
    if (remaining < session.refillThreshold) {
      _triggerRoamFetch();
    }
  }

  /// 拉一批候选歌曲并追加到当前队列。
  ///
  /// 多种子 refill：
  /// - 主种子 = 当前播放的歌曲
  /// - 副种子 = 从 session.seeds 中随机抽 1 颗（避免与当前曲重复）
  /// - 两个种子并发 fetchBatch(size: 2) → 合并 → shuffle → take 4
  /// - `_roamFetchInFlight` 防重入
  /// - 失败 / 0 候选：debugPrint 留痕，下次 currentIndex 变化再用新 seed 重试
  Future<void> _triggerRoamFetch() async {
    final session = _roamSession;
    final current = _playlistService.currentMusic;
    if (session == null || current == null) return;

    // 副种子：从 session.seeds 中随机抽 1 颗（剔除与 currentMusic 同一首的）
    final pool = session.seeds.where((s) => !s.sameTrackAs(current)).toList();
    final companion = pool.isNotEmpty
        ? pool[_random.nextInt(pool.length)]
        : null;
    final seeds = companion != null && !companion.sameTrackAs(current)
        ? [current, companion]
        : [current];

    _roamFetchInFlight = true;
    try {
      final futures = seeds.map(
        (s) =>
            _roamingService.fetchBatch(seed: s, style: session.style, size: 2),
      );
      final batches = await Future.wait(futures);
      final merged = batches.expand((l) => l).toList()..shuffle(_random);
      final unique = _dedupByIdCid(merged).take(4).toList();
      if (unique.isNotEmpty) {
        await _playlistService.addAllToPlaylist(unique);
        debugPrint(
          '[PlayerCoordinator] roam refilled +${unique.length} (seeds=${seeds.length}, style=${session.style.name})',
        );
      } else {
        debugPrint('[PlayerCoordinator] roam refill: 0 candidates');
      }
    } catch (e) {
      debugPrint('[PlayerCoordinator] roam refill failed: $e');
    } finally {
      _roamFetchInFlight = false;
    }
  }

  /// 按 (bvid, cid) 去重；空 cid 视为通配。
  List<Music> _dedupByIdCid(List<Music> list) {
    final out = <Music>[];
    for (final m in list) {
      if (!out.any((e) => _sameTrack(e, m))) out.add(m);
    }
    return out;
  }

  /// 音频状态变化处理
  void _onAudioStateChanged(AudioState state) {
    _updateNotificationControls();
  }

  /// 播放位置变化处理
  void _onPositionChanged(Duration position) {
    _updateNotificationControls();
    // 检查预加载触发
    _checkPreloadTrigger();
  }

  /// 播放模式变化处理
  void _onPlayModeChanged() {
    _notificationService.sendCustomEvent({
      'type': 'playModeChanged',
      'mode': _audioService.playMode.value.index,
    });
  }

  /// 播放列表变化处理
  void _onPlaylistChanged() {
    _updateNotificationControls();
  }

  /// 收藏列表变化处理
  void _onFavoritesChanged() {
    _updateNotificationControls();
  }

  /// 当前索引变化处理
  void _onCurrentIndexChanged() {
    _updateNotificationControls();
    // 每次曲目切换都检查队列余量，触发 roam refill（如果激活）
    _checkRoamRefill();
  }

  /// 更新通知控制按钮
  void _updateNotificationControls() {
    final playlist = _playlistService.currentPlaylist.value;
    final currentIndex = _playlistService.currentIndexSync;
    final currentMusic = _playlistService.currentMusic;

    final controls = _notificationService.getMediaControls(
      hasPlaylist: playlist.isNotEmpty,
      currentIndex: currentIndex,
      playlistLength: playlist.length,
      isPlaying: _audioService.isPlaying,
      isFavorite:
          currentMusic != null && _playlistService.isFavorite(currentMusic),
    );

    _notificationService.updatePlaybackState(
      playing: _audioService.isPlaying,
      position: _audioService.currentPosition,
      // 首次填上真实缓冲位置（mpv demuxer-cache-time）；换引擎前这里恒为
      // Duration.zero。
      bufferedPosition: _audioService.currentBufferedPosition,
      controls: controls,
    );
  }

  // ============ Getters ============

  /// 获取当前播放状态（PlayerState sealed class）
  ValueListenable<PlayerState> get playerState => _audioService.playerState;

  /// 获取当前播放位置
  ValueListenable<Duration> get position => _audioService.position;

  /// 获取当前音频时长
  ValueListenable<Duration> get duration => _audioService.duration;

  /// 获取当前播放模式
  ValueListenable<PlayMode> get playMode => _audioService.playMode;

  /// 当前是否处于漫游模式。
  bool get isRoaming => _roamSession != null;

  /// 当前漫游会话的风格档位。
  RoamStyle? get roamStyle => _roamSession?.style;

  /// 当前漫游会话的续杯阈值（仅当 [isRoaming] 为 true 时有意义）。
  int? get roamRefillThreshold => _roamSession?.refillThreshold;

  /// 当前漫游会话的用户挑选种子（1 颗 lowData / 3 颗 normal）。
  ///
  /// 仅当 [isRoaming] 为 true 时有意义。用于续杯的多种子拉取。
  List<Music> get roamSeeds => _roamSession?.seeds ?? const [];

  /// 获取当前播放的音乐
  Music? get currentMusic => _playlistService.currentMusic;

  /// 获取播放列表
  ValueListenable<List<Music>> get playlist => _playlistService.currentPlaylist;

  /// 当前播放索引（ValueListenable，用于监听切歌）
  ValueListenable<int?> get currentIndexNotifier =>
      _playlistService.currentIndex;

  /// 获取播放历史
  ValueListenable<List<Music>> get playHistory => _playlistService.playHistory;

  /// 获取收藏列表
  ValueListenable<List<Music>> get favorites => _playlistService.favorites;

  /// 获取是否正在播放
  bool get isPlaying => _audioService.isPlaying;

  /// 获取当前播放索引
  int? get currentIndex => _playlistService.currentIndexSync;

  /// 获取播放列表长度
  int get playlistLength => _playlistService.playlistLength;

  /// 获取播放进度百分比
  double get progressPercentage => _audioService.progressPercentage;

  /// 记录实际命中的流音质；试看流额外触发一次 UI 提示。
  ///
  /// 首次播放与 crossfade / 预加载换入都走这里，保证试看曲无论从哪条路径
  /// 开始出声都会提示一次。
  void _markActualQuality(String qualityId) {
    _audioService.setActualQuality(qualityId);
    if (qualityId == kPreviewQualityId) {
      chargePreviewNotice.value++;
    }
  }

  /// 释放资源
  Future<void> dispose() async {
    _cancelPendingPlayIntent();
    _audioService.onPlaybackCompleted = null;
    _audioService.onPositionChanged = null;
    _audioService.onStateChanged = null;

    _audioService.playMode.removeListener(_onPlayModeChanged);
    _playlistService.currentPlaylist.removeListener(_onPlaylistChanged);
    _playlistService.currentIndex.removeListener(_onCurrentIndexChanged);
    _playlistService.favorites.removeListener(_onFavoritesChanged);

    _cancelDebouncedSwitch();
    _countdownTimer?.cancel();
    pauseAfterCurrentTrack.dispose();
    roamingNotifier.dispose();
    chargePreviewNotice.dispose();
    // 释放 AutoMix 片段文件并收起第三播放器（best effort）。
    _clearPreloadState();
    _audioService.onActiveSourceError = null;
    _activeRemoteMusic = null;
    await _releaseActiveStreamSession();
    await _audioService.dispose();
    await _playlistService.dispose();
  }
}

enum _PlaybackSourceKind { local, stream, download, cancelled }

/// `_playCurrentTrack` 解析出的本次播放源。
///
/// 在线源只分两种：已经发布成本地 HTTP 的流任务，和流端点不可用时直接跑
/// 整份缓存的下载句柄。两者都不把 CDN URL 交给 mpv。
final class _PlaybackSource {
  const _PlaybackSource.local(this.path, this.qualityId)
    : kind = _PlaybackSourceKind.local,
      resolution = null,
      session = null;

  const _PlaybackSource.stream(
    this.path,
    this.qualityId, {
    required this.resolution,
    required this.session,
  }) : kind = _PlaybackSourceKind.stream;

  const _PlaybackSource.download(this.resolution, this.qualityId)
    : kind = _PlaybackSourceKind.download,
      path = '',
      session = null;

  const _PlaybackSource.cancelled()
    : kind = _PlaybackSourceKind.cancelled,
      path = '',
      qualityId = '',
      resolution = null,
      session = null;

  /// 本地路径或 loopback URL；整份缓存时为空。
  final String path;

  final String qualityId;

  final _PlaybackSourceKind kind;

  /// 在线源的解析结果；本地源为空。流失败后用它重跑整份缓存。
  final AudioStreamResolution? resolution;

  /// 流任务会话；本地 / 整份缓存为空。
  final AudioStreamSession? session;

  bool get cancelled => kind == _PlaybackSourceKind.cancelled;

  bool get isStream => kind == _PlaybackSourceKind.stream;

  bool get isDownload => kind == _PlaybackSourceKind.download;

  bool get isRemote => isStream || isDownload;

  Future<void> releaseStream() async {
    await session?.release();
  }
}
