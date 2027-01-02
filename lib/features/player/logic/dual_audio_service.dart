// ignore_for_file: constant_identifier_names

import 'dart:async';
import 'dart:math' as math;

import 'package:dart_automix/dart_automix.dart' show TempoCurve;
import 'package:flutter/foundation.dart';
import 'package:mpv_audio_kit/mpv_audio_kit.dart' as mpv;
import 'package:rxdart/rxdart.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:bilimusic/domain/play_mode.dart';
import 'package:bilimusic/features/player/models/player_state.dart';
import 'package:bilimusic/features/settings/logic/audio_output_options.dart';

/// 播放器角色枚举
enum PlayerRole {
  active, // 当前正在播放的活跃播放器
  standby, // 预加载下一首的待命播放器
}

/// 播放器状态信息
class PlayerStateInfo {
  final mpv.PlayerApi player;
  PlayerRole role;
  double volume;
  String? currentUrl;
  bool isReady;

  PlayerStateInfo({
    required this.player,
    this.role = PlayerRole.standby,
    this.volume = 1.0,
    this.currentUrl,
    this.isReady = false,
  });

  /// 重置播放器状态
  void reset() {
    volume = 1.0;
    currentUrl = null;
    isReady = false;
  }
}

/// 一次 crossfade 事务的状态，随调用链传递并在各 await 之后自查。
class _CrossfadeTxn {
  bool aborted = false;
}

/// 一次 AutoMix 片段过渡事务的状态。
///
/// 与 [_CrossfadeTxn] 同构：过渡一开始就先 [_swapPlayers]，active 立刻是
/// 下一首 B、standby 是旧曲 A。之后三者（B / 片段 / A）都按角色受控，所以
/// 不再需要「是否已交换」「片段是否已出声」这类读侧阶段标记。
class _AutomixTxn {
  /// 中止标记：所有等待循环每个 tick 都查。
  bool aborted = false;

  /// 是否已有接管路径（暂停 / 取消 / 异常恢复）完成收尾。
  bool handled = false;

  /// 收尾 Future 的单飞槽：暂停 / 取消 / 异常恢复谁先接管谁写入，其它入口
  /// （例如 playActive）等待它，避免并发收尾把新装载的流停掉。
  Future<void>? cleanupFuture;

  /// B 的接续点（无曲线时 `entry + overlap`；有共享 tempo curve 时
  /// `entry + b_source_s`）：暂停时把它当作交接完成的位置。
  final Duration continueAt;

  _AutomixTxn(this.continueAt);
}

/// 双播放器音频服务（引擎：mpv_audio_kit / libmpv）
/// 管理两个Player实例交替工作,实现真正的交叉淡入淡出
///
/// 与 just_audio 的关键差异：
/// - 系统媒体会话（通知栏 / SMTC / MPRIS）由 `audio_service` 独占，
///   两个 Player 不得调 `setMediaSession`（每进程单例，第二个持有者抛
///   StateError）；
/// - 播放/暂停认 `playWhenReady`（意图轴），`playing` 仅代表"真正出声"，
///   seek/缓冲期间会瞬抖；
/// - `stream.*` 不回放当前值，订阅前必须用 `player.state` 播种；
/// - `open()` 返回只等 loadfile 回复，就绪以 `seekCompleted` 或首个非零
///   `duration` 为准；
/// - mpv 音量是 0–100 百分比，应用层 0.0–1.0 由 `_toMpvVolume` 单点换算。
class DualAudioService {
  // 两个播放器实例(使用late延迟初始化)
  late PlayerStateInfo _playerA;
  late PlayerStateInfo _playerB;

  // 统一状态机：替代原 _state / CrossfadeState / _isPreloading / _isCrossfading 三件套
  final ValueNotifier<PlayerState> _playerState = ValueNotifier(PlayerIdle());
  final ValueNotifier<Duration> _position = ValueNotifier(Duration.zero);
  final ValueNotifier<Duration> _duration = ValueNotifier(Duration.zero);
  final ValueNotifier<PlayMode> _playMode = ValueNotifier(PlayMode.sequential);
  // 实时音质：实际命中的流音质代码（30xxx），由 PlayerCoordinator 取流后写入；
  // 空串表示尚未取流（UI 回退显示设置里的请求音质）。
  final ValueNotifier<String> _actualQualityId = ValueNotifier('');

  // ── 音频输出观测（音频输出页消费）────────────────────────────────
  // A/B 两路播放器的 `audio-device-list` 并集。mpv 在 core 初始化之后才
  // 报真设备，起步阶段是空列表——页面据此显示「设备列表尚未就绪」。
  final ValueNotifier<List<mpv.Device>> audioDevices = ValueNotifier(const []);

  // 当前实际生效的输出设备。mpv 请求的设备不在时会**回退到 auto**，
  // 这个回退必须让页面看见，否则用户会以为「我明明选了耳机」。
  final ValueNotifier<mpv.Device> audioDevice = ValueNotifier(mpv.Device.auto);

  // 待命播放器的初始音量种子。equal-power 曲线从 0 起，AudioTrack 长时静音会卡顿，
  // 所以保留一个极小非零值让 AudioTrack 持续激活；0.01 听感上无影响。
  // （换算成 mpv 百分比是 1.0，语义不变。）
  final double _standbyVolume = 0.01;
  // 音频轨道启动的额外延迟。配合上面的极小种子音量，50ms 已足够稳定。
  final int _audioTrackStartupDelay = 50;

  // 待命播放器的起播点（AutoMix 的 B 入口秒）。
  //
  // 默认 `Duration.zero`，即「从曲目开头起播」——与引入 AutoMix 之前完全
  // 一致。PlayerCoordinator 拿到引擎的 cue 后经 [setStandbyStart] 写入，
  // [_primeActive] 在 fade 开始前 seek 到这里；待命播放器 reset（那条流
  // 已经卸掉）时必须一起归零，否则会被下一首的预载继承。
  Duration _standbyStart = Duration.zero;

  /// 本次 `playActive` 起播前要跳到的位置（启动恢复上次进度时由
  /// PlayerCoordinator 预先写入；其它播放路径保持 null，从 0 起播）。
  Duration? _pendingStartPosition;

  /// 启动恢复的占位时间线：当前还没有装载音源，但 UI 需要看到上次的
  /// 曲目进度与暂停态（按播放键时再从该位置真正装载）。
  bool _restoredTimeline = false;

  // 音量：相对音量模型
  // 实际输出 = _numericalValue（用户设定，持久化） × _relativeVolume（fade 内部比率 0..1）
  static const String KEY_VOLUME = 'player_volume';
  static const double DEFAULT_VOLUME = 1.0;
  final ValueNotifier<double> _numericalValue = ValueNotifier(DEFAULT_VOLUME);
  final ValueNotifier<double> _relativeVolume = ValueNotifier(1.0);
  double _previousNonZeroValue = DEFAULT_VOLUME;

  // 订阅管理
  final List<StreamSubscription> _subscriptions = [];

  // 回调函数
  Function()? onPlaybackCompleted;
  Function(Duration)? onPositionChanged;
  Function(AudioState)? onStateChanged;

  /// 活跃播放器的流装载失败（mpv `end-file error`）。
  ///
  /// 参数是失败源的标识，与 [currentAudioUrl] 写入的值一致。播放器此时已经
  /// 被置回 Idle；调用方可以据此切到 direct URL / 整份下载回退。只在
  /// active 路、且不是 AutoMix 片段事务期间触发。
  void Function(String source)? onActiveSourceError;

  DualAudioService();

  // initialize() 是否已跑过（见其注释里的幂等说明）。
  bool _initialized = false;

  // dispose() 是否已跑过（见其注释里的幂等说明）。
  bool _disposed = false;

  // 播放请求世代。内容替换（open）本身由 mpv_audio_kit 的 load epoch 保证
  // 「后发者胜」，但旧请求在 open 返回后还会继续写音量 / 发起 play()。
  // 每次 playActive / stop / beginPlayRequest 都会自增这里，旧请求醒来后
  // 发现世代已变就整段放弃，不再产生任何副作用。
  int _playEpoch = 0;

  // 在途 crossfade 事务。用户暂停 / 停止 / 切歌时经 [_abortCrossfade] 置位，
  // 在途事务在每个 await 之后只认自己这一份标记，以「中止」收尾。
  _CrossfadeTxn? _crossfadeTxn;

  // ── AutoMix 片段（第三播放器）──────────────────────────────────────
  //
  // 片段是「A 尾 + B 头」离线渲染出来的一小段 WAV（1.5–12 s）。它单独占
  // 一个播放器，不参与 [_playerA]/[_playerB] 的角色交换：
  //   A 播当前曲 → 到出口时 A 快速淡出、片段接手 → 片段尾把 standby 上的
  //   B 从入口接过来 → 交换 A/B 角色，片段退场。
  //
  // **惰性创建**：只有 AutoMix 开启、第一次预载片段时才建。关闭 AutoMix 的
  // 用户不会多养一个 libmpv 实例，也不会多一份内存。
  PlayerStateInfo? _segmentPlayer;

  // 片段播放器创建的单飞 Future（并发预载只创建一次，避免 libmpv 泄漏）。
  Future<bool>? _ensuringSegmentPlayer;

  // 在途片段事务；与 [_crossfadeTxn] 互斥（同时只允许一种过渡）。
  _AutomixTxn? _automixTxn;

  // 接缝参数。
  //
  // 两处接缝都不再「发 play 命令后按墙钟淡出旧声源」：新声源先静音预卷，
  // 等它真的在走时钟，再按旧声源的实时内容位置静音 seek 对齐，最后才做
  // 短交叉。这些常数只影响听感，不影响正确性。
  static const int _automixHeadFadeMs = 120;

  /// 尾部交接的增益窗口。
  ///
  /// 刻意做得比头部短：片段的尾巴已经是 B 的内容（引擎的等功率曲线收到
  /// `gb → 1`，`mixEqualPower`），两路本质上是同一段音频，正确的做法是
  /// 「快速拼接」而不是「长时间交叉」。窗口越长，两路 AO 缓冲差 / 对齐
  /// 残差造成的中段梳状或电平起伏越明显——真机上就是「像音量从 0 拉到满」
  /// 的那种长斜坡。
  static const int _automixTailFadeMs = 80;

  /// 等「新声源真的在走」的上限。超过就回退，绝不在静音里淡出旧声源。
  static const Duration _automixAudibleTimeout = Duration(milliseconds: 1200);

  /// 预卷判定「真的在走」需要的位置前进量。
  ///
  /// `playing` 变 true 比真实出声早 100–300ms（mpv 一 unpause 就报 playing，
  /// 但 AO 还在初始化 / 解码器还没吐数据）。拿它当证据，日志里就会出现
  /// 「片段对齐误差 -173ms」这种假启动，紧接着的淡入正好落在空洞上。
  static const Duration _automixClockAdvance = Duration(milliseconds: 80);

  /// seek 之后的回填窗口。seek 会 flush demuxer/AO，紧跟着淡入就会把回填
  /// 空洞原样播出来（真机听感是「有人快速按了几下暂停」）。这段窗口里旧
  /// 声源仍在满音量，新声源静音，多等不亏。
  static const Duration _automixSettleWindow = Duration(milliseconds: 200);

  /// 回填窗口内的停顿判定：位置这么久没前进，就认为还在回填，窗口延长一档。
  static const Duration _automixFlowStall = Duration(milliseconds: 120);

  /// 尾部对齐提前量：交接点之前这么久就把 B 对齐好并让它跑稳，
  /// 交接点只剩纯增益交叉，不再「片段淡出、B 还在回填」。
  static const int _automixTailAlignLead = 600;

  /// 内容对齐容差。跨两个独立 libmpv 实例，存在固定的 AO 缓冲差；
  /// 30ms 以内听感上已经是同一点，继续迭代只会反复 flush（每次 flush 都是
  /// 一个新的回填空洞）。
  static const Duration _automixAlignTolerance = Duration(milliseconds: 30);

  // 音频输出四项的最近一次请求值。片段播放器惰性创建，创建时要按这四个
  // 值重放一次，否则「用户选了耳机 / 独占」在片段上会退回默认设备。
  Duration _audioDelay = Duration.zero;
  bool _audioExclusive = false;
  int _audioSampleRate = 0;
  mpv.Device _audioDevice = mpv.Device.auto;

  /// 应用层音量是 0.0–1.0 线性值，mpv 的 `volume` 是 0–100 百分比。
  /// 全链路**只此一处换算**，所有调用点一律传应用层值。
  /// `volume-max` 默认 130，应用层 clamp 后天然 ≤100，不需要 setVolumeMax。
  double _toMpvVolume(double v01) => v01 * 100;

  /// 创建播放器。**两个 Player 都不得调用 setMediaSession**：
  /// mpv_audio_kit 的媒体会话是每进程单例（Player._mediaSessionOwner），
  /// A/B 双播放器下第二个持有者会直接抛 StateError。系统媒体会话
  /// （通知栏 / SMTC / MPRIS）由 audio_service 独占。
  ///
  /// `resumePlayback` 显式关闭：音乐播放器语义是「每次 open 都从头播」，
  /// 绝不静默续播（虽然我们从不调 writeResumeConfig，这是双保险）。
  /// `autoPlay` 保持默认 false：open 只装载不播放，播放由 play() 显式发起。
  ///
  /// 缓存上限同时收窄为 32MiB 前向，回跳 4MiB。
  mpv.PlayerApi _createPlayer() {
    final player = mpv.Player(
      configuration: const mpv.PlayerConfiguration(resumePlayback: false),
    );
    // fire-and-forget：写入失败（dispose 竞态会抛 StateError）不能变成未处理的
    // 异步错误。
    unawaited(
      player
          .setDemuxer(
            mpv.DemuxerSettings(
              maxBytes: 32 * 1024 * 1024,
              maxBackBytes: 4 * 1024 * 1024,
            ),
          )
          .catchError(_ignorePlayerSetupError),
    );
    unawaited(
      player
          .setCache(mpv.CacheSettings(secs: const Duration(seconds: 120)))
          .catchError(_ignorePlayerSetupError),
    );
    return player;
  }

  /// 播放器参数写入失败只记日志，不影响播放主流程。
  void _ignorePlayerSetupError(Object error, StackTrace stack) {
    debugPrint('[DualAudioService] 播放器缓存参数设置失败，沿用默认值: $error');
  }

