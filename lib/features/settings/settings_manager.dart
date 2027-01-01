// ignore_for_file: constant_identifier_names

import 'package:flutter/cupertino.dart';
import 'package:flutter/foundation.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:bilimusic/domain/audio_quality.dart';
import 'package:bilimusic/domain/detail_background_style.dart';
import 'package:bilimusic/features/roam/models/roam_style.dart';
import 'package:bilimusic/features/settings/logic/audio_output_options.dart';
import 'package:bilimusic/shared/utils/title_meta_filter.dart';

/// 设置管理器
class SettingsManager extends ChangeNotifier {
  // 设置键名常量
  static const String KEY_NOTIFICATIONS_ENABLED = 'notifications_enabled';
  static const String KEY_APPEARANCE = 'appearance';
  static const String KEY_THEME = 'theme';
  static const String KEY_AUTO_PLAY_NEXT = 'auto_play_next';
  static const String KEY_REMEMBER_PLAYBACK_POSITION =
      'remember_playback_position';
  static const String KEY_ALWAYS_SHOW_MINI_PLAYER = 'always_show_mini_player';
  static const String KEY_SHOW_LYRICS = 'show_lyrics';
  // 桌面歌词（Windows/Linux/macOS 原生悬浮窗）。
  // 开关本身是运行期内存状态；这里只保留锁定 / 位置等需要跨启动延续的设置。
  static const String KEY_DESKTOP_LYRICS_CLICK_THROUGH =
      'desktop_lyrics_click_through';
  static const String KEY_DESKTOP_LYRICS_X = 'desktop_lyrics_x';
  static const String KEY_DESKTOP_LYRICS_Y = 'desktop_lyrics_y';
  static const String KEY_DESKTOP_LYRICS_MONITOR = 'desktop_lyrics_monitor';
  static const String KEY_DETAIL_BACKGROUND_STYLE = 'detail_background_style';
  static const String KEY_BLUR_EFFECT = 'blur_effect'; // 新增毛玻璃取色效果设置项
  static const String KEY_AUDIO_QUALITY = 'audio_quality'; // 播放音质设置项
  static const String KEY_VERSION_CODE = 'version_code';

  // 音频输出设置键名（音频输出页的四项 + 一次性免责闸门）。
  // 全是扁平标量，所以进 SettingsManager 而不是像 DSP 效果包那样单独开
  // 一个服务——见 `AudioEffectsService.prefsKey` 的「嵌套 JSON、与扁平
  // 设置不同源」那段注释，我们正好在它划的界线另一侧。
  static const String KEY_AUDIO_OUTPUT_DISCLAIMER =
      'audio_output_disclaimer_accepted';
  static const String KEY_AUDIO_DELAY_MS = 'audio_delay_ms';
  static const String KEY_AUDIO_EXCLUSIVE = 'audio_exclusive';
  static const String KEY_AUDIO_SAMPLERATE = 'audio_samplerate';
  static const String KEY_AUDIO_DEVICE = 'audio_device';

  // Crossfade相关设置键名
  static const String KEY_CROSSFADE_ENABLED = 'crossfade_enabled';
  static const String KEY_CROSSFADE_DURATION = 'crossfade_duration';
  static const String KEY_CROSSFADE_AUTO = 'crossfade_auto';
  static const String KEY_PRELOAD_SECONDS = 'preload_seconds';

  // AutoMix（Beta）设置键名：用分频段 EQ 片段完成自动切歌过渡。
  // 与 crossfade 互斥，两个 setter 会先关对方再开自己。
  static const String KEY_AUTOMIX_ENABLED = 'automix_enabled';

  // 漫游模式设置键名
  static const String KEY_ROAM_STYLE = 'roam_style';
  static const String KEY_ROAM_REFILL_THRESHOLD = 'roam_refill_threshold';

  // 局域网同步设置键名
  static const String KEY_LAN_SYNC_MODE = 'lan_sync_mode';
  static const String KEY_LAN_SYNC_DEVICE_NAME = 'lan_sync_device_name';

  // 窗口行为设置键名
  static const String KEY_CLOSE_BEHAVIOR = 'close_behavior';

  // 本地 RPC（本机 JSON-RPC over WebSocket）开关
  static const String KEY_LOCAL_RPC_ENABLED = 'local_rpc_enabled';

  // 标题过滤规则设置键名
  static const String KEY_TITLE_META_FILTER = 'title_meta_filter';
  static const String KEY_TITLE_FILTER_RULES = 'title_filter_rules';

  // 音乐 / 图片缓存上限设置键名（单位 MB）。
  // 真正按字节淘汰的是 core 的 CacheBudget，这里只持久化用户设定的 MB 值，
  // 由组合根 `app_providers.dart` 换算并同步过去。
  static const String KEY_MUSIC_CACHE_LIMIT_MB = 'music_cache_limit_mb';
  static const String KEY_IMAGE_CACHE_LIMIT_MB = 'image_cache_limit_mb';

  // 上次启动时的版本号；用于区分「初次启动」和「升级」。
  static const String KEY_LAST_BOOT_VERSION = 'last_boot_version';

