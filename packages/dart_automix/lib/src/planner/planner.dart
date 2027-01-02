/// 配对规划：输入两份 `Analysis`，输出过渡 `Plan`。
///
/// 流程：
///   * 速度兼容 → mode（beatmatch_blend / filter_swap / crossfade）
///   * 调性距离（Camelot 数字环形距离）→ overlap 上限
///   * 出口（A 的 downbeat）打分 + 假结尾否决
///   * 入口（B 的 downbeat）打分 + 弱 intro / 假入口保护
///   * overlap 夹取链 + 整小节取整
///   * Fallback 阶梯 L0–L4（L3 直接落到 crossfade）
library;

import 'dart:math' as math;
import 'dart:typed_data';

import '../core/dsp_math.dart';
import '../core/tempo_curve.dart';
import 'presets.dart';

export 'presets.dart';

/// 对齐带通范围（planner 自身不用，留给渲染侧）。
const List<double> alignHz = <double>[30.0, 120.0];

// --------------------------------------------------------------------------- #
// 基础工具
// --------------------------------------------------------------------------- #
bool _truthy(Object? v) {
  if (v == null) return false;
  if (v is bool) return v;
  if (v is num) return v != 0;
  if (v is String) return v.isNotEmpty;
  if (v is Iterable) return v.isNotEmpty;
  if (v is Map) return v.isNotEmpty;
  return true;
}

double _f(Object? v, [double fallback = 0.0]) {
  if (v is num) return v.toDouble();
  if (v is String) return double.tryParse(v) ?? fallback;
  return fallback;
}

int _i(Object? v, [int fallback = 0]) {
  if (v is int) return v;
  if (v is num) return v.toInt();
  if (v is String) return int.tryParse(v) ?? fallback;
  return fallback;
}

Map<String, dynamic> _map(Object? v) {
  if (v is Map) {
    final out = <String, dynamic>{};
    for (final e in v.entries) {
      out['${e.key}'] = e.value;
    }
    return out;
  }
  return <String, dynamic>{};
}

List<double> _doubleList(Object? v) {
  if (v is List) {
    final out = <double>[];
    for (final x in v) {
      if (x is num) out.add(x.toDouble());
    }
    return out;
  }
  return <double>[];
}

Float64List _f64Of(List<double> v) => Float64List.fromList(v);

String _f4(double v) => v.toStringAsFixed(4);
String _f2(double v) => v.toStringAsFixed(2);

/// 浮点数转字符串（用于失败重试的 reason 文本）。
String _pyRepr(Object? v) {
  if (v is double) {
    if (v.isNaN) return 'nan';
    if (v.isInfinite) return v > 0 ? 'inf' : '-inf';
    if (v == v.roundToDouble() && v.abs() < 1e16) return '${v.toInt()}.0';
    return v.toString();
  }
  return '$v';
}

double _meanRange(Float64List x, int start, int end) {
  final lo = start < 0 ? 0 : start;
  final hi = end > x.length ? x.length : end;
  if (hi <= lo) return 0.0;
  var s = 0.0;
  for (var i = lo; i < hi; i++) {
    s += x[i];
  }
  return s / (hi - lo);
}

double _maxRange(Float64List x, int start, int end) {
  final lo = start < 0 ? 0 : start;
  final hi = end > x.length ? x.length : end;
  var m = double.negativeInfinity;
  for (var i = lo; i < hi; i++) {
    if (x[i] > m) m = x[i];
  }
  return m;
}

int _argminAbs(List<double> grid, double target) {
  var best = 0;
  var bestD = (grid[0] - target).abs();
  for (var i = 1; i < grid.length; i++) {
    final d = (grid[i] - target).abs();
    if (d < bestD) {
      bestD = d;
      best = i;
    }
  }
  return best;
}

Float64List _repeat2(Float64List x) {
  final out = Float64List(x.length * 2);
  for (var i = 0; i < x.length; i++) {
    out[2 * i] = x[i];
    out[2 * i + 1] = x[i];
  }
  return out;
}

/// 按 score 稳定降序排序（同分时保持 index 升序）。
void _sortCandidatesDesc(List<Map<String, dynamic>> cands) {
  cands.sort((x, y) {
    final sx = (x['score'] as num).toDouble();
    final sy = (y['score'] as num).toDouble();
    if (sy != sx) return sy.compareTo(sx);
    return (x['index'] as int).compareTo(y['index'] as int);
  });
}

// --------------------------------------------------------------------------- #
// Camelot / 调性距离
// --------------------------------------------------------------------------- #
int camelotNumber(Object? camelot) {
  try {
    var s = '${camelot ?? ''}'.trim().toUpperCase();
    // 去掉末尾的 A / B 后缀
    while (s.isNotEmpty && (s.endsWith('A') || s.endsWith('B'))) {
      s = s.substring(0, s.length - 1);
    }
    return int.parse(s);
  } catch (_) {
    return 0;
  }
}

String camelotLetter(Object? camelot) {
  final s = '${camelot ?? ''}'.trim().toUpperCase();
  if (s.isEmpty) return '';
  final last = s[s.length - 1];
  return (last == 'A' || last == 'B') ? last : '';
}

/// 同数字（含 relative）=0，否则数字环形距离 1–6。
int camelotDistance(Object? ca, Object? cb) {
  final a = camelotNumber(ca);
  final b = camelotNumber(cb);
  if (a <= 0 || b <= 0) return 3; // 未知调性：按中等冲突处理
  final d = (a - b).abs() % 12;
  return math.min(d, 12 - d);
}

/// 含相对大小调歧义的解释：top-2 若互为 relative 则两者等价（同数字 = 0）。
Map<String, dynamic> keyDistanceInfo(
  Map<String, dynamic> a,
  Map<String, dynamic> b,
) {
  final aOpts = <String>['${a['camelot'] ?? ''}'];
  final bOpts = <String>['${b['camelot'] ?? ''}'];
  // 相对大小调歧义：把 top-2 里同数字的另一个解释也作为候选
  for (final entry in <MapEntry<Map<String, dynamic>, List<String>>>[
    MapEntry(a, aOpts),
    MapEntry(b, bOpts),
  ]) {
    final top2 = entry.key['key_top2'];
    if (top2 is List) {
      final take = top2.take(2);
      for (final cand in take) {
        if (cand is Map) {
          final cam = cand['camelot'];
          if (_truthy(cam)) {
            final camS = '$cam';
            if (!entry.value.contains(camS)) entry.value.add(camS);
          }
        }
      }
    }
  }
  var bestD = 1 << 30;
  var bestA = aOpts.isEmpty ? '' : aOpts.first;
  var bestB = bOpts.isEmpty ? '' : bOpts.first;
  for (final ka in aOpts) {
    for (final kb in bOpts) {
      final d = camelotDistance(ka, kb);
      if (d < bestD) {
        bestD = d;
        bestA = ka;
        bestB = kb;
      }
    }
  }
  final relAmbiguous =
      _truthy(a['key_relative_pair_top2']) ||
      _truthy(b['key_relative_pair_top2']);
  return <String, dynamic>{
    'camelot_a': a['camelot'],
    'camelot_b': b['camelot'],
    'camelot_a_used': bestA,
    'camelot_b_used': bestB,
    'camelot_distance': bestD,
    'a_key': a['key'],
    'b_key': b['key'],
    'relative_ambiguous': relAmbiguous,
  };
}

// --------------------------------------------------------------------------- #
// 小工具
// --------------------------------------------------------------------------- #
/// 拍周期：优先用 comb/中值网格实测值，没有就退回 60/bpm。
double _beat(Map<String, dynamic> a) {
  for (final key in <String>['beat_period_measured_s', 'beat_period_s']) {
    final v = a[key];
    if (_truthy(v) && _f(v) > 0.1) return _f(v);
  }
  return 60.0 / math.max(_f(a['bpm'], 120.0), 1e-6);
}

double _bpmMeasured(Map<String, dynamic> a) {
  for (final key in <String>['bpm_measured', 'bpm_comb', 'bpm_from_grid']) {
    final v = a[key];
    if (_truthy(v) && _f(v) > 20) return _f(v);
  }
  return _f(a['bpm'], 120.0);
}

double _dur(Map<String, dynamic> a) => _f(a['duration_s'], 0.0);

Float64List _arr(Map<String, dynamic> a, String name) {
  final energy = _map(a['energy']);
  final v = energy[name];
  return _f64Of(_doubleList(v));
}

/// cue 网格：bar_phase 不确定时退到 2 拍网格。
List<double> _downbeats(Map<String, dynamic> a, Map<String, dynamic> params) {
  if (_truthy(a['bar_phase_uncertain'])) {
    final g = _doubleList(a['downbeats_2beat_s']);
    if (g.length >= 4) return g;
  }
  return _doubleList(a['downbeats_s']);
}

bool _isHalfGrid(Map<String, dynamic> a, Map<String, dynamic> params) =>
    _truthy(a['bar_phase_uncertain']) &&
    _doubleList(a['downbeats_2beat_s']).length >= 4;

double _clip01(double x) => clipNum(x, 0.0, 1.0);

// --------------------------------------------------------------------------- #
// 出口
// --------------------------------------------------------------------------- #
/// 假结尾否决。
bool _exitVetoed(int i, Float64List barRms) {
  if (barRms.length < 5 || i < 1 || i + 1 >= barRms.length) return false;
  final med = medianOf(barRms);
  if (med <= 0) return false;
  final before = barRms[i - 1];
  final after = barRms[i];
  final later = i + 1 < barRms.length ? _maxRange(barRms, i + 1, i + 5) : 0.0;
  return before > 0.5 * med && after < 0.12 * med && later > 0.4 * med;
}

