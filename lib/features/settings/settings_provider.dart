import 'package:flutter/foundation.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import 'package:bilimusic/app/app_providers.dart';
import 'package:bilimusic/core/storage/cache_manager.dart';
import 'package:bilimusic/features/settings/settings_manager.dart';

final _settingsManagerProvider = settingsManagerProvider;

@immutable
class SettingsState {
  final bool notificationsEnabled;
  final String appearance;
  final String theme;
  final bool autoPlayNext;

  /// 退出时是否记忆当前曲目与播放位置，并在启动时恢复。
  final bool rememberPlaybackPosition;

  /// 竖屏下是否在详情页之外的其他页面也显示迷你播放器。
  final bool alwaysShowMiniPlayer;
  final bool showLyrics;

  /// 桌面歌词是否点击穿透（锁定）。关闭后可以拖动。
  final bool desktopLyricsClickThrough;

  /// 详情页背景样式：`solid` / `blur` / `fluid`。
  final String detailBackgroundStyle;
  final bool blurEffect;
  final String audioQuality;

  /// AutoMix（Beta）：自动选过渡点、用分频段 EQ 片段完成过渡。
  /// 与 [crossfadeEnabled] 互斥，互斥由 SettingsManager 的 setter 保证。
  final bool automixEnabled;
  final bool crossfadeEnabled;
  final int crossfadeDuration;

  /// 自动过渡：过渡位置与时长按曲目时长推导，忽略 [crossfadeDuration]。
  final bool crossfadeAuto;
  final int preloadSeconds;
  final String lanSyncMode;
  final String lanSyncDeviceName;
  final String closeBehavior;

  /// 本地 RPC（本机 JSON-RPC over WebSocket）开关，默认关闭。
  final bool localRpcEnabled;

  /// 标题过滤开关与用户自定义规则（正则源码）。
  final bool titleMetaFilterEnabled;
  final List<String> titleFilterRules;

  /// 音乐 / 图片缓存上限（MB）。超出后按最久未用淘汰，单位与落盘值一致。
  final int musicCacheLimitMb;
  final int imageCacheLimitMb;

  // 音频输出四项 + 免责说明。
  //
  // 四项的唯一写入口是 PlayerCoordinator（先落 SettingsManager 再推
  // A/B 两路播放器），UI 走`audioOutputCommandsProvider`；manager
  //`notifyListeners` 之后[_onManagerChanged] 会把新值带回来。
  // 协议闸门例外——它不进引擎，由 [SettingsNotifier.acceptAudioOutputDisclaimer] 直接委托 manager。
  final bool audioOutputDisclaimerAccepted;
  final int audioDelayMs;
  final bool audioExclusive;
  final int audioSampleRate;
  final String audioDeviceName;

  const SettingsState({
    this.notificationsEnabled = true,
    this.appearance = 'system',
    this.theme = 'lucent',
    this.autoPlayNext = true,
    this.rememberPlaybackPosition = false,
    this.alwaysShowMiniPlayer = true,
    this.showLyrics = true,
    this.desktopLyricsClickThrough = true,
    this.detailBackgroundStyle = 'fluid',
    this.blurEffect = false,
    this.audioQuality = '30280',
    this.automixEnabled = false,
    this.crossfadeEnabled = false,
    this.crossfadeDuration = 3000,
    this.crossfadeAuto = false,
    this.preloadSeconds = 10,
    this.lanSyncMode = 'off',
    this.lanSyncDeviceName = '',
    this.closeBehavior = 'prompt',
    this.localRpcEnabled = false,
    this.titleMetaFilterEnabled = false,
    this.titleFilterRules = const [],
    this.musicCacheLimitMb = 512,
    this.imageCacheLimitMb = 256,
    this.audioOutputDisclaimerAccepted = false,
    this.audioDelayMs = 0,
    this.audioExclusive = false,
    this.audioSampleRate = 0,
    this.audioDeviceName = '',
  });

