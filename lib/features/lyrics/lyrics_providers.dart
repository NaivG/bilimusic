import 'dart:async';
import 'dart:ui' show Color;

import 'package:desktop_lyrics/desktop_lyrics.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/painting.dart' show FontWeight, TextAlign;
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_riverpod/legacy.dart';

import 'package:bilimusic/domain/music.dart';
import 'package:bilimusic/features/lyrics/lyric_progress_source.dart';
import 'package:bilimusic/features/lyrics/lyric_source.dart';
import 'package:bilimusic/app/app_providers.dart';
import 'package:bilimusic/features/lyrics/logic/desktop_lyric_frame_resolver.dart';
import 'package:bilimusic/features/lyrics/logic/super_lyric_document.dart';
import 'package:bilimusic/features/lyrics/services/super_lyric_service.dart';
import 'package:bilimusic/features/player/playback_providers.dart';
import 'package:bilimusic/features/playlist/playlist_providers.dart';
import 'package:bilimusic/features/lyrics/lyrics_service.dart';
import 'package:bilimusic/features/settings/settings_manager.dart';
import 'package:bilimusic/shared/utils/platform_helper.dart';

/// 把 `LyricsService` 重新以 `ChangeNotifierProvider` 暴露,使 UI providers
/// 在歌词缓存更新时自动重建(预热 / 切源完成都会触发 [ChangeNotifier.notifyListeners])。
///
/// 实例的所有权在 `lyricsServiceProvider`(它的 `ref.onDispose` 负责 dispose)。
/// `ChangeNotifierProvider` 默认会在自己被释放时再 dispose 一次返回的 notifier
/// ——退出应用释放容器时就成了双 dispose。共享实例必须关掉这个默认行为。
final lyricsRevisionProvider = ChangeNotifierProvider<LyricsService>((ref) {
  return ref.watch(lyricsServiceProvider);
}, disposeNotifier: false);

/// 用户手动指定的歌词来源。
///
/// 作用域必须跟着来源走。sourceId 是「来源 + 该来源里这首歌的 id」
/// (`ne:123456`),改成按曲目比对后就不依赖任何监听时序,
/// 不属于当前曲目的选择直接视为未选。
class LyricSelection {
  const LyricSelection({
    required this.musicIdentity,
    required this.cid,
    required this.sourceId,
  });

  /// 绑定到某首曲子。
  factory LyricSelection.of(Music music, String sourceId) => LyricSelection(
    musicIdentity: LyricsService.musicIdentityOf(music),
    cid: music.cid,
    sourceId: sourceId,
  );

  /// 与分P无关的曲目身份([LyricsService.musicIdentityOf])。
  final String musicIdentity;

  /// 所属分P的 cid,可能是空串(`ensureCid` 回填前的队列条目)。
  final String cid;

  /// 选中来源的 [LyricSource.id]。
  final String sourceId;

  /// 是否仍然作用于 [music]。
  ///
  /// 不直接比 `(id, cid)` 字面量:曲中 `ensureCid` 回填 cid 会重建 Music 对象
  /// (同 id,cid 从空到有),那不是切歌;只有两边 cid 都非空且不同才算换了分P。
  bool appliesTo(Music music) {
    if (musicIdentity != LyricsService.musicIdentityOf(music)) return false;
    if (cid.isEmpty || music.cid.isEmpty) return true;
    return cid == music.cid;
  }
}

/// 用户手动选中的歌词来源(按曲目记忆,切歌自动失效)。
class SelectedLyricSource extends Notifier<LyricSelection?> {
  @override
  LyricSelection? build() => null;

  /// 用户在「歌词来源」菜单里为 [music] 指定了 [sourceId]。
  void select(Music music, String sourceId) {
    state = LyricSelection.of(music, sourceId);
  }

  /// 复位(清空歌词缓存这类让旧 sourceId 失效的场景)。
  void clear() => state = null;
}

final selectedLyricSourceProvider =
    NotifierProvider<SelectedLyricSource, LyricSelection?>(
      SelectedLyricSource.new,
    );

/// 手动来源在**当前曲目**下的取值:属于别的曲目(切歌了)就当没选。
final currentMusicSelectedLyricSourceProvider = Provider<String?>((ref) {
  final music = ref.watch(currentMusicProvider);
  final selection = ref.watch(selectedLyricSourceProvider);
  if (music == null || selection == null) return null;
  return selection.appliesTo(music) ? selection.sourceId : null;
});

