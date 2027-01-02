import 'package:dart_automix/dart_automix.dart' as automix;

/// 一次「智能过渡」的最终参数：播放器只需要这几个数 + 可选的共享曲线。
///
/// 全部是绝对秒（相对各自曲目），由 [AutomixService] 从 planner 的
/// [automix.AutomixPlan] 换算好；播放器侧只按曲线做片段期间的对齐。
class AutomixCue {
  /// A 的过渡起点：播到这个位置就开始 fade out。
  final double exitSeconds;

  /// B 的起播点：待命播放器 seek 到这里再 fade in。
  final double entrySeconds;

  /// 过渡时长（秒），已夹在 1.5–12 秒的可用区间内。
  final double overlapSeconds;

  /// 引擎选的模式（`beatmatch_blend` / `filter_swap` / `crossfade`）。
  final String mode;

  /// A / B 的 BPM，仅用于日志与调试。
  final double bpmA;
  final double bpmB;

  /// beatmatch_blend 时 A 的标称变速比（1.0 = 不变速）。没有
  /// [tempoCurve] 时，片段渲染据此把 A 的尾段保持音高地拉伸到 B 的重叠时长。
  final double stretchRatio;

  /// 共享逐拍 tempo curve（首拍 A 速度 → 末拍 B 速度，唱句 / 重音处变速
  /// 更小）。非空时 A 尾与 B 头都按这条曲线映射到同一 output 时间线，
  /// 片段输出时长与 B 原生消费时长不再相等。
  final automix.TempoCurve? tempoCurve;

  const AutomixCue({
    required this.exitSeconds,
    required this.entrySeconds,
    required this.overlapSeconds,
    required this.mode,
    this.bpmA = 0,
    this.bpmB = 0,
    this.stretchRatio = 1.0,
    this.tempoCurve,
  });

  /// 是否启用共享 tempo curve（只看 beatmatch_blend + 非空曲线）。
  bool get usesTempoCurve => mode == 'beatmatch_blend' && tempoCurve != null;

  /// A 尾需要解码的原生源时长（秒）。
  double get aSourceSeconds => usesTempoCurve
      ? tempoCurve!.aSourceSeconds
      : overlapSeconds * stretchRatio;

  /// B 头需要解码的原生源时长（秒）。
  double get bSourceSeconds =>
      usesTempoCurve ? tempoCurve!.bSourceSeconds : overlapSeconds;

  /// 片段播完后 B 的接续偏移（相对 [entrySeconds]，秒）。
  double get bContinueSeconds => bSourceSeconds;

  /// 过渡时长（毫秒），播放器接口要的是 int。
  int get overlapMs => (overlapSeconds * 1000).round();

  /// 出口（毫秒）。
  int get exitMs => (exitSeconds * 1000).round();

  /// 入口（毫秒）。
  int get entryMs => (entrySeconds * 1000).round();

  @override
  String toString() =>
      'AutomixCue($mode, exit=${exitSeconds.toStringAsFixed(2)}s, '
      'entry=${entrySeconds.toStringAsFixed(2)}s, '
      'overlap=${overlapSeconds.toStringAsFixed(2)}s, '
      'ratio=${stretchRatio.toStringAsFixed(3)}, '
      '${tempoCurve == null ? '' : 'curve=${tempoCurve!.beats}beats, '}'
      '${bpmA.toStringAsFixed(1)}→${bpmB.toStringAsFixed(1)}bpm)';
}

/// 一段已经渲染好、可以直接交给播放器的 EQ 过渡片段。
///
/// 片段是「A 的出口起 overlap 秒」与「B 的入口起 overlap 秒」两段 48 kHz
/// 立体声在离线 isolate 里做分频段 EQ 交叉 + limiter 的结果，落在系统临时
/// 目录里，播放结束即删除。它是 AutoMix（Beta）的可选增强：渲染失败时
/// 播放器回退固定 crossfade，不影响播放。
class AutomixSegment {
  /// 本地 WAV（48 kHz / 立体声 / 32 位 float）。
  final String path;

  /// 片段时长（毫秒）= 本次过渡的 overlap。
  final int overlapMs;

  /// B 的入口（与 [AutomixCue.entryMs] 一致）。
  final int entryMs;

  /// B 的接续点：有共享 tempo curve 时 = [entryMs] + B 原生消费时长
  /// （`b_source_s`），否则 = [entryMs] + [overlapMs]。
  final int continueMs;

  /// 渲染时采用的过渡模式（`filter_swap` / `beatmatch_blend` / `crossfade`）。
  final String mode;

  /// 片段实际帧数（每声道）。
  final int frames;

  /// 片段采样率。
  final int sampleRate;

  /// 缓存键（sha1，诊断用）。
  final String key;

  const AutomixSegment({
    required this.path,
    required this.overlapMs,
    required this.entryMs,
    required this.continueMs,
    required this.mode,
    this.frames = 0,
    this.sampleRate = 48000,
    this.key = '',
  });

  @override
  String toString() =>
      'AutomixSegment($mode, ${overlapMs}ms, entry=${entryMs}ms, '
      'continue=${continueMs}ms, $sampleRate Hz/$frames 帧)';
}

/// AutoMix 的运行时门面：解码 → 分析（独立 isolate）→ 规划 → [AutomixCue]，
/// 以及可选的 EQ 过渡片段渲染（[prepareSegment]）。
///
/// 全部自动：没有预设选择，模式 / 小节数由引擎规则决定；用户唯一的开关是
/// 设置里的「AutoMix（Beta）」（与交叉淡入淡出互斥）。调用方只需要在
/// 「开始播放一首歌」「预载下一首」「过渡片段就绪」三个时机各调一次。
abstract class AutomixService {
  /// 曲目开始播放：后台分析这一首（结果进缓存，供下次配对用）。
  ///
  /// 幂等、立即返回。分析失败只记日志，不影响播放。
  void warmCurrent(String path);

  /// 预载下一首时调用：分析 + 规划，返回可用的过渡参数。
  ///
  /// 任一环节失败或超时都返回 null，调用方回落到原有的固定 crossfade。
  Future<AutomixCue?> prepareTransition({
    required String fromPath,
    required String toPath,
  });

  /// 同步取已经算好的过渡参数；没有就返回 null（不阻塞）。
  AutomixCue? cueFor(String fromPath, String toPath);

  /// 预渲染「A 尾 + B 头」的 EQ 过渡片段。
  ///
  /// - 幂等、可重复调用；命中磁盘缓存直接返回；
  /// - 失败（解码 / 渲染 / 写盘）返回 null，调用方回退固定 crossfade；
  /// - 必须捕获所有异常，不向播放链路抛；
  /// - 每段片段只服务一次过渡，播放结束后由 [releaseSegment] 删除。
  Future<AutomixSegment?> prepareSegment({
    required String fromPath,
    required String toPath,
    required AutomixCue cue,
  });

  /// 删除片段文件（best effort；路径必须落在本服务自己的缓存目录内）。
  void releaseSegment(AutomixSegment segment);

  /// 丢掉某个路径的缓存（文件内容变了 / 删除时调）。
  void invalidate(String path);

  /// 释放 isolate 与临时文件。
  Future<void> dispose();
}