  SettingsState copyWith({
    bool? notificationsEnabled,
    String? appearance,
    String? theme,
    bool? autoPlayNext,
    bool? rememberPlaybackPosition,
    bool? alwaysShowMiniPlayer,
    bool? showLyrics,
    bool? desktopLyricsClickThrough,
    String? detailBackgroundStyle,
    bool? blurEffect,
    String? audioQuality,
    bool? automixEnabled,
    bool? crossfadeEnabled,
    int? crossfadeDuration,
    bool? crossfadeAuto,
    int? preloadSeconds,
    String? lanSyncMode,
    String? lanSyncDeviceName,
    String? closeBehavior,
    bool? localRpcEnabled,
    bool? titleMetaFilterEnabled,
    List<String>? titleFilterRules,
    int? musicCacheLimitMb,
    int? imageCacheLimitMb,
    bool? audioOutputDisclaimerAccepted,
    int? audioDelayMs,
    bool? audioExclusive,
    int? audioSampleRate,
    String? audioDeviceName,
  }) {
    return SettingsState(
      notificationsEnabled: notificationsEnabled ?? this.notificationsEnabled,
      appearance: appearance ?? this.appearance,
      theme: theme ?? this.theme,
      autoPlayNext: autoPlayNext ?? this.autoPlayNext,
      rememberPlaybackPosition:
          rememberPlaybackPosition ?? this.rememberPlaybackPosition,
      alwaysShowMiniPlayer: alwaysShowMiniPlayer ?? this.alwaysShowMiniPlayer,
      showLyrics: showLyrics ?? this.showLyrics,
      desktopLyricsClickThrough:
          desktopLyricsClickThrough ?? this.desktopLyricsClickThrough,
      detailBackgroundStyle:
          detailBackgroundStyle ?? this.detailBackgroundStyle,
      blurEffect: blurEffect ?? this.blurEffect,
      audioQuality: audioQuality ?? this.audioQuality,
      automixEnabled: automixEnabled ?? this.automixEnabled,
      crossfadeEnabled: crossfadeEnabled ?? this.crossfadeEnabled,
      crossfadeDuration: crossfadeDuration ?? this.crossfadeDuration,
      crossfadeAuto: crossfadeAuto ?? this.crossfadeAuto,
      preloadSeconds: preloadSeconds ?? this.preloadSeconds,
      lanSyncMode: lanSyncMode ?? this.lanSyncMode,
      lanSyncDeviceName: lanSyncDeviceName ?? this.lanSyncDeviceName,
      closeBehavior: closeBehavior ?? this.closeBehavior,
      localRpcEnabled: localRpcEnabled ?? this.localRpcEnabled,
      titleMetaFilterEnabled:
          titleMetaFilterEnabled ?? this.titleMetaFilterEnabled,
      titleFilterRules: titleFilterRules ?? this.titleFilterRules,
      musicCacheLimitMb: musicCacheLimitMb ?? this.musicCacheLimitMb,
      imageCacheLimitMb: imageCacheLimitMb ?? this.imageCacheLimitMb,
      audioOutputDisclaimerAccepted:
          audioOutputDisclaimerAccepted ?? this.audioOutputDisclaimerAccepted,
      audioDelayMs: audioDelayMs ?? this.audioDelayMs,
      audioExclusive: audioExclusive ?? this.audioExclusive,
      audioSampleRate: audioSampleRate ?? this.audioSampleRate,
      audioDeviceName: audioDeviceName ?? this.audioDeviceName,
    );
  }

  /// 从 manager 拉一份完整快照。[build] 与 [_onManagerChanged] 共用，
  /// 否则加字段时两处必然漏一边。
  factory SettingsState.fromManager(SettingsManager s) {
    return SettingsState(
      notificationsEnabled: s.notificationsEnabled,
      appearance: s.appearance,
      theme: s.theme,
      autoPlayNext: s.autoPlayNext,
      rememberPlaybackPosition: s.rememberPlaybackPosition,
      alwaysShowMiniPlayer: s.alwaysShowMiniPlayer,
      showLyrics: s.showLyrics,
      desktopLyricsClickThrough: s.desktopLyricsClickThrough,
      detailBackgroundStyle: s.detailBackgroundStyle,
      blurEffect: s.blurEffect,
      audioQuality: s.audioQuality,
      automixEnabled: s.automixEnabled,
      crossfadeEnabled: s.crossfadeEnabled,
      crossfadeDuration: s.crossfadeDuration,
      crossfadeAuto: s.crossfadeAuto,
      preloadSeconds: s.preloadSeconds,
      lanSyncMode: s.lanSyncMode,
      lanSyncDeviceName: s.lanSyncDeviceName,
      closeBehavior: s.closeBehavior,
      localRpcEnabled: s.localRpcEnabled,
      titleMetaFilterEnabled: s.titleMetaFilterEnabled,
      titleFilterRules: [for (final rule in s.titleFilterRules) rule.source],
      musicCacheLimitMb: s.musicCacheLimitMb,
      imageCacheLimitMb: s.imageCacheLimitMb,
      audioOutputDisclaimerAccepted: s.audioOutputDisclaimerAccepted,
      audioDelayMs: s.audioDelayMs,
      audioExclusive: s.audioExclusive,
      audioSampleRate: s.audioSampleRate,
      audioDeviceName: s.audioDeviceName,
    );
  }
}

