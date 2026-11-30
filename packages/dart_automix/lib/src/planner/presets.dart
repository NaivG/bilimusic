/// 参数与预设（移植自 Python 参考实现 `engine/presets.py`）。
///
/// 与 Python 原实现的差异：
///   * `echo_out` 模式被放弃（听感差），因此 DEFAULTS 里不再有 `echo` 参数块，
///     PRESETS 里不再有 `echo1`；任何地方出现 `echo_out` 都抛 [ArgumentError]。
///   * `hard_cut` 模式被放弃（硬切听感差）：原 `hard_cut`
///     的兜底语义改为 [crossfade]——固定 `crossfade_s`（默认 3 s）的全频等功率
///     交叉淡化；任何地方出现 `hard_cut` 都抛 [ArgumentError]。
///   * `mode` 合法值：`beatmatch_blend` / `filter_swap` / `crossfade` / `auto`。
///
/// 其余合并顺序、参数名、默认值、round 口径与 `engine/presets.py` 完全一致。
library;

import 'dart:convert';

/// echo 模式/preset 已废弃。所有入口用这条消息拒绝。
const String echoOutRemovedMessage =
    'echo_out has been removed (echo preset/mode abandoned, sounds bad); '
    'use crossfade instead';

/// 硬切听感太差，`hard_cut` 模式已被 `crossfade` 取代。
const String hardCutRemovedMessage =
    'hard_cut has been removed (abrupt cut sounds bad); use crossfade instead';

/// `mode` 的合法取值（`auto` = 交给自动规则）。
const List<String> allowedModes = <String>[
  'beatmatch_blend',
  'filter_swap',
  'crossfade',
  'auto',
];

// --------------------------------------------------------------------------- #
// 默认参数
// --------------------------------------------------------------------------- #
/// `engine/presets.py::DEFAULTS`（去掉 `echo` 块）。
///
/// 用函数返回字面量：每次调用都得到独立的嵌套 Map，天然是深拷贝。
Map<String, dynamic> defaultParams() => <String, dynamic>{
  // 结构
  'bars': null, // None = 由 planner 规则决定；否则强制小节数
  'mode': null, // None = 自动；可强制 beatmatch_blend / filter_swap / crossfade
  // crossfade 模式的固定交叉淡化秒数（不按小节对齐，夹在 1.5–12 s）
  'crossfade_s': 8.0,
  'exit_shift_bars': 0, // 出口在自动选点基础上前后挪几小节（正=更晚）
  'exit_s': null, // 显式覆盖出口时间（秒，None=自动）
  'entry_s': null, // 显式覆盖入口时间（秒）
  'entry_shift_bars': 0, // 入口偏移（正=更晚）
  'min_exit_frac': 0.90, // 出口默认不早于 A 的 90%
  'min_exit_rms_rel': 0.12, // 出口处 RMS 至少为全曲中位数的 12%
  'max_entry_frac': 0.19, // 入口默认不晚于 B 的 19%
  'stretch_source': 'a', // "a"（A 尾段变速）/ "none"
  'period_measure_window_s': 12.0,
  'half_double': true, // 允许半/倍拍速度匹配
  // 分频段 EQ
  'low_hz': 200.0,
  'mid_hz': 3000.0,
  'mid_dip_db': -4.0,
  'high_air_db': 1.5,
  'curve_sharpness': 1.0,

  // 各段交叉窗口（overlap 归一化时间 0..1）
  'bass_swap': <String, dynamic>{
    'a_out_start': 0.00,
    'a_out_end': 0.35,
    'b_in_start': 0.40,
    'b_in_end': 0.70,
  },
  'mid_window': <String, dynamic>{'a_out_start': 0.10, 'b_in_end': 0.90},
  'high_window': <String, dynamic>{
    'a_out_start': 0.00,
    'a_out_end': 0.45,
    'b_in_start': 0.05,
    'b_in_end': 0.60,
  },

  // filter_swap 扫频
  'filter_swap': <String, dynamic>{
    'a_hpf_start_hz': 80.0,
    'a_hpf_end_hz': 4500.0,
    'b_lpf_start_hz': 320.0,
    'b_lpf_end_hz': 18000.0,
    'sweep_end': 0.55,
  },

  // 输出
  'target_lufs': -14.0,
  'true_peak_dbtp': -1.0,
  'limiter_margin_db': 0.3,
  'limiter_lookahead_ms': 6.0,
  'limiter_release_ms': 120.0,
  'seam_fade_ms': 20.0,
};