  // 默认值
  static const bool DEFAULT_NOTIFICATIONS_ENABLED = true;
  static const String DEFAULT_APPEARANCE = 'system';
  static const String DEFAULT_THEME = 'lucent';
  static const bool DEFAULT_AUTO_PLAY_NEXT = true;
  static const bool DEFAULT_REMEMBER_PLAYBACK_POSITION = false;
  static const bool DEFAULT_ALWAYS_SHOW_MINI_PLAYER = false;
  static const bool DEFAULT_SHOW_LYRICS = true;
  // 锁定（点击穿透）默认开启，避免覆盖层挡住桌面点击。
  static const bool DEFAULT_DESKTOP_LYRICS_CLICK_THROUGH = true;
  // 详情页背景样式：纯色 / 高斯模糊 / 动态流体。
  static const String DEFAULT_DETAIL_BACKGROUND_STYLE = 'fluid';
  static const bool DEFAULT_BLUR_EFFECT = false;
  static const String DEFAULT_AUDIO_QUALITY = '30280'; // 默认 192K 高品
  static const int DEFAULT_VERSION_CODE = 80;
  static const bool DEFAULT_PC_MODE = false;

  // 音频输出默认值：延迟 0ms、不开独占、采样率跟随源、设备跟随系统。
  static const bool DEFAULT_AUDIO_OUTPUT_DISCLAIMER = false;
  static const int DEFAULT_AUDIO_DELAY_MS = 0;
  static const bool DEFAULT_AUDIO_EXCLUSIVE = false;
  static const int DEFAULT_AUDIO_SAMPLERATE = 0; // 0 = 自动
  static const String DEFAULT_AUDIO_DEVICE = ''; // 空串 = mpv auto

  // Crossfade相关默认值
  static const bool DEFAULT_CROSSFADE_ENABLED = false; // 默认关闭
  static const int DEFAULT_CROSSFADE_DURATION = 3000; // 3秒
  static const bool DEFAULT_CROSSFADE_AUTO = false; // 自动过渡默认关闭
  static const int DEFAULT_PRELOAD_SECONDS = 10; // 剩10秒时预加载

  // AutoMix（Beta）默认关闭：Beta 功能保持 opt-in。
  static const bool DEFAULT_AUTOMIX_ENABLED = false;

  // 漫游模式默认值
  static const RoamStyle DEFAULT_ROAM_STYLE = RoamStyle.balanced;
  static const int DEFAULT_ROAM_REFILL_THRESHOLD = 2;

  // 局域网同步默认值
  static const String DEFAULT_LAN_SYNC_MODE = 'off';
  static const String DEFAULT_LAN_SYNC_DEVICE_NAME = '';

  // 关闭行为取值
  static const String CLOSE_BEHAVIOR_PROMPT = 'prompt'; // 弹出提示
  static const String CLOSE_BEHAVIOR_MINIMIZE_TRAY = 'minimize_tray'; // 最小化至托盘
  static const String CLOSE_BEHAVIOR_EXIT = 'exit'; // 直接退出

  // 窗口行为默认值：关闭时弹窗询问
  static const String DEFAULT_CLOSE_BEHAVIOR = CLOSE_BEHAVIOR_PROMPT;

  // 本地 RPC 默认关闭：opt-in，开启后才绑定 loopback 并写发现文件。
  static const bool DEFAULT_LOCAL_RPC_ENABLED = false;

  // 标题过滤规则默认值：opt-in，规则默认全空（只有内置规则）
  static const bool DEFAULT_TITLE_META_FILTER = false;
  static const String DEFAULT_TITLE_FILTER_RULES = '[]';

  // 缓存上限默认值与可调范围（MB）。默认值与 core 的 CacheBudget 保持一致：
  // 音乐 512 MB、图片 256 MB，用户可在 64 MB ~ 8 GB 之间调整。
  static const int DEFAULT_MUSIC_CACHE_LIMIT_MB = 512;
  static const int DEFAULT_IMAGE_CACHE_LIMIT_MB = 256;
  static const int MIN_CACHE_LIMIT_MB = 64;
  static const int MAX_CACHE_LIMIT_MB = 8192;

  // 单例实例
  static final SettingsManager _instance = SettingsManager._internal();
  factory SettingsManager() => _instance;
  SettingsManager._internal();

  // 设置值的内存缓存，避免频繁读取磁盘
  Map<String, dynamic> _cache = {};

  // AutoMix / crossfade 两个互斥 setter 的串行链。
  //
  // 互斥检查读的是 `_cache`，而 `_cache` 要等 `_saveSetting` 里的
  // `SharedPreferences` await 完成后才更新；两个 setter 并发进入时可能都
  // 读到「对方为 false」而各自通过守卫，最终双 true。串行化之后，后一个
  // 一定会看到前一个已经写入的内存值。
  Future<void> _exclusiveSettingsChain = Future<void>.value();

  Future<void> _runExclusiveSetting(Future<void> Function() task) {
    final result = _exclusiveSettingsChain.then((_) => task());
    _exclusiveSettingsChain = result.then<void>(
      (_) {},
      onError: (Object _, StackTrace _) {},
    );
    return result;
  }

  /// 初始化设置管理器
  Future<void> init() async {
    await _migrateLegacyKeys();
    await _loadAllSettings();
    // init 是异步的；在它完成前就读过 settingsProvider 的消费者（例如
    // 启动期创建的桌面歌词同步器）需要一次通知才能拿到磁盘上的真实值。
    notifyListeners();
  }