class SettingsNotifier extends Notifier<SettingsState> {
  @override
  SettingsState build() {
    final s = ref.read(_settingsManagerProvider);
    s.addListener(_onManagerChanged);
    ref.onDispose(() => s.removeListener(_onManagerChanged));
    return SettingsState.fromManager(s);
  }

  void _onManagerChanged() {
    state = SettingsState.fromManager(ref.read(_settingsManagerProvider));
  }

  /// 委托给 SettingsManager：开关的内存缓存由 manager 持有，
  /// manager notify 之后由 [_onManagerChanged] 把新状态带回来。
  Future<void> setNotificationsEnabled(bool value) async {
    await ref.read(_settingsManagerProvider).setNotificationsEnabled(value);
  }

  /// 委托给 SettingsManager 落盘并刷新其内存缓存：
  /// PlayerCoordinator 每次播放都读 manager.audioQuality，必须保证最新。
  Future<void> setAudioQuality(String? value) async {
    if (value == null) return;
    await ref.read(_settingsManagerProvider).setAudioQuality(value);
  }

  Future<void> setAppearance(String? value) async {
    if (value == null) return;
    await ref.read(_settingsManagerProvider).setAppearance(value);
  }

  Future<void> setTheme(String? value) async {
    if (value == null) return;
    await ref.read(_settingsManagerProvider).setTheme(value);
  }

  /// 委托给 SettingsManager：manager notify 之后
  /// [_onManagerChanged] 会把新状态带回来。
  Future<void> setAutoPlayNext(bool value) async {
    await ref.read(_settingsManagerProvider).setAutoPlayNext(value);
  }

  Future<void> setRememberPlaybackPosition(bool value) async {
    await ref.read(_settingsManagerProvider).setRememberPlaybackPosition(value);
  }

  Future<void> setAlwaysShowMiniPlayer(bool value) async {
    await ref.read(_settingsManagerProvider).setAlwaysShowMiniPlayer(value);
  }

  Future<void> setShowLyrics(bool value) async {
    await ref.read(_settingsManagerProvider).setShowLyrics(value);
  }

  Future<void> setDesktopLyricsClickThrough(bool value) async {
    await ref
        .read(_settingsManagerProvider)
        .setDesktopLyricsClickThrough(value);
  }

  Future<void> setDetailBackgroundStyle(String? value) async {
    if (value == null) return;
    await ref.read(_settingsManagerProvider).setDetailBackgroundStyle(value);
  }

  Future<void> setBlurEffect(bool value) async {
    await ref.read(_settingsManagerProvider).setBlurEffect(value);
  }

  /// 同意音频输出页的免责说明。不进引擎，直接委托 manager 落盘
  /// （同 [setCloseBehavior] 的「委托 + 刷新其内存缓存」写法），
  /// manager notify 之后 [_onManagerChanged] 会把新状态带回来。
  Future<void> acceptAudioOutputDisclaimer() async {
    await ref
        .read(_settingsManagerProvider)
        .setAudioOutputDisclaimerAccepted(true);
  }

  /// 委托给 SettingsManager：
  /// PlayerCoordinator 每次触发过渡都读 manager.crossfadeEnabled /
  /// crossfadeDuration / preloadSeconds 的内存缓存。
  Future<void> setCrossfadeEnabled(bool value) async {
    await ref.read(_settingsManagerProvider).setCrossfadeEnabled(value);
  }