/// 当前曲目的歌词载荷 (自动 / 切源后的)。
///
/// 行为:
/// - 监听 [currentMusicProvider]:切歌后手动来源自动不再参与
///   ([currentMusicSelectedLyricSourceProvider] 变 null),直接走自动选源。
/// - 监听 [lyricsRevisionProvider],后台预热 / 切源完成触发重建。
/// - 当前曲目有生效的手动来源 → 调 `LyricsService.fetchBySourceId`;
///   取不到就回退自动选源(用户主动挑「本地」除外)。
/// - 否则调 `LyricsService.lyricsFor`(缓存命中秒回)。
final currentMusicLyricsProvider =
    AsyncNotifierProvider<_CurrentMusicLyricsNotifier, LyricsPayload?>(
      _CurrentMusicLyricsNotifier.new,
    );

class _CurrentMusicLyricsNotifier extends AsyncNotifier<LyricsPayload?> {
  @override
  Future<LyricsPayload?> build() async {
    final music = ref.watch(currentMusicProvider);
    if (music == null) return null;

    // 监听服务更新 (预热完成 / 切源完成)
    ref.watch(lyricsRevisionProvider);

    final svc = ref.read(lyricsServiceProvider);
    final selected = ref.watch(currentMusicSelectedLyricSourceProvider);
    if (selected != null) {
      // 用户主动挑「本地」= 不要网络歌词，直接给空载荷
      // （详情页收到 null 会换成占位词，不会留着上一首的模型）。
      if (selected == localLyricSourceId) return null;

      final payload = await svc.fetchBySourceId(selected, music);
      if (payload != null) return payload;
      // 手选来源这次没拿到词(候选表里已经没有它 / 该来源确实没有这首的歌词):
      // 回退自动选源,而不是把 null 交给 UI —— UI 收到 null 就不会替换
      // lyricController 里已有的内容,屏幕上会一直留着上一首的歌词,
      // 而且这条路命中缓存后不会再自动重取,用户只能手动重选一次。
    }
    return svc.lyricsFor(music);
  }
}

/// 当前曲目的可选歌词来源列表(初次进入详情页立刻可读,后台预热完成后自动刷新)。
final currentMusicLyricSourcesProvider = Provider<List<LyricSource>>((ref) {
  final music = ref.watch(currentMusicProvider);
  ref.watch(lyricsRevisionProvider);
  if (music == null) return const <LyricSource>[];
  return ref.read(lyricsServiceProvider).sourcesFor(music);
});

/// 桌面歌词的运行期开关。
///
/// 刻意不落盘：每次启动都从关闭开始，开关入口在横屏播放栏（音量左侧）。
/// 持久化只留给锁定 / 位置这类需要跨启动延续的设置。
final desktopLyricsEnabledProvider =
    NotifierProvider<DesktopLyricsEnabled, bool>(DesktopLyricsEnabled.new);

class DesktopLyricsEnabled extends Notifier<bool> {
  @override
  bool build() => false;

  void toggle() => state = !state;
}

/// 桌面歌词同步器。
///
/// 只负责“当前帧”的驱动：歌词文档来自 [currentMusicLyricsProvider]，播放位置
/// 来自 [lyricProgressSourceProvider]，开关来自 [desktopLyricsEnabledProvider]，
/// 样式 / 锁定 / 位置来自设置。原生窗口本身由组合根的
/// [desktopLyricsControllerProvider] 持有。
final desktopLyricsSyncProvider = NotifierProvider<DesktopLyricsSync, void>(
  DesktopLyricsSync.new,
);

class DesktopLyricsSync extends Notifier<void> {
  static const Duration _frameInterval = Duration(milliseconds: 33);
  static const Duration _positionSaveInterval = Duration(seconds: 2);

  Timer? _timer;
  DesktopLyrics? _controller;
  PlayerLyricProgressSource? _source;
  SettingsManager? _settings;
  LyricsPayload? _payload;
  Music? _lastMusic;
  LyricsPayload? _lastPayload;
  DesktopLyricsConfig? _appliedConfig;
  Future<void> _configWrites = Future<void>.value();
  bool _enabled = false;
  bool _clickThrough = true;
  bool _emptyFrameSent = false;
  bool _disposed = false;
  DateTime _lastPositionSave = DateTime.fromMillisecondsSinceEpoch(0);