  /// 一次性迁移:旧的 `theme_mode`/`theme_color` 键值迁到 `appearance`/`theme`。
  /// 仅在新键未写入时执行,避免覆盖用户新设置。
  Future<void> _migrateLegacyKeys() async {
    const legacyAppearance = 'theme_mode';
    const legacyTheme = 'theme_color';
    final prefs = await SharedPreferences.getInstance();
    var migrated = false;
    if (!prefs.containsKey(KEY_APPEARANCE) &&
        prefs.containsKey(legacyAppearance)) {
      final v = prefs.getString(legacyAppearance);
      if (v != null) {
        await prefs.setString(KEY_APPEARANCE, v);
        migrated = true;
      }
      await prefs.remove(legacyAppearance);
    }
    if (!prefs.containsKey(KEY_THEME) && prefs.containsKey(legacyTheme)) {
      final v = prefs.getString(legacyTheme);
      if (v != null) {
        await prefs.setString(KEY_THEME, v);
        migrated = true;
      }
      await prefs.remove(legacyTheme);
    }
    // 旧的「流体背景效果」开关迁移。
    const legacyFluidBackground = 'fluid_background';
    if (!prefs.containsKey(KEY_DETAIL_BACKGROUND_STYLE) &&
        prefs.containsKey(legacyFluidBackground)) {
      final enabled = prefs.getBool(legacyFluidBackground) ?? false;
      await prefs.setString(
        KEY_DETAIL_BACKGROUND_STYLE,
        enabled
            ? DetailBackgroundStyle.blur.name
            : DetailBackgroundStyle.solid.name,
      );
      await prefs.remove(legacyFluidBackground);
      migrated = true;
    }
    if (migrated) {
      debugPrint('SettingsManager: migrated legacy keys');
    }
  }