/// 出口候选池（按 score 降序）。仅在严格窗口没有候选时才放宽到 0.60x 时长。
List<Map<String, dynamic>> exitCandidates(
  Map<String, dynamic> a,
  double overlapS,
  double ratioA,
  Map<String, dynamic> params,
  List<String> warnings,
) {
  final dur = _dur(a);
  final gridFull = _downbeats(a, params);
  if (gridFull.length < 2) return <Map<String, dynamic>>[];
  var barRms = _arr(a, 'bar_rms');
  var barLow = _arr(a, 'bar_low');
  var barOn = _arr(a, 'bar_on');
  final half = _isHalfGrid(a, params);
  final n = math.min(gridFull.length, barRms.length * (half ? 2 : 1));
  final grid = gridFull.sublist(0, n);
  if (half) {
    barRms = _repeat2(barRms);
    barLow = _repeat2(barLow);
    barOn = _repeat2(barOn);
  }
  final medRms = medianOf(barRms) + 1e-9;
  final medLow = medianOf(barLow) + 1e-9;
  final onP95 = barOn.isNotEmpty ? percentileOf(barOn, 95.0) + 1e-9 : 1.0;

  final beat = _beat(a);
  final tailNeed = overlapS * math.max(ratioA, 1e-6);
  final minExit = _f(params['min_exit_frac'], 0.80) * dur;
  final maxExit = dur - 0.3 - tailNeed;
  final minRmsRel = _f(params['min_exit_rms_rel'], 0.12);

  var cands = <Map<String, dynamic>>[];
  for (final relaxFrac in <double>[minExit, 0.60 * dur]) {
    final relaxed = relaxFrac < minExit - 1e-9;
    cands = <Map<String, dynamic>>[];
    for (var i = 0; i < n; i++) {
      final t = grid[i];
      if (t < relaxFrac || t > maxExit) continue;
      if (t > dur - math.max(2.0 * beat, 0.3)) continue;
      if (_exitVetoed(i, barRms)) continue;
      final eRel = _at(barRms, i) / medRms;
      final lowRel = _at(barLow, i) / medLow;
      if (eRel < minRmsRel) continue;
      final nxt = i + 1 < n ? _meanRange(barRms, i + 1, i + 5) : _at(barRms, i);
      final trend = _clip01(1.0 - nxt / (_at(barRms, i) + 1e-9));
      final late = _clip01(
        (t / dur - relaxFrac) / math.max(1.0 - relaxFrac, 1e-6),
      );
      final dbS = _clip01(_at(barOn, i) / onP95);
      final score =
          0.25 * _clip01(eRel / 1.5) +
          0.20 * _clip01(lowRel / 1.5) +
          0.10 * trend +
          0.35 * late +
          0.10 * dbS;
      final phrase = i % 8 == 0 ? 0.08 : (i % 4 == 0 ? 0.04 : 0.0);
      cands.add(<String, dynamic>{
        'index': i,
        'time_s': t,
        'score': score + phrase,
        'score_base': score,
        'phrase_bonus': phrase,
        'energy_rel': eRel,
        'low_rel': lowRel,
        'post_trend': trend,
        'lateness': late,
        'downbeat_strength': dbS,
        'retention': roundN(1.0 - t / dur, 4),
        'relaxed_tier': relaxed,
      });
    }
    if (cands.isNotEmpty) {
      if (relaxed) {
        warnings.add(
          'exit_relaxed_to:${(relaxFrac / dur).toStringAsFixed(2)}x_dur',
        );
      }
      _sortCandidatesDesc(cands);
      return cands;
    }
  }
  final tTarget = math.max(minExit, dur - 0.3 - tailNeed);
  final j = _argminAbs(grid, tTarget);
  warnings.add('exit_no_candidate:fallback_nearest_downbeat');
  return <Map<String, dynamic>>[
    <String, dynamic>{
      'index': j,
      'time_s': grid[j],
      'score': 0.0,
      'score_base': 0.0,
      'phrase_bonus': 0.0,
      'energy_rel': 1.0,
      'low_rel': 1.0,
      'post_trend': 0.0,
      'lateness': 0.0,
      'downbeat_strength': 0.0,
      'fallback': true,
      'relaxed_tier': false,
    },
  ];
}

Map<String, dynamic>? selectExit(
  Map<String, dynamic> a,
  double overlapS,
  double ratioA,
  Map<String, dynamic> params,
  List<String> warnings,
) {
  final cands = exitCandidates(a, overlapS, ratioA, params, warnings);
  return cands.isEmpty ? null : cands.first;
}

double _at(Float64List x, int i) => (i >= 0 && i < x.length) ? x[i] : 0.0;

// --------------------------------------------------------------------------- #
// 入口候选
// --------------------------------------------------------------------------- #
/// 入口候选池（按 score 降序）。仅在严格窗口没有候选时才放宽到 0.30x 时长。
List<Map<String, dynamic>> entryCandidates(
  Map<String, dynamic> b,
  Map<String, dynamic> params,
  List<String> warnings,
) {
  final dur = _dur(b);
  final gridFull = _downbeats(b, params);
  var barRms = _arr(b, 'bar_rms');
  var barLow = _arr(b, 'bar_low');
  var barOn = _arr(b, 'bar_on');
  final half = _isHalfGrid(b, params);
  final div = half ? 2 : 1;
  final n = math.min(gridFull.length, barRms.length * div);
  if (n < 3) return <Map<String, dynamic>>[];
  final grid = gridFull.sublist(0, n);
  if (half) {
    barRms = _repeat2(barRms);
    barLow = _repeat2(barLow);
    barOn = _repeat2(barOn);
  }
  final medRms = medianOf(barRms) + 1e-9;
  final medLow = medianOf(barLow) + 1e-9;
  final onP95 = percentileOf(barOn, 95.0) + 1e-9;

  final loT = 0.02 * dur;
  final maxFrac = _f(params['max_entry_frac'], 0.20);
  var cands = <Map<String, dynamic>>[];
  for (final hiFrac in <double>[maxFrac, 0.30]) {
    final relaxed = hiFrac > maxFrac + 1e-9;
    final hiT = hiFrac * dur;
    cands = <Map<String, dynamic>>[];
    for (var i = 0; i < n; i++) {
      final t = grid[i];
      if (t < loT || t > hiT) continue;
      if (i + 8 >= n) continue;
      final windowRms = Float64List.fromList(barRms.sublist(i, i + 8));
      final windowLow = Float64List.fromList(barLow.sublist(i, i + 8));
      if (medianOf(windowRms) < 0.55 * medRms) continue;
      if (medianOf(windowLow) < 0.45 * medLow) continue;
      final first2 = _meanRange(barRms, i, i + 2);
      final jump = _clip01((first2 / medRms - 0.7) / 0.8);
      final sustained = _clip01((medianOf(windowRms) / medRms - 0.5) / 0.7);
      final dbS = _clip01(_at(barOn, i) / onP95);
      final early = _clip01(1.0 - (t - loT) / math.max(hiT - loT, 1e-6));
      final score = 0.30 * jump + 0.28 * sustained + 0.12 * dbS + 0.30 * early;
      final phrase = i % 8 == 0 ? 0.08 : (i % 4 == 0 ? 0.04 : 0.0);
      cands.add(<String, dynamic>{
        'index': i,
        'time_s': t,
        'score': score + phrase,
        'score_base': score,
        'phrase_bonus': phrase,
        'jump': jump,
        'sustained': sustained,
        'downbeat_strength': dbS,
        'earliness': early,
        'relaxed_tier': relaxed,
      });
    }
    if (cands.isNotEmpty) {
      if (relaxed) {
        warnings.add('entry_relaxed_to:${hiFrac.toStringAsFixed(2)}x_dur');
      }
      _sortCandidatesDesc(cands);
      return cands;
    }
  }
  warnings.add('entry_no_candidate');
  return <Map<String, dynamic>>[];
}

Map<String, dynamic>? selectEntry(
  Map<String, dynamic> b,
  Map<String, dynamic> params,
  List<String> warnings,
) {
  final cands = entryCandidates(b, params, warnings);
  return cands.isEmpty ? null : cands.first;
}

double entryProtection(
  Map<String, dynamic> b,
  double entryS,
  Map<String, dynamic> params,
  List<String> warnings,
) {
  final grid = _doubleList(b['downbeats_s']);
  final barRms = _arr(b, 'bar_rms');
  if (grid.isEmpty || barRms.length < 4) return entryS;
  final med = medianOf(barRms) + 1e-9;
  final beat = _beat(b);
  final bar = 4.0 * beat;
  var entry = entryS;
  var j = _argminAbs(grid, entry);
  // 弱 intro：entry 前中位 RMS < 0.15*median 且长度 < 4 小节 → entry 前移到 0
  final pre = j > 0
      ? Float64List.fromList(barRms.sublist(0, j))
      : Float64List(0);
  if (pre.isNotEmpty && medianOf(pre) < 0.15 * med && grid[j] < 4.0 * bar) {
    warnings.add('entry_protection:weak_intro->entry0');
    entry = 0.0;
    j = 0;
  }
  // 假入口：entry 后 1 小节 RMS 骤降 > 6 dB → 后移 1 小节
  if (j + 2 < barRms.length) {
    final r1 = _at(barRms, j) + 1e-9;
    final r2 = _at(barRms, j + 1) + 1e-9;
    if (20.0 * (math.log(r2 / r1) / math.ln10) < -6.0) {
      warnings.add('entry_protection:fake_entry_shift+1bar');
      entry = j + 1 < grid.length ? grid[j + 1] : entry + bar;
    }
  }
  return entry;
}