  /// 初始化两个播放器实例。
  ///
  /// **幂等**：组合根（`dualAudioServiceProvider`）和 `PlayerCoordinator.initialize`
  /// 会各调一次。历史上第二次调用会默默重建一对播放器、丢弃旧的一对——
  /// just_audio 时代只是白建两个 AudioPlayer，mpv 时代等于白养两份 libmpv
  /// 句柄与事件 isolate（还要重复挂监听），必须拦下。
  void initialize() {
    if (_initialized) {
      debugPrint('[DualAudioService] 已初始化，跳过重复 initialize');
      return;
    }
    _initialized = true;
    _playerA = PlayerStateInfo(
      player: _createPlayer(),
      role: PlayerRole.active,
    );
    _playerB = PlayerStateInfo(
      player: _createPlayer(),
      role: PlayerRole.standby,
    );

    _setupPlayerListeners(_playerA);
    _setupPlayerListeners(_playerB);

    // 两路的设备订阅都挂好之后，再从同步快照建立基线（stream.* 不回放
    // 当前值）。此后任何一侧的 audio-device-list / audio-device 变化都会
    // 重走一遍这两行的逻辑，晚一步的事件覆盖这里的初值即可。
    _publishAudioDevices();
    audioDevice.value = _activePlayer.player.state.audioDevice;

    // 异步加载持久化音量（不影响初始化流程）
    _loadPersistedVolume();

    debugPrint('[DualAudioService] 双播放器初始化完成');
  }