  /// 加载所有设置到缓存
  Future<void> _loadAllSettings() async {
    final prefs = await SharedPreferences.getInstance();

    _cache[KEY_NOTIFICATIONS_ENABLED] =
        prefs.getBool(KEY_NOTIFICATIONS_ENABLED) ??
        DEFAULT_NOTIFICATIONS_ENABLED;
    _cache[KEY_APPEARANCE] =
        prefs.getString(KEY_APPEARANCE) ?? DEFAULT_APPEARANCE;
    _cache[KEY_THEME] = prefs.getString(KEY_THEME) ?? DEFAULT_THEME;

    _cache[KEY_AUTO_PLAY_NEXT] =
        prefs.getBool(KEY_AUTO_PLAY_NEXT) ?? DEFAULT_AUTO_PLAY_NEXT;
    _cache[KEY_REMEMBER_PLAYBACK_POSITION] =
        prefs.getBool(KEY_REMEMBER_PLAYBACK_POSITION) ??
        DEFAULT_REMEMBER_PLAYBACK_POSITION;
    _cache[KEY_ALWAYS_SHOW_MINI_PLAYER] =
        prefs.getBool(KEY_ALWAYS_SHOW_MINI_PLAYER) ??
        DEFAULT_ALWAYS_SHOW_MINI_PLAYER;
    _cache[KEY_SHOW_LYRICS] =
        prefs.getBool(KEY_SHOW_LYRICS) ?? DEFAULT_SHOW_LYRICS;
    _cache[KEY_DESKTOP_LYRICS_CLICK_THROUGH] =
        prefs.getBool(KEY_DESKTOP_LYRICS_CLICK_THROUGH) ??
        DEFAULT_DESKTOP_LYRICS_CLICK_THROUGH;
    _cache[KEY_DESKTOP_LYRICS_X] = prefs.getInt(KEY_DESKTOP_LYRICS_X);
    _cache[KEY_DESKTOP_LYRICS_Y] = prefs.getInt(KEY_DESKTOP_LYRICS_Y);
    _cache[KEY_DESKTOP_LYRICS_MONITOR] =
        prefs.getString(KEY_DESKTOP_LYRICS_MONITOR) ?? '';
    _cache[KEY_DETAIL_BACKGROUND_STYLE] = DetailBackgroundStyle.fromString(
      prefs.getString(KEY_DETAIL_BACKGROUND_STYLE),
    ).name;
    _cache[KEY_BLUR_EFFECT] =
        prefs.getBool(KEY_BLUR_EFFECT) ?? DEFAULT_BLUR_EFFECT; // 新增加载
    _cache[KEY_AUDIO_QUALITY] =
        prefs.getString(KEY_AUDIO_QUALITY) ?? DEFAULT_AUDIO_QUALITY; // 加载播放音质
    _cache[KEY_VERSION_CODE] = DEFAULT_VERSION_CODE;

    // 加载音频输出设置
    _cache[KEY_AUDIO_OUTPUT_DISCLAIMER] =
        prefs.getBool(KEY_AUDIO_OUTPUT_DISCLAIMER) ??
        DEFAULT_AUDIO_OUTPUT_DISCLAIMER;
    _cache[KEY_AUDIO_DELAY_MS] =
        prefs.getInt(KEY_AUDIO_DELAY_MS) ?? DEFAULT_AUDIO_DELAY_MS;
    _cache[KEY_AUDIO_EXCLUSIVE] =
        prefs.getBool(KEY_AUDIO_EXCLUSIVE) ?? DEFAULT_AUDIO_EXCLUSIVE;
    _cache[KEY_AUDIO_SAMPLERATE] =
        prefs.getInt(KEY_AUDIO_SAMPLERATE) ?? DEFAULT_AUDIO_SAMPLERATE;
    _cache[KEY_AUDIO_DEVICE] =
        prefs.getString(KEY_AUDIO_DEVICE) ?? DEFAULT_AUDIO_DEVICE;

    // 加载Crossfade相关设置
    final crossfadeEnabled =
        prefs.getBool(KEY_CROSSFADE_ENABLED) ?? DEFAULT_CROSSFADE_ENABLED;
    _cache[KEY_CROSSFADE_ENABLED] = crossfadeEnabled;
    _cache[KEY_CROSSFADE_DURATION] =
        prefs.getInt(KEY_CROSSFADE_DURATION) ?? DEFAULT_CROSSFADE_DURATION;
    _cache[KEY_CROSSFADE_AUTO] =
        prefs.getBool(KEY_CROSSFADE_AUTO) ?? DEFAULT_CROSSFADE_AUTO;
    _cache[KEY_PRELOAD_SECONDS] =
        prefs.getInt(KEY_PRELOAD_SECONDS) ?? DEFAULT_PRELOAD_SECONDS;

    // 加载 AutoMix 开关。它与 crossfade 互斥：正常路径下两个 setter 已保证
    // 不会同时落成 true，这里只兜底手改 / 损坏的偏好文件——两者同时为 true
    // 时让位给既有的交叉淡入淡出（它也是 AutoMix 不可用时的回退路径）。
    _cache[KEY_AUTOMIX_ENABLED] =
        (prefs.getBool(KEY_AUTOMIX_ENABLED) ?? DEFAULT_AUTOMIX_ENABLED) &&
        !crossfadeEnabled;

    // 加载漫游模式设置
    _cache[KEY_ROAM_STYLE] =
        prefs.getString(KEY_ROAM_STYLE) ?? DEFAULT_ROAM_STYLE.name;
    _cache[KEY_ROAM_REFILL_THRESHOLD] =
        prefs.getInt(KEY_ROAM_REFILL_THRESHOLD) ??
        DEFAULT_ROAM_REFILL_THRESHOLD;

    // 加载局域网同步设置
    _cache[KEY_LAN_SYNC_MODE] =
        prefs.getString(KEY_LAN_SYNC_MODE) ?? DEFAULT_LAN_SYNC_MODE;
    _cache[KEY_LAN_SYNC_DEVICE_NAME] =
        prefs.getString(KEY_LAN_SYNC_DEVICE_NAME) ??
        DEFAULT_LAN_SYNC_DEVICE_NAME;

    // 加载窗口行为设置
    _cache[KEY_CLOSE_BEHAVIOR] =
        prefs.getString(KEY_CLOSE_BEHAVIOR) ?? DEFAULT_CLOSE_BEHAVIOR;

    // 加载本地 RPC 开关
    _cache[KEY_LOCAL_RPC_ENABLED] =
        prefs.getBool(KEY_LOCAL_RPC_ENABLED) ?? DEFAULT_LOCAL_RPC_ENABLED;

    // 加载标题过滤开关与自定义规则，并同步静态入口：
    // API 解析在 domain 层（fromArchiveJson / fromViewApi 等），
    // 那里读不到 SettingsManager，只能读 TitleMetaFilter 的静态标志。
    final titleMetaFilter =
        prefs.getBool(KEY_TITLE_META_FILTER) ?? DEFAULT_TITLE_META_FILTER;
    _cache[KEY_TITLE_META_FILTER] = titleMetaFilter;
    TitleMetaFilter.enabled = titleMetaFilter;

    final rawRules =
        prefs.getString(KEY_TITLE_FILTER_RULES) ?? DEFAULT_TITLE_FILTER_RULES;
    _cache[KEY_TITLE_FILTER_RULES] = rawRules;
    TitleMetaFilter.userRules = TitleFilterRule.decodeList(rawRules);

    // 加载音乐 / 图片缓存上限（MB）：历史脏数据在读取时夹取，脏值舍弃。
    _cache[KEY_MUSIC_CACHE_LIMIT_MB] = clampCacheLimitMb(
      prefs.getInt(KEY_MUSIC_CACHE_LIMIT_MB) ?? DEFAULT_MUSIC_CACHE_LIMIT_MB,
    );
    _cache[KEY_IMAGE_CACHE_LIMIT_MB] = clampCacheLimitMb(
      prefs.getInt(KEY_IMAGE_CACHE_LIMIT_MB) ?? DEFAULT_IMAGE_CACHE_LIMIT_MB,
    );
  }

  /// 获取通知设置
  bool get notificationsEnabled =>
      _cache[KEY_NOTIFICATIONS_ENABLED] ?? DEFAULT_NOTIFICATIONS_ENABLED;

  /// 设置通知设置
  Future<void> setNotificationsEnabled(bool value) async {
    await _saveSetting(KEY_NOTIFICATIONS_ENABLED, value);
    _cache[KEY_NOTIFICATIONS_ENABLED] = value;
  }

  /// 获取外观设置 (system / light / dark)
  String get appearance => _cache[KEY_APPEARANCE] ?? DEFAULT_APPEARANCE;

  /// 设置外观
  Future<void> setAppearance(String value) async {
    await _saveSetting(KEY_APPEARANCE, value);
    _cache[KEY_APPEARANCE] = value;
  }

  /// 获取主题设置 (lucent / nocturne / verdant / solarized / nord / gruvbox)
  String get theme => _cache[KEY_THEME] ?? DEFAULT_THEME;

  /// 设置主题
  Future<void> setTheme(String value) async {
    await _saveSetting(KEY_THEME, value);
    _cache[KEY_THEME] = value;
  }