// --------------------------------------------------------------------------- #
// overlap 夹取
// --------------------------------------------------------------------------- #
/// overlap 夹取链 + 整小节取整 + 4–16 s 上下限。
Map<String, dynamic> clampOverlap(
  int barsTarget,
  Map<String, dynamic> a,
  Map<String, dynamic> b,
  double exitS,
  double entryS,
  double ratioA, {
  double maxOverlapS = 16.0,
}) {
  final durA = _dur(a);
  final durB = _dur(b);
  final beatB = _beat(b);
  final barB = 4.0 * beatB;
  var bars = math.max(1, barsTarget);
  final dur0 = bars * barB;
  final hardCap = math.max(1.0, math.min(16.0, maxOverlapS));
  final limits = <String, double>{
    '16s': 16.0,
    'max_overlap_s': hardCap,
    '0.25min_dur': 0.25 * math.min(durA, durB),
    'durA_exit': (durA - 0.3 - exitS) / math.max(ratioA, 1e-6),
    'durB_entry': durB - entryS - 4.0 * beatB,
  };
  var cap = dur0;
  var minLimits = double.infinity;
  for (final v in limits.values) {
    if (v < cap) cap = v;
    if (v < minLimits) minLimits = v;
  }
  bars = (cap / barB + 1e-9).floor();
  if (bars < 1) {
    return <String, dynamic>{
      'ok': false,
      'bars': 0,
      'duration_s': 0.0,
      'cap': cap,
      'limits': limits,
    };
  }
  // 下限 4 s：能涨就涨到 >= 4 s 的整小节
  if (bars * barB < 4.0) {
    final need = (4.0 / barB - 1e-9).ceil();
    if (need * barB <= minLimits) {
      bars = need;
    } else if (bars < 2) {
      return <String, dynamic>{
        'ok': false,
        'bars': bars,
        'duration_s': bars * barB,
        'cap': cap,
        'limits': limits,
      };
    }
  }
  var dur = bars * barB;
  if (dur > hardCap + 1e-9) {
    bars = math.max(1, (hardCap / barB + 1e-9).floor());
    dur = bars * barB;
  }
  return <String, dynamic>{
    'ok': bars >= 2,
    'bars': bars,
    'duration_s': roundN(dur, 6),
    'beat_period_s': roundN(beatB, 6),
    'beats': bars * 4,
    'cap': roundN(cap, 6),
    'limits': <String, dynamic>{
      for (final e in limits.entries) e.key: roundN(e.value, 6),
    },
    'bar_b': roundN(barB, 6),
  };
}

// --------------------------------------------------------------------------- #
// crossfade 窗口
// --------------------------------------------------------------------------- #
/// crossfade 模式的最短可用窗口：再短就又回到「硬切」听感了。
const double _minCrossfadeS = 1.5;

/// crossfade 的固定秒数：`crossfade_s`（默认 3 s）夹在 1.5–12 s。
double _crossfadeSeconds(Map<String, dynamic> p) {
  final raw = p.containsKey('crossfade_s') ? _f(p['crossfade_s'], 3.0) : 3.0;
  return clipNum(raw, _minCrossfadeS, 12.0);
}

/// crossfade 的 overlap：固定秒数、全频等功率，**不**按小节对齐。
///
/// 约束只有三条：`crossfade_s` 本身、A 出口后剩下的尾巴（按 ratio_a 换算）、
/// B 入口后的余量。取最小值后仍不到 [allowShort] 对应的下限就返回
/// `ok=false`，由调用方决定是缩到更短还是走 L4 兜底。
///
/// `bars` / `beats` 恒为 0：交叉淡化不落在小节网格上，`duration_s` 才是
/// 播放器真正用的值。
Map<String, dynamic> _crossfadeOverlap(
  double seconds,
  Map<String, dynamic> a,
  Map<String, dynamic> b,
  double exitS,
  double entryS,
  double ratioA, {
  bool allowShort = false,
}) {
  final durA = _dur(a);
  final durB = _dur(b);
  final beatA = _beat(a);
  final beatB = _beat(b);
  final limits = <String, double>{
    'crossfade_s': seconds,
    'durA_exit': (durA - 0.3 - exitS) / math.max(ratioA, 1e-6),
    'durB_entry': durB - entryS - 0.05,
  };
  var dur = seconds;
  for (final v in limits.values) {
    if (v < dur) dur = v;
  }
  final floorS = allowShort ? 0.05 : _minCrossfadeS;
  final ok = dur >= floorS;
  return <String, dynamic>{
    'ok': ok,
    // 交叉淡化不按小节对齐，这两个字段恒为 0（duration_s 才是真值）。
    'bars': 0,
    'beats': 0,
    'duration_s': roundN(ok ? dur : 0.0, 6),
    'beat_period_s': roundN(beatA, 6),
    'bar_b': roundN(4.0 * beatB, 6),
    'cap': roundN(math.max(dur, 0.0), 6),
    'limits': <String, dynamic>{
      for (final e in limits.entries) e.key: roundN(e.value, 6),
    },
  };
}

/// 吸附到不晚于 [target] 的最近 downbeat（网格为空时原样返回 [target]）。
///
/// 出口尾巴不够时用这个夹取：取最近的 downbeat 但**不允许超过**可用上限，
/// 否则吸附后可能再一次吃掉 A 的尾巴。
double _snapDownbeatNotAfter(
  Map<String, dynamic> a,
  Map<String, dynamic> p,
  double target,
) {
  final grid = _downbeats(a, p);
  var best = target;
  var found = false;
  for (final t in grid) {
    if (t <= target + 1e-9 && (!found || t > best)) {
      best = t;
      found = true;
    }
  }
  return found ? best : target;
}

// --------------------------------------------------------------------------- #
// 主入口
// --------------------------------------------------------------------------- #
// --------------------------------------------------------------------------- #
// 出口 / 入口联合打分
// --------------------------------------------------------------------------- #
class _CharProfile {
  final double lowRel;
  final double midRel;
  final double highRel;
  final double attack;
  final double level;
  final double? width;

  const _CharProfile(
    this.lowRel,
    this.midRel,
    this.highRel,
    this.attack,
    this.level,
    this.width,
  );
}

class _TrackView {
  final Map<String, dynamic> raw;
  final Float64List barRms;
  final Float64List barLow;
  final Float64List barMid;
  final Float64List barHigh;
  final Float64List barOn;
  final List<Float64List?> barChroma;
  final Float64List? barVocal;
  final Float64List? barVocalMax;
  final Float64List? beatVocal;
  final Float64List? barWidth;
  final Float64List? beatStrength;
  final Float64List? beatAccent;
  final List<double> sectionTimes;
  final List<double> sectionStrengths;
  final List<double> downbeats4;
  final int barPhase;
  final double beatPeriod;

  _TrackView._(
    this.raw,
    this.barRms,
    this.barLow,
    this.barMid,
    this.barHigh,
    this.barOn,
    this.barChroma,
    this.barVocal,
    this.barVocalMax,
    this.beatVocal,
    this.barWidth,
    this.beatStrength,
    this.beatAccent,
    this.sectionTimes,
    this.sectionStrengths,
    this.downbeats4,
    this.barPhase,
    this.beatPeriod,
  );

  factory _TrackView(Map<String, dynamic> raw) {
    final energy = _map(raw['energy']);
    final chroma = <Float64List?>[];
    final rawChroma = energy['bar_chroma'];
    if (rawChroma is List) {
      for (final row in rawChroma) {
        if (row is List && row.length >= 12) {
          final vec = Float64List(12);
          var n2 = 0.0;
          for (var c = 0; c < 12; c++) {
            final v = row[c] is num ? (row[c] as num).toDouble() : 0.0;
            vec[c] = v;
            n2 += v * v;
          }
          if (n2 > 1e-12) {
            final inv = 1.0 / math.sqrt(n2);
            for (var c = 0; c < 12; c++) {
              vec[c] *= inv;
            }
            chroma.add(vec);
          } else {
            chroma.add(null);
          }
        } else {
          chroma.add(null);
        }
      }
    }
    Float64List? optArr(String key) {
      final v = energy[key];
      if (v is! List || v.isEmpty) return null;
      final out = _doubleList(v);
      return out.isEmpty ? null : _f64Of(out);
    }

    final secT = <double>[];
    final secS = <double>[];
    final rawSections = raw['sections'];
    if (rawSections is List) {
      for (final sec in rawSections) {
        if (sec is Map) {
          final t = _f(sec['time_s'], double.nan);
          final st = _f(sec['strength'], 0.0);
          if (t.isFinite) {
            secT.add(t);
            secS.add(st);
          }
        }
      }
    }
    final beatStrength = () {
      final v = raw['downbeat_strength'];
      if (v is! List || v.isEmpty) return null;
      return _f64Of(_doubleList(v));
    }();
    final phaseRaw = raw['bar_phase'];
    final phase = phaseRaw is num ? phaseRaw.toInt() : -1;
    return _TrackView._(
      raw,
      _arr(raw, 'bar_rms'),
      _arr(raw, 'bar_low'),
      _arr(raw, 'bar_mid'),
      _arr(raw, 'bar_high'),
      _arr(raw, 'bar_on'),
      chroma,
      optArr('bar_vocal'),
      optArr('bar_vocal_max'),
      optArr('beat_vocal'),
      optArr('bar_width'),
      beatStrength,
      optArr('beat_accent'),
      secT,
      secS,
      _doubleList(raw['downbeats_s']),
      phase,
      _beat(raw),
    );
  }