  /// 从 SharedPreferences 恢复音量，并应用到两个播放器
  Future<void> _loadPersistedVolume() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      final v = (prefs.getDouble(KEY_VOLUME) ?? DEFAULT_VOLUME).clamp(0.0, 1.0);
      _numericalValue.value = v;
      if (v > 0) _previousNonZeroValue = v;
      await _activePlayer.player.setVolume(_toMpvVolume(v));
      await _standbyPlayer.player.setVolume(_toMpvVolume(v));
      debugPrint('[DualAudioService] 恢复音量 $v');
    } catch (e) {
      debugPrint('[DualAudioService] 恢复音量失败 $e');
    }
  }

  /// 获取活跃播放器引用
  PlayerStateInfo get _activePlayer {
    return _playerA.role == PlayerRole.active ? _playerA : _playerB;
  }

  /// 是否存在可读的播放器实例（未初始化时 late 字段不可读）。
  bool get _hasPlayer => _initialized;

  /// 获取待命播放器引用
  PlayerStateInfo get _standbyPlayer {
    return _playerA.role == PlayerRole.standby ? _playerA : _playerB;
  }

  /// 为播放器建立监听。
  ///
  /// 与 just_audio 的 BehaviorSubject 相反，mpv_audio_kit 的 `stream.*`
  /// **不回放当前值**——订阅瞬间不会收到当前值，只收之后的增量。
  /// 所以末尾必须先播种一次；否则 crossfade 交换角色、standby 复用时
  /// 状态机会停在旧值。事件回调里一律读 `player.state` 同步快照（包保证
  /// 快照先于对应流事件更新）。
  void _setupPlayerListeners(PlayerStateInfo playerInfo) {
    final player = playerInfo.player;

    // 播放/暂停意图轴：状态机、通知栏都认它；跨 seek 与缓冲稳定。
    _subscriptions.add(
      player.stream.playWhenReady.listen(
        (_) => _recomputeAudioState(playerInfo),
      ),
    );
    // 实际出声轴 + 两种"卡"。`playing` 在 seek/缓冲期间会瞬抖，
    // 绝不拿来判播放/暂停，只在派生状态时经由 state 快照参与 spinner 判定。
    _subscriptions.add(
      player.stream.playing.listen((_) => _recomputeAudioState(playerInfo)),
    );
    _subscriptions.add(
      player.stream.buffering.listen((_) => _recomputeAudioState(playerInfo)),
    );
    _subscriptions.add(
      player.stream.pausedForCache.listen(
        (_) => _recomputeAudioState(playerInfo),
      ),
    );
    // 自然 EOF（keep-open 策略下 mpv 停在末尾，completed 是权威"播完"信号）。
    _subscriptions.add(
      player.stream.completed.listen((_) => _recomputeAudioState(playerInfo)),
    );
    // 每次 loadfile / seek 后 mpv 重新初始化播放环（PLAYBACK_RESTART）
    // 都会触发 seekCompleted——「文件就绪」的权威信号，standby 的 isReady 由它置位。
    _subscriptions.add(
      player.stream.seekCompleted.listen(
        (_) => _markReadyIfPreloaded(playerInfo),
      ),
    );
    // duration 也是 standby 就绪的兜底信号（首个非零时长）；同时喂给 UI。
    _subscriptions.add(
      player.stream.duration.listen((duration) {
        _markReadyIfPreloaded(playerInfo);
        if (playerInfo.role == PlayerRole.active && duration > Duration.zero) {
          _duration.value = duration;
        }
      }),
    );
    // 监听播放位置(保留 200ms 节流；mpv 侧约 30Hz)
    _subscriptions.add(
      player.stream.position
          .transform(
            ThrottleStreamTransformer<Duration>(
              (_) => Stream<Duration>.periodic(
                const Duration(milliseconds: 200),
                (_) => Duration.zero,
              ),
            ),
          )
          .listen((position) {
            if (playerInfo.role == PlayerRole.active) {
              _position.value = position;
              onPositionChanged?.call(position);
            }
          }),
    );
    // 引擎侧终态错误（装载/解码失败）：mpv 的 open() 只等命令回复，装载失败
    // 是异步 end-file 事件——不像 just_audio 的 setUrl 会直接抛。不接住的话
    // active 会永远停在 PlayerBuffering，standby 的 isReady 永不置位。
    _subscriptions.add(
      player.stream.error.listen(
        (error) => _handleEngineError(playerInfo, error),
      ),
    );

    // 输出设备清单：两路各报一份 `audio-device-list`，每次事件都按两路的
    // 当前快照重算并集（增删都能反映，不只是追加）。
    _subscriptions.add(
      player.stream.audioDevices.listen((_) => _publishAudioDevices()),
    );
    // 当前设备只认**活跃那路**的事件：`_broadcast` 总是把两路设成同一个值，
    // 由活跃路回读既不会串，也能把 mpv 的「请求的设备不存在，回退到 auto」
    // 如实带出来。
    _subscriptions.add(
      player.stream.audioDevice.listen((device) {
        if (playerInfo.role == PlayerRole.active) audioDevice.value = device;
      }),
    );

    _seedFromState(playerInfo);
  }

  /// 用 A/B（以及已创建的片段播放器）的当前快照重算 [audioDevices]。
  ///
  /// 取并集而不是「谁最后报的听谁的」：几路的清单应该一致，但更新时机
  /// 会差一拍，取后者会让下拉在 crossfade 前后闪一下。
  void _publishAudioDevices() {
    if (!_initialized) return;
    final lists = <List<mpv.Device>>[
      _playerA.player.state.audioDevices,
      _playerB.player.state.audioDevices,
    ];
    final segment = _segmentPlayer;
    if (segment != null) lists.add(segment.player.state.audioDevices);
    audioDevices.value = mergeAudioDevices(lists);
  }

  /// 播种：mpv 的流不回放当前值，订阅之后先从同步快照推一次派生状态，
  /// 让状态机 / _position / _duration 从真实状态出发，而不是停在默认值。
  void _seedFromState(PlayerStateInfo playerInfo) {
    _recomputeAudioState(playerInfo);
    if (playerInfo.role == PlayerRole.active) {
      final state = playerInfo.player.state;
      _position.value = state.position;
      if (state.duration > Duration.zero) {
        _duration.value = state.duration;
      }
    }
  }

  /// 从 mpv 的同步状态快照派生应用层状态机（只在事件到达时调用）。
  ///
  /// 轴语义：
  /// - `playWhenReady`  = 播放/暂停意图（按钮、通知栏、状态机都认它）
  /// - `playing`        = 真正出声（mpv `core-idle` 取反；seek/缓冲期间瞬抖）
  /// - `buffering`      = start-file → file-loaded 的装载缓冲
  /// - `pausedForCache` = 播放中网络断流卡顿（mpv 的 paused-for-cache）
  /// - `completed`      = 自然 EOF
  void _recomputeAudioState(PlayerStateInfo playerInfo) {
    // AutoMix 片段过渡期间状态由事务显式维护，
    // 静音预卷 / 对齐 / 暂停收尾由事务驱动。
    if (_automixTxn != null) return;
    final state = playerInfo.player.state;

    // 检测播放完成——只认活跃播放器，且只在进入该状态时触发一次
    // （completed 流本身去重，这里再加状态机守卫，防止重复回调 Coordinator）。
    if (state.completed &&
        playerInfo.role == PlayerRole.active &&
        _playerState.value is! PlayerCompleted) {
      debugPrint('[DualAudioService] 检测到播放完成');
      _playerState.value = PlayerCompleted();
      onPlaybackCompleted?.call();
      return;
    }

    // 更新内部状态(只报告活跃播放器的状态)
    if (playerInfo.role == PlayerRole.active) {
      AudioState newState;
      if (state.completed) {
        // 已处于 PlayerCompleted 时的后续事件维持 stopped，不翻回 paused
        newState = AudioState.stopped;
      } else if (state.buffering || state.pausedForCache) {
        newState = AudioState.buffering;
      } else {
        // 意图轴：playWhenReady 才是"要不要播"。mpv 的 `playing` 是实际出声，
        // seek/缓冲期间会瞬抖——用它会让 UI 每次 seek 闪一下暂停。
        newState = state.playWhenReady ? AudioState.playing : AudioState.paused;
      }

      // 只在状态真正改变时才更新，避免不必要的通知
      if (_audioStateOf(_playerState.value) != newState) {
        debugPrint(
          '[DualAudioService] 状态变更 ${_audioStateOf(_playerState.value)} -> $newState '
          '(intent=${state.playWhenReady}, output=${state.playing}, '
          'buffering=${state.buffering}, stalled=${state.pausedForCache}, '
          'completed=${state.completed})',
        );
        _syncPlayerStateFromAudio(newState);
        onStateChanged?.call(newState);
      }
    }
  }

  /// standby 的就绪门。
  ///
  /// `open()` 返回只代表 loadfile 回复落地、文件还没解码；若照旧立即置位
  /// isReady，crossfade 会在静音里开始（fade 进去听不到声）。现在由两个
  /// 就绪信号置位：
  /// - `seekCompleted`（PLAYBACK_RESTART，每次 loadfile 后必触发一次）；
  /// - 首个非零 `duration`（FILE_LOADED 时到达，兜底）。
  /// 只认「预加载过且未就绪」的 standby，避免 seek / 角色复用误置位。
  void _markReadyIfPreloaded(PlayerStateInfo playerInfo) {
    if (playerInfo.role != PlayerRole.standby) return;
    if (playerInfo.currentUrl == null || playerInfo.isReady) return;
    if (playerInfo.player.state.duration > Duration.zero) {
      playerInfo.isReady = true;
      debugPrint(
        '[DualAudioService] 待命播放器就绪 (${playerInfo.player.state.duration})',
      );
    }
  }

  /// 引擎装载失败的兜底：mpv 把装载失败异步化（end-file error 事件），
  /// 不接住的话 active 会永远停在 PlayerBuffering。stop 的 reason=0 不进
  /// 这条流（只报真失败），所以正常停止/切歌不会误触。
  void _handleEngineError(
    PlayerStateInfo playerInfo,
    mpv.MpvPlayerError error,
  ) {
    if (playerInfo.currentUrl == null) return;
    if (error is! mpv.MpvEndFileError) return;
    // 片段过渡期间 A/B 的状态由片段事务自己维护；只有片段播放器自己的
    // 引擎错误需要把 isReady 拉低（让等待循环走超时/交接）。
    if (_automixTxn != null && !identical(playerInfo, _segmentPlayer)) {
      debugPrint(
        '[DualAudioService] 片段过渡中忽略 ${playerInfo.role} 的引擎错误: '
        '${error.message}',
      );
      return;
    }
    debugPrint(
      '[DualAudioService] 装载失败 (${playerInfo.role}): ${error.message} '
      '(code=${error.code})',
    );
    final failedSource = playerInfo.currentUrl;
    if (playerInfo.role == PlayerRole.standby) {
      playerInfo.isReady = false;
    } else if (_playerState.value is! PlayerIdle &&
        _playerState.value is! PlayerCompleted) {
      // 与 playActive 的 catch 同一语义：回到 Idle，让 UI 可重试
      _playerState.value = PlayerIdle();
      onStateChanged?.call(AudioState.stopped);
      // 回调放在状态落定之后：监听方可以立刻发起 direct URL 回退，
      // UI 至少能看到一次 Idle -> Buffering，而不是停在旧状态。
      if (failedSource != null) {
        onActiveSourceError?.call(failedSource);
      }
    }
  }

  /// 从 AudioState 推导 PlayerState，保留 fadeCountdown
  void _syncPlayerStateFromAudio(AudioState audioState) {
    final current = _playerState.value;
    final fadeCountdown = current is PlayerPlaying
        ? current.fadeCountdown
        : null;

    switch (audioState) {
      case AudioState.playing:
        _playerState.value = PlayerPlaying(fadeCountdown: fadeCountdown);
        break;
      case AudioState.paused:
        _playerState.value = PlayerPaused();
        break;
      case AudioState.buffering:
        _playerState.value = PlayerBuffering();
        break;
      case AudioState.stopped:
        _playerState.value = PlayerIdle();
        break;
    }
  }

  /// 从 PlayerState 提取 AudioState 等价值（仅用于日志/旧回调）
  static AudioState _audioStateOf(PlayerState state) {
    return switch (state) {
      PlayerIdle _ => AudioState.stopped,
      PlayerBuffering _ => AudioState.buffering,
      PlayerPlaying _ => AudioState.playing,
      PlayerPaused _ => AudioState.paused,
      PlayerCompleted _ => AudioState.stopped,
    };
  }

  // ============ 公开API ============

  /// 获取活跃播放器
  mpv.PlayerApi get activePlayer => _activePlayer.player;

  /// 获取待命播放器
  mpv.PlayerApi get standbyPlayer => _standbyPlayer.player;

  /// 获取当前播放状态（PlayerState sealed class 单一状态机）
  ValueListenable<PlayerState> get playerState => _playerState;

  /// 旧 AudioState 派生（仅给 BaseAudioHandler / 旧 UI 兜底用）
  AudioState get currentAudioState => _audioStateOf(_playerState.value);

  /// 获取当前播放位置
  ValueNotifier<Duration> get position => _position;

  /// 获取当前音频时长
  ValueNotifier<Duration> get duration => _duration;

  /// 获取当前播放模式
  ValueNotifier<PlayMode> get playMode => _playMode;

  /// 当前实际播放流的音质代码（30xxx）；空串表示尚未取流。
  ValueListenable<String> get actualQualityId => _actualQualityId;

  /// 获取是否正在播放 —— 意图轴。
  bool get isPlaying {
    if (_automixTxn != null) return _playerState.value is PlayerPlaying;
    return _hasPlayer && _activePlayer.player.state.playWhenReady;
  }

  /// 获取当前播放位置(同步)
  Duration get currentPosition => _restoredTimeline
      ? _position.value
      : (_hasPlayer ? _activePlayer.player.state.position : _position.value);

  /// 获取当前音频时长(同步)
  Duration get currentDuration => _restoredTimeline
      ? _duration.value
      : (_hasPlayer ? _activePlayer.player.state.duration : _duration.value);

  /// 当前活跃曲目的播放源（本地文件路径或网络 URL），尚未装载时为空。
  ///
  /// AutoMix 用它当「A → B」配对分析里的 fromPath。未初始化时
  /// 没有播放器实例，必须走 [_hasPlayer] 守卫，不能读 late 字段。
  String? get currentAudioUrl => _hasPlayer ? _activePlayer.currentUrl : null;

  /// 待命播放器当前装载的播放源（尚未装载时为空）。
  ///
  /// 协调器在发起过渡前用它快照「下一首流」，失败回滚时据此判断 active 是否已切到新曲。
  String? get standbyAudioUrl => _hasPlayer ? _standbyPlayer.currentUrl : null;

  /// 当前已缓冲到的绝对位置（mpv `demuxer-cache-time`）。
  ///
  /// mpv_audio_kit 的 `PlayerState.buffer` 文档明确：这是从曲目开头的绝对
  /// 时间戳，可直接用作 audio_service 的 bufferedPosition（不要再加
  /// position）。取与 position 的较大者，避免 demuxer 抖动瞬间出现
  /// bufferedPosition < updatePosition；未装载时两者都是零，天然退化为
  /// 旧行为。
  Duration get currentBufferedPosition {
    if (_restoredTimeline || !_hasPlayer) return _position.value;
    final state = _activePlayer.player.state;
    final position = state.position;
    final buffer = state.buffer;
    return buffer > position ? buffer : position;
  }

  /// 获取播放进度百分比
  double get progressPercentage {
    if (_restoredTimeline) {
      final total = _duration.value.inMilliseconds;
      return total == 0 ? 0.0 : _position.value.inMilliseconds / total;
    }
    final state = _activePlayer.player.state;
    if (state.duration.inMilliseconds == 0) {
      return 0.0;
    }
    return state.position.inMilliseconds / state.duration.inMilliseconds;
  }

  /// 展示启动恢复的占位时间线：未装载音源前先让 UI 看到上次的曲目进度，
  /// 并把状态置为暂停（按播放键时由协调器按该位置装载）。
  void showRestoredTimeline({
    required Duration position,
    required Duration duration,
  }) {
    _restoredTimeline = true;
    _position.value = position < Duration.zero ? Duration.zero : position;
    _duration.value = duration < Duration.zero ? Duration.zero : duration;
    _playerState.value = PlayerPaused();
  }

  /// 更新占位时间线的播放位置（恢复态下拖动进度条）。
  void updateRestoredTimelinePosition(Duration position) {
    if (!_restoredTimeline) return;
    _position.value = position < Duration.zero ? Duration.zero : position;
  }

  /// 结束占位时间线，后续从真实播放器读数。
  void clearRestoredTimeline() {
    _restoredTimeline = false;
  }

  /// 设置下一次 [playActive] 装载完成后的起播位置。
  ///
  /// 只在真正开始装载时消费；位置为零等同不设置。
  void setPendingStartPosition(Duration position) {
    _pendingStartPosition = position > Duration.zero ? position : null;
  }

  /// 是否处于淡入淡出中（替代旧 isCrossfading + crossfadeState）
  bool get isFading =>
      _playerState.value is PlayerPlaying &&
      (_playerState.value as PlayerPlaying).fadeCountdown != null;

  /// 检查待命播放器是否就绪
  bool get isStandbyReady => _standbyPlayer.isReady;

  /// 片段播放器是否已创建并就绪（AutoMix 未启用时恒为 false）。
  bool get isSegmentReady {
    final segment = _segmentPlayer;
    return segment != null && segment.isReady;
  }

  /// 片段是否已经装进播放器（诊断用；比 [isSegmentReady] 宽松，不要求
  /// duration 已回填）。
  bool get hasSegmentPlayer => _segmentPlayer != null;

  /// 诊断用：片段播放器（未创建时为 null）。
  PlayerStateInfo? get segmentPlayerInfo => _segmentPlayer;

  /// 用户音量（供 UI 订阅）
  ValueListenable<double> get volume => _numericalValue;

  /// 当前实际输出音量 = 用户值 × 相对比率
  double get effectiveVolume => _numericalValue.value * _relativeVolume.value;

  /// 当前 fade 相对比率（实际输出 = 用户音量 × 它）。诊断用。
  double get relativeVolume => _relativeVolume.value;

  /// 诊断用：当前出声的那路播放器（测试页读引擎快照，不参与播放逻辑）。
  PlayerStateInfo get activePlayerInfo => _activePlayer;

  /// 诊断用：待命（预加载）的那路播放器。
  PlayerStateInfo get standbyPlayerInfo => _standbyPlayer;

  /// 写状态机：替代 setPreloading + 直接赋值 crossfadeState/_isCrossfading
  void setPlayerState(PlayerState state) {
    _playerState.value = state;
  }

  /// 写入实际命中的流音质代码（PlayerCoordinator 在取流成功后调用）
  void setActualQuality(String qualityId) {
    _actualQualityId.value = qualityId;
  }

  // ============ 音量控制 ============

  /// 设置用户音量（持久化）。fade 进行中只更新用户值，fade 曲线自己走完。
  Future<void> setVolume(double value) async {
    final v = value.clamp(0.0, 1.0);
    _numericalValue.value = v;
    if (v > 0) _previousNonZeroValue = v;
    if (_automixTxn != null) {
      // 片段过渡期间三路音量由事务自己的曲线管理（A 淡出 / 片段 / B 淡入）。
      // 这里若按 _relativeVolume 乘一遍会把曲线覆盖成 0 或跳变；只记用户值，
      // 事务在交接 / 收尾时用最新值归位。
      await _persistVolume(v);
      return;
    }
    final effective = v * _relativeVolume.value;
    await _activePlayer.player.setVolume(_toMpvVolume(effective));
    await _standbyPlayer.player.setVolume(_toMpvVolume(effective));
    final segment = _segmentPlayer;
    if (segment != null) {
      await segment.player.setVolume(_toMpvVolume(effective));
      segment.volume = effective;
    }
    await _persistVolume(v);
  }

  Future<void> _persistVolume(double v) async {
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.setDouble(KEY_VOLUME, v);
    } catch (e) {
      debugPrint('[DualAudioService] 保存音量失败 $e');
    }
  }

  /// 静音 / 取消静音切换
  Future<void> toggleMute() async {
    if (_numericalValue.value > 0) {
      await setVolume(0);
    } else {
      await setVolume(_previousNonZeroValue);
    }
  }

  // ============ 音频效果（DSP af 链） ============

  /// 最近一次下发给两个播放器的效果包（诊断用；事实来源在
  /// `AudioEffectsService`）。
  mpv.AudioEffects _audioEffects = const mpv.AudioEffects();
  mpv.AudioEffects get audioEffects => _audioEffects;

  /// 把整包效果原子地下发给 **两个** 播放器。
  ///
  /// **两路都必须写**：crossfade 交换角色后原 standby 变 active，只写
  /// 一路会出现「切歌后效果凭空消失」的幽灵问题。`af` 是 per-instance
  /// 属性、不随 loadfile 丢失，启动时由 PlayerCoordinator 恢复一次即可，
  /// 不需要在每次 open 时重放。
  ///
  /// typed bundle 拥有整条 af 链（`setRawProperty('af', ...)` 会被包
  /// 拒绝）；本类的首笔写入即使全默认也必须发出——包内 `_afChainWritten`
  /// 语义要求第一次写覆盖 mpv.conf 里可能残留的 af。
  ///
  /// 单路失败只记日志不抛：效果包的事实来源在 AudioEffectsService，
  /// 一路失败（另一路成功）会导致两路 af 不一致的瞬时偏差，但 crossfade
  /// 只在两路都成功应用时才听感一致；下次启动会整体重放。调用方
  /// （PlayerCoordinator）拿到的是已吞错的 Future，可安全 await。
  Future<void> setAudioEffects(mpv.AudioEffects effects) async {
    if (!_initialized) {
      debugPrint('[DualAudioService] 未初始化，跳过效果下发');
      return;
    }
    _audioEffects = effects;
    try {
      await _activePlayer.player.setAudioEffects(effects);
    } catch (e) {
      debugPrint('[DualAudioService] 活跃播放器应用效果失败: $e');
    }
    try {
      await _standbyPlayer.player.setAudioEffects(effects);
    } catch (e) {
      debugPrint('[DualAudioService] 待命播放器应用效果失败: $e');
    }
    // 片段播放器与 A/B 走同一条用户效果链：片段虽然离线渲染过 EQ 过渡，
    // 用户自己的 EQ / 压缩器等仍应保持一致，否则过渡期间音色会跳。
    final segment = _segmentPlayer;
    if (segment != null) {
      try {
        await segment.player.setAudioEffects(effects);
      } catch (e) {
        debugPrint('[DualAudioService] 片段播放器应用效果失败: $e');
      }
    }
  }

  // ============ 音频输出（延迟 / 独占 / 采样率 / 设备）============

  /// 把一次输出属性写下发给 **A/B 两路**播放器。
  ///
  /// 与 [setAudioEffects] 同构，差别只在错误策略：效果包那边单路失败
  /// 永远吞掉（事实来源在服务层，下次启动整体重放）；这里**两路都失败
  /// 才 rethrow**——用户刚在设置页点了一下，一个 SnackBar 比静默失败诚实，
  /// 而单路成功仍然值得继续用（另一路下次启动补上）。
  ///
  /// `_broadcast` 也是「逐字段下发」的落点：`audio-exclusive` /
  /// `audio-samplerate` / `audio-device` 任一变更都会让 mpv **重建 AO**
  /// （短暂静音），`audio-delay` 不会，所以调用方每次只推改动的那一项，
  /// 不要图省事打包成一个 apply()。
  Future<void> _broadcast(
    String what,
    Future<void> Function(mpv.PlayerApi player) apply,
  ) async {
    if (!_initialized) {
      debugPrint('[DualAudioService] 未初始化，跳过$what 下发');
      return;
    }
    Object? firstError;
    var succeeded = false;
    final players = <PlayerStateInfo>[_activePlayer, _standbyPlayer];
    final segment = _segmentPlayer;
    if (segment != null) players.add(segment);
    for (final info in players) {
      try {
        await apply(info.player);
        succeeded = true;
      } catch (e) {
        firstError ??= e;
        debugPrint('[DualAudioService] $what 下发失败（${info.role.name}）: $e');
      }
    }
    if (!succeeded && firstError != null) throw firstError;
  }

  /// 音频延迟（正数＝声音延后）。改它不重建 AO，不产生断音。
  Future<void> setAudioDelay(Duration delay) async {
    await _broadcast('音频延迟', (p) => p.setAudioDelay(delay));
    _audioDelay = delay;
  }

  /// 硬件直通 / 独占模式（WASAPI · ALSA · CoreAudio）。重建 AO。
  Future<void> setAudioExclusive(bool exclusive) async {
    await _broadcast('硬件直通', (p) => p.setAudioExclusive(exclusive));
    _audioExclusive = exclusive;
  }

  /// 强制 DAC 采样率，`0` 为自动。重建 AO。
  Future<void> setAudioSampleRate(int rate) async {
    await _broadcast('采样率', (p) => p.setAudioSampleRate(rate));
    _audioSampleRate = rate;
  }

  /// 输出设备（mpv 的 `Device.name`）。重建 AO；请求的设备不在时 mpv 会
  /// 回退到 auto，回读走 [audioDevice]。
  Future<void> setAudioDevice(mpv.Device device) async {
    await _broadcast('输出设备', (p) => p.setAudioDevice(device));
    _audioDevice = device;
  }

  // ============ 播放控制方法 ============

  /// 播放源是网络流还是本地文件路径（回归测试与 AutoMix 跳过判据共用）。
  ///
  /// 判据用 `://` 而不是 `Uri.parse(...).scheme`：`C:\Users\...` 会被解析成
  /// "scheme = c"，据此判断必然误判。网络流（http/https/rtmp/content/asset…）
  /// 一定带 `://`；本地绝对路径（`C:\...`、`/home/...`、`\\server\share\...`）
  /// 都不带。
  ///
  /// 判据用 `://` 而不是 `Uri.parse(...).scheme`：`C:\Users\...` 会被解析成
  /// "scheme = c"，据此判断必然误判。网络流（http/https/rtmp/content/asset…）
  /// 一定带 `://`；本地绝对路径（`C:\...`、`/home/...`、`\\server\share\...`）
  /// 都不带。
  ///
  /// just_audio 时代它决定走 `setUrl` 还是 `setFilePath`（本地路径必须
  /// 绕开 setUrl 的百分号编码）；mpv 的 `open(Media(...))` 网络与本地统一入口，
  /// 生产代码不再分支，判据保留给单测。
  static bool isRemoteSource(String source) => source.contains('://');

  /// 把播放源交给播放器：mpv 对网络 URL 与本地路径统一入口。
  ///
  /// 生产链路只有两种源：loopback 地址（[AudioStreamTask] 的分段流）和音乐
  /// 缓存 / 离线目录里的本地文件。两者都不再需要额外请求头；CDN 认证由
  /// `AudioStreamTask` 自己处理。
  ///
  /// mpv_audio_kit 的 uri_resolver 只转换 `asset://` 与 Android `content://`，
  /// 其余——包括**裸文件系统路径**（`C:\...`、`/data/user/0/...`）——原样透传给
  /// loadfile。离线命名 `<歌手> - <标题> [cid].m4a`（空格/中文/方括号）
  /// 直接可开，见 `test/player/mpv_path_preflight_test.dart`。
  ///
  /// **历史包袱已卸下**：just_audio 的 `setUrl` 曾把本地路径百分号编码
  /// （`MIMI_music%20-%20%E3%80%90...%5D.m4a`）导致 `Cannot open file`，
  /// 那时需要 `setFilePath` 分支绕行；换 mpv 后这条约束消失，不再区分。
  static Future<void> _setSource(mpv.PlayerApi player, String source) {
    return player.open(mpv.Media(source));
  }

  /// 作废在途的 [playActive]：新切歌意图已出现，但新流还没取到。
  ///
  /// 正在出声的旧曲不受影响（新流装载好之前照常播）；但旧流如果只是
  /// 「已发起 play、还在装载 / 解码」，必须先按住——否则它会在新曲的
  /// 元数据下突然响起来，直到新流就绪才被替换。
  void beginPlayRequest() {
    _playEpoch++;
    _abortCrossfade();
    if (_automixTxn != null) {
      // 取消过渡会把 B 恢复为当前曲目并收起 standby 旧曲 / 片段。
      unawaited(_abortAutomixTransition());
    }
    if (!_initialized || _disposed) return;
    final player = _activePlayer.player;
    if (player.state.playing) return;
    unawaited(
      player.pause().catchError((Object e) {
        debugPrint('[DualAudioService] 按住旧装载失败（忽略）: $e');
      }),
    );
  }

  /// 作废尚未落地的 [playActive] 请求。
  ///
  /// 暂停 / 定时关闭这类接管随后会调用 [pause]，由它按暂停语义收尾。
  void invalidatePendingPlay() {
    _playEpoch++;
  }

  /// 使用活跃播放器播放 URL（或本地文件路径）。
  Future<void> playActive(String url) => _playActive(url);

  Future<void> _playActive(String url) async {
    // 新的播放请求优先于在途 crossfade / AutoMix 片段，让事务停在原处。
    final epoch = ++_playEpoch;
    final pendingStart = _pendingStartPosition;
    _pendingStartPosition = null;
    _restoredTimeline = false;
    if (pendingStart != null) {
      // 恢复起播：先保持占位时间线显示的位置，避免切到 0 再跳回。
      _position.value = pendingStart;
    } else {
      // 新曲装载：清掉上一首残留的进度，别让 UI / 退出落盘读到旧值。
      _position.value = Duration.zero;
      _duration.value = Duration.zero;
    }
    _abortCrossfade();
    await _abortAutomixTransition();
    // 装载准备期间可能已被暂停 / 停止 / 定时关闭接管，直接放弃。
    if (epoch != _playEpoch) {
      debugPrint('[DualAudioService] 播放请求已过期（装载前），放弃 $url');
      return;
    }
    try {
      debugPrint('[DualAudioService] 开始播放 $url');
      _playerState.value = PlayerBuffering();
      await _setSource(_activePlayer.player, url);
      // 装载期间已有更新的播放请求 / stop：旧请求直接收手，别在它之后
      // 再写音量、currentUrl 或发起 play() 把新曲盖掉。
      if (epoch != _playEpoch) {
        debugPrint('[DualAudioService] 播放请求已过期，放弃 $url');
        return;
      }
      // 注意：这里**不能**再 seek(0)。open() 返回只等 loadfile 回复，此刻文件
      // 尚未解码，mpv 对加载中的 seek 直接抛错（实测 MpvException code=-12）。
      // 新 loadfile 本来就从 0 开始（工厂里已关 resumePlayback）。
      _relativeVolume.value = 1.0;
      final v = _numericalValue.value;
      await _activePlayer.player.setVolume(_toMpvVolume(v));
      if (epoch != _playEpoch) {
        debugPrint('[DualAudioService] 播放请求已过期（音量阶段），放弃 $url');
        return;
      }
      _activePlayer.volume = v;
      _activePlayer.currentUrl = url;
      _activePlayer.isReady = true;
      var startApplied = true;
      if (pendingStart != null) {
        startApplied = await _seekBeforePlay(pendingStart, epoch);
        if (epoch != _playEpoch) {
          debugPrint('[DualAudioService] 播放请求已过期（恢复进度阶段），放弃 $url');
          return;
        }
      }
      await _activePlayer.player.play();
      if (pendingStart != null && !startApplied) {
        unawaited(_seekAfterPlaybackReady(pendingStart, epoch));
      }
      // 注意：不立即设置_playerState为playing，让播放器状态监听器来更新状态
      debugPrint('[DualAudioService] 播放命令已发送');
    } catch (e) {
      if (epoch != _playEpoch) {
        debugPrint('[DualAudioService] 过期播放请求失败（已忽略） $e');
        return;
      }
      debugPrint('[DualAudioService] 播放失败 $e');
      _playerState.value = PlayerIdle();
      rethrow;
    }
  }

  /// 在真正 play 之前等到文件解析出时长，再跳到上次退出时的位置。
  ///
  /// `open()` 只等 loadfile 命令回复，文件尚未就绪时 seek 会被 mpv 拒绝
  /// （MpvException code=-12）。等待时长出现即视为可 seek；短超时后仍未
  /// 就绪则先正常起播，由 [_seekAfterPlaybackReady] 在后台补跳，避免
  /// 恢复进度把出音拖慢好几秒。
  Future<bool> _seekBeforePlay(Duration position, int epoch) async {
    final deadline = DateTime.now().add(const Duration(seconds: 2));
    while (epoch == _playEpoch && !_disposed) {
      final state = _activePlayer.player.state;
      if (state.duration > Duration.zero) break;
      if (state.completed || _playerState.value is PlayerIdle) return false;
      if (DateTime.now().isAfter(deadline)) return false;
      await Future<void>.delayed(const Duration(milliseconds: 50));
    }
    if (epoch != _playEpoch || _disposed) return false;
    return _seekToPendingStart(position, epoch);
  }

  /// 预等待超时后的后台补跳：播放已展开，等时长可用后再落到恢复位置。
  Future<void> _seekAfterPlaybackReady(Duration position, int epoch) async {
    final deadline = DateTime.now().add(const Duration(seconds: 8));
    while (epoch == _playEpoch && !_disposed) {
      final state = _activePlayer.player.state;
      if (state.duration > Duration.zero) break;
      if (state.completed || _playerState.value is PlayerIdle) return;
      if (DateTime.now().isAfter(deadline)) {
        debugPrint('[DualAudioService] 等待音频就绪超时，跳过恢复到 $position');
        return;
      }
      await Future<void>.delayed(const Duration(milliseconds: 100));
    }
    if (epoch != _playEpoch || _disposed) return;
    await _seekToPendingStart(position, epoch);
  }

  Future<bool> _seekToPendingStart(Duration position, int epoch) async {
    final duration = _activePlayer.player.state.duration;
    if (duration <= Duration.zero) return false;
    var target = position;
    if (target >= duration) {
      target = duration - const Duration(milliseconds: 500);
    }
    if (target <= Duration.zero) return true;
    try {
      await _activePlayer.player.seek(target);
      if (epoch != _playEpoch || _disposed) return true;
      debugPrint('[DualAudioService] 已恢复到 $target');
      return true;
    } catch (error) {
      debugPrint('[DualAudioService] 恢复到 $target 失败: $error');
      return false;
    }
  }

  /// 设定待命播放器的起播点（AutoMix 的 B 入口）。
  ///
  /// 拿到 cue 时记录，等过渡开始时 seek 过去；
  /// 若此刻已就绪且不在过渡中，则立刻 seek 一次，省掉开始前的那次往返。
  void setStandbyStart(Duration d) {
    _standbyStart = d;
    if (d == Duration.zero) return;
    // 未初始化 / 已释放：没有可 seek 的实例（late 字段不可读）。
    if (!_hasPlayer || _disposed) return;
    // 已就绪且不在过渡中：立刻 seek
    if (_standbyPlayer.isReady &&
        _crossfadeTxn == null &&
        _automixTxn == null &&
        !isFading) {
      unawaited(
        _standbyPlayer.player.seek(d).catchError((Object e) {
          debugPrint('[DualAudioService] 待命播放器 seek($d) 失败（忽略）: $e');
        }),
      );
    }
  }

  /// 预加载音频到待命播放器（参数可能是网络 URL 或本地文件路径）。
  Future<void> preloadToStandby(String url) => _preloadToStandby(url);

  Future<void> _preloadToStandby(String url) async {
    try {
      debugPrint('[DualAudioService] 开始预加载 $url');
      // 注意：不要修改_playerState，因为这是standby播放器，不应该影响UI显示的active状态

      // 新装载开始：上一次预加载留下的 AutoMix 入口点属于旧流，先归零。
      // 新的入口点由 PlayerCoordinator 在本方法返回后算出的 cue 写入——
      // 不归零的话，上一首的 cue 会被这条新流继承（B 从错误的秒数起播）。
      _standbyStart = Duration.zero;

      // 新装载开始：上一次预加载的 ready 立即作废，就绪信号只认这一次。
      _standbyPlayer.isReady = false;
      await _setSource(_standbyPlayer.player, url);
      _standbyPlayer.currentUrl = url;
      // **不能**在这里置位 isReady——open() 返回时文件还没解码，照旧置位
      // 会让 crossfade 在静音里开始。isReady 改由就绪信号置位（seekCompleted /
      // 首个非零 duration，见 _markReadyIfPreloaded）；executeCrossfade 的
      // isReady 守卫保持不变。
      // 不在这里设置音量为0.0，避免AudioTrack进入长时间mute状态
      // 音量将在executeCrossfade时设置

      debugPrint('[DualAudioService] 预加载已发起，等待就绪信号');
    } catch (e) {
      debugPrint('[DualAudioService] 预加载失败 $e');
      _standbyPlayer.isReady = false;
      rethrow;
    }
  }

  /// 丢弃待命播放器上已装入的指定预加载流。
  ///
  /// 预加载完成时用户可能已经切歌，这条流不该留到下一次 crossfade。
  /// 只认 [url] 对得上的那条流；fade 进行中 standby 是正在接管的另一路，
  /// 绝不能在这里停。
  Future<void> discardStandby(String url) async {
    // 过渡事务（含 prime 阶段，isFading 尚未置位）中 standby 是正在接管的
    // 那一路（AutoMix 下是仍在出声的旧曲 A），绝不能在这里停。
    if (_crossfadeTxn != null || _automixTxn != null || isFading) return;
    if (_standbyPlayer.currentUrl != url) return;
    debugPrint('[DualAudioService] 丢弃过期预加载 $url');
    await _standbyPlayer.player.stop();
    _standbyPlayer.reset();
    // 那条流已经卸掉，它的 AutoMix 入口点一并作废。
    _standbyStart = Duration.zero;
    await _standbyPlayer.player.setVolume(_toMpvVolume(_numericalValue.value));
  }

  // ============ AutoMix 片段（第三播放器） ============

  /// 确保片段播放器已创建。
  ///
  /// 惰性创建：只有 AutoMix 开启并真的要预载片段时才建。返回 false 表示
  /// 当前环境不支持（未初始化 / 已释放 / 创建失败），调用方
  /// 应当回退固定 crossfade。
  ///
  /// **单飞**：并发 `preloadSegment`（跨预载轮次可能重叠）只允许创建一次，
  /// 否则后写者会覆盖 `_segmentPlayer`，先创建的 Player 永远不会被 dispose
  /// （libmpv 句柄 + 事件订阅泄漏）。
  Future<bool> ensureSegmentPlayer() {
    if (_disposed || !_initialized) {
      debugPrint('[DualAudioService] 当前状态不允许创建片段播放器');
      return Future<bool>.value(false);
    }
    if (_segmentPlayer != null) return Future<bool>.value(true);
    final pending = _ensuringSegmentPlayer;
    if (pending != null) return pending;
    late final Future<bool> future;
    future = _createSegmentPlayerOnce().whenComplete(() {
      if (identical(_ensuringSegmentPlayer, future)) {
        _ensuringSegmentPlayer = null;
      }
    });
    _ensuringSegmentPlayer = future;
    return future;
  }

  Future<bool> _createSegmentPlayerOnce() async {
    PlayerStateInfo? info;
    try {
      info = PlayerStateInfo(player: _createPlayer(), role: PlayerRole.standby);
      _setupPlayerListeners(info);
      // 惰性创建发生在播放中途：把当下的音量 / 效果链 / 输出配置补上。
      await info.player.setVolume(_toMpvVolume(_numericalValue.value));
      try {
        await info.player.setAudioEffects(_audioEffects);
      } catch (e) {
        debugPrint('[DualAudioService] 片段播放器应用效果失败: $e');
      }
      try {
        await info.player.setAudioDelay(_audioDelay);
        await info.player.setAudioExclusive(_audioExclusive);
        await info.player.setAudioSampleRate(_audioSampleRate);
        await info.player.setAudioDevice(_audioDevice);
      } catch (e) {
        debugPrint('[DualAudioService] 片段播放器输出配置失败: $e');
      }
      _segmentPlayer = info;
      _publishAudioDevices();
      debugPrint('[DualAudioService] AutoMix 片段播放器已创建');
      return true;
    } catch (e) {
      debugPrint('[DualAudioService] 创建片段播放器失败: $e');
      if (info != null) {
        try {
          await info.player.dispose();
        } catch (_) {}
      }
      return false;
    }
  }

  /// 把片段 WAV 装进片段播放器（open + 等 duration 就绪），音量置 0。
  ///
  /// 失败抛异常，由 PlayerCoordinator 捕获后回退固定 crossfade。
  Future<void> preloadSegment(String path) async {
    if (!await ensureSegmentPlayer()) {
      throw StateError('片段播放器不可用');
    }
    final info = _segmentPlayer!;
    if (info.currentUrl == path && info.isReady) return;

    info.isReady = false;
    info.currentUrl = null;
    try {
      await info.player.setVolume(0);
      info.volume = 0;
      await _setSource(info.player, path);
      info.currentUrl = path;
      // 本地 WAV 的 duration 通常在 FILE_LOADED 的一两拍内到达；给 8 秒
      // 兜底（大文件 / 慢盘），超时即视为装载失败。
      final deadline = DateTime.now().add(const Duration(seconds: 8));
      while (DateTime.now().isBefore(deadline)) {
        if (info.player.state.duration > Duration.zero) break;
        await Future<void>.delayed(const Duration(milliseconds: 50));
      }
      final duration = info.player.state.duration;
      if (duration <= Duration.zero) {
        throw StateError('片段装载超时（duration 未就绪）');
      }
      info.isReady = true;
      await info.player.setVolume(0);
      info.volume = 0;
      debugPrint(
        '[DualAudioService] AutoMix 片段已装载 ${duration.inMilliseconds}ms: $path',
      );
    } catch (e) {
      info.reset();
      try {
        await info.player.stop();
      } catch (_) {}
      rethrow;
    }
  }

  /// 丢弃片段播放器上的片段（停止 + 复位 + 音量归位）。
  ///
  /// 片段过渡进行中调用会同时中止事务：这是「用户切歌 / 停止 / 清空预载」
  /// 的统一入口，不能让它把还需要的 A/B 一起带走。
  Future<void> discardSegment() async {
    await _abortAutomixTransition();
    final info = _segmentPlayer;
    if (info == null) return;
    info.reset();
    try {
      await info.player.setVolume(_toMpvVolume(_numericalValue.value));
      info.volume = _numericalValue.value;
    } catch (e) {
      debugPrint('[DualAudioService] 片段播放器音量归位失败: $e');
    }
  }

  /// 执行一次 AutoMix 片段过渡。
  ///
  /// **顺序**：先立即交换角色，再控制两者与第三播放器上的片段。
  ///
  /// 前置条件（不满足时在动音频之前返回 false，调用方可安全回退）：
  ///   * 片段已 [preloadSegment] 就绪；
  ///   * 待命播放器上下一首已就绪（入口点由 [setStandbyStart] 写入）。
  ///
  /// **接缝策略**：两处接缝都不采用「发 play 命令就按墙钟
  /// 淡出旧声源」，而是：
  ///   1. 新声源先**静音预卷**（音量 0 起播），等它的**时钟真的在走**
  ///      （不认 `playing`：那个信号比真实出声早 100–300ms）；
  ///   2. 按旧声源的**实时内容位置**做一次静音 seek 对齐，然后留一段
  ///      **回填窗口**：seek 会 flush demuxer/AO，这段时间里只观察不淡入；
  ///   3. 窗口结束后才复测误差、做短交叉、停旧声源。
  /// 旧声源在切断前一定还有声，新声源一定已经 warm 且回填完成，因此不会
  /// 出现静音洞；对齐 seek 也永远与淡入隔着一个窗口，不会被听成「按了
  /// 几下暂停」。
  ///
  /// [exitAt] 是片段内容 0 对应的 A 曲目绝对位置（引擎 cue 的 exit）。
  /// [continueAt] 是 B 的接续点（`entry + overlap`）。
  ///
  /// 返回 true 表示交接完成（B 已在 active 上继续播放）；false 表示被暂停 /
  /// 切歌接管，或失败已回滚到旧曲 A。
  /// 若失败发生在 A 已退场之后会尽量把 B 从接续点拉起并按完成返回 true。
  Future<bool> executeAutomixSegment({
    required int overlapMs,
    required Duration exitAt,
    required Duration continueAt,
    Duration? entryAt,
    TempoCurve? tempoCurve,
    int handoffMs = _automixTailFadeMs,
  }) async {
    if (!_hasPlayer || _disposed) return false;
    // 用户在这之前已经暂停：不要在暂停态里起播片段。
    if (_playerState.value is PlayerPaused) {
      debugPrint('[DualAudioService] 当前为暂停态，跳过 AutoMix 片段');
      return false;
    }
    if (_automixTxn != null || _crossfadeTxn != null || isFading) {
      debugPrint('[DualAudioService] 已有过渡在进行，跳过 AutoMix 片段');
      return false;
    }
    final segment = _segmentPlayer;
    if (segment == null || !segment.isReady) {
      debugPrint('[DualAudioService] 片段未就绪，跳过 AutoMix 片段');
      return false;
    }
    if (!_standbyPlayer.isReady) {
      debugPrint('[DualAudioService] 待命播放器未就绪，跳过 AutoMix 片段');
      return false;
    }

    final txn = _AutomixTxn(continueAt);
    _automixTxn = txn;
    // 先交换角色：B 立刻成为 active，
    // 旧曲 A 退为 standby 在原地继续出声，直到头部交叉淡出把它停掉。
    _swapPlayers();
    _playerState.value = PlayerPlaying(
      fadeCountdown: (overlapMs / 1000).ceil(),
    );

    final segmentDuration = segment.player.state.duration > Duration.zero
        ? segment.player.state.duration
        : Duration(milliseconds: overlapMs);
    final entry = entryAt ?? (continueAt - Duration(milliseconds: overlapMs));
    // 片段必须留出 handoff 的尾部与一点余量，对齐目标不能贴到片段末尾。
    final maxContent =
        segmentDuration -
        Duration(milliseconds: handoffMs) -
        const Duration(milliseconds: 80);

    // B 的静音预卷与片段预卷并行：越早 warm，尾部越不需要在关键路径上
    // seek+play。最坏情况（600ms 超时）也远早于最短 1.5s 的交接点。
    final activePreroll = _prerollActiveForHandoff(txn, entry);

    try {
      debugPrint(
        '[DualAudioService] AutoMix 片段过渡开始: '
        '片段=${segmentDuration.inMilliseconds}ms, exit=$exitAt, '
        '接续点=$continueAt',
      );

      // 1) 片段静音预卷：先让它真的走起来，再谈淡入。这是头缝的门。
      if (!await _prerollSegmentForHandoff(txn)) {
        if (txn.aborted) {
          await _settleAbortedAutomix(txn);
          return false;
        }
        debugPrint('[DualAudioService] 片段未在超时内起播，放弃片段过渡');
        return await _abortAutomixBeforeOldStopped(txn, activePreroll);
      }

      // 2) 静音对齐：片段内容 p 对应 A 的 exitAt+p。seek 在音量 0 下做，
      // 不可闻；旧曲 A 一直满音量放着，直到第 3 步。
      if (!await _alignSegmentToOld(txn, exitAt, maxContent)) {
        if (txn.aborted) {
          await _settleAbortedAutomix(txn);
          return false;
        }
        debugPrint('[DualAudioService] 片段无法对齐当前曲位置，放弃片段过渡');
        return await _abortAutomixBeforeOldStopped(txn, activePreroll);
      }

      // 3) 头部交叉：片段已出声且内容对齐，才允许旧曲 A 淡出。
      await _crossfadeOldToSegment(txn, _automixHeadFadeMs);
      if (txn.aborted) {
        await _settleAbortedAutomix(txn);
        return false;
      }

      // 4) 交接点**之前**就把 B 对齐好并让它跑稳：seek + 回填窗口全都发生
      //    在片段还满音量的时候，交接点上只剩纯增益交叉。
      await _waitForSegmentHandoff(
        txn,
        segmentDuration,
        handoffMs + _automixTailAlignLead,
      );
      if (txn.aborted) {
        await _settleAbortedAutomix(txn);
        return false;
      }

      // 5) 尾部：B 已 warm 时按片段的实时内容位置静音对齐；没 warm（极慢
      //    设备 / 装载失败）才退回老的 seek+play 路径。
      final activeLive = await activePreroll;
      if (txn.aborted) {
        await _settleAbortedAutomix(txn);
        return false;
      }
      var activeAligned = false;
      if (activeLive) {
        activeAligned = await _alignActiveToSegment(
          txn,
          entry,
          tempoCurve,
          segmentDuration,
        );
      }
      if (txn.aborted) {
        await _settleAbortedAutomix(txn);
        return false;
      }

      // 6) 等片段走到真正的交接点，再推纯增益交叉。对齐已经提前做完，
      //    这里不再有 seek，250ms 淡入不会撞上 B 的回填空洞。
      if (activeAligned) {
        await _waitForSegmentHandoff(txn, segmentDuration, handoffMs);
        if (txn.aborted) {
          await _settleAbortedAutomix(txn);
          return false;
        }
        // 一行诊断：片段还剩多少、B 与片段的内容差多少。真机接缝听感异常
        // 时这两项配合 [_logSeamState] 足以定位是时间轴还是电平问题。
        final segmentLeft = segmentDuration - segment.player.state.position;
        final contentOffset =
            _activePlayer.player.state.position -
            (entry + segment.player.state.position);
        debugPrint(
          '[DualAudioService] 尾部接缝: 片段剩 ${segmentLeft.inMilliseconds}ms, '
          '内容偏移 ${contentOffset.inMilliseconds}ms',
        );
        await _crossfadeSegmentToActive(
          txn,
          handoffMs,
          segmentDuration: segmentDuration,
        );
      } else {
        debugPrint('[DualAudioService] 下一首未预卷对齐，退回 seek+play 交接');
        await _handoffSegmentToActiveLegacy(
          txn,
          continueAt,
          handoffMs,
          entryAt: entry,
          segmentDuration: segmentDuration,
          tempoCurve: tempoCurve,
        );
      }
      if (txn.aborted) {
        await _settleAbortedAutomix(txn);
        return false;
      }

      // 7) 收尾：片段与旧曲卸载、音量归位。
      await _finalizeAutomixSwap(txn);
      if (txn.aborted) {
        await _settleAbortedAutomix(txn);
        return false;
      }
      debugPrint('[DualAudioService] AutoMix 片段过渡完成');
      return true;
    } catch (e, stack) {
      debugPrint('[DualAudioService] AutoMix 片段过渡失败: $e\n$stack');
      txn.aborted = true;
      final existing = txn.cleanupFuture;
      if (existing != null) {
        try {
          await existing;
        } catch (_) {}
        return false;
      }
      txn.handled = true;
      // 失败收尾：等 B 预卷收尾、停片段，再按旧曲 A 是否还在决定回滚或拉起 B。
      final recovery = _recoverAfterAutomixFailure(activePreroll, continueAt);
      txn.cleanupFuture = recovery;
      try {
        return await recovery;
      } catch (recoverError, recoverStack) {
        debugPrint(
          '[DualAudioService] AutoMix 片段失败恢复异常: '
          '$recoverError\n$recoverStack',
        );
        return false;
      }
    } finally {
      if (identical(_automixTxn, txn)) _automixTxn = null;
      final cur = _playerState.value;
      if (cur is PlayerPlaying && cur.fadeCountdown != null) {
        _playerState.value = PlayerPlaying();
      }
    }
  }

  /// 头部 / 对齐阶段失败：回滚到旧曲，交给调用方回退固定 crossfade。
  Future<bool> _abortAutomixBeforeOldStopped(
    _AutomixTxn txn,
    Future<bool> activePreroll,
  ) async {
    final existing = txn.cleanupFuture;
    if (existing != null) {
      await existing;
      return false;
    }
    txn.aborted = true;
    txn.handled = true;
    final cleanup = _recoverAfterAutomixFailure(activePreroll, txn.continueAt);
    txn.cleanupFuture = cleanup;
    await cleanup;
    return false;
  }

  /// 等某一路播放器**时钟真的在走**：位置相对 [baseline] 至少前进
  /// [minAdvance]，且不在 seek 中。
  ///
  /// `play()` / `seek()` 的 Future 只代表命令落地，`state.playing` 也只代表
  /// 「已经 unpause」——mpv 在 AO 初始化、解码器还没吐数据时就报 playing，
  /// 真实音频时钟要晚 100–300ms。接缝上所有「新声源已经能听」的判断都必须
  /// 以位置前进为准，否则淡入会落在假启动的空洞里。
  Future<bool> _waitForClockAdvance(
    _AutomixTxn txn,
    PlayerStateInfo info, {
    required Duration baseline,
    Duration minAdvance = _automixClockAdvance,
    Duration timeout = _automixAudibleTimeout,
  }) async {
    final deadline = DateTime.now().add(timeout);
    while (DateTime.now().isBefore(deadline)) {
      if (txn.aborted) return false;
      final state = info.player.state;
      if (state.completed) return false;
      if (!state.seeking && state.position - baseline >= minAdvance) {
        return true;
      }
      await Future<void>.delayed(const Duration(milliseconds: 10));
    }
    if (txn.aborted) return false;
    final state = info.player.state;
    return !state.seeking && state.position - baseline >= minAdvance;
  }

  /// seek 之后的「回填 + 稳定」窗口。
  ///
  /// seek 会 flush demuxer 与 AO：紧跟着淡入，这段回填的静音会原样播出来。
  /// 所以每次对齐 seek 之后都先跑一个 [window]：窗口内只观察位置推进，
  /// 一旦出现 ≥ [_automixFlowStall] 的停顿（还在回填）就再延长一档。窗口
  /// 结束时无条件返回——旧声源仍在满音量，多等一会儿没有代价，只有好处。
  Future<void> _settleIncoming(
    _AutomixTxn txn,
    PlayerStateInfo info, {
    Duration window = _automixSettleWindow,
  }) async {
    final started = DateTime.now();
    var deadline = started.add(window);
    var lastPos = info.player.state.position;
    var lastMove = started;
    var extended = false;
    while (DateTime.now().isBefore(deadline)) {
      if (txn.aborted) return;
      final now = DateTime.now();
      final pos = info.player.state.position;
      if (pos > lastPos) {
        lastPos = pos;
        lastMove = now;
      } else if (now.difference(lastMove) > _automixFlowStall && !extended) {
        extended = true;
        deadline = deadline.add(window);
        lastMove = now;
        debugPrint('[DualAudioService] 新声源回填未完成，静音等待延长一档');
      }
      await Future<void>.delayed(const Duration(milliseconds: 20));
    }
  }

  /// 片段静音预卷：先 play 起来并确认**时钟在走**（不认 playing），音量保持 0。
  ///
  /// 这一步把「片段冷启动」从接缝上挪走：等它真的在出声后，头部只剩一次
  /// 静音 seek 对齐 + 回填窗口 + 120ms 交叉。
  Future<bool> _prerollSegmentForHandoff(_AutomixTxn txn) async {
    final segment = _segmentPlayer!;
    _safeSetVolume(segment.player, 0);
    segment.volume = 0;
    if (txn.aborted) return false;
    final baseline = segment.player.state.position;
    try {
      await segment.player.play();
    } catch (e) {
      debugPrint('[DualAudioService] 片段预卷起播失败: $e');
      return false;
    }
    // 起播与暂停/切歌可能交错：已经中止就立刻收声，别让 play() 把
    // 已经停掉的片段又拉起来。
    if (txn.aborted) {
      await _stopSegmentPlayer();
      return false;
    }
    final ok = await _waitForClockAdvance(txn, segment, baseline: baseline);
    if (!ok && !txn.aborted) {
      debugPrint('[DualAudioService] 片段预卷超时（时钟未走）');
    }
    return ok;
  }

  /// 下一首静音预卷：seek 到入口、play 起来、音量 0，等它的**时钟**在走。
  ///
  /// 与片段预卷并行做，尾部剩一次静音 seek 对齐 + 回填窗口 + 短交叉。
  Future<bool> _prerollActiveForHandoff(_AutomixTxn txn, Duration entry) async {
    final active = _activePlayer;
    if (active.currentUrl == null || !active.isReady) return false;
    var start = entry;
    if (start < Duration.zero) start = Duration.zero;
    try {
      await active.player.setVolume(0);
      active.volume = 0;
      if (txn.aborted) return false;
      await active.player.seek(start);
      if (txn.aborted) return false;
      await active.player.play();
    } catch (e) {
      debugPrint('[DualAudioService] 下一首预卷失败（尾部退回 seek+play）: $e');
      return false;
    }
    // 与 pause() 的交错：暂停收尾已经把 B seek 到接续点并按住，这里不能再
    // 把 B 留在播放态，否则 UI 是暂停、B 的时钟却在走。
    if (txn.aborted) {
      try {
        await active.player.pause();
      } catch (_) {}
      return false;
    }
    final ok = await _waitForClockAdvance(txn, active, baseline: start);
    if (!ok && !txn.aborted) {
      debugPrint('[DualAudioService] 下一首预卷超时（时钟未走）');
    }
    return ok;
  }

  /// 静音下把片段 seek 到与 A 当前内容对齐的位置。
  ///
  /// 片段内容 p 对应 A 的 `exitAt+p`。每次 seek 之后**必须**跑完回填窗口
  /// （[_settleIncoming]）再复测，不能 seek 完立刻淡入：seek 会 flush
  /// demuxer/AO，回填的静音正好落在淡入里，就是真机上听到的「一顿一顿」。
  ///
  /// 最多修正三次（每次 seek 都带一个回填窗口），之后 30–120ms 的残差带着
  /// 继续（有 A 的短交叉掩盖），超过 120ms 才放弃片段、回退固定 crossfade。
  /// seek 期间 A 一直满音量出声，全过程不可闻。
  Future<bool> _alignSegmentToOld(
    _AutomixTxn txn,
    Duration exitAt,
    Duration maxContent,
  ) async {
    final segment = _segmentPlayer!;
    final old = _standbyPlayer;
    var lead = Duration.zero;
    var lastError = Duration.zero;
    for (var attempt = 0; attempt < 3; attempt++) {
      if (txn.aborted) return false;
      final oldPosition = old.player.state.position;
      var target = oldPosition - exitAt + lead;
      if (target < Duration.zero) target = Duration.zero;
      if (target > maxContent) {
        debugPrint(
          '[DualAudioService] 片段对齐目标 ${target.inMilliseconds}ms 超出可用范围 '
          '${maxContent.inMilliseconds}ms（A 已过出口太远）',
        );
        return false;
      }
      try {
        await segment.player.seek(target);
      } catch (e) {
        debugPrint('[DualAudioService] 片段对齐 seek 失败: $e');
        return false;
      }
      await _settleIncoming(txn, segment);
      if (txn.aborted) return false;
      lastError =
          segment.player.state.position - (old.player.state.position - exitAt);
      if (lastError.abs() <= _automixAlignTolerance) {
        debugPrint(
          '[DualAudioService] 片段对齐完成: 误差 ${lastError.inMilliseconds}ms '
          '(第 ${attempt + 1} 次)',
        );
        return true;
      }
      lead = _nextAlignLead(lead, lastError);
      debugPrint(
        '[DualAudioService] 片段对齐误差 ${lastError.inMilliseconds}ms，'
        '再校一次（预补偿 ${lead.inMilliseconds}ms）',
      );
    }
    if (lastError.abs() > const Duration(milliseconds: 120)) {
      debugPrint(
        '[DualAudioService] 片段对齐误差 ${lastError.inMilliseconds}ms 过大，放弃片段过渡',
      );
      return false;
    }
    debugPrint(
      '[DualAudioService] 片段对齐未收敛（误差 ${lastError.inMilliseconds}ms），继续',
    );
    return true;
  }

  /// 对齐 seek 的滞后预补偿。
  ///
  /// 实测残差 `e = lead - 实际滞后`，所以把 `lead - e` 当下一次的预补偿，
  /// 第二次就能把 A 在 seek 落地之前多走的那几十毫秒补掉。夹在 0–400ms：
  /// 负值没有意义，超过 400ms 说明这台机器 seek 已经很慢，再补也只是把
  /// 目标推到片段尾部。
  Duration _nextAlignLead(Duration lead, Duration error) {
    final next = lead - error;
    if (next < Duration.zero) return Duration.zero;
    if (next > const Duration(milliseconds: 400)) {
      return const Duration(milliseconds: 400);
    }
    return next;
  }

  /// 尾部静音对齐：B 的内容目标 = `entry + 片段的实时位置`（无 tempo curve）。
  ///
  /// 关键点：用片段的**实时**位置算目标，而不是固定的 `continueAt-handoff`。
  /// 轮询/seek 每迟到一毫秒，目标就跟着走一毫秒，不会累积成内容错位。
  /// 有共享 tempo curve 时 B 在片段里被逐拍拉伸，目标改为按
  /// [_alignTarget] 从片段结束接续点反推，保证交接点上两路内容一致。
  ///
  /// 这个函数在交接点之前 [_automixTailAlignLead] 就被调用，所以 seek 与
  /// 回填窗口都发生在片段还满音量的时候，交接点只剩纯增益交叉。
  Future<bool> _alignActiveToSegment(
    _AutomixTxn txn,
    Duration entry,
    TempoCurve? tempoCurve,
    Duration segmentDuration,
  ) async {
    final active = _activePlayer;
    final segment = _segmentPlayer!;
    final activeDuration = active.player.state.duration;
    var lead = Duration.zero;
    var lastError = Duration.zero;
    for (var attempt = 0; attempt < 3; attempt++) {
      if (txn.aborted) return false;
      final segmentPosition = segment.player.state.position;
      var target =
          _alignTarget(entry, segmentPosition, segmentDuration, tempoCurve) +
          lead;
      if (target < Duration.zero) target = Duration.zero;
      if (activeDuration > Duration.zero) {
        final max = activeDuration - const Duration(milliseconds: 500);
        if (target > max) target = max;
      }
      try {
        await active.player.seek(target);
      } catch (e) {
        debugPrint('[DualAudioService] 下一首对齐 seek 失败: $e');
        return false;
      }
      await _settleIncoming(txn, active);
      if (txn.aborted) return false;
      final expected = _alignTarget(
        entry,
        segment.player.state.position,
        segmentDuration,
        tempoCurve,
      );
      lastError = active.player.state.position - expected;
      if (lastError.abs() <= _automixAlignTolerance) {
        debugPrint(
          '[DualAudioService] 下一首对齐完成: 误差 ${lastError.inMilliseconds}ms '
          '(第 ${attempt + 1} 次)',
        );
        return true;
      }
      lead = _nextAlignLead(lead, lastError);
      debugPrint(
        '[DualAudioService] 下一首对齐误差 ${lastError.inMilliseconds}ms，'
        '再校一次（预补偿 ${lead.inMilliseconds}ms）',
      );
    }
    // 尾部宁可带一点内容误差，也不要把片段停掉制造静音洞。
    debugPrint(
      '[DualAudioService] 下一首对齐未收敛（误差 ${lastError.inMilliseconds}ms），继续',
    );
    return true;
  }

  /// 头部交叉：片段已预卷且对齐，这里只推 120ms 等功率增益。
  ///
  /// 用等功率（cos/sin）而不是线性互补：A 与片段是两个独立 libmpv 实例，
  /// AO 缓冲差决定了两路不可能样本对齐，线性曲线在中点功率掉 3dB，听感
  /// 就是接缝处「塌一下」。
  Future<void> _crossfadeOldToSegment(_AutomixTxn txn, int fadeMs) async {
    final segment = _segmentPlayer!;
    final old = _standbyPlayer;
    final userVolume = _numericalValue.value;
    await old.player.setVolume(_toMpvVolume(userVolume));
    old.volume = userVolume;
    _safeSetVolume(segment.player, 0);
    segment.volume = 0;
    _logSeamState('头部', old.player, segment.player);

    final startMs = DateTime.now().millisecondsSinceEpoch;
    while (!txn.aborted) {
      final elapsed = DateTime.now().millisecondsSinceEpoch - startMs;
      final p = (elapsed / fadeMs).clamp(0.0, 1.0);
      final oldGain = userVolume * math.cos(0.5 * math.pi * p);
      final segmentGain = userVolume * math.sin(0.5 * math.pi * p);
      _safeSetVolume(old.player, oldGain);
      old.volume = oldGain;
      _safeSetVolume(segment.player, segmentGain);
      segment.volume = segmentGain;
      if (p >= 1.0) break;
      await Future<void>.delayed(const Duration(milliseconds: 20));
    }
    if (txn.aborted) return;

    // 旧曲 A 的尾巴已经完整包含在片段里，且片段已确认出声：停掉 A。
    try {
      await old.player.stop();
    } catch (e) {
      debugPrint('[DualAudioService] 停止旧曲 A 失败（忽略）: $e');
    }
    old.reset();
    // 片段接管期间不走 relativeVolume 语义（曲线是显式 setVolume），保持
    // 1.0 让用户在过渡中调音量时不会把片段/下一首乘成 0。
    _relativeVolume.value = 1.0;
  }

  /// 等片段播到「片段尾 - handoff」。
  Future<void> _waitForSegmentHandoff(
    _AutomixTxn txn,
    Duration segmentDuration,
    int handoffMs,
  ) async {
    final segment = _segmentPlayer;
    if (segment == null) return;
    final handoffAt = segmentDuration - Duration(milliseconds: handoffMs);
    final deadline = DateTime.now().add(
      segmentDuration + const Duration(seconds: 2),
    );
    while (!txn.aborted) {
      final pos = segment.player.state.position;
      if (pos >= handoffAt) return;
      if (segment.player.state.completed) return;
      if (DateTime.now().isAfter(deadline)) {
        debugPrint('[DualAudioService] 片段等待交接超时，直接交接');
        return;
      }
      await Future<void>.delayed(const Duration(milliseconds: 25));
    }
  }

  /// 尾部交叉：B 已预卷且对齐，这里只推等功率增益，不碰 seek/play。
  ///
  /// 两个细节：
  ///   * 等功率（cos/sin）：片段的尾巴已经是 B 的内容（引擎用等功率曲线
  ///     收尾，`gb → 1`），但两路是独立 AO，缓冲差让它们不可能样本对齐；
  ///     线性互补在中点功率掉 3dB，听感就是「接缝塌一下 / 像音量从 0 拉满」。
  ///   * 曲线按片段**剩余时间**收紧：交接点可能被对齐/等待推晚，曲线一旦
  ///     跨过片段 EOF，就只剩 B 单边淡入——那听起来正是「音量 0→100」。
  Future<void> _crossfadeSegmentToActive(
    _AutomixTxn txn,
    int fadeMs, {
    Duration? segmentDuration,
  }) async {
    final segment = _segmentPlayer!;
    final active = _activePlayer;
    final userVolume = _numericalValue.value;
    // Android AudioTrack 在长时间 0 音量后恢复可能出现首帧卡顿：沿用
    // crossfade 的极小非零种子（[_standbyVolume]），再升到用户音量。
    final seed = (_standbyVolume * userVolume).clamp(0.0, userVolume);

    var effectiveMs = fadeMs;
    if (segmentDuration != null) {
      final remaining = segmentDuration - segment.player.state.position;
      final fit = remaining.inMilliseconds - 30;
      if (fit < effectiveMs) {
        effectiveMs = fit.clamp(60, effectiveMs);
        debugPrint(
          '[DualAudioService] 片段剩余 ${remaining.inMilliseconds}ms，'
          '尾部交叉收紧到 ${effectiveMs}ms',
        );
      }
    }

    await active.player.setVolume(_toMpvVolume(seed));
    active.volume = seed;

    final startMs = DateTime.now().millisecondsSinceEpoch;
    while (!txn.aborted) {
      final elapsed = DateTime.now().millisecondsSinceEpoch - startMs;
      final p = (elapsed / effectiveMs).clamp(0.0, 1.0);
      final segmentGain = userVolume * math.cos(0.5 * math.pi * p);
      _safeSetVolume(segment.player, segmentGain);
      segment.volume = segmentGain;
      final activeGain =
          seed + (userVolume - seed) * math.sin(0.5 * math.pi * p);
      _safeSetVolume(active.player, activeGain);
      active.volume = activeGain;
      if (p >= 1.0) break;
      await Future<void>.delayed(const Duration(milliseconds: 20));
    }
  }

  /// 接缝诊断：一次交叉开始前把两路的关键状态打一行日志。
  ///
  /// 真机「听起来像音量 0→100」时，这行能区分两种完全不同的原因：
  /// 另一路根本没出声（`playing=false` / `ao` 不是 active / `completed`），
  /// 还是两路都在、只是电平或相位不匹配。
  void _logSeamState(String tag, mpv.PlayerApi first, mpv.PlayerApi second) {
    final a = first.state;
    final b = second.state;
    debugPrint(
      '[DualAudioService] $tag交叉状态: '
      'out(pos=${a.position.inMilliseconds}ms vol=${a.volume.toStringAsFixed(1)} '
      'playing=${a.playing} completed=${a.completed} ao=${a.audioOutputState.name}) '
      '| in(pos=${b.position.inMilliseconds}ms vol=${b.volume.toStringAsFixed(1)} '
      'playing=${b.playing} completed=${b.completed} ao=${b.audioOutputState.name})',
    );
  }

  /// 尾部对齐目标（B 的绝对位置）。
  ///
  /// 没有共享 tempo curve 时 B 内容与片段位置线性相等，目标就是
  /// `entry + segmentPosition`。有曲线时 B 在片段里被逐拍拉伸，而尾部 B
  /// 实时播放器始终按 1x 走：按「片段结束时 B 正好落在接续点
  /// `entry + b_source_s`」反推当前位置，交接点（片段最后 80 ms，最后一拍
  /// 已回到 B 原速）上两路内容一致。
  Duration _alignTarget(
    Duration entry,
    Duration segmentPosition,
    Duration segmentDuration,
    TempoCurve? curve,
  ) {
    if (curve == null) return entry + segmentPosition;
    final remainingUs = (segmentDuration - segmentPosition).inMicroseconds;
    final endUs = (curve.bSourceSeconds * 1000000.0).round();
    final targetUs = endUs - remainingUs;
    final target = Duration(microseconds: targetUs);
    return target < Duration.zero ? entry : entry + target;
  }

  /// 旧的尾部交接（seek + play + 立刻淡出），只作为「B 没热起来」的兜底。
  ///
  /// 它仍有静音洞风险（seek+起播可能超过 250ms），所以正常路径不再走它；
  /// 保留是为了在极慢设备上宁可保持旧行为，也不至于完全不交接。
  Future<void> _handoffSegmentToActiveLegacy(
    _AutomixTxn txn,
    Duration continueAt,
    int handoffMs, {
    Duration? entryAt,
    Duration? segmentDuration,
    TempoCurve? tempoCurve,
  }) async {
    final segment = _segmentPlayer!;
    final active = _activePlayer;
    final userVolume = _numericalValue.value;
    final seed = (_standbyVolume * userVolume).clamp(0.0, userVolume);
    Duration target;
    if (tempoCurve != null &&
        entryAt != null &&
        segmentDuration != null &&
        segmentDuration > Duration.zero) {
      var handoffPos = segmentDuration - Duration(milliseconds: handoffMs);
      if (handoffPos < Duration.zero) handoffPos = Duration.zero;
      target = _alignTarget(entryAt, handoffPos, segmentDuration, tempoCurve);
    } else {
      target = continueAt - Duration(milliseconds: handoffMs);
    }
    if (target < Duration.zero) target = Duration.zero;

    await active.player.setVolume(_toMpvVolume(seed));
    active.volume = seed;
    await active.player.seek(target);
    if (txn.aborted) return;
    unawaited(
      active.player.play().catchError((Object e) {
        debugPrint('[DualAudioService] 交接起播失败: $e');
      }),
    );

    final startMs = DateTime.now().millisecondsSinceEpoch;
    while (!txn.aborted) {
      final elapsed = DateTime.now().millisecondsSinceEpoch - startMs;
      final p = (elapsed / handoffMs).clamp(0.0, 1.0);
      _safeSetVolume(segment.player, userVolume * (1.0 - p));
      segment.volume = userVolume * (1.0 - p);
      final activeGain = seed + (userVolume - seed) * p;
      _safeSetVolume(active.player, activeGain);
      active.volume = activeGain;
      if (p >= 1.0) break;
      await Future<void>.delayed(const Duration(milliseconds: 20));
    }
  }

  /// 片段交接收尾：卸载片段与旧曲 A、音量归位。
  Future<void> _finalizeAutomixSwap(_AutomixTxn txn) async {
    if (txn.aborted) return;
    final userVolume = _numericalValue.value;
    final active = _activePlayer;
    if (!active.player.state.playWhenReady) {
      await active.player.play();
      if (txn.aborted) return;
    }

    _relativeVolume.value = 1.0;
    await active.player.setVolume(_toMpvVolume(userVolume));
    active.volume = userVolume;
    if (txn.aborted) return;

    await _stopSegmentPlayer();
    if (txn.aborted) return;

    // 旧曲 A 已在头部淡出阶段停掉；再收一次复位，防残留。
    final standby = _standbyPlayer;
    try {
      await standby.player.stop();
    } catch (e) {
      debugPrint('[DualAudioService] 停止旧曲 A 失败（忽略）: $e');
    }
    standby.reset();
    _standbyStart = Duration.zero;
    _safeSetVolume(standby.player, userVolume);
    standby.volume = userVolume;
    if (txn.aborted) return;

    final duration = active.player.state.duration;
    if (duration > Duration.zero) _duration.value = duration;
    _position.value = active.player.state.position;
    _playerState.value = PlayerPlaying();
    onStateChanged?.call(AudioState.playing);
    debugPrint('[DualAudioService] 片段交接完成');
  }

  /// 片段失败后的收尾：A 还在就回滚交给固定 crossfade；A 已退场则把 B 从
  /// 接续点拉起来。
  Future<bool> _recoverAfterAutomixFailure(
    Future<bool> activePreroll,
    Duration continueAt,
  ) async {
    try {
      // 等预卷收尾：避免它在回滚 / 恢复开始后才去动 B。
      await activePreroll;
    } catch (_) {}
    await _stopSegmentPlayer();
    if (_playerState.value is PlayerPaused) return false;

    final old = _standbyPlayer;
    if (old.currentUrl != null) {
      // 旧曲 A 还没退场（头部淡出之前失败）：把角色换回 A active / B standby，
      // 留给调用方回退固定 crossfade。
      debugPrint('[DualAudioService] AutoMix 片段过渡失败，回滚到旧曲');
      _relativeVolume.value = 1.0;
      final v = _numericalValue.value;
      final newPlayer = _activePlayer;
      try {
        await newPlayer.player.pause();
      } catch (_) {}
      _swapPlayers();
      try {
        await _activePlayer.player.setVolume(_toMpvVolume(v));
        _activePlayer.volume = v;
      } catch (e) {
        debugPrint('[DualAudioService] 回滚后恢复旧曲音量失败（忽略）: $e');
      }
      _safeSetVolume(_standbyPlayer.player, 0);
      _standbyPlayer.volume = 0;
      _playerState.value = PlayerPlaying();
      onStateChanged?.call(AudioState.playing);
      return false;
    }
    // A 已退场（片段已经接管后失败）：把 active B 从接续点拉起来。
    return _recoverAutomixToActive(continueAt);
  }

  /// 片段失败兜底：B 已在 active 上，从接续点恢复播放并清掉旧曲 standby。
  Future<bool> _recoverAutomixToActive(Duration continueAt) async {
    final active = _activePlayer;
    if (active.currentUrl == null) return false;
    final userVolume = _numericalValue.value;
    try {
      _relativeVolume.value = 1.0;
      await active.player.setVolume(_toMpvVolume(userVolume));
      active.volume = userVolume;
      await active.player.seek(continueAt);
      await active.player.play();
      final standby = _standbyPlayer;
      try {
        await standby.player.stop();
      } catch (_) {}
      standby.reset();
      _standbyStart = Duration.zero;
      _safeSetVolume(standby.player, userVolume);
      standby.volume = userVolume;
      _position.value = continueAt;
      final duration = active.player.state.duration;
      if (duration > Duration.zero) _duration.value = duration;
      _playerState.value = PlayerPlaying();
      onStateChanged?.call(AudioState.playing);
      debugPrint('[DualAudioService] AutoMix 片段失败，已从接续点恢复下一首');
      return true;
    } catch (e) {
      debugPrint('[DualAudioService] AutoMix 片段失败恢复失败: $e');
      try {
        await active.player.stop();
      } catch (_) {}
      active.reset();
      _playerState.value = PlayerIdle();
      onStateChanged?.call(AudioState.stopped);
      return false;
    }
  }

  /// 暂停落在片段过渡期间：直接完成交接，把下一首 B 停在接续点。
  ///
  /// 不重播片段是刻意的：用户按下暂停时希望「这一首从现在开始停」，
  /// 而不是 resume 后先补播一段过渡音频。
  Future<void> _pauseAutomixTransition(_AutomixTxn txn) async {
    if (txn.handled) {
      final pending = txn.cleanupFuture;
      if (pending != null) {
        try {
          await pending;
        } catch (_) {}
      }
      final state = _playerState.value;
      if (state is PlayerPaused || state is PlayerIdle) return;
      // 收尾期间没有落成暂停态（例如恰好回滚到旧曲）：按普通双路暂停收住。
      _relativeVolume.value = 1.0;
      _playerState.value = PlayerPaused();
      try {
        await Future.wait([
          _activePlayer.player.pause(),
          _standbyPlayer.player.pause(),
        ]);
        final v = _numericalValue.value;
        await Future.wait([
          _activePlayer.player.setVolume(_toMpvVolume(v)),
          _standbyPlayer.player.setVolume(_toMpvVolume(v)),
        ]);
        _activePlayer.volume = v;
        _standbyPlayer.volume = v;
      } catch (e) {
        debugPrint('[DualAudioService] 片段收尾阶段暂停失败: $e');
      }
      onStateChanged?.call(AudioState.paused);
      return;
    }
    txn.aborted = true;
    txn.handled = true;
    final cleanup = _finishPauseAutomix(txn);
    txn.cleanupFuture = cleanup;
    await cleanup;
  }

  Future<void> _finishPauseAutomix(_AutomixTxn txn) async {
    final userVolume = _numericalValue.value;
    _relativeVolume.value = 1.0;
    await _stopSegmentPlayer();
    // 旧曲 A 在 standby：停掉并复位。
    final standby = _standbyPlayer;
    try {
      await standby.player.stop();
    } catch (_) {}
    standby.reset();
    _standbyStart = Duration.zero;
    _safeSetVolume(standby.player, userVolume);
    standby.volume = userVolume;
    // 下一首 B 是 active：停在接续点（不重播片段）。
    final active = _activePlayer;
    // 订阅必须在发起 seek 之前：seekCompleted 是广播流，落地事件可能在
    // seek() 命令回复前后立刻到达。
    final landed = Completer<void>();
    late final StreamSubscription<void> sub;
    sub = active.player.stream.seekCompleted.listen((_) {
      final pos = active.player.state.position;
      if (!landed.isCompleted &&
          (pos - txn.continueAt).abs() <= const Duration(milliseconds: 80)) {
        landed.complete();
      }
    });
    try {
      await active.player.setVolume(_toMpvVolume(userVolume));
      active.volume = userVolume;
      await active.player.seek(txn.continueAt);
      // 等 seek 真正落地（PLAYBACK_RESTART 先更新 state.position 再发
      // seekCompleted），防止外部读到错误的暂停点。
      try {
        await landed.future.timeout(const Duration(milliseconds: 600));
      } on TimeoutException {
        debugPrint('[DualAudioService] 片段中暂停：等待接续点 seek 落地超时');
      }
      await active.player.pause();
    } catch (e) {
      debugPrint('[DualAudioService] 片段中暂停收尾失败: $e');
    } finally {
      await sub.cancel();
    }
    _position.value = txn.continueAt;
    final duration = active.player.state.duration;
    if (duration > Duration.zero) _duration.value = duration;
    _playerState.value = PlayerPaused();
    onStateChanged?.call(AudioState.paused);
    debugPrint(
      '[DualAudioService] AutoMix 片段中暂停：已停在下一首 '
      '${txn.continueAt.inMilliseconds}ms',
    );
    if (identical(_automixTxn, txn)) _automixTxn = null;
  }

  /// 片段事务被中止后的收尾（切歌 / 停止 / 装载失败）。
  ///
  /// 单飞：已有收尾 Future（暂停 / 异常恢复 / 前一次取消）直接复用，
  /// 避免并发收尾把新装载的流停掉。
  Future<void> _settleAbortedAutomix(_AutomixTxn txn) {
    final existing = txn.cleanupFuture;
    if (existing != null) return existing;
    if (txn.handled) return Future<void>.value();
    final cleanup = _finishAbortedAutomix(txn);
    txn.cleanupFuture = cleanup;
    return cleanup;
  }

  /// 取消片段过渡：收起片段与旧曲 A，把 active 下一首 B 的音量恢复成用户值。
  Future<void> _finishAbortedAutomix(_AutomixTxn txn) async {
    txn.handled = true;
    debugPrint('[DualAudioService] 中止 AutoMix 片段过渡，收起片段与旧曲');
    await _stopSegmentPlayer();
    final standby = _standbyPlayer;
    try {
      await standby.player.stop();
    } catch (e) {
      debugPrint('[DualAudioService] 中止片段停止旧曲失败（忽略）: $e');
    }
    standby.reset();
    _standbyStart = Duration.zero;
    final userVolume = _numericalValue.value;
    _safeSetVolume(standby.player, userVolume);
    standby.volume = userVolume;
    _relativeVolume.value = 1.0;
    final active = _activePlayer;
    if (active.currentUrl != null) {
      try {
        await active.player.setVolume(_toMpvVolume(userVolume));
      } catch (e) {
        debugPrint('[DualAudioService] 中止片段恢复下一首音量失败（忽略）: $e');
      }
      active.volume = userVolume;
    }
    if (identical(_automixTxn, txn)) _automixTxn = null;
  }

  /// 中止在途片段事务并停掉片段播放器（异步入口用）。
  ///
  /// 有片段事务时：收起片段，并停掉此时位于 standby 的旧曲 A（过渡一开始
  /// 就已 swap，standby 是正在淡出的旧曲。没有片段事务时只停片段播放器。
  Future<void> _abortAutomixTransition() async {
    final txn = _automixTxn;
    if (txn == null) {
      await _stopSegmentPlayer();
      return;
    }
    txn.aborted = true;
    await _settleAbortedAutomix(txn);
  }

  /// 停掉片段播放器并复位（不碰 A/B）。
  Future<void> _stopSegmentPlayer() async {
    final segment = _segmentPlayer;
    if (segment == null) return;
    try {
      await segment.player.stop();
    } catch (e) {
      debugPrint('[DualAudioService] 停止片段播放器失败（忽略）: $e');
    }
    segment.reset();
    _safeSetVolume(segment.player, _numericalValue.value);
    segment.volume = _numericalValue.value;
  }

  /// setVolume 是 50Hz 级高频调用，写失败（播放器刚好被停止）只记日志，
  /// 不能让未处理的异步错误冒到 zone。
  void _safeSetVolume(mpv.PlayerApi player, double volume01) {
    unawaited(
      player.setVolume(_toMpvVolume(volume01)).catchError((Object e) {
        debugPrint('[DualAudioService] 音量写入失败（忽略）: $e');
      }),
    );
  }

  /// 作废在途 crossfade（若有）：曲线在下一 tick 退出，收尾停在 active 新曲上。
  void _abortCrossfade() {
    final txn = _crossfadeTxn;
    if (txn == null) return;
    if (!txn.aborted) debugPrint('[DualAudioService] 中止在途 Crossfade');
    txn.aborted = true;
  }

  /// 执行交叉淡入淡出切换（编排：swap → _primeActive → fade curve → finalize）
  Future<void> executeCrossfade(int durationMs) async {
    if (_crossfadeTxn != null || isFading) {
      debugPrint('[DualAudioService] Crossfade已在进行中,跳过');
      return;
    }

    if (!_standbyPlayer.isReady) {
      debugPrint('[DualAudioService] 待命播放器未就绪,无法执行crossfade');
      throw Exception('Standby player not ready');
    }

    debugPrint('[DualAudioService] 开始Crossfade,时长${durationMs}ms');

    final txn = _CrossfadeTxn();
    _crossfadeTxn = txn;
    // 交换角色。
    _swapPlayers();
    try {
      await _primeActive(txn);
      if (txn.aborted) {
        await _settleAbortedCrossfade();
        return;
      }

      // 延长延迟确保AudioTrack完全启动
      await Future.delayed(Duration(milliseconds: _audioTrackStartupDelay));
      if (txn.aborted) {
        await _settleAbortedCrossfade();
        return;
      }

      await _performFadeCurve(durationMs, txn);
      if (txn.aborted) {
        await _settleAbortedCrossfade();
        return;
      }

      await _finalizeSwap(txn);
      if (txn.aborted) {
        await _settleAbortedCrossfade();
        return;
      }
    } catch (e) {
      debugPrint('[DualAudioService] Crossfade失败 $e');
      // 已中止的事务只做收尾。
      if (txn.aborted) {
        await _settleAbortedCrossfade();
      } else {
        await _recoverFromCrossfadeError();
      }
      rethrow;
    } finally {
      if (identical(_crossfadeTxn, txn)) _crossfadeTxn = null;
      // fade 结束时清掉 fadeCountdown，但保留 Playing/Paused 本身
      final cur = _playerState.value;
      if (cur is PlayerPlaying) {
        _playerState.value = PlayerPlaying();
      }
    }
  }

  /// 中止收尾：active 停在新曲 B（音量归位），收起 standby 跟
  /// 正在淡出的旧曲 A。
  Future<void> _settleAbortedCrossfade() async {
    debugPrint('[DualAudioService] Crossfade已中止，收起 standby');
    _relativeVolume.value = 1.0;
    final v = _numericalValue.value;
    try {
      await _activePlayer.player.setVolume(_toMpvVolume(v));
      _activePlayer.volume = v;
      await _standbyPlayer.player.stop();
      _standbyPlayer.reset();
      // 待命路已收起，AutoMix 入口点跟着归零。
      _standbyStart = Duration.zero;
      await _standbyPlayer.player.setVolume(_toMpvVolume(v));
      _standbyPlayer.volume = v;
    } catch (e) {
      debugPrint('[DualAudioService] Crossfade中止收尾失败 $e');
    }
  }

  /// Step 1：准备新曲 active 播放器（音量 + seek + play）。
  /// 音量故意给到 `_standbyVolume * _numericalValue`（非 0），避免 AudioTrack
  /// 进入长时间 mute；乘上用户音量，确保不会超过用户设定的听感峰值。
  Future<void> _primeActive(_CrossfadeTxn txn) async {
    final primeVolume = _standbyVolume * _numericalValue.value;
    await _activePlayer.player.setVolume(_toMpvVolume(primeVolume));
    _activePlayer.volume = primeVolume;
    // 暂停/停止可能落在上面几个 await 之间，事务已中止就别再起播。
    if (txn.aborted) return;
    _relativeVolume.value = 0.0;
    // 走到这里 isReady 已由就绪信号置位（executeCrossfade 守卫过），文件已解码，
    // seek 不会再撞"加载中"窗口（加载中的 seek 会抛 MpvException）。
    // 起播点默认为零；有 AutoMix 计划时是引擎算出的 B 入口（[_standbyStart]）。
    // **不在这里归零**：fade 之前必须还留着，等收尾 / 中止时才清。
    await _activePlayer.player.seek(_standbyStart);
    if (txn.aborted) return;

    // mpv 的 play() 是乐观写入（意图轴同步置位）+ 异步命令：内部先等 bring-up
    // 再发 pause=no，命令回复在事件 isolate 上异步落地。这里保持 fire-and-forget，
    // 与 just_audio 时代一致：fade 曲线紧随其后，await 反而让 active 的启动
    // 延迟叠加进 fade 时间轴。
    _activePlayer.player.play();
  }

  /// Equal-power 交叉淡入淡出曲线增益。
  /// p ∈ [0,1]：返回 (active 增益, standby 增益)。
  /// sin²(πp/2) + cos²(πp/2) = 1 → 两路叠加后感知响度恒定，
  /// 避免了线性振幅叠加在中段塌陷的问题。
  ({double active, double standby}) _equalPowerGains(double p) {
    final theta = p * math.pi / 2;
    return (active: math.sin(theta), standby: math.cos(theta));
  }

  /// 在 fade 时间轴上推进一步：setVolume 不 await，
  /// 与 _primeActive 对 play() 的 fire-and-forget 处理保持一致，
  /// 避免 50Hz 下平台通道往返延迟堆积；最新值会在音频线程覆盖旧值。
  void _applyFadeStep(double p) {
    final gains = _equalPowerGains(p);
    final userVolume = _numericalValue.value;
    _relativeVolume.value = p;

    final standbyVolume = userVolume * gains.standby;
    final activeVolume = userVolume * gains.active;

    unawaited(_standbyPlayer.player.setVolume(_toMpvVolume(standbyVolume)));
    _standbyPlayer.volume = standbyVolume;
    unawaited(_activePlayer.player.setVolume(_toMpvVolume(activeVolume)));
    _activePlayer.volume = activeVolume;
  }

  /// Step 3：按 wall clock 在 50Hz 节奏上连续推进 active/standby 音量。
  /// 相对音量模型：实际音量 = _numericalValue（用户设定）× _relativeVolume（fade 比率）
  Future<void> _performFadeCurve(int durationMs, _CrossfadeTxn txn) async {
    // 进入曲线前就要确认事务还在，暂停/停止可能落在 swap 与这里之间。
    if (txn.aborted) return;

    // 标记进入 fading 子态（Coordinator 会持续更新 fadeCountdown）
    _playerState.value = PlayerPlaying(
      fadeCountdown: (durationMs / 1000).ceil(),
    );

    const tickMs = 20; // 50Hz，肉眼/听感无台阶
    final startMs = DateTime.now().millisecondsSinceEpoch;

    final completer = Completer<void>();
    Timer.periodic(const Duration(milliseconds: tickMs), (timer) {
      // 暂停 / 停止 / 切歌都会中止事务，曲线停在当前音量，收尾交给
      // executeCrossfade 的 aborted 分支。
      if (txn.aborted) {
        timer.cancel();
        if (!completer.isCompleted) completer.complete();
        return;
      }
      final elapsed = DateTime.now().millisecondsSinceEpoch - startMs;
      final p = (elapsed / durationMs).clamp(0.0, 1.0);
      _applyFadeStep(p);

      if (p >= 1.0) {
        timer.cancel();
        if (!completer.isCompleted) completer.complete();
      }
    });

    return completer.future;
  }

  /// Step 4-6：fade 完成后把 active 音量拉满、停止旧曲 standby、归位。
  Future<void> _finalizeSwap(_CrossfadeTxn txn) async {
    // 用户在曲线结束前后按了暂停/停止：不归位音量、更不把新 active 拉起来。
    if (txn.aborted) return;

    // 重置相对比率为 1.0，active 拉回到用户音量
    _relativeVolume.value = 1.0;
    final v = _numericalValue.value;
    await _activePlayer.player.setVolume(_toMpvVolume(v));
    _activePlayer.volume = v;

    // setVolume 的 await 期间用户可能已经暂停：意图已变，不能补 play()。
    if (txn.aborted) return;

    // 确保新 active 仍在播放（意图轴判断）
    if (!_activePlayer.player.state.playWhenReady) {
      debugPrint('[DualAudioService] 新active播放器未播放，重新启动');
      await _activePlayer.player.play();
    }
    if (txn.aborted) return;

    // 停止旧曲。mpv 的 stop 会卸载文件并归零播放头，所以不再补 seek(0)。
    await Future.delayed(const Duration(milliseconds: 100));
    if (txn.aborted) return;
    await _standbyPlayer.player.stop();
    _standbyPlayer.reset();
    // 旧曲已卸掉，它作为待命路留下的 AutoMix 入口点一并清空。
    _standbyStart = Duration.zero;

    debugPrint('[DualAudioService] Crossfade完成, active 已切到新曲');
  }

  /// 交换活跃/待命角色，并立刻把位置 / 时长读数切到新的 active。
  void _swapPlayers() {
    if (_playerA.role == PlayerRole.active) {
      _playerA.role = PlayerRole.standby;
      _playerB.role = PlayerRole.active;
    } else {
      _playerB.role = PlayerRole.standby;
      _playerA.role = PlayerRole.active;
    }
    _syncTimelineFromActive();
    debugPrint('[DualAudioService] 播放器角色已交换');
  }

  /// 角色交换后立即刷新同步读数（位置 / 时长）
  void _syncTimelineFromActive() {
    if (!_hasPlayer) return;
    final state = _activePlayer.player.state;
    if (state.duration > Duration.zero) _duration.value = state.duration;
    _position.value = state.position;
  }

  /// 从Crossfade错误中恢复
  Future<void> _recoverFromCrossfadeError() async {
    debugPrint('[DualAudioService] 从Crossfade错误中恢复');
    _relativeVolume.value = 1.0;

    // 确保至少有一个播放器在播放（意图轴判断）
    if (!_activePlayer.player.state.playWhenReady &&
        _standbyPlayer.player.state.playWhenReady) {
      _swapPlayers();
      final v = _numericalValue.value;
      await _activePlayer.player.setVolume(_toMpvVolume(v));
      _activePlayer.volume = v;
      await _standbyPlayer.player.stop();
      _standbyPlayer.reset();
      _standbyStart = Duration.zero;
      await _standbyPlayer.player.setVolume(_toMpvVolume(v));
      _standbyPlayer.volume = v;
    } else if (!_standbyPlayer.player.state.playWhenReady) {
      await stop();
      return;
    }

    if (_playerState.value is PlayerPlaying) {
      _playerState.value = PlayerPlaying();
    } else {
      _playerState.value = PlayerIdle();
    }
  }

  /// 取消crossfade并准备播放新首歌
  /// 如果url为null，则只取消crossfade状态，不播放新歌曲
  Future<void> cancelAndPlay(String? url) async {
    // 取消过渡也意味着「当前这次装载不再作数」。
    _abortCrossfade();
    await _abortAutomixTransition();
    _playEpoch++;
    // 清掉 fade 子态
    if (_playerState.value is PlayerPlaying) {
      _playerState.value = PlayerPlaying();
    }

    // 清空待命播放器。stop 会卸载文件并归零播放头，不再补 seek(0)。
    _relativeVolume.value = 1.0;
    await _standbyPlayer.player.stop();
    await _standbyPlayer.player.setVolume(_toMpvVolume(_numericalValue.value));
    _standbyPlayer.reset();
    // 待命路清空后，它的 AutoMix 入口点不再有意义。
    _standbyStart = Duration.zero;

    // 如果提供了URL，则播放新歌曲
    if (url != null) {
      await playActive(url);
    }
  }

  /// 暂停播放
  ///
  /// crossfade 窗口内 active 是新曲（淡入中）、standby 是旧曲（淡出中）。
  /// 同时作废在途事务，曲线停在当前音量。
  Future<void> pause() async {
    // 暂停语义改为「完成交接、停在 B 的接续点」
    final automixTxn = _automixTxn;
    if (automixTxn != null) {
      await _pauseAutomixTransition(automixTxn);
      return;
    }
    final wasCrossfading = _crossfadeTxn != null || isFading;
    _abortCrossfade();
    _relativeVolume.value = 1.0;
    // 完成态是 _recomputeAudioState 的去重判据
    final cur = _playerState.value;
    if (cur is PlayerPlaying || cur is PlayerBuffering) {
      _playerState.value = PlayerPaused();
    }

    // 两路同时按：swap 之后 standby 上可能还是满音量的旧曲，
    // 串行等 active 的 pause 回复会让它多响一会儿。
    await Future.wait([
      _activePlayer.player.pause(),
      _standbyPlayer.player.pause(),
    ]);

    // 两路音量归位到用户值：暂停期间不出声，resume 后即是用户设定音量。
    final v = _numericalValue.value;
    await Future.wait([
      _activePlayer.player.setVolume(_toMpvVolume(v)),
      _standbyPlayer.player.setVolume(_toMpvVolume(v)),
    ]);
    _activePlayer.volume = v;
    _standbyPlayer.volume = v;
    debugPrint(
      wasCrossfading
          ? '[DualAudioService] Crossfade中暂停（两路已按住）'
          : '[DualAudioService] 暂停',
    );
  }

  /// 恢复播放
  Future<void> resume() async {
    await _activePlayer.player.play();

    // 确保音量为用户设定值
    _relativeVolume.value = 1.0;
    final v = _numericalValue.value;
    await _activePlayer.player.setVolume(_toMpvVolume(v));
    _activePlayer.volume = v;

    // 不在这里手动设置状态，让意图轴监听器自动处理
  }

  /// 停止播放
  Future<void> stop() async {
    // 先作废在途装载、crossfade 与 AutoMix 片段：stop 之后旧请求不得再 play()。
    _abortCrossfade();
    await _abortAutomixTransition();
    _playEpoch++;
    _pendingStartPosition = null;
    _restoredTimeline = false;
    await _activePlayer.player.stop();
    await _standbyPlayer.player.stop();
    // mpv 的 stop 会卸载文件并归零播放头，不需要（也不能）再 seek(0)：
    // 空载播放器上的 seek 会抛 MpvException。
    _activePlayer.reset();
    _standbyPlayer.reset();
    // 停止后两路都空了，AutoMix 的入口点没有宿主流，归零。
    _standbyStart = Duration.zero;
    _relativeVolume.value = 1.0;
    _playerState.value = PlayerIdle();
    _actualQualityId.value = '';
    onStateChanged?.call(AudioState.stopped);
  }

  /// 跳转到指定位置
  Future<void> seek(Duration position) async {
    // 片段过渡期间 active 正在被静音预卷 / 对齐，seek 会
    // 破坏接缝与时间轴；过渡最长几秒，先忽略，等交接完成再让用户拖进度。
    if (_automixTxn != null) {
      debugPrint('[DualAudioService] AutoMix 片段过渡中忽略 seek($position)');
      return;
    }
    await _activePlayer.player.seek(position);
  }

  /// 切换播放模式
  void togglePlayMode() {
    final currentIndex = _playMode.value.index;
    final nextIndex = (currentIndex + 1) % PlayMode.values.length;
    _playMode.value = PlayMode.values[nextIndex];
    debugPrint('[DualAudioService] 播放模式切换为 ${_playMode.value}');
  }

  /// 显式设置播放模式（与 togglePlayMode 互不影响）。
  ///
  /// 仅支持 [PlayMode] 中的值；漫游期间固定顺序播放（不可切换）由
  /// PlayerCoordinator 负责锁定与恢复，本层只负责执行切模式指令。
  void setPlayMode(PlayMode mode) {
    _playMode.value = mode;
    debugPrint('[DualAudioService] setPlayMode $mode');
  }

  /// 本实例是否已完成释放（见 [dispose] 的幂等说明）。
  ///
  /// 置位在 [dispose] 开头、各资源释放之前，所以「已置位」只代表释放已经开始，
  /// 不代表已经收尾——await 过那次 [dispose] 的调用方才能当收尾判断用。
  bool get isDisposed => _disposed;

  /// 释放资源。
  ///
  /// **幂等**：容器释放时会遍历整个 provider 图，[DualAudioService] 有两个释放方
  /// ——组合根的 `dualAudioServiceProvider`（`ref.onDispose`）与持有它的
  /// `PlayerCoordinator.dispose()`两者都会走到这里。
  Future<void> dispose() async {
    if (_disposed) {
      debugPrint('[DualAudioService] 已释放，跳过重复 dispose');
      return;
    }
    _disposed = true;
    _abortCrossfade();
    await _abortAutomixTransition();
    _playEpoch++;
    _pendingStartPosition = null;
    _restoredTimeline = false;
    debugPrint('[DualAudioService] 开始释放资源');

    // 取消所有订阅：先摘出快照再清空列表，避免「cancel 期间又有 add」导致
    // ConcurrentModificationError（cancel 可能同步触发监听回调）。单个取消失败
    // 只记日志，不能中断后面的播放器释放。
    final subscriptions = List<StreamSubscription>.of(_subscriptions);
    _subscriptions.clear();
    for (final sub in subscriptions) {
      try {
        await sub.cancel();
      } catch (e) {
        debugPrint('[DualAudioService] 取消订阅失败 $e');
      }
    }

    // 停止并释放两个播放器：即使上一步出过问题也必须走到这里，
    // 否则 libmpv 线程会带着活跃解码器被进程退出拆掉。
    // dispose() 幂等，且内部会先摘媒体会话再拆 libmpv（不需要手动清理）。
    //
    // 只在 initialize() 真的跑过时走。
    if (_initialized) {
      final players = <PlayerStateInfo>[_playerA, _playerB];
      final segment = _segmentPlayer;
      if (segment != null) players.add(segment);
      for (final info in players) {
        try {
          await info.player.stop();
        } catch (e) {
          debugPrint('[DualAudioService] 停止播放器失败 $e');
        }
        try {
          await info.player.dispose();
        } catch (e) {
          debugPrint('[DualAudioService] 释放播放器失败 $e');
        }
      }
    }

    audioDevices.dispose();
    audioDevice.dispose();

    debugPrint('[DualAudioService] 资源释放完成');
  }
}