  /// 获取自动播放下一首设置
  bool get autoPlayNext => _cache[KEY_AUTO_PLAY_NEXT] ?? DEFAULT_AUTO_PLAY_NEXT;

  /// 设置自动播放下一首
  Future<void> setAutoPlayNext(bool value) async {
    await _saveSetting(KEY_AUTO_PLAY_NEXT, value);
    _cache[KEY_AUTO_PLAY_NEXT] = value;
  }

  /// 是否在退出时记忆播放位置并在启动时恢复。
  bool get rememberPlaybackPosition =>
      _cache[KEY_REMEMBER_PLAYBACK_POSITION] ??
      DEFAULT_REMEMBER_PLAYBACK_POSITION;

  /// 设置是否记忆播放位置。
  Future<void> setRememberPlaybackPosition(bool value) async {
    await _saveSetting(KEY_REMEMBER_PLAYBACK_POSITION, value);
    _cache[KEY_REMEMBER_PLAYBACK_POSITION] = value;
  }

  /// 竖屏下是否在详情页之外的其他页面也显示迷你播放器
  bool get alwaysShowMiniPlayer =>
      _cache[KEY_ALWAYS_SHOW_MINI_PLAYER] ?? DEFAULT_ALWAYS_SHOW_MINI_PLAYER;

  /// 设置竖屏下是否在详情页之外的其他页面也显示迷你播放器
  Future<void> setAlwaysShowMiniPlayer(bool value) async {
    await _saveSetting(KEY_ALWAYS_SHOW_MINI_PLAYER, value);
    _cache[KEY_ALWAYS_SHOW_MINI_PLAYER] = value;
  }

  /// 获取显示歌词设置
  bool get showLyrics => _cache[KEY_SHOW_LYRICS] ?? DEFAULT_SHOW_LYRICS;

  /// 设置显示歌词
  Future<void> setShowLyrics(bool value) async {
    await _saveSetting(KEY_SHOW_LYRICS, value);
    _cache[KEY_SHOW_LYRICS] = value;
  }

  /// 桌面歌词是否锁定（点击穿透）。
  bool get desktopLyricsClickThrough =>
      _cache[KEY_DESKTOP_LYRICS_CLICK_THROUGH] ??
      DEFAULT_DESKTOP_LYRICS_CLICK_THROUGH;

  /// 切换桌面歌词的点击穿透。关闭后用户可以拖动歌词窗口。
  Future<void> setDesktopLyricsClickThrough(bool value) async {
    await _saveSetting(KEY_DESKTOP_LYRICS_CLICK_THROUGH, value);
    _cache[KEY_DESKTOP_LYRICS_CLICK_THROUGH] = value;
  }

  /// 上次保存的桌面歌词位置（逻辑像素，相对显示器工作区）。
  int? get desktopLyricsX => _cache[KEY_DESKTOP_LYRICS_X] as int?;

  /// 上次保存的桌面歌词纵坐标。
  int? get desktopLyricsY => _cache[KEY_DESKTOP_LYRICS_Y] as int?;

  /// 上次保存的桌面歌词所在显示器设备名。
  String get desktopLyricsMonitor =>
      _cache[KEY_DESKTOP_LYRICS_MONITOR] as String? ?? '';

  /// 持久化桌面歌词位置。x/y 用整数逻辑像素，避免 SharedPreferences
  /// 没有 double 写入分支。
  Future<void> setDesktopLyricsPosition(
    int x,
    int y,
    String monitorName,
  ) async {
    await _saveSetting(KEY_DESKTOP_LYRICS_X, x);
    await _saveSetting(KEY_DESKTOP_LYRICS_Y, y);
    await _saveSetting(KEY_DESKTOP_LYRICS_MONITOR, monitorName);
  }