  int get nBars => barRms.length;
  double get barPeriod => 4.0 * beatPeriod;

  bool get hasVocal =>
      (barVocalMax != null && barVocalMax!.isNotEmpty) ||
      (barVocal != null && barVocal!.isNotEmpty);

  int barIndexAt(double t) {
    if (nBars <= 0) return 0;
    final start = downbeats4.isNotEmpty ? downbeats4.first : 0.0;
    final idx = ((t - start) / math.max(barPeriod, 1e-6) + 1e-6).floor();
    return idx.clamp(0, nBars - 1);
  }

  double vocalAtBar(int idx) {
    if (btn(idx) < 0) return 0.0;
    if (barVocalMax != null && barVocalMax!.isNotEmpty) {
      return _at(barVocalMax!, idx);
    }
    if (barVocal != null && barVocal!.isNotEmpty) {
      return _at(barVocal!, idx);
    }
    return 0.0;
  }

  /// 从 [startTime] 起的共享第 [beatIdx] 拍对应的展平拍索引（每小节 4 拍）；
  /// 越界时返回 -1。
  int _flatBeatIndex(double startTime, int beatIdx) {
    final barIdx = barIndexAt(startTime) + beatIdx ~/ 4;
    if (barIdx < 0 || barIdx >= nBars) return -1;
    return barIdx * 4 + (beatIdx % 4);
  }

  /// [startTime] 之后第 [beatIdx] 拍的逐拍人声概率；缺少逐拍数据时退回
  /// 小节级人声分数。
  double vocalAtBeat(double startTime, int beatIdx) {
    final flat = _flatBeatIndex(startTime, beatIdx);
    if (flat >= 0 && beatVocal != null && flat < beatVocal!.length) {
      return _at(beatVocal!, flat);
    }
    final barIdx = barIndexAt(startTime) + beatIdx ~/ 4;
    return vocalAtBar(barIdx);
  }

  /// [startTime] 之后第 [beatIdx] 拍的重音强度。优先使用对齐后的
  /// `energy.beat_accent`，否则由 `downbeat_strength`（结合小节相位）或
  /// `bar_on` 推导。
  double accentAtBeat(double startTime, int beatIdx) {
    final flat = _flatBeatIndex(startTime, beatIdx);
    if (flat >= 0 && beatAccent != null && flat < beatAccent!.length) {
      return _at(beatAccent!, flat);
    }
    if (beatStrength != null && beatStrength!.isNotEmpty) {
      final barIdx = barIndexAt(startTime) + beatIdx ~/ 4;
      final phase = barPhase >= 0 ? barPhase : 0;
      final idx = phase + barIdx * 4 + (beatIdx % 4);
      if (idx >= 0 && idx < beatStrength!.length) {
        return _at(beatStrength!, idx);
      }
    }
    final barIdx = barIndexAt(startTime) + beatIdx ~/ 4;
    return _at(barOn, barIdx);
  }

  int btn(int idx) => (idx >= 0 && idx < nBars) ? idx : -1;

  double sectionAt(double t) {
    if (sectionTimes.isEmpty) return 0.0;
    final tol = math.min(0.75 * barPeriod, 2.0);
    var best = 0.0;
    for (var i = 0; i < sectionTimes.length; i++) {
      if ((sectionTimes[i] - t).abs() <= tol + 1e-6) {
        final s = sectionStrengths[i].clamp(0.0, 1.0).toDouble();
        if (s > best) best = s;
      }
    }
    return best;
  }

  Float64List? accentWindow(double startTime, int countBars) {
    final bs = beatStrength;
    if (bs == null || barPhase < 0 || countBars <= 0) return null;
    final b0 = barIndexAt(startTime);
    final start = barPhase + 4 * b0;
    final len = 4 * countBars;
    if (start < 0 || start + len > bs.length) return null;
    return Float64List.sublistView(bs, start, start + len);
  }

  Float64List? chromaAt(int idx) {
    if (idx < 0 || idx >= barChroma.length) return null;
    return barChroma[idx];
  }
}

_CharProfile? _characterWindow(
  _TrackView v,
  double startTime,
  int count, {
  bool endingAt = false,
}) {
  if (v.nBars < 2) return null;
  final barDur = v.barPeriod;
  final rawStart = endingAt ? startTime - count * barDur : startTime;
  final i0 = v.barIndexAt(rawStart);
  final idxs = <int>[];
  for (var k = 0; k < count; k++) {
    final idx = i0 + k;
    if (idx >= 0 && idx < v.nBars) idxs.add(idx);
  }
  if (idxs.isEmpty) return null;
  double med(Float64List x) {
    final vals = Float64List.fromList([for (final i in idxs) _at(x, i)]);
    return medianOf(vals);
  }

  final rms = med(v.barRms);
  if (rms <= 1e-7) return null;
  final low = med(v.barLow);
  final mid = med(v.barMid);
  final high = med(v.barHigh);
  final on = med(v.barOn);
  final ref = percentileOf(v.barRms, 80.0) + 1e-9;
  final onP95 = percentileOf(v.barOn, 95.0) + 1e-9;
  double db(double x) => 20.0 * math.log(math.max(x, 1e-7)) / math.ln10;
  final lowRel = clipNum(db(low / rms), -30.0, 12.0);
  final midRel = clipNum(db(mid / rms), -30.0, 12.0);
  final highRel = clipNum(db(high / rms), -30.0, 12.0);
  final attack = clipNum(on / onP95, 0.0, 2.5);
  final level = clipNum(db(rms / ref), -20.0, 12.0);
  double? width;
  if (v.barWidth != null && v.barWidth!.isNotEmpty) {
    width = med(v.barWidth!);
  }
  return _CharProfile(lowRel, midRel, highRel, attack, level, width);
}

double _centeredCosine(Float64List a, Float64List b) {
  var ma = 0.0, mb = 0.0;
  for (var i = 0; i < 12; i++) {
    ma += a[i];
    mb += b[i];
  }
  ma /= 12.0;
  mb /= 12.0;
  var dot = 0.0, da = 0.0, db = 0.0, na = 0.0, nb = 0.0;
  for (var i = 0; i < 12; i++) {
    final x = a[i] - ma;
    final y = b[i] - mb;
    dot += x * y;
    da += x * x;
    db += y * y;
    na += a[i] * a[i];
    nb += b[i] * b[i];
  }
  // 平坦的打击乐能量没有音高证据：不做无意义的相似 / 冲突判断。
  if (da <= 0.18 * 0.18 * na || db <= 0.18 * 0.18 * nb) return 0.0;
  if (da <= 1e-12 || db <= 1e-12) return 0.0;
  return dot / math.sqrt(da * db);
}

