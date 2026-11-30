/// 配对规划（移植自 Python 参考实现 `engine/planner.py`）。
///
/// 输入两份 `Analysis`，输出 `Plan`：
///   * 速度兼容 → mode（beatmatch_blend / filter_swap / crossfade）
///   * 调性距离（Camelot 数字环形距离）→ overlap 上限
///   * 出口（A 的 downbeat）打分 + 假结尾否决
///   * 入口（B 的 downbeat）打分 + 弱 intro / 假入口保护
///   * overlap 夹取链 + 整小节取整
///   * Fallback 阶梯 L0–L4（L3 = echo_out 已废弃，直接 L4 crossfade）
///
/// **echo_out 已废弃**（听感差）。engine 里所有会自动选到 echo_out
/// 的分支在 Dart 侧一律落到 `crossfade`/`filter_swap` 等可听模式，并在
/// `mode_reason` 里写明、在 `fallback.warnings` 里追加
/// `echo_out_removed:<原因>`：
///   * `|r-1|>0.20`            → `echo_out_removed:speed_diff>0.20`
///   * Camelot 距离 >= 5       → `echo_out_removed:camelot>=5`
///   * Camelot 距离 == 4（非 filter_swap 情况）→ `echo_out_removed:camelot=4`
///   * fallback 阶梯 L3（echo_out 1 小节）→ `echo_out_removed:fallback_L3`
///
/// **hard_cut 已废弃**（硬切听感太差）。原来会落
/// `hard_cut` 的三类情形（`|r-1|>0.20`、Camelot 距离 >= 4、选不出合法
/// 出口/入口）现在一律落到 `crossfade`：
/// crossfade 语义：overlap = `crossfade_s`（默认 3 s，夹在 1.5–12 s，并且
/// 不越过 A 尾 / B 头的可用余量）、stretch none（ratio 1.0）、出口与入口仍走
/// 正常的打分选点（`selectExit` 的 overlap 估计取 `crossfade_s`），
/// fallback.level = `L4`，渲染侧做全频等功率交叉。
///
/// 除 echo / hard_cut 映射外，所有阈值、权重、夹取链、round 口径与 Python
/// 完全一致。
library;

import 'dart:math' as math;
import 'dart:typed_data';

import '../core/dsp_math.dart';
import 'presets.dart';

export 'presets.dart';

/// `engine/planner.py::ALIGN_HZ`（对齐带通范围，planner 自身不用，留给 render）。
const List<double> alignHz = <double>[30.0, 120.0];

// --------------------------------------------------------------------------- #
// 基础工具（Python 语义）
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

/// Python `repr(float)` 足够接近的版本（只用在失败重试的 reason 文本里）。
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

/// Python `list.sort(key=score, reverse=True)` 的稳定等价（同分时保持 index 升序）。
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
    // Python: .rstrip("AB")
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

Map<String, dynamic>? selectExit(
  Map<String, dynamic> a,
  double overlapS,
  double ratioA,
  Map<String, dynamic> params,
  List<String> warnings,
) {
  final dur = _dur(a);
  final gridFull = _downbeats(a, params);
  if (gridFull.length < 2) return null;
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
  final minExit = _f(params['min_exit_frac'], 0.85) * dur;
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
      if (eRel < minRmsRel) continue; // 切在近静音/淡出尾：接缝会塌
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
      });
    }
    if (cands.isNotEmpty) {
      if (relaxed) {
        warnings.add(
          'exit_relaxed_to:${(relaxFrac / dur).toStringAsFixed(2)}x_dur',
        );
      }
      _sortCandidatesDesc(cands);
      return cands.first;
    }
  }
  // 退化：把 exit 前移，用 dur - tail 对齐到最近 downbeat
  final tTarget = math.max(minExit, dur - 0.3 - tailNeed);
  final j = _argminAbs(grid, tTarget);
  warnings.add('exit_no_candidate:fallback_nearest_downbeat');
  return <String, dynamic>{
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
  };
}

double _at(Float64List x, int i) => (i >= 0 && i < x.length) ? x[i] : 0.0;

