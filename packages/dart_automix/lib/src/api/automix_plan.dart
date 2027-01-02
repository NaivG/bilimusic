import 'dart:math' as math;

import '../core/tempo_curve.dart';

/// 过渡模式。
enum AutomixMode {
  /// 变速对齐后整段交叉淡化（默认、听感最好）。
  beatmatchBlend('beatmatch_blend'),

  /// 分频段 EQ 交叉：低频先切、高频后切，不做变速。
  filterSwap('filter_swap'),

  /// 交叉淡化：固定秒数的全频等功率混合（不做分频段 EQ / 变速）。
  ///
  /// 速度比或调性差太大、或者选不出合法出口/入口时使用。
  crossfade('crossfade');

  const AutomixMode(this.json);

  /// 与引擎 JSON 一致的字符串值。
  final String json;

  /// `hard_cut` 作为 [crossfade] 的兼容别名接受。
  static AutomixMode parse(String? raw) => switch (raw) {
    'beatmatch_blend' => AutomixMode.beatmatchBlend,
    'filter_swap' => AutomixMode.filterSwap,
    'hard_cut' => AutomixMode.crossfade,
    _ => AutomixMode.crossfade,
  };
}

/// 一次过渡的规划结果：A 从哪一秒退出、B 从哪一秒进入、重叠多久。
///
/// 内部是 planner 的完整 JSON（[raw]），这里给出播放器真正需要的字段。
/// 可 JSON 往返，可直接缓存。
class AutomixPlan {
  /// planner 原始输出（见 `planner.dart::buildPlan`）。
  final Map<String, dynamic> raw;

  const AutomixPlan(this.raw);

  factory AutomixPlan.fromJson(Map<String, dynamic> json) => AutomixPlan(json);

  Map<String, dynamic> toJson() => raw;

  Map<String, dynamic> get _a =>
      (raw['a'] as Map?)?.cast<String, dynamic>() ?? const {};

  Map<String, dynamic> get _b =>
      (raw['b'] as Map?)?.cast<String, dynamic>() ?? const {};

  Map<String, dynamic> get _overlap =>
      (raw['overlap'] as Map?)?.cast<String, dynamic>() ?? const {};

  /// A 的过渡出口（绝对秒）。
  double get aExitSeconds => _num(_a['exit_s']);

  /// B 的起播点（绝对秒）。0 表示从头。
  double get bEntrySeconds => _num(_b['entry_s']);

  /// 过渡时长（秒）。
  double get overlapSeconds => _num(_overlap['duration_s']);

  /// 过渡小节数。
  int get bars => (_overlap['bars'] as num?)?.toInt() ?? 0;

  /// 过渡模式。
  AutomixMode get mode => AutomixMode.parse(raw['mode'] as String?);

  /// A 的标称变速比（1.0 = 不变速）。
  ///
  /// 这是 A 与 B 的原始拍周期之比，也是没有 tempo curve 时的常数拉伸比。
  /// `beatmatch_blend` 下通常还带有逐拍共享 tempo curve（见 [tempoCurve]），
  /// 渲染时应以该曲线为准。
  double get stretchRatio => _num((raw['stretch'] as Map?)?['ratio']);

  /// 共享逐拍 tempo curve；非 beatmatch 计划或缺少曲线数据时为 null。
  ///
  /// 首拍保持 A 的原速，末拍到达 B 的原速；唱句 / 重音处权重更低。渲染器
  /// 通过它把 A 尾与 B 头都映射到同一条 output 时间线上。
  TempoCurve? get tempoCurve {
    final curve = (raw['stretch'] as Map?)?['curve'];
    if (curve is Map) {
      return TempoCurve.fromJson(curve.cast<String, dynamic>());
    }
    return null;
  }

  /// 使用的预设名。
  String get preset => (raw['preset'] as String?) ?? 'default';

  /// 降级等级：0 = 无降级，数字越大降级越重。
  ///
  /// planner 写的是字符串（`'L0'` / `'L1'` / `'L2'` / `'L4'`，见
  /// `planner.dart` 的 fallback 段），这里把字母前缀剥掉再转 int——直接
  /// `as num` 会在运行期抛 `String is not a subtype of num`。
  int get fallbackLevel {
    final v = (raw['fallback'] as Map?)?['level'];
    if (v is num) return v.toInt();
    if (v is String) {
      final digits = v.replaceAll(RegExp('[^0-9]'), '');
      return int.tryParse(digits) ?? 0;
    }
    return 0;
  }

  /// 规划过程中的告警。
  List<String> get warnings => [
    for (final w in (raw['warnings'] as List?) ?? const [])
      if (w is String) w,
  ];

  /// 决策理由。
  List<String> get modeReason => [
    for (final w in (raw['mode_reason'] as List?) ?? const [])
      if (w is String) w,
  ];

  /// 这个计划能不能直接拿去驱动播放器。
  ///
  /// 只要求时间点自洽：出口落在 A 内、入口落在 B 内、重叠非负。
  /// 正常计划（含 [crossfade]）的 overlap 都大于 0；允许 0 是为了兼容
  /// 可能缺少 overlap 的计划 JSON（播放器侧会夹到最短淡出）。
  bool get isUsable {
    final durA = _num(_a['duration_s']);
    final durB = _num(_b['duration_s']);
    if (durA <= 0 || durB <= 0) return false;
    if (aExitSeconds <= 0 || aExitSeconds > durA) return false;
    if (bEntrySeconds < 0 || bEntrySeconds >= durB) return false;
    if (overlapSeconds < 0 || overlapSeconds > durA) return false;
    const huge = double.infinity;
    return aExitSeconds.isFinite &&
        bEntrySeconds.isFinite &&
        overlapSeconds.isFinite &&
        aExitSeconds != huge;
  }

  /// 给播放器用的过渡时长：异常值（0 / 超界）时夹到 1.5–12 秒。
  ///
  /// `crossfade` 计划的时长已经在 planner 里按 `crossfade_s`（默认 3 s）定好，
  /// 这里只做兜底夹取。
  double get playerOverlapSeconds =>
      math.min(12.0, math.max(1.5, overlapSeconds));

  @override
  String toString() =>
      'AutomixPlan(${mode.json}, exit='
      '${aExitSeconds.toStringAsFixed(2)}s, entry='
      '${bEntrySeconds.toStringAsFixed(2)}s, overlap='
      '${overlapSeconds.toStringAsFixed(2)}s, ratio='
      '${stretchRatio.toStringAsFixed(3)})';

  static double _num(Object? v) {
    if (v is num) return v.toDouble();
    if (v is String) return double.tryParse(v) ?? 0.0;
    return 0.0;
  }
}