Map<String, double> _jointScore(
  _TrackView va,
  _TrackView vb,
  double exitT,
  double entryT,
  double ovDur, {
  double aScale = 1.0,
}) {
  var delta = 0.0;
  var harmony = 0.0;
  var clash = 0.0;
  var phraseA = 0.0;
  var phraseB = 0.0;
  var toneGap = 0.0;
  var energyGap = 0.0;
  var attackGap = 0.0;
  var groove = 0.5;
  var vocalOverlap = 0.0;
  var vocalPeak = 0.0;
  var midPhraseA = 0.0;
  var midPhraseB = 0.0;
  final barA = math.max(va.barPeriod, 1e-6);
  final barB = math.max(vb.barPeriod, 1e-6);
  // A 被拉伸到 B 的速度时，其源时间线以共享输出时钟的 `aScale` 倍推进。
  final aOvDur = ovDur * aScale;
  final ovBarsA = math.max(1, (aOvDur / barA).round());
  final ovBarsB = math.max(1, (ovDur / barB).round());

  // 1) 对齐后的重叠小节局部和声一致性。
  if (va.barChroma.isNotEmpty && vb.barChroma.isNotEmpty) {
    final ai = va.barIndexAt(exitT);
    final bi = vb.barIndexAt(entryT);
    final nCmp = math.min(4, math.min(ovBarsA, ovBarsB));
    final sumA = Float64List(12);
    final sumB = Float64List(12);
    var used = 0;
    var compared = 0;
    var clashCount = 0;
    for (var k = 0; k < nCmp; k++) {
      final ra = va.chromaAt(ai + k);
      final rb = vb.chromaAt(bi + k);
      if (ra == null || rb == null) continue;
      for (var c = 0; c < 12; c++) {
        sumA[c] += ra[c];
        sumB[c] += rb[c];
      }
      used++;
      // 单音主导且相差半音 / 三全音 / 大七度时记为冲突。
      var maxA = 0.0, secondA = 0.0, argA = 0;
      var maxB = 0.0, secondB = 0.0, argB = 0;
      for (var c = 0; c < 12; c++) {
        if (ra[c] > maxA) {
          secondA = maxA;
          maxA = ra[c];
          argA = c;
        } else if (ra[c] > secondA) {
          secondA = ra[c];
        }
        if (rb[c] > maxB) {
          secondB = maxB;
          maxB = rb[c];
          argB = c;
        } else if (rb[c] > secondB) {
          secondB = rb[c];
        }
      }
      if (maxA >= 0.32 &&
          maxA >= 1.15 * secondA &&
          maxB >= 0.32 &&
          maxB >= 1.15 * secondB) {
        compared++;
        final interval = (argA - argB) % 12;
        if (interval == 1 || interval == 6 || interval == 11) clashCount++;
      }
    }
    if (used > 0) {
      harmony = _centeredCosine(sumA, sumB);
      clash = compared > 0 ? clashCount / compared : 0.0;
      delta += 0.42 * harmony - 0.28 * clash;
    }
  }

  // 2) 两端乐句 / 段边界加分。
  phraseA = va.sectionAt(exitT);
  phraseB = vb.sectionAt(entryT);
  delta += 0.30 * phraseA + 0.30 * phraseB;

  // 3) 交接前后的编排连续性：比较重叠结束后 A 最后两小节与 B 最先两小节。
  final ca = _characterWindow(va, exitT + aOvDur, 2, endingAt: true);
  final cb = _characterWindow(vb, entryT + ovDur, 2);
  if (ca != null && cb != null) {
    toneGap =
        ((ca.lowRel - cb.lowRel).abs() +
            (ca.midRel - cb.midRel).abs() +
            (ca.highRel - cb.highRel).abs()) /
        3.0;
    energyGap = (ca.level - cb.level).abs();
    attackGap = (ca.attack - cb.attack).abs();
    final widthGap = (ca.width != null && cb.width != null)
        ? (ca.width! - cb.width!).abs()
        : 0.0;
    final toneN = _clip01(toneGap / 12.0);
    final energyN = _clip01(energyGap / 12.0);
    final attackN = _clip01(attackGap / 1.2);
    final widthN = _clip01(widthGap / 0.35);
    delta -= 0.24 * toneN + 0.20 * energyN + 0.12 * attackN + 0.08 * widthN;
  }

  // 4) 重叠段重音 / groove 相似度。
  final ga = va.accentWindow(exitT, math.min(ovBarsA, 4));
  final gb = vb.accentWindow(entryT, math.min(ovBarsB, 4));
  if (ga != null && gb != null && ga.isNotEmpty && gb.isNotEmpty) {
    final n = math.min(ga.length, gb.length);
    var dot = 0.0, na = 0.0, nb = 0.0;
    for (var i = 0; i < n; i++) {
      dot += ga[i] * gb[i];
      na += ga[i] * ga[i];
      nb += gb[i] * gb[i];
    }
    if (na > 1e-12 && nb > 1e-12) {
      groove = dot / math.sqrt(na * nb);
      delta += 0.14 * (groove - 0.5);
    }
  }

  // 5) 前景 / 人声重叠保护。
  if (va.hasVocal && vb.hasVocal) {
    final samples = math.max(1, math.min(8, (ovDur / barB).round()));
    var ovSum = 0.0, peak = 0.0, covA = 0.0, covB = 0.0;
    for (var j = 0; j < samples; j++) {
      final u = (j + 0.5) / samples;
      final aBar = va.barIndexAt(exitT + u * aOvDur);
      final bBar = vb.barIndexAt(entryT + u * ovDur);
      final vA = va.vocalAtBar(aBar);
      final vB = vb.vocalAtBar(bBar);
      ovSum += vA * vB;
      final mn = vA < vB ? vA : vB;
      if (mn > peak) peak = mn;
      covA += vA;
      covB += vB;
    }
    vocalOverlap = ovSum / samples;
    vocalPeak = peak;
    final presence = (covA / samples) * (covB / samples);
    final aEnd = va.barIndexAt(exitT + aOvDur - 1e-3);
    if (aEnd + 1 < va.nBars &&
        va.vocalAtBar(aEnd) > 0.55 &&
        va.vocalAtBar(aEnd + 1) > 0.50) {
      midPhraseA = 1.0;
    }
    final bStart = vb.barIndexAt(entryT);
    if (bStart > 0 &&
        vb.vocalAtBar(bStart - 1) > 0.55 &&
        vb.vocalAtBar(bStart) > 0.50) {
      midPhraseB = 1.0;
    }
    delta -=
        1.15 * vocalOverlap +
        0.35 * vocalPeak +
        0.18 * presence +
        0.15 * midPhraseA +
        0.20 * midPhraseB;
  }
  return <String, double>{
    'delta': delta,
    'harmony': harmony,
    'clash': clash,
    'phrase_a': phraseA,
    'phrase_b': phraseB,
    'tone_gap': toneGap,
    'energy_gap': energyGap,
    'attack_gap': attackGap,
    'groove': groove,
    'vocal_overlap': vocalOverlap,
    'vocal_peak': vocalPeak,
    'mid_phrase_a': midPhraseA,
    'mid_phrase_b': midPhraseB,
  };
}

double _maxOverlapS(Map<String, dynamic> p) =>
    math.max(1.0, _f(p['max_overlap_s'], 16.0));

/// 计算共享 tempo curve 的逐拍灵活性。
///
/// 唱句与共同重音处权重更低，变速更多落在空隙里。
List<double> _tempoFlexibility(
  _TrackView va,
  _TrackView vb,
  double exitT,
  double entryT,
  int beats,
) {
  final out = List<double>.filled(beats, 1.0);
  for (var k = 0; k < beats; k++) {
    final vaBeat = va.vocalAtBeat(exitT, k);
    final vbBeat = vb.vocalAtBeat(entryT, k);
    var voice = vaBeat > vbBeat ? vaBeat : vbBeat;
    voice = clipNum(voice, 0.0, 1.0).toDouble();
    final accA = clipNum(va.accentAtBeat(exitT, k), 0.0, 1.0).toDouble();
    final accB = clipNum(vb.accentAtBeat(entryT, k), 0.0, 1.0).toDouble();
    final hits = accA < accB ? accA : accB;
    out[k] = clipNum(1.0 - 0.65 * voice - 0.25 * hits, 0.10, 1.0).toDouble();
  }
  return out;
}

/// 为 beatmatch 重叠段构建共享 tempo curve，返回曲线与（可能缩短的）小节数，
/// 保证最后一拍仍落在 overlap 时长上限内。
({TempoCurve curve, int bars}) _sharedTempoCurve({
  required _TrackView va,
  required _TrackView vb,
  required double exitT,
  required double entryT,
  required double aPeriod,
  required double bPeriod,
  required int bars,
  required double maxOverlapS,
}) {
  var barsOut = bars;
  while (barsOut >= 1) {
    final beats = barsOut * 4;
    final flex = _tempoFlexibility(va, vb, exitT, entryT, beats);
    final curve = TempoCurve.propose(
      aPeriodSeconds: aPeriod,
      bPeriodSeconds: bPeriod,
      beats: beats,
      flexibility: flex,
    );
    if (curve.durationSeconds <= maxOverlapS + 1e-6 || barsOut == 1) {
      return (curve: curve, bars: barsOut);
    }
    barsOut--;
  }
  final beats = 4;
  return (
    curve: TempoCurve.propose(
      aPeriodSeconds: aPeriod,
      bPeriodSeconds: bPeriod,
      beats: beats,
      flexibility: _tempoFlexibility(va, vb, exitT, entryT, beats),
    ),
    bars: 1,
  );
}

bool _jointAutoEligible(
  Map<String, dynamic> p,
  String? modeOverride,
  int? barsOverride,
  int exitShift,
  int entryShift,
) {
  if (modeOverride != null &&
      modeOverride.isNotEmpty &&
      modeOverride != 'auto') {
    return false;
  }
  if (barsOverride != null) return false;
  if (p['exit_s'] != null || p['entry_s'] != null) return false;
  if (exitShift != 0 || entryShift != 0) return false;
  if (_truthy(p['bars'])) return false;
  final pm = p['mode'];
  if (_truthy(pm) && '$pm' != 'auto') return false;
  return true;
}