/// `engine/presets.py::PRESETS`（去掉 `echo1`）。
///
/// 每次调用返回独立字面量，避免被调用方改坏。
Map<String, Map<String, dynamic>> presetDefs() =>
    <String, Map<String, dynamic>>{
      'default': <String, dynamic>{},
      'safe4': <String, dynamic>{
        'bars': 4,
        'low_hz': 200.0,
        'mid_hz': 3000.0,
        'mid_dip_db': -4.0,
        'high_air_db': 1.5,
        'curve_sharpness': 1.0,
        'stretch_source': 'a',
      },
      'long8': <String, dynamic>{
        'bars': 8,
        'low_hz': 200.0,
        'mid_hz': 3000.0,
        'mid_dip_db': -6.0,
        'high_air_db': 1.5,
        'curve_sharpness': 0.65,
        'stretch_source': 'a',
        'mid_window': <String, dynamic>{'a_out_start': 0.06, 'b_in_end': 0.94},
        'high_window': <String, dynamic>{
          'a_out_start': 0.00,
          'a_out_end': 0.55,
          'b_in_start': 0.02,
          'b_in_end': 0.70,
        },
      },
      'punchy2': <String, dynamic>{
        'bars': 2,
        'low_hz': 200.0,
        'mid_hz': 3000.0,
        'mid_dip_db': 0.0,
        'high_air_db': 2.0,
        'curve_sharpness': 1.8,
        'stretch_source': 'a',
        'bass_swap': <String, dynamic>{
          'a_out_start': 0.00,
          'a_out_end': 0.22,
          'b_in_start': 0.30,
          'b_in_end': 0.55,
        },
        'mid_window': <String, dynamic>{'a_out_start': 0.05, 'b_in_end': 0.82},
        'high_window': <String, dynamic>{
          'a_out_start': 0.00,
          'a_out_end': 0.30,
          'b_in_start': 0.02,
          'b_in_end': 0.40,
        },
      },
      'filter4': <String, dynamic>{
        'mode': 'filter_swap',
        'bars': 4,
        'stretch_source': 'none',
        'low_hz': 200.0,
        'mid_hz': 3000.0,
      },
      'late_entry': <String, dynamic>{
        'bars': 4,
        'entry_shift_bars': 8,
        'stretch_source': 'a',
      },
    };

// --------------------------------------------------------------------------- #
// 深拷贝 / 深合并
// --------------------------------------------------------------------------- #
Map<String, dynamic> _asStringMap(Map<dynamic, dynamic> m) {
  final out = <String, dynamic>{};
  for (final e in m.entries) {
    out['${e.key}'] = e.value;
  }
  return out;
}

Object? deepCopyAny(Object? v) {
  if (v is Map) {
    final out = <String, dynamic>{};
    for (final e in v.entries) {
      out['${e.key}'] = deepCopyAny(e.value);
    }
    return out;
  }
  if (v is List) {
    return <dynamic>[for (final x in v) deepCopyAny(x)];
  }
  return v;
}

/// `engine/presets.py::_deep_merge`：dict 递归合并，其它类型直接覆盖。
Map<String, dynamic> deepMerge(
  Map<String, dynamic> base,
  Map<String, dynamic> patch,
) {
  final out = Map<String, dynamic>.from(deepCopyAny(base) as Map);
  for (final e in patch.entries) {
    final cur = out[e.key];
    final v = e.value;
    if (v is Map && cur is Map) {
      out[e.key] = deepMerge(_asStringMap(cur), _asStringMap(v));
    } else {
      out[e.key] = deepCopyAny(v);
    }
  }
  return out;
}