  @override
  void build() {
    _disposed = false;
    _controller = ref.watch(desktopLyricsControllerProvider);
    _source = ref.watch(lyricProgressSourceProvider);
    final manager = ref.read(settingsManagerProvider);
    _settings = manager;
    final wasEnabled = _enabled;
    _enabled = ref.watch(desktopLyricsEnabledProvider);
    _clickThrough = manager.desktopLyricsClickThrough;
    // 关闭只是隐藏窗口，文本仍留在原生侧；趁控制器还处于 enabled 状态
    // 先发一帧空白，避免下次打开时先闪出旧歌词。
    if (wasEnabled && !_enabled) {
      final controller = _controller;
      if (controller != null) _clearFrame(controller);
    }
    // 直接听 SettingsManager：init() 是异步的，settingsProvider 在它完成前
    // 可能已经用默认值建过；管理器自己的 notify 才是磁盘值的唯一可靠来源。
    manager.addListener(_onSettingsChanged);

    final music = ref.watch(currentMusicProvider);
    final lyrics = ref.watch(currentMusicLyricsProvider).value;
    final payload =
        (music != null &&
            lyrics != null &&
            lyrics.songKey == LyricsService.songKeyOf(music))
        ? lyrics
        : null;
    _payload = payload;

    // 切歌 / 切歌词来源：先清掉原生窗口里上一份歌词，再应用配置并由定时器
    // 重发新帧。新歌可能还在前奏（resolver 返回 null），不清空的话旧句子
    // 会一直留到第一句歌词出现。
    final contentChanged =
        !_isSameMusic(_lastMusic, music) || !identical(_lastPayload, payload);
    _lastMusic = music;
    _lastPayload = payload;
    if (contentChanged) {
      final controller = _controller;
      if (controller != null) _clearFrame(controller);
    }
    _applyConfig();
    _syncTimer();

    ref.onDispose(() {
      _disposed = true;
      _timer?.cancel();
      _timer = null;
      _appliedConfig = null;
      _settings?.removeListener(_onSettingsChanged);
      // 不要在这里调用 hide()：build 因切歌 / 换词重跑时，旧 build 延迟执行
      // 的关闭会和下一轮 apply(enabled: true) 竞争，把刚恢复的显示配置覆盖掉，
      // 结果就是切歌后桌面歌词不再出现。真正关闭由禁用时的 apply 和组合根
      // 的 controller.dispose 负责。
    });
  }

  /// 曲目身份是否未变。
  ///
  /// 曲中 `ensureCid` 回填 cid 会重建 Music、songKey 随之变化，但仍然是
  /// 同一首曲子，不该清空桌面歌词；只有两边 cid 都非空且不同才算换歌。
  bool _isSameMusic(Music? previous, Music? next) {
    if (previous == null || next == null) return previous == next;
    if (LyricsService.musicIdentityOf(previous) !=
        LyricsService.musicIdentityOf(next)) {
      return false;
    }
    if (previous.cid.isEmpty || next.cid.isEmpty) return true;
    return previous.cid == next.cid;
  }

  void _onSettingsChanged() {
    final manager = _settings;
    if (manager == null) return;
    _clickThrough = manager.desktopLyricsClickThrough;
    _applyConfig();
    _syncTimer();
  }

  String get _fontFamily {
    if (PlatformHelper.isWindows) return 'Microsoft YaHei';
    if (PlatformHelper.isMacOS) return 'PingFang SC';
    return 'Noto Sans CJK SC';
  }