Map<String, dynamic>? _jointSelect({
  required Map<String, dynamic> a,
  required Map<String, dynamic> b,
  required Map<String, dynamic> p,
  required String mode,
  required double durA,
  required double durB,
  required double ratioA,
  required double crossfadeS,
  required int baseBars,
  required List<String> warnings,
}) {
  final isCrossfade = mode == 'crossfade';
  final maxOverlapS = _maxOverlapS(p);
  final beatB = _beat(b);
  final barB = 4.0 * beatB;
  final maxBarsCap = math.max(
    1,
    (maxOverlapS / math.max(barB, 1e-6) + 1e-9).floor(),
  );
  final targetBars = math.max(1, math.min(baseBars, maxBarsCap));
  final exitRatio = isCrossfade ? 1.0 : ratioA;
  final aScale = mode == 'beatmatch_blend' ? ratioA : 1.0;

  final entries = entryCandidates(b, p, warnings);
  if (entries.isEmpty) return null;
  final va = _TrackView(a);
  final vb = _TrackView(b);

  final protectedEntry = <int, ({double time, List<String> extraWarns})>{};
  ({double time, List<String> extraWarns}) protect(int idx) {
    final cached = protectedEntry[idx];
    if (cached != null) return cached;
    final en = entries[idx];
    final temp = <String>[];
    final t = entryProtection(b, _f(en['time_s']), p, temp);
    final res = (time: t, extraWarns: temp);
    protectedEntry[idx] = res;
    return res;
  }

  final exitSide = <int>[if (isCrossfade) 0 else targetBars];
  if (!isCrossfade) {
    for (var bars = targetBars - 1; bars >= 1; bars--) {
      exitSide.add(bars);
    }
  }

  for (final barsT in exitSide) {
    // 各长度档位沿用该小节数对应的出口窗口估计，严格 / 放宽两档的窗口
    // 语义保持不变，同时所有出口 / 入口组合都参与联合打分。
    double estS;
    if (isCrossfade) {
      estS = crossfadeS;
    } else {
      final est = clampOverlap(
        barsT,
        a,
        b,
        0.55 * durA,
        0.02 * durB,
        ratioA,
        maxOverlapS: maxOverlapS,
      );
      estS = _truthy(est['duration_s'])
          ? _f(est['duration_s'])
          : barsT * 4.0 * beatB;
    }
    final tierWarnings = <String>[];
    final exits = exitCandidates(a, estS, exitRatio, p, tierWarnings);
    if (exits.isEmpty) continue;

    Map<String, dynamic>? bestCombo;
    double bestScore = double.negativeInfinity;

    for (var ei = 0; ei < exits.length; ei++) {
      final ex = exits[ei];
      final exitT = _f(ex['time_s']);
      for (var ni = 0; ni < entries.length; ni++) {
        final en = entries[ni];
        final prot = protect(ni);
        final entryT = prot.time;
        final baseScore = _f(ex['score']) + _f(en['score']);

        if (isCrossfade) {
          final ov = _crossfadeOverlap(
            crossfadeS,
            a,
            b,
            exitT,
            entryT,
            exitRatio,
          );
          if (ov['ok'] != true) continue;
          final ovDur = _f(ov['duration_s']);
          final js = _jointScore(va, vb, exitT, entryT, ovDur, aScale: aScale);
          final score = baseScore + js['delta']!;
          if (score > bestScore + 1e-12) {
            bestScore = score;
            bestCombo = <String, dynamic>{
              ..._candidatePair(ex, en, entryT, js, prot.extraWarns),
              'overlap': ov,
              'warnings': [...prot.extraWarns],
            };
          }
          continue;
        }

        final phraseA = va.sectionAt(exitT);
        final phraseB = vb.sectionAt(entryT);
        final canonical =
            barsT == targetBars || barsT == 2 || barsT == 4 || barsT == 8;
        final phraseOpening =
            canonical ||
            phraseA >= 0.45 ||
            phraseB >= 0.45 ||
            entryT <= 0.02 * durB;
        if (!phraseOpening) continue;
        final ov = clampOverlap(
          barsT,
          a,
          b,
          exitT,
          entryT,
          ratioA,
          maxOverlapS: maxOverlapS,
        );
        if (ov['ok'] != true) continue;
        final actualBars = _i(ov['bars']);
        final ovDur = _f(ov['duration_s']);
        if (ovDur <= 0) continue;
        final js = _jointScore(va, vb, exitT, entryT, ovDur, aScale: aScale);
        final lengthBonus =
            (barsT == targetBars ? 0.12 : (canonical ? 0.03 : 0.0)) +
            0.01 * math.min(actualBars / targetBars, 1.0);
        final score = baseScore + js['delta']! + lengthBonus;
        if (score > bestScore + 1e-12) {
          bestScore = score;
          final pair = _candidatePair(ex, en, entryT, js, prot.extraWarns);
          pair['overlap'] = ov;
          bestCombo = pair;
        }
      }
    }
    if (bestCombo != null) {
      warnings.addAll(tierWarnings);
      return bestCombo;
    }
  }
  return null;
}

Map<String, dynamic> _candidatePair(
  Map<String, dynamic> ex,
  Map<String, dynamic> en,
  double entryT,
  Map<String, double> js,
  List<String> extraWarns,
) {
  return <String, dynamic>{
    'exit_candidate': <String, dynamic>{
      ...ex,
      'joint_score': roundN(js['delta']!, 4),
      'joint_harmony': roundN(js['harmony']!, 4),
      'joint_clash': roundN(js['clash']!, 4),
      'joint_phrase_a': roundN(js['phrase_a']!, 4),
      'joint_tone_gap_db': roundN(js['tone_gap']!, 3),
      'joint_energy_gap_db': roundN(js['energy_gap']!, 3),
      'joint_groove': roundN(js['groove']!, 4),
      'joint_vocal_overlap': roundN(js['vocal_overlap']!, 4),
    },
    'entry_candidate': <String, dynamic>{
      ...en,
      'time_s': entryT,
      'joint_score': roundN(js['delta']!, 4),
      'joint_harmony': roundN(js['harmony']!, 4),
      'joint_clash': roundN(js['clash']!, 4),
      'joint_phrase_b': roundN(js['phrase_b']!, 4),
      'joint_energy_gap_db': roundN(js['energy_gap']!, 3),
      'joint_groove': roundN(js['groove']!, 4),
      'joint_vocal_overlap': roundN(js['vocal_overlap']!, 4),
      'joint_vocal_peak': roundN(js['vocal_peak']!, 4),
      'joint_mid_phrase_a': roundN(js['mid_phrase_a']!, 3),
      'joint_mid_phrase_b': roundN(js['mid_phrase_b']!, 3),
    },
    'warnings': extraWarns,
  };
}