// --------------------------------------------------------------------------- #
// mode 校验（echo_out / hard_cut 已废弃）
// --------------------------------------------------------------------------- #
/// 拒绝 `echo_out` / `hard_cut`；未知 mode 抛 [ArgumentError]。
/// `null` 表示"自动"。
void validateModeValue(Object? value) {
  if (value == null) return;
  final s = '$value';
  if (s == 'echo_out') {
    throw ArgumentError(echoOutRemovedMessage);
  }
  if (s == 'hard_cut') {
    throw ArgumentError(hardCutRemovedMessage);
  }
  if (!allowedModes.contains(s)) {
    throw ArgumentError(
      'unknown mode $s; '
      'allowed: ${allowedModes.join(', ')} '
      '(echo_out / hard_cut have been removed)',
    );
  }
}

void _validateModeDeep(Object? v) {
  if (v is Map) {
    for (final e in v.entries) {
      if ('${e.key}' == 'mode') validateModeValue(e.value);
      _validateModeDeep(e.value);
    }
  } else if (v is List) {
    for (final x in v) {
      _validateModeDeep(x);
    }
  }
}

// --------------------------------------------------------------------------- #
// resolve_params
// --------------------------------------------------------------------------- #
/// 合并 DEFAULTS → preset → `--params` JSON → 显式 CLI 覆盖
/// （`engine/presets.py::resolve_params`）。
///
/// [params] 可以是 JSON 字符串、`@file.json`，或已解析的 Map。
/// 结果里带 `preset` 键；`echo_out` / `hard_cut` 出现在任何 mode 位置都抛
/// [ArgumentError]。
Map<String, dynamic> resolveParams({
  String? preset,
  Object? params,
  Map<String, dynamic>? overrides,
}) {
  var out = defaultParams();
  if (preset != null && preset.isNotEmpty) {
    final name = preset.toLowerCase();
    final defs = presetDefs();
    if (!defs.containsKey(name)) {
      final names = defs.keys.toList()..sort();
      throw ArgumentError('unknown preset $preset; available: $names');
    }
    _validateModeDeep(defs[name]);
    out = deepMerge(out, defs[name]!);
    out['preset'] = name;
  } else {
    out['preset'] = 'default';
  }

  var patch = <String, dynamic>{};
  if (params is String && params.trim().isNotEmpty) {
    // 库版本只接受内联 JSON（CLI 时代的 `@file.json` 分支已裁掉：那是给
    // dart run 用的，库调用方直接传 Map）。
    final decoded = jsonDecode(params.trim());
    if (decoded is Map) {
      patch = _asStringMap(decoded);
    } else {
      throw ArgumentError('--params JSON must be an object');
    }
  } else if (params is Map) {
    patch = _asStringMap(params);
  }
  if (patch.isNotEmpty) {
    _validateModeDeep(patch);
    out = deepMerge(out, patch);
    out['preset'] = '${out['preset']}+custom';
  }
  if (overrides != null) {
    final clean = <String, dynamic>{};
    for (final e in overrides.entries) {
      if (e.value != null) clean[e.key] = e.value;
    }
    if (clean.isNotEmpty) {
      _validateModeDeep(clean);
      out = deepMerge(out, clean);
    }
  }
  validateModeValue(out['mode']);
  return out;
}

/// `engine/presets.py::list_presets`：预设表（深拷贝，调用方可随意改）。
Map<String, Map<String, dynamic>> presetTable() {
  final defs = presetDefs();
  return <String, Map<String, dynamic>>{
    for (final e in defs.entries)
      e.key: Map<String, dynamic>.from(deepCopyAny(e.value) as Map),
  };
}