  void _applyConfig() {
    final controller = _controller;
    final settings = _settings;
    if (controller == null || settings == null) return;

    final x = settings.desktopLyricsX;
    final y = settings.desktopLyricsY;
    final hasPosition = x != null && y != null;
    final config = DesktopLyricsConfig(
      interaction: DesktopLyricsInteractionConfig(
        enabled: _enabled,
        clickThrough: _clickThrough,
      ),
      text: DesktopLyricsTextConfig(
        fontSize: 34,
        textColor: const Color(0xFFF7F7FF),
        fontFamily: _fontFamily,
        textAlign: TextAlign.center,
        fontWeight: FontWeight.w600,
        translationFontSize: 18,
      ),
      background: const DesktopLyricsBackgroundConfig(
        opacity: 0.9,
        backgroundColor: Color(0xCC101018),
        backgroundRadius: 18,
        backgroundPadding: 10,
      ),
      gradient: const DesktopLyricsGradientConfig(textGradientEnabled: false),
      layout: DesktopLyricsLayoutConfig(
        overlayWidth: 980,
        // 固定高度：窗口常驻，不再随每句歌词/翻译的测量结果改尺寸。
        // 148 可容纳 34px 主歌词 + 最多两行 18px 翻译及内边距。
        overlayHeight: 148,
        overlayX: hasPosition ? x.toDouble() : null,
        overlayY: hasPosition ? y.toDouble() : null,
        monitorName: settings.desktopLyricsMonitor.isEmpty
            ? null
            : settings.desktopLyricsMonitor,
      ),
    );
    if (config == _appliedConfig) return;
    _appliedConfig = config;
    // 串行写配置：控制器只拿「已生效的配置」做去重，快速关→开时后一次
    // apply 可能被前一次尚未落地的关闭配置误判成重复而直接丢弃，
    // 原生窗口就再也不显示了。排队等前一次真正生效后再发下一次。
    _configWrites = _configWrites
        .then((_) async {
          final target = _controller;
          if (target == null) return;
          await target.apply(config);
        })
        .catchError((Object error, StackTrace stack) {
          debugPrint('desktop_lyrics apply failed: $error\n$stack');
        });
  }

  void _syncTimer() {
    final controller = _controller;
    if (controller == null) return;

    if (!_enabled) {
      _timer?.cancel();
      _timer = null;
      return;
    }
    if (_timer == null) {
      // 重新打开时原生窗口可能还保留着关闭前的句子，归零后首帧会重新发送
      // （包括空白帧），避免新歌前奏期间旧词滞留。
      _emptyFrameSent = false;
      _timer = Timer.periodic(_frameInterval, (_) => _tick());
    }
  }

  void _tick() {
    if (_disposed || !_enabled) return;
    final controller = _controller;
    if (controller == null) return;

    final source = _source;
    final payload = _payload;
    if (source == null || payload == null) {
      _renderEmpty(controller);
      return;
    }

    final frame = DesktopLyricFrameResolver.resolve(
      document: payload.document,
      position: source.position,
    );
    if (frame == null) {
      _renderEmpty(controller);
    } else {
      _emptyFrameSent = false;
      unawaited(controller.render(frame));
    }
    _maybeSavePosition(controller);
  }

  /// 清掉原生窗口里上一首 / 上一个来源的残留歌词。
  ///
  /// 控制器对相同帧会去重，所以显式发送空白帧后仍把 [_emptyFrameSent] 归零：
  /// 后续即使又算出同一句也要重新发一次，保证「先清空、再重发」。
  void _clearFrame(DesktopLyrics controller) {
    _emptyFrameSent = false;
    unawaited(
      controller.render(const DesktopLyricsFrame.line(currentLine: '')),
    );
  }

  void _renderEmpty(DesktopLyrics controller) {
    if (_emptyFrameSent) return;
    // 配置还没在原生侧启用时 render 会被控制器忽略；此时不能把“已清空”
    // 当成事实，等下一帧配置生效后再补发，否则旧歌词会一直留着。
    if (!controller.state.interaction.enabled) return;
    _emptyFrameSent = true;
    unawaited(
      controller.render(const DesktopLyricsFrame.line(currentLine: '')),
    );
  }

  void _maybeSavePosition(DesktopLyrics controller) {
    if (_clickThrough) return;
    final settings = _settings;
    if (settings == null) return;

    final now = DateTime.now();
    if (now.difference(_lastPositionSave) < _positionSaveInterval) return;
    _lastPositionSave = now;

    unawaited(() async {
      final position = await controller.getPosition();
      if (position == null || !position.hasCustomPosition) return;
      final x = position.x.round();
      final y = position.y.round();
      if (x == settings.desktopLyricsX &&
          y == settings.desktopLyricsY &&
          position.monitorName == settings.desktopLyricsMonitor) {
        return;
      }
      await settings.setDesktopLyricsPosition(x, y, position.monitorName);
    }());
  }
}