Map<String, dynamic> buildPlan(
  Map<String, dynamic> a,
  Map<String, dynamic> b, {
  Map<String, dynamic>? params,
  String? modeOverride,
  int? barsOverride,
}) {
  final p = params ?? resolveParams();
  validateModeValue(modeOverride);
  validateModeValue(p['mode']);
  final warnings = <String>[];
  final reasons = <String>[];
  // 先记录 echo_out 的迁移提示，等最终 mode 定稿后只在落到 crossfade 时输出。
  final echoRemovedWarnings = <String>[];
  // crossfade 模式的固定秒数（mode 决策与 overlap 计算共用同一个值）。
  final crossfadeS = _crossfadeSeconds(p);

  final durA = _dur(a);
  final durB = _dur(b);
  final bpmA = _f(a['bpm'], 120.0);
  final bpmB = _f(b['bpm'], 120.0);
  final beatA = _beat(a);
  final beatB = _beat(b);
  // 速度比：优先用实测拍周期（BPM 量化会带来 ~2% 误差）；bpm_measured 仅用于报告
  final bpmAM = _bpmMeasured(a);
  final bpmBM = _bpmMeasured(b);
  final r = bpmAM / bpmBM;
  final dGen = (r - 1.0).abs();
  final rBenchmark = bpmA / bpmB;

  // ---------------- 速度兼容 / mode ----------------
  var mode = 'beatmatch_blend';
  var halfDouble = false;
  var rEff = r;
  var baseBars = 8;
  var aggressive = false;
  if (dGen <= 0.06) {
    reasons.add('|r-1|=${_f4(dGen)}<=0.06 → beatmatch, 8 bars');
  } else if (dGen <= 0.10) {
    mode = 'beatmatch_blend';
    baseBars = 4;
    aggressive = true;
    reasons.add(
      '0.06<|r-1|=${_f4(dGen)}<=0.10 → beatmatch(4 bars, aggressive)',
    );
  } else {
    var resolved = false;
    final halfDoubleEnabled = p.containsKey('half_double')
        ? _truthy(p['half_double'])
        : true;
    if (halfDoubleEnabled) {
      for (final cand in <MapEntry<double, String>>[
        MapEntry(bpmA / (2.0 * bpmB), 'half'),
        MapEntry(2.0 * bpmA / bpmB, 'double'),
      ]) {
        if ((cand.key - 1.0).abs() <= 0.10) {
          rEff = cand.key;
          halfDouble = true;
          resolved = true;
          reasons.add(
            '|r-1|=${_f4(dGen)}>0.10，半/倍拍候选 '
            '${cand.value} r2=${_f4(cand.key)} 可用',
          );
          break;
        }
      }
    }
    if (resolved) {
      mode = 'beatmatch_blend';
      baseBars = 4;
      aggressive = (rEff - 1.0).abs() > 0.06;
      reasons.add('半/倍拍匹配 → beatmatch(4 bars, half_double=True)');
    } else if (dGen <= 0.20) {
      mode = 'filter_swap';
      baseBars = 4;
      reasons.add('0.10<|r-1|=${_f4(dGen)}<=0.20 → filter_swap(4 bars)');
    } else {
      // 统一落到 crossfade：固定秒数的全频等功率交叉。
      mode = 'crossfade';
      baseBars = 1;
      reasons.add(
        '|r-1|=${_f4(dGen)}>0.20 → crossfade '
        '(echo_out removed: speed_diff>0.20)',
      );
      echoRemovedWarnings.add('echo_out_removed:speed_diff>0.20');
    }
  }

  final ratioA0 = 1.0 / rEff;
  // 拍周期/倍率自检：ratio_a * periodA / periodB 应该约等于 1
  final periodRatioErr = (ratioA0 * beatB / math.max(beatA, 1e-9) - 1.0).abs();
  if (periodRatioErr > 0.005) {
    warnings.add(
      'beat_period_mismatch:ratio_a*periodA/periodB-1=${_f4(periodRatioErr)}',
    );
  }

  // ---------------- 调性 ----------------
  final keyInfo = keyDistanceInfo(a, b);
  final kd = keyInfo['camelot_distance'] as int;
  reasons.add(
    'Camelot 距离 = $kd（${keyInfo['camelot_a']} → '
    '${keyInfo['camelot_b']}）',
  );
  final energyA = _map(a['energy']);
  final energyB = _map(b['energy']);
  final energyHigh =
      _f(energyA['rms_median'], 0.0) > 0.08 &&
      _f(energyB['rms_median'], 0.0) > 0.08;
  if (kd >= 5) {
    // crossfade（固定秒数等功率交叉）
    mode = 'crossfade';
    baseBars = 1;
    reasons.add('调性距离 $kd>=5 → crossfade (echo_out removed: camelot>=5)');
    echoRemovedWarnings.add('echo_out_removed:camelot>=5');
  } else if (kd == 4) {
    if (dGen < 0.02 && energyHigh) {
      mode = 'filter_swap';
      baseBars = 4;
      reasons.add('调性距离 4 但 |r-1|<0.02 且能量高 → filter_swap(4 bars)');
    } else {
      // crossfade（固定秒数等功率交叉）
      mode = 'crossfade';
      baseBars = 1;
      reasons.add('调性距离 4 → crossfade (echo_out removed: camelot=4)');
      echoRemovedWarnings.add('echo_out_removed:camelot=4');
    }
  } else if (kd == 2 || kd == 3) {
    baseBars = math.min(baseBars, 4);
    reasons.add('调性距离 $kd ∈ 2–3 → overlap 上限 4 小节');
  }

  // ---------------- 置信度惩戒 ----------------
  final beatConf = math.min(
    _f(a.containsKey('beat_conf') ? a['beat_conf'] : 1.0, 1.0),
    _f(b.containsKey('beat_conf') ? b['beat_conf'] : 1.0, 1.0),
  );
  if (beatConf < 0.6) {
    baseBars = math.min(baseBars, 4);
    aggressive = true;
    warnings.add('beat_conf=${_f2(beatConf)}<0.6 → 降级 L1(4 bars, aggressive)');
    reasons.add('beat_conf=${_f2(beatConf)}<0.6 → L1');
  }
  final uncertain =
      _truthy(a['bar_phase_uncertain']) || _truthy(b['bar_phase_uncertain']);
  if (uncertain) {
    baseBars = math.min(baseBars, 4);
    warnings.add('bar_phase_uncertain: downbeat 置信度低 → 退 2 拍网格 + overlap 4 小节');
    reasons.add('bar_phase_uncertain → overlap 上限 4 小节');
  }

  // 强制覆盖
  if (modeOverride != null &&
      modeOverride.isNotEmpty &&
      modeOverride != 'auto') {
    final mo = modeOverride;
    if (!allowedModes.contains(mo)) {
      throw ArgumentError('unknown mode $mo');
    }
    reasons.add('mode 被显式覆盖为 $mo');
    mode = mo;
  }
  if (barsOverride != null) {
    baseBars = barsOverride;
    reasons.add('bars 被显式覆盖为 $baseBars');
  } else if (_truthy(p['bars'])) {
    baseBars = _i(p['bars']);
    reasons.add('bars 由 preset/params 设为 $baseBars');
  }
  final pm = p['mode'];
  if (_truthy(pm) && '$pm' != 'auto') {
    // params 里显式给 mode（`auto` 视为自动，忽略）
    mode = '$pm';
    reasons.add('mode 由 preset/params 设为 $mode');
  }

  var stretchOn = '${p['stretch_source'] ?? 'a'}'.toLowerCase() == 'a';
  if (mode == 'filter_swap' || mode == 'crossfade') {
    stretchOn = false;
  }
  if (stretchOn && !halfDouble && (ratioA0 - 1.0).abs() <= 0.003) {
    stretchOn = false;
    reasons.add('|ratio_a-1|<=0.003 → 跳过变速');
  }

  // ---------------- exit / entry / overlap ----------------
  Map<String, dynamic>? exitSel;
  Map<String, dynamic>? entrySel;
  Map<String, dynamic>? ov;
  var ratioA = ratioA0;
  final barsTry = <int>[
    baseBars,
    if (8 < baseBars) 8,
    if (4 < baseBars) 4,
    if (2 < baseBars) 2,
  ];
  final exitShift = _i(
    _truthy(p['exit_shift_bars']) ? p['exit_shift_bars'] : 0,
  );
  final entryShift = _i(
    _truthy(p['entry_shift_bars']) ? p['entry_shift_bars'] : 0,
  );

  if (_jointAutoEligible(
    p,
    modeOverride,
    barsOverride,
    exitShift,
    entryShift,
  )) {
    final joint = _jointSelect(
      a: a,
      b: b,
      p: p,
      mode: mode,
      durA: durA,
      durB: durB,
      ratioA: ratioA,
      crossfadeS: crossfadeS,
      baseBars: baseBars,
      warnings: warnings,
    );
    if (joint != null) {
      exitSel = Map<String, dynamic>.from(joint['exit_candidate'] as Map);
      entrySel = Map<String, dynamic>.from(joint['entry_candidate'] as Map);
      final ovRaw = joint['overlap'] ?? joint['ov'];
      ov = ovRaw is Map ? Map<String, dynamic>.from(ovRaw) : null;
      final extra = joint['warnings'];
      if (extra is List) {
        for (final w in extra) {
          if (w is String) warnings.add(w);
        }
      }
    }
  } else {
    for (final barsT in barsTry) {
      // crossfade 的窗口是固定秒数，不参与「按小节缩短重试」；它也不变速，
      // 因此出口估计的 ratio 固定为 1.0。
      final isCrossfade = mode == 'crossfade';
      final exitRatio = isCrossfade ? 1.0 : ratioA;
      var estS = crossfadeS;
      if (!isCrossfade) {
        final est = clampOverlap(
          barsT,
          a,
          b,
          0.55 * durA,
          0.02 * durB,
          ratioA,
          maxOverlapS: _maxOverlapS(p),
        );
        estS = _truthy(est['duration_s'])
            ? _f(est['duration_s'])
            : barsT * 4.0 * beatB;
      }
      var ex = selectExit(a, estS, exitRatio, p, warnings);
      if (ex == null) continue;
      if (p['exit_s'] != null) {
        // 显式指定出口时间（吸附到最近的 cue 网格点）
        final tgt = _f(p['exit_s']);
        final grid = _downbeats(a, p);
        final j = _argminAbs(grid, tgt);
        ex = <String, dynamic>{
          ...ex,
          'index': j,
          'time_s': grid[j],
          'explicit': true,
        };
      }
      if (exitShift != 0) {
        final grid = _downbeats(a, p);
        final steps = exitShift * (_isHalfGrid(a, p) ? 2 : 1);
        final j = (_i(ex['index']) + steps).clamp(0, grid.length - 1);
        ex = <String, dynamic>{...ex, 'index': j, 'time_s': grid[j]};
      }
      var en = selectEntry(b, p, warnings);
      if (en == null) continue;
      if (p['entry_s'] != null) {
        final tgt = _f(p['entry_s']);
        final grid = _downbeats(b, p);
        final j = _argminAbs(grid, tgt);
        en = <String, dynamic>{
          ...en,
          'index': j,
          'time_s': grid[j],
          'explicit': true,
        };
      }
      if (entryShift != 0) {
        final grid = _downbeats(b, p);
        final steps = entryShift * (_isHalfGrid(b, p) ? 2 : 1);
        final j = (_i(en['index']) + steps).clamp(0, grid.length - 1);
        en = <String, dynamic>{...en, 'index': j, 'time_s': grid[j]};
      }
      final entryS = entryProtection(b, _f(en['time_s']), p, warnings);
      en = <String, dynamic>{...en, 'time_s': entryS};
      if (mode == 'crossfade') {
        // crossfade：固定秒数、全频等功率，不按小节对齐。
        ov = _crossfadeOverlap(
          crossfadeS,
          a,
          b,
          _f(ex['time_s']),
          entryS,
          exitRatio,
        );
      } else {
        ov = clampOverlap(
          barsT,
          a,
          b,
          _f(ex['time_s']),
          entryS,
          ratioA,
          maxOverlapS: _maxOverlapS(p),
        );
      }
      if (ov['ok'] == true) {
        exitSel = ex;
        entrySel = en;
        break;
      }
      reasons.add('bars=$barsT 夹取后无效（cap=${_pyRepr(ov['cap'])}）→ 缩短重试');
    }
  }

  if (exitSel == null || entrySel == null || ov == null || ov['ok'] != true) {
    // L0 → L1 → L2 → L4
    warnings.add('fallback_reason:no_valid_exit_entry_L4');
    warnings.add('echo_out_removed:fallback_L3');
    reasons.add('找不到合法 exit/entry → L4 crossfade');
    mode = 'crossfade';
    final gridA = _downbeats(a, p);
    final exT = math.max(0.6 * durA, math.min(durA - 0.5, 0.75 * durA));
    final j = gridA.isNotEmpty ? _argminAbs(gridA, exT) : 0;
    final gridB = _downbeats(b, p);
    final k = gridB.isNotEmpty ? _argminAbs(gridB, 0.05 * durB) : 0;
    exitSel = <String, dynamic>{
      'index': j,
      'time_s': gridA.isNotEmpty ? gridA[j] : exT,
      'score': 0.0,
      'score_base': 0.0,
      'phrase_bonus': 0.0,
      'energy_rel': 0.0,
      'low_rel': 0.0,
      'post_trend': 0.0,
      'lateness': 0.0,
      'downbeat_strength': 0.0,
    };
    entrySel = <String, dynamic>{
      'index': k,
      'time_s': gridB.isNotEmpty ? gridB[k] : 0.0,
      'score': 0.0,
      'score_base': 0.0,
      'phrase_bonus': 0.0,
      'jump': 0.0,
      'sustained': 0.0,
      'downbeat_strength': 0.0,
      'earliness': 0.0,
    };
    // L4 也要给一段可听的交叉淡化：先按 crossfade_s 算，尾巴实在不够时
    // 接受更短的窗口（min 0.05 s），不回退到 0 长度的硬切。
    ov = _crossfadeOverlap(
      crossfadeS,
      a,
      b,
      _f(exitSel['time_s']),
      _f(entrySel['time_s']),
      1.0,
      allowShort: true,
    );
    if (ov['ok'] != true) {
      // 极端短曲（连 0.05 s 余量都没有）：仍给一个正窗口——播放器会把
      // playerOverlapSeconds 夹到 1.5 s，片段解码失败时回退固定 crossfade；
      // 总之不要输出 0 长度（那等于又回到硬切）。
      ov = <String, dynamic>{
        ...ov,
        'ok': true,
        'duration_s': 0.05,
        'cap': 0.05,
      };
    }
  }

  var exitS = _f(exitSel['time_s']);
  var entryS = _f(entrySel['time_s']);
  var overlapS = _f(ov['duration_s']);
  if (mode == 'filter_swap' || mode == 'crossfade') {
    ratioA = 1.0;
    stretchOn = false;
  }
  if (!stretchOn) ratioA = 1.0;

  // 共享逐拍 tempo curve：从首拍 A 的原生拍周期过渡到末拍 B 的原生拍周期。
  // 仅 beatmatch_blend 且变速源为 A 时启用；filter_swap / crossfade 保持原速。
  final curveEligible =
      mode == 'beatmatch_blend' &&
      '${p['stretch_source'] ?? 'a'}'.toLowerCase() == 'a';
  TempoCurve? tempoCurve;
  final aPeriodEff = beatB * ratioA; // A 的有效拍周期（含半 / 倍拍）
  final curveCap = math.min(16.0, _maxOverlapS(p));
  if (curveEligible && _i(ov['bars']) > 0) {
    final va = _TrackView(a);
    final vb = _TrackView(b);
    final originalBars = _i(ov['bars']);
    final built = _sharedTempoCurve(
      va: va,
      vb: vb,
      exitT: exitS,
      entryT: entryS,
      aPeriod: aPeriodEff,
      bPeriod: beatB,
      bars: originalBars,
      maxOverlapS: curveCap,
    );
    tempoCurve = built.curve;
    if (built.bars != originalBars) {
      ov = <String, dynamic>{
        ...ov,
        'bars': built.bars,
        'beats': built.bars * 4,
        'duration_s': roundN(tempoCurve.durationSeconds, 6),
      };
      warnings.add('tempo_curve_trimmed:bars=${built.bars}');
    }
    overlapS = tempoCurve.durationSeconds;
  }
  final originalAS = tempoCurve?.aSourceSeconds ?? overlapS * ratioA;

  // 出口约束复核（A 尾段原速时长必须够）。crossfade 的尾巴就是交叉淡化
  // 窗口本身，所以所有模式都要过这一关。
  if (exitS + originalAS > durA - 0.3 + 1e-6) {
    warnings.add('exit_tail_too_short:clamped');
    final target = math.max(0.0, durA - 0.3 - originalAS);
    exitS = _snapDownbeatNotAfter(a, p, target);
    if (tempoCurve != null) {
      // 出口移到了更早的小节，重新计算其唱句 / 重音权重。
      final built = _sharedTempoCurve(
        va: _TrackView(a),
        vb: _TrackView(b),
        exitT: exitS,
        entryT: entryS,
        aPeriod: aPeriodEff,
        bPeriod: beatB,
        bars: _i(ov['bars']),
        maxOverlapS: curveCap,
      );
      tempoCurve = built.curve;
      overlapS = tempoCurve.durationSeconds;
      ov['bars'] = built.bars;
      ov['beats'] = built.bars * 4;
      ov['duration_s'] = roundN(overlapS, 6);
    }
  }

  // 只有最终确实落到 crossfade 时才输出 echo_out 迁移提示。
  if (mode == 'crossfade') warnings.addAll(echoRemovedWarnings);

  final fallbackLevel = switch (mode) {
    'beatmatch_blend' => aggressive ? 'L1' : 'L0',
    'filter_swap' => 'L2',
    'crossfade' => 'L4',
    _ => throw ArgumentError('unknown mode $mode'),
  };

  final curveType = switch (mode) {
    'beatmatch_blend' => 'eq_bass_swap',
    'filter_swap' => 'filter_sweep',
    'crossfade' => 'crossfade',
    _ => throw ArgumentError('unknown mode $mode'),
  };
  // 调性距离 ≥ 2 时一律缩短 overlap
  final String keyAction;
  if (kd >= 2) {
    keyAction = 'shorten_overlap';
  } else {
    keyAction = 'none';
  }

  final plan = <String, dynamic>{
    'version': '2.0',
    'preset': p['preset'] ?? 'default',
    'a': <String, dynamic>{
      'path': a['path'],
      'bpm': bpmA,
      'duration_s': durA,
      'exit_s': roundN(exitS, 4),
      'downbeat_s': roundN(exitS, 4),
      'bar_index': _i(exitSel['index']),
      'beat_period_s': roundN(beatA, 6),
      'lufs': a['lufs'],
      'key': a['key'],
      'camelot': a['camelot'],
      'beat_conf': a['beat_conf'],
      'downbeat_conf': a['downbeat_conf'],
      'outro_start_s': _map(a['energy'])['outro_start_s'],
    },
    'b': <String, dynamic>{
      'path': b['path'],
      'bpm': bpmB,
      'duration_s': durB,
      'entry_s': roundN(entryS, 4),
      'downbeat_s': roundN(entryS, 4),
      'bar_index': _i(entrySel['index']),
      'beat_period_s': roundN(beatB, 6),
      'lufs': b['lufs'],
      'key': b['key'],
      'camelot': b['camelot'],
      'beat_conf': b['beat_conf'],
      'downbeat_conf': b['downbeat_conf'],
      'intro_end_s': _map(b['energy'])['intro_end_s'],
    },
    'mode': mode,
    'mode_reason': reasons,
    'tempo': <String, dynamic>{
      'bpm_a': bpmA,
      'bpm_b': bpmB,
      'bpm_a_measured': roundN(bpmAM, 4),
      'bpm_b_measured': roundN(bpmBM, 4),
      'period_a_s': roundN(beatA, 6),
      'period_b_s': roundN(beatB, 6),
      'r': roundN(r, 6),
      'r_benchmark': roundN(rBenchmark, 6),
      'ratio_a': roundN(1.0 / rEff, 6),
      'period_ratio_error': roundN(periodRatioErr, 5),
      'beat_conf_a': a['beat_conf'],
      'beat_conf_b': b['beat_conf'],
    },
    'fallback': <String, dynamic>{
      'level': fallbackLevel,
      'aggressive_stretch': aggressive,
      'warnings': warnings,
    },
    'stretch': <String, dynamic>{
      'source': stretchOn ? 'a' : 'none',
      'ratio': roundN(ratioA, 6),
      'half_double': halfDouble,
      'skip': !stretchOn,
      'curve': tempoCurve?.toJson(),
    },
    'overlap': <String, dynamic>{
      'bars': _i(ov['bars']),
      'beats': ov['beats'] == null ? 0 : _i(ov['beats']),
      'duration_s': roundN(overlapS, 6),
      'beat_period_s': roundN(
        _truthy(ov['beat_period_s']) ? _f(ov['beat_period_s']) : beatB,
        6,
      ),
      'original_a_s': roundN(originalAS, 6),
      'original_b_s': roundN(tempoCurve?.bSourceSeconds ?? overlapS, 6),
      'cap_limits': ov['limits'] ?? <String, dynamic>{},
      'cap': ov['cap'] ?? 0.0,
    },
    'key': <String, dynamic>{...keyInfo, 'action': keyAction},
    'curve': <String, dynamic>{
      'type': curveType,
      'low_hz': _f(p['low_hz']),
      'mid_hz': _f(p['mid_hz']),
      'mid_dip_db': _f(p['mid_dip_db']),
      'high_air_db': _f(p['high_air_db']),
      'curve_sharpness': _f(p['curve_sharpness']),
      'bass_swap': p['bass_swap'],
      'mid_window': p['mid_window'],
      'high_window': p['high_window'],
    },
    'exit_candidate': exitSel,
    'entry_candidate': entrySel,
    'align': <String, dynamic>{
      'coarse_lag_ms': null,
      'fine_lag_ms': null,
      'drift_ms': null,
      'drift_ok': null,
      'ratio_correction': 1.0,
      'entry_shift_ms': 0.0,
    },
    'params': p,
    'output': <String, dynamic>{
      'sample_rate': 48000,
      'channels': 2,
      'target_lufs': _f(p['target_lufs']),
      'true_peak_dbtp': _f(p['true_peak_dbtp']),
    },
    'warnings': warnings,
  };
  return plan;
}