// --------------------------------------------------------------------------- #
// 入口
// --------------------------------------------------------------------------- #
Map<String, dynamic>? selectEntry(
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
  if (n < 3) return null;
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
  final maxFrac = _f(params['max_entry_frac'], 0.19);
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
      });
    }
    if (cands.isNotEmpty) {
      if (relaxed) {
        warnings.add('entry_relaxed_to:${hiFrac.toStringAsFixed(2)}x_dur');
      }
      _sortCandidatesDesc(cands);
      return cands.first;
    }
  }
  warnings.add('entry_no_candidate');
  return null;
}

/// 弱 intro 裁剪 + 假入口保护。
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
  double ratioA,
) {
  final durA = _dur(a);
  final durB = _dur(b);
  final beatB = _beat(b);
  final barB = 4.0 * beatB;
  var bars = math.max(1, barsTarget);
  final dur0 = bars * barB;
  final limits = <String, double>{
    '16s': 16.0,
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
  if (dur > 16.0) {
    bars = math.max(1, (16.0 / barB).floor());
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
// crossfade 窗口（替代已废弃的 hard_cut）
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
/// 否则吸附一次就可能又把 A 的尾巴吃掉（旧实现只取最近点，存在这个风险）。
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
  // echo_out 已废弃：先记下"本应走 echo_out"的警告，等最终 mode 定稿后只在
  // 真正落到 crossfade 时输出（预设强制 filter_swap 等情况下不该警告）。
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
      // engine 这里选 echo_out（1 小节）。echo 与硬切都已废弃 →
      // crossfade：固定秒数的全频等功率交叉，不做硬切。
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
    // engine: echo_out（1 小节）→ crossfade（固定秒数等功率交叉）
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
      // engine: echo_out（1 小节）→ crossfade（固定秒数等功率交叉）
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
    // params 里显式给 mode（auto 视为"自动"，engine 在这里会崩，故按语义忽略）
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

  for (final barsT in barsTry) {
    // crossfade 的窗口是固定秒数，不参与「按小节缩短重试」；它也不变速，
    // 所以出口估计的 ratio 固定为 1.0。其它模式照旧。
    final isCrossfade = mode == 'crossfade';
    final exitRatio = isCrossfade ? 1.0 : ratioA;
    var estS = crossfadeS;
    if (!isCrossfade) {
      final est = clampOverlap(barsT, a, b, 0.55 * durA, 0.02 * durB, ratioA);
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
      // crossfade：固定秒数、全频等功率，不按小节对齐（engine 的 echo_out
      // 分支与旧的硬切分支都已废弃）。
      ov = _crossfadeOverlap(
        crossfadeS,
        a,
        b,
        _f(ex['time_s']),
        entryS,
        exitRatio,
      );
    } else {
      ov = clampOverlap(barsT, a, b, _f(ex['time_s']), entryS, ratioA);
    }
    if (ov['ok'] == true) {
      exitSel = ex;
      entrySel = en;
      break;
    }
    reasons.add('bars=$barsT 夹取后无效（cap=${_pyRepr(ov['cap'])}）→ 缩短重试');
  }

  if (exitSel == null || entrySel == null || ov == null || ov['ok'] != true) {
    // L0→L1→L2→L4（engine 的 L3 = echo_out 已废弃）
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
  final overlapS = _f(ov['duration_s']);
  if (mode == 'filter_swap' || mode == 'crossfade') {
    ratioA = 1.0;
    stretchOn = false;
  }
  if (!stretchOn) ratioA = 1.0;
  final originalAS = overlapS * ratioA;

  // 出口约束复核（A 尾段原速时长必须够）。crossfade 的尾巴就是交叉淡化
  // 窗口本身，所以所有模式都要过这一关。
  if (exitS + originalAS > durA - 0.3 + 1e-6) {
    warnings.add('exit_tail_too_short:clamped');
    final target = math.max(0.0, durA - 0.3 - originalAS);
    exitS = _snapDownbeatNotAfter(a, p, target);
  }

  // echo_out 已废弃：只有最终确实落到 crossfade 时才提示
  // （预设强制 filter_swap 等情况下不要把"本应 echo"的警告塞进非 echo 计划）。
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
  // engine: kd>=4 且 mode==echo_out → "echo_out"；echo 已废弃 → 一律 shorten_overlap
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