/// Android 原生侧 SuperLyricApi 歌词推送同步器。
///
/// 只负责把「当前曲目有效歌词」与「系统媒体会话实际曲目」对齐后推给原生：
/// - 媒体会话尚未切到当前曲目（crossfade 中 / 元数据尚未上报）时先不动旧歌词；
/// - 媒体会话切到当前曲目后发布对应文档；没有有效歌词时清除；
/// - 会话停止（媒体会话曲目清空）时清除。
///
/// 播放进度 / 暂停 / 倍速由 SuperLyric 服务端从 MediaSession 采集，
/// 这里不逐帧推送。
final superLyricSyncProvider = NotifierProvider<SuperLyricSync, void>(
  SuperLyricSync.new,
);

class SuperLyricSync extends Notifier<void> {
  static const String _clearKey = 'clear';

  SuperLyricService? _service;
  _SuperLyricCommand? _pending;
  Future<void>? _drainFuture;
  String? _scheduledKey;
  bool _disposed = false;

  @override
  void build() {
    _disposed = false;
    _service = ref.watch(superLyricServiceProvider);
    final service = _service;
    if (service == null) {
      ref.onDispose(() {
        _disposed = true;
      });
      return;
    }

    final music = ref.watch(currentMusicProvider);
    final mediaMusic = ref.watch(mediaSessionMusicProvider);
    final lyrics = ref.watch(currentMusicLyricsProvider).value;

    ref.onDispose(() {
      _disposed = true;
    });

    _reconcile(music, mediaMusic, lyrics);
  }

  void _reconcile(Music? music, Music? mediaMusic, LyricsPayload? lyrics) {
    if (_disposed) return;
    if (mediaMusic == null) {
      // 启动初期尚未建立媒体会话时不主动打扰服务；曾经推过歌词才需要清除。
      if (_scheduledKey != null && _scheduledKey != _clearKey) {
        _enqueueClear();
      }
      return;
    }
    if (music == null || !music.sameTrackAs(mediaMusic)) {
      // 队列已指向下一首，但系统媒体会话还停在上一首（crossfade / 取流中）：
      // 保留上一首的歌词不动，等元数据真正切换时再发布新曲目。
      return;
    }

    if (lyrics == null || lyrics.songKey != LyricsService.songKeyOf(music)) {
      _enqueueClear();
      return;
    }
    final document = SuperLyricDocumentBuilder.build(
      music: mediaMusic,
      document: lyrics.document,
    );
    if (document == null) {
      _enqueueClear();
      return;
    }

    final payload = lyrics;
    final key = <Object?>[
      LyricsService.songKeyOf(mediaMusic),
      mediaMusic.title,
      mediaMusic.artist.displayName,
      mediaMusic.album,
      mediaMusic.duration?.inMilliseconds,
      payload.songKey,
      payload.sourceId,
      identityHashCode(payload.document),
    ].join('\u0000');
    _enqueue(_SuperLyricCommand(key: key, document: document));
  }

  void _enqueueClear() {
    if (_disposed) return;
    if (_scheduledKey == _clearKey) return;
    _scheduledKey = _clearKey;
    _pending = const _SuperLyricCommand(key: _clearKey);
    _kickDrain();
  }

  void _enqueue(_SuperLyricCommand command) {
    if (_disposed) return;
    if (command.key == _scheduledKey) return;
    _scheduledKey = command.key;
    _pending = command;
    _kickDrain();
  }

  void _kickDrain() {
    if (_drainFuture != null) return;
    _drainFuture = _drain().whenComplete(() {
      _drainFuture = null;
      if (!_disposed && _pending != null) _kickDrain();
    });
  }

  Future<void> _drain() async {
    final service = _service;
    if (service == null) return;
    while (!_disposed) {
      final command = _pending;
      if (command == null) return;
      _pending = null;
      try {
        if (command.document != null) {
          await service.publish(command.document!);
        } else {
          await service.clear();
        }
      } catch (error) {
        debugPrint('[SuperLyric] 同步歌词失败: $error');
      }
    }
  }
}

class _SuperLyricCommand {
  const _SuperLyricCommand({required this.key, this.document});

  final String key;
  final Map<String, Object?>? document;
}