  /// 清除保存的桌面歌词位置（回到默认底部居中）。
  Future<void> clearDesktopLyricsPosition() async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.remove(KEY_DESKTOP_LYRICS_X);
    await prefs.remove(KEY_DESKTOP_LYRICS_Y);
    await prefs.remove(KEY_DESKTOP_LYRICS_MONITOR);
    _cache.remove(KEY_DESKTOP_LYRICS_X);
    _cache.remove(KEY_DESKTOP_LYRICS_Y);
    _cache[KEY_DESKTOP_LYRICS_MONITOR] = '';
    notifyListeners();
  }

  /// 获取详情页背景样式（`solid` / `blur` / `fluid`）。
  String get detailBackgroundStyle =>
      _cache[KEY_DETAIL_BACKGROUND_STYLE] ?? DEFAULT_DETAIL_BACKGROUND_STYLE;

  /// 设置详情页背景样式。
  Future<void> setDetailBackgroundStyle(String value) async {
    final normalized = DetailBackgroundStyle.fromString(value).name;
    await _saveSetting(KEY_DETAIL_BACKGROUND_STYLE, normalized);
    _cache[KEY_DETAIL_BACKGROUND_STYLE] = normalized;
  }

  /// 获取毛玻璃取色效果设置
  bool get blurEffect => _cache[KEY_BLUR_EFFECT] ?? DEFAULT_BLUR_EFFECT;

  /// 设置毛玻璃取色效果
  Future<void> setBlurEffect(bool value) async {
    await _saveSetting(KEY_BLUR_EFFECT, value);
    _cache[KEY_BLUR_EFFECT] = value;
  }

  /// 获取播放音质设置 (30216=64K / 30232=132K / 30280=192K / 30250=杜比 / 30251=Hi-Res)
  String get audioQuality => _cache[KEY_AUDIO_QUALITY] ?? DEFAULT_AUDIO_QUALITY;

  /// 设置播放音质
  Future<void> setAudioQuality(String value) async {
    await _saveSetting(KEY_AUDIO_QUALITY, value);
    _cache[KEY_AUDIO_QUALITY] = value;
  }

  /// 通用设置保存方法
  Future<void> _saveSetting(String key, dynamic value) async {
    try {
      final prefs = await SharedPreferences.getInstance();

      if (value is bool) {
        await prefs.setBool(key, value);
      } else if (value is String) {
        await prefs.setString(key, value);
      } else if (value is int) {
        await prefs.setInt(key, value);
      }
      _cache[key] = value;
    } catch (e) {
      // 处理保存设置时的错误，例如日志记录
      debugPrint('Error saving setting $key: $e');
    }
    notifyListeners(); // 通知监听器设置已更改
  }

  // ============ Crossfade相关设置 ============

  /// 获取是否启用Crossfade
  bool get crossfadeEnabled =>
      _cache[KEY_CROSSFADE_ENABLED] ?? DEFAULT_CROSSFADE_ENABLED;

  /// 设置是否启用Crossfade
  ///
  /// 与 AutoMix（Beta）互斥：开启前先落盘关闭 AutoMix，保证任何一次
  /// [notifyListeners] 时监听者都不会看到两者同时为 true。
  Future<void> setCrossfadeEnabled(bool value) {
    return _runExclusiveSetting(() async {
      if (value && automixEnabled) {
        await _saveSetting(KEY_AUTOMIX_ENABLED, false);
        _cache[KEY_AUTOMIX_ENABLED] = false;
      }
      await _saveSetting(KEY_CROSSFADE_ENABLED, value);
      _cache[KEY_CROSSFADE_ENABLED] = value;
    });
  }

  /// 获取是否启用自动Crossfade（过渡位置与时长按曲目时长推导）
  bool get crossfadeAuto =>
      _cache[KEY_CROSSFADE_AUTO] ?? DEFAULT_CROSSFADE_AUTO;

  /// 设置是否启用自动Crossfade
  Future<void> setCrossfadeAuto(bool value) async {
    await _saveSetting(KEY_CROSSFADE_AUTO, value);
    _cache[KEY_CROSSFADE_AUTO] = value;
  }

  /// 获取Crossfade时长(毫秒)
  int get crossfadeDuration =>
      _cache[KEY_CROSSFADE_DURATION] ?? DEFAULT_CROSSFADE_DURATION;

  /// 设置Crossfade时长(毫秒),范围1-10秒
  Future<void> setCrossfadeDuration(int value) async {
    // 限制范围在1000-10000毫秒之间
    final clampedValue = value.clamp(1000, 10000);

    // 确保淡入淡出时长不超过提前加载时间（转换为秒比较）
    final preloadSecondsValue = preloadSeconds;
    final crossfadeSeconds = (clampedValue / 1000).ceil();

    if (crossfadeSeconds > preloadSecondsValue) {
      // 如果淡入淡出时长超过提前加载时间，则自动调整提前加载时间
      await _saveSetting(KEY_PRELOAD_SECONDS, crossfadeSeconds);
      _cache[KEY_PRELOAD_SECONDS] = crossfadeSeconds;
    }

    await _saveSetting(KEY_CROSSFADE_DURATION, clampedValue);
    _cache[KEY_CROSSFADE_DURATION] = clampedValue;
  }

  /// 获取预加载触发时间(秒)
  int get preloadSeconds =>
      _cache[KEY_PRELOAD_SECONDS] ?? DEFAULT_PRELOAD_SECONDS;

  /// 设置预加载触发时间(秒),范围5-30秒
  Future<void> setPreloadSeconds(int value) async {
    // 限制范围在5-30秒之间
    final clampedValue = value.clamp(5, 30);

    // 确保提前加载时间不小于淡入淡出时长（转换为秒比较）
    final crossfadeDurationSeconds = (crossfadeDuration / 1000).ceil();
    final finalValue = clampedValue < crossfadeDurationSeconds
        ? crossfadeDurationSeconds
        : clampedValue;

    await _saveSetting(KEY_PRELOAD_SECONDS, finalValue);
    _cache[KEY_PRELOAD_SECONDS] = finalValue;
  }

  // ============ AutoMix（Beta）相关设置 ============

  /// 获取是否启用 AutoMix（Beta）：自动选过渡点并用分频段 EQ 片段完成过渡。
  bool get automixEnabled =>
      _cache[KEY_AUTOMIX_ENABLED] ?? DEFAULT_AUTOMIX_ENABLED;

  /// 设置是否启用 AutoMix（Beta）。
  ///
  /// 与交叉淡入淡出互斥：开启前先落盘关闭 crossfade，保证任何一次
  /// [notifyListeners] 时监听者（播放侧按这两个 getter 分流）都不会看到
  /// 两者同时为 true。两个 setter 共享一条串行链，避免并发写双 true。
  Future<void> setAutomixEnabled(bool value) {
    return _runExclusiveSetting(() async {
      if (value && crossfadeEnabled) {
        await _saveSetting(KEY_CROSSFADE_ENABLED, false);
        _cache[KEY_CROSSFADE_ENABLED] = false;
      }
      await _saveSetting(KEY_AUTOMIX_ENABLED, value);
      _cache[KEY_AUTOMIX_ENABLED] = value;
    });
  }

  // ============ 漫游模式相关设置 ============

  /// 获取漫游风格档位，默认 [RoamStyle.balanced]。
  RoamStyle get roamStyle {
    final name = _cache[KEY_ROAM_STYLE] as String?;
    if (name == null) return DEFAULT_ROAM_STYLE;
    return RoamStyle.values.firstWhere(
      (e) => e.name == name,
      orElse: () => DEFAULT_ROAM_STYLE,
    );
  }

  /// 设置漫游风格档位（持久化）。
  Future<void> setRoamStyle(RoamStyle value) async {
    await _saveSetting(KEY_ROAM_STYLE, value.name);
  }

  /// 获取队列剩余触发 fetch 的阈值（默认 2，范围 1~5）。
  int get roamRefillThreshold =>
      _cache[KEY_ROAM_REFILL_THRESHOLD] ?? DEFAULT_ROAM_REFILL_THRESHOLD;

  /// 设置阈值并夹到 1~5。
  Future<void> setRoamRefillThreshold(int value) async {
    final clamped = value.clamp(1, 5);
    await _saveSetting(KEY_ROAM_REFILL_THRESHOLD, clamped);
  }

  // ============ 局域网同步相关设置 ============

  /// 局域网同步模式：`off` / `private` / `public`。
  String get lanSyncMode => _cache[KEY_LAN_SYNC_MODE] ?? DEFAULT_LAN_SYNC_MODE;

  Future<void> setLanSyncMode(String value) async {
    await _saveSetting(KEY_LAN_SYNC_MODE, value);
  }

  /// 用户自定义的设备名。空字符串表示沿用 DeviceIdentity 的默认值。
  String get lanSyncDeviceName =>
      _cache[KEY_LAN_SYNC_DEVICE_NAME] ?? DEFAULT_LAN_SYNC_DEVICE_NAME;

  Future<void> setLanSyncDeviceName(String value) async {
    await _saveSetting(KEY_LAN_SYNC_DEVICE_NAME, value);
  }

  // ============ 窗口行为相关设置 ============

  /// 获取窗口关闭行为
  /// (prompt=弹出提示 / minimize_tray=最小化至托盘 / exit=直接退出)
  String get closeBehavior =>
      _cache[KEY_CLOSE_BEHAVIOR] ?? DEFAULT_CLOSE_BEHAVIOR;

  /// 设置窗口关闭行为
  Future<void> setCloseBehavior(String value) async {
    await _saveSetting(KEY_CLOSE_BEHAVIOR, value);
  }

  /// 获取关闭行为的文本描述
  String getCloseBehaviorText(String mode) {
    switch (mode) {
      case CLOSE_BEHAVIOR_MINIMIZE_TRAY:
        return '最小化至托盘';
      case CLOSE_BEHAVIOR_EXIT:
        return '直接退出';
      case CLOSE_BEHAVIOR_PROMPT:
      default:
        return '弹出提示';
    }
  }

  // ============ 本地 RPC 相关设置 ============

  /// 是否开启本地 RPC（默认关闭）。
  bool get localRpcEnabled =>
      _cache[KEY_LOCAL_RPC_ENABLED] ?? DEFAULT_LOCAL_RPC_ENABLED;

  /// 设置本地 RPC 开关。
  ///
  /// RpcServerService 监听 manager 的 notifyListeners 在运行时启停服务；
  /// 开启时才绑定 loopback 并写发现文件，关闭时关闭连接并清理文件。
  Future<void> setLocalRpcEnabled(bool value) async {
    await _saveSetting(KEY_LOCAL_RPC_ENABLED, value);
  }

  // ============ 标题过滤规则 ============

  /// 是否启用标题过滤（默认关闭）。
  bool get titleMetaFilterEnabled =>
      _cache[KEY_TITLE_META_FILTER] ?? DEFAULT_TITLE_META_FILTER;

  /// 设置标题过滤开关。
  ///
  /// 必须先同步 [TitleMetaFilter.enabled] 再落盘：标题过滤发生在 API
  /// 响应解析时（domain 层的解析工厂），那里读不到 Riverpod /
  /// SettingsManager，只能读纯 Dart 的静态标志。
  Future<void> setTitleMetaFilterEnabled(bool value) async {
    TitleMetaFilter.enabled = value;
    await _saveSetting(KEY_TITLE_META_FILTER, value);
  }

  /// 用户自定义的正则表达式规则（不含内置规则）。
  List<TitleFilterRule> get titleFilterRules => TitleMetaFilter.userRules;

  /// 覆盖整张自定义规则表。
  ///
  /// 同 [setTitleMetaFilterEnabled]：先同步纯 Dart 的静态规则表再落盘，
  /// 否则新拉取的标题仍按旧规则过滤。非法正则原样保留在列表里
  /// （设置页靠它提示用户），运行期由过滤器跳过。
  Future<void> setTitleFilterRules(List<TitleFilterRule> rules) async {
    TitleMetaFilter.userRules = rules;
    await _saveSetting(
      KEY_TITLE_FILTER_RULES,
      TitleFilterRule.encodeList(rules),
    );
  }

  /// 追加一条自定义规则；已存在同一源码时不做任何事。
  Future<void> addTitleFilterRule(String source) async {
    final trimmed = source.trim();
    if (trimmed.isEmpty) return;
    final rules = titleFilterRules;
    if (rules.any((r) => r.source == trimmed)) return;
    await setTitleFilterRules([...rules, TitleFilterRule(source: trimmed)]);
  }

  /// 按源码删除一条自定义规则。
  Future<void> removeTitleFilterRule(String source) async {
    final rules = titleFilterRules.where((r) => r.source != source).toList();
    if (rules.length == titleFilterRules.length) return;
    await setTitleFilterRules(rules);
  }

  // ============ 缓存上限相关设置 ============

  /// 把缓存上限（MB）夹到 [MIN_CACHE_LIMIT_MB, MAX_CACHE_LIMIT_MB]。
  static int clampCacheLimitMb(int value) =>
      value.clamp(MIN_CACHE_LIMIT_MB, MAX_CACHE_LIMIT_MB);

  /// 音乐缓存上限（MB）。超出后由 core 的 SizeBoundedCacheManager 按最久
  /// 未用淘汰，不再按条数 / 天数。
  int get musicCacheLimitMb =>
      _cache[KEY_MUSIC_CACHE_LIMIT_MB] ?? DEFAULT_MUSIC_CACHE_LIMIT_MB;

  /// 设置音乐缓存上限（MB），夹取后落盘。
  Future<void> setMusicCacheLimitMb(int value) async {
    await _saveSetting(KEY_MUSIC_CACHE_LIMIT_MB, clampCacheLimitMb(value));
  }

  /// 图片缓存上限（MB），淘汰规则与音乐缓存一致。
  int get imageCacheLimitMb =>
      _cache[KEY_IMAGE_CACHE_LIMIT_MB] ?? DEFAULT_IMAGE_CACHE_LIMIT_MB;

  /// 设置图片缓存上限（MB），夹取后落盘。
  Future<void> setImageCacheLimitMb(int value) async {
    await _saveSetting(KEY_IMAGE_CACHE_LIMIT_MB, clampCacheLimitMb(value));
  }

  // ============ 启动版本 ============

  /// 直接从盘上读上次启动的版本号。
  ///
  /// [init] 是 fire-and-forget 的，门控绕开内存缓存直接读盘。
  ///
  /// 空串 / 全空白 / null 都按「从未记录」处理。
  Future<String?> loadLastBootVersion() async {
    final prefs = await SharedPreferences.getInstance();
    final value = prefs.getString(KEY_LAST_BOOT_VERSION)?.trim();
    return value == null || value.isEmpty ? null : value;
  }

  /// 记录本次启动的版本号，供下次启动判断是首启还是升级。
  Future<void> setLastBootVersion(String version) async {
    _cache[KEY_LAST_BOOT_VERSION] = version;
    await _saveSetting(KEY_LAST_BOOT_VERSION, version);
  }

  /// 获取外观的文本描述
  String getAppearanceText(String mode) {
    switch (mode) {
      case 'system':
        return '跟随系统';
      case 'light':
        return '浅色';
      case 'dark':
        return '深色';
      default:
        return '跟随系统';
    }
  }

  // ============ 音频输出相关设置 ============
  //
  // 这四项的**唯一写入口是 PlayerCoordinator**（落盘之后还要推 A/B 两路
  // 播放器，见 `player_coordinator.dart` 的 setAudio* 系列）。这里的
  // setter 只给「读不到引擎也要能写」的场景兜底——目前没有调用方。

  /// 是否已同意音频输出页的免责说明（一次性闸门，同意后不再弹）。
  bool get audioOutputDisclaimerAccepted =>
      _cache[KEY_AUDIO_OUTPUT_DISCLAIMER] ?? DEFAULT_AUDIO_OUTPUT_DISCLAIMER;

  /// 同意免责说明。只有这一个键由 UI 直接写，它不进引擎。
  Future<void> setAudioOutputDisclaimerAccepted(bool value) async {
    await _saveSetting(KEY_AUDIO_OUTPUT_DISCLAIMER, value);
  }

  /// 音频延迟（毫秒，正数＝声音延后）。
  int get audioDelayMs => _cache[KEY_AUDIO_DELAY_MS] ?? DEFAULT_AUDIO_DELAY_MS;

  Future<void> setAudioDelayMs(int value) async {
    await _saveSetting(KEY_AUDIO_DELAY_MS, clampAudioDelay(value));
  }

  /// 硬件直通 / 独占模式（WASAPI · ALSA · CoreAudio）。
  bool get audioExclusive =>
      _cache[KEY_AUDIO_EXCLUSIVE] ?? DEFAULT_AUDIO_EXCLUSIVE;

  Future<void> setAudioExclusive(bool value) async {
    await _saveSetting(KEY_AUDIO_EXCLUSIVE, value);
  }

  /// 强制 DAC 采样率，`0` 表示跟随音源。
  int get audioSampleRate =>
      _cache[KEY_AUDIO_SAMPLERATE] ?? DEFAULT_AUDIO_SAMPLERATE;

  Future<void> setAudioSampleRate(int value) async {
    await _saveSetting(KEY_AUDIO_SAMPLERATE, value);
  }

  /// 输出设备的 mpv `Device.name`，空串表示跟随系统。
  String get audioDeviceName =>
      _cache[KEY_AUDIO_DEVICE] ?? DEFAULT_AUDIO_DEVICE;

  Future<void> setAudioDeviceName(String value) async {
    await _saveSetting(KEY_AUDIO_DEVICE, value);
  }

  /// 获取播放音质的文本描述
  String getAudioQualityText(String qualityId) =>
      AudioQualityInfo.of(qualityId).label;
}