  /// 委托给 SettingsManager：AutoMix 与 crossfade 的互斥由 manager 保证
  /// （开启任一即关闭另一个），UI 只镜像；manager notify 之后
  /// [_onManagerChanged] 会把新状态带回来。
  Future<void> setAutomixEnabled(bool value) async {
    await ref.read(_settingsManagerProvider).setAutomixEnabled(value);
  }

  /// 委托给 SettingsManager：夹取范围（1–10 秒）与「时长不得超过预加载
  /// 时间」的不变量由 manager 统一维护。
  Future<void> setCrossfadeDuration(int value) async {
    await ref.read(_settingsManagerProvider).setCrossfadeDuration(value);
  }

  /// 委托给 SettingsManager。
  Future<void> setCrossfadeAuto(bool value) async {
    await ref.read(_settingsManagerProvider).setCrossfadeAuto(value);
  }

  /// 委托给 SettingsManager：夹取范围（5–30 秒）与「不得小于淡入淡出
  /// 时长」的不变量由 manager 统一维护。
  Future<void> setPreloadSeconds(int value) async {
    await ref.read(_settingsManagerProvider).setPreloadSeconds(value);
  }

  /// 委托给 SettingsManager（理由见 [setAutoPlayNext]）：
  /// LanSyncService 监听 manager 的 notifyListeners 在运行时切换模式。
  Future<void> setLanSyncMode(String? value) async {
    if (value == null) return;
    await ref.read(_settingsManagerProvider).setLanSyncMode(value);
  }

  Future<void> setLanSyncDeviceName(String value) async {
    await ref.read(_settingsManagerProvider).setLanSyncDeviceName(value);
  }

  /// 委托给 SettingsManager 落盘并刷新其内存缓存：
  /// 窗口监听器在关闭时同步读 manager.closeBehavior，必须保证最新。
  Future<void> setCloseBehavior(String? value) async {
    if (value == null) return;
    await ref.read(_settingsManagerProvider).setCloseBehavior(value);
  }

  /// 委托给 SettingsManager：RpcServerService 监听 manager 通知在运行时
  /// 启停本地 RPC 服务。
  Future<void> setLocalRpcEnabled(bool value) async {
    await ref.read(_settingsManagerProvider).setLocalRpcEnabled(value);
  }

  /// 委托给 SettingsManager：除了落盘还要同步 TitleMetaFilter 静态开关
  /// （API 解析入口读的是它），manager notify 之后 [_onManagerChanged]
  /// 会把新状态带回来。
  Future<void> setTitleMetaFilterEnabled(bool value) async {
    await ref.read(_settingsManagerProvider).setTitleMetaFilterEnabled(value);
  }

  /// 追加一条自定义正则规则。manager 负责去重、同步静态规则表并 notify，
  /// 之后 [_onManagerChanged] 会把新的规则列表带回来。
  Future<void> addTitleFilterRule(String source) async {
    await ref.read(_settingsManagerProvider).addTitleFilterRule(source);
  }

  /// 按源码删除一条自定义规则。
  Future<void> removeTitleFilterRule(String source) async {
    await ref.read(_settingsManagerProvider).removeTitleFilterRule(source);
  }

  /// 修改音乐缓存上限（MB）：manager 落盘并 notify（UI 经
  /// [_onManagerChanged] 立刻刷新），随后立即按新预算淘汰一次。
  Future<void> setMusicCacheLimitMb(int value) async {
    await ref.read(_settingsManagerProvider).setMusicCacheLimitMb(value);
    await LocalStorage.enforceCacheLimits();
    // 分片预算跟着音乐缓存走；改小上限后立即按新预算淘汰一次。
    await ref.read(audioStreamManagerProvider)?.maintain();
  }

  /// 修改图片缓存上限（MB），语义同 [setMusicCacheLimitMb]。
  Future<void> setImageCacheLimitMb(int value) async {
    await ref.read(_settingsManagerProvider).setImageCacheLimitMb(value);
    await LocalStorage.enforceCacheLimits();
  }
}

final settingsProvider = NotifierProvider<SettingsNotifier, SettingsState>(
  SettingsNotifier.new,
);
