import '../analysis/analyze.dart' show engineVersion;

/// 单曲分析结果：`analyzePcm` 输出的 JSON 结构 + 调用方给的稳定 id。
///
/// 内部仍是 `Map<String, dynamic>`（与 Python 引擎的 JSON 完全同构），这里
/// 只暴露表现层和 planner 真正用得到的少量字段；需要更多细节时读 [raw]。
///
/// 可 JSON 往返（[toJson] / [fromJson]），可直接落库当缓存。
class TrackAnalysis {
  /// 调用方给的稳定键（曲目 id / 本地路径 / sha1 均可），用于缓存与配对。
  final String id;

  /// 原始分析 JSON（`analyzePcm` 的输出）。
  final Map<String, dynamic> raw;

  const TrackAnalysis({required this.id, required this.raw});

  factory TrackAnalysis.fromJson(Map<String, dynamic> json) => TrackAnalysis(
    id: (json['id'] as String?) ?? '',
    raw: (json['raw'] as Map).cast<String, dynamic>(),
  );

  Map<String, dynamic> toJson() => <String, dynamic>{
    'id': id,
    'engine_version': engineVersion,
    'raw': raw,
  };

  /// 时长（秒）。
  double get durationSeconds => _num(raw['duration_s']);

  /// 节拍检测出的 BPM。
  double get bpm => _num(raw['bpm']);

  /// 拍周期（秒），来自常量拍网格。
  double get beatPeriodSeconds => _num(raw['beat_period_s']);

  /// 首拍相位（秒）。
  double get barPhaseSeconds => _num(raw['bar_phase']);

  /// 小节数。
  int get barCount =>
      (raw['downbeats_s'] as List?)?.length ?? _downbeats.length;

  /// 综合性响度（LUFS）。
  double get lufs => _num(raw['lufs']);

  /// 调性，如 `C major`。
  String get key => (raw['key'] as String?) ?? '';

  /// Camelot 编号，如 `8B`。
  String get camelot => (raw['camelot'] as String?) ?? '';

  /// 段落标签（intro / verse / chorus / outro …）。
  List<String> get sectionLabels => [
    for (final s in (raw['sections'] as List?) ?? const [])
      if (s is Map && s['label'] is String) s['label'] as String,
  ];

  /// 引擎版本，用于缓存失效判断。
  String get engineVersionTag => (raw['engine_version'] as String?) ?? '';

  /// 拍点起始时间（秒）——planner 用它算小节网格。
  List<double> get _downbeats => [
    for (final v in (raw['downbeats_s'] as List?) ?? const [])
      if (v is num) v.toDouble(),
  ];

  static double _num(Object? v) {
    if (v is num) return v.toDouble();
    if (v is String) return double.tryParse(v) ?? 0.0;
    return 0.0;
  }

  @override
  String toString() =>
      'TrackAnalysis($id, ${durationSeconds.toStringAsFixed(1)}s, '
      '${bpm.toStringAsFixed(1)}bpm, $key/$camelot)';
}
