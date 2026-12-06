import 'dart:math' as math;

import '../core/dsp_math.dart';
import '../core/loudness.dart';
import '../render/crossover.dart';
import '../render/mastering.dart';
import 'automix_plan.dart';
import 'decoded_audio.dart';

/// 一段 EQ 过渡片段的渲染结果。
class EqTransitionResult {
  /// Planar Float32 PCM，未做 ±1 裁剪；声道数跟随输入（1 或 2）。
  final DecodedAudio audio;

  /// 诊断信息：mode / 时长 / 峰值 / limiter 增益 / 告警。
  final Map<String, dynamic> report;

  const EqTransitionResult(this.audio, this.report);
}

/// EQ 片段渲染的默认 DSP 参数。
///
/// 这里**故意不含** `target_lufs` / `normalizeLufs` / `true_peak_dbtp` /
/// `limiter_margin_db`：片段路径不做 LUFS 归一，limiter 的 ceiling 与时间
/// 常数由 [renderEqTransitionSegment] 的具名参数直接给出，避免同一参数出现
/// 两个真值来源。
const Map<String, dynamic> _defaultParams = {
  'low_hz': 200.0,
  'mid_hz': 3000.0,
  'mid_dip_db': -4.0,
  'high_air_db': 1.5,
  'curve_sharpness': 1.0,
  'bass_swap': {
    'a_out_start': 0.0,
    'a_out_end': 0.35,
    'b_in_start': 0.4,
    'b_in_end': 0.7,
  },
  'mid_window': {'a_out_start': 0.1, 'b_in_end': 0.9},
  'high_window': {
    'a_out_start': 0.0,
    'a_out_end': 0.45,
    'b_in_start': 0.05,
    'b_in_end': 0.6,
  },
  'filter_swap': {
    'a_hpf_start_hz': 80.0,
    'a_hpf_end_hz': 4500.0,
    'b_lpf_start_hz': 320.0,
    'b_lpf_end_hz': 18000.0,
    'sweep_end': 0.55,
  },
  'seam_fade_ms': 20.0,
};

/// 把调用方参数浅合并到默认值上（嵌套 map 整体替换）。
Map<String, dynamic> _resolveParams(Map<String, dynamic>? given) {
  if (given == null || given.isEmpty) {
    return <String, dynamic>{..._defaultParams};
  }
  return <String, dynamic>{..._defaultParams, ...given};
}

/// 校验输入片段的结构约束（契约 §1.1）：非空、同采样率、同声道数，
/// 声道数只能是 1 或 2，且每个声道长度一致。
void _validateInputs(DecodedAudio aTail, DecodedAudio bHead) {
  if (aTail.frames <= 0 || bHead.frames <= 0) {
    throw ArgumentError(
      'aTail / bHead 不能为空（frames=${aTail.frames}/${bHead.frames}）',
    );
  }
  if (aTail.sampleRate != bHead.sampleRate) {
    throw ArgumentError(
      'aTail / bHead 采样率必须一致（${aTail.sampleRate} vs ${bHead.sampleRate}）',
    );
  }
  if (aTail.sampleRate <= 0) {
    throw ArgumentError('采样率必须大于 0（实际 ${aTail.sampleRate}）');
  }
  if (aTail.channelCount != bHead.channelCount) {
    throw ArgumentError(
      'aTail / bHead 声道数必须一致（${aTail.channelCount} vs ${bHead.channelCount}）',
    );
  }
  if (aTail.channelCount != 1 && aTail.channelCount != 2) {
    throw ArgumentError('声道数只能是 1 或 2（实际 ${aTail.channelCount}）');
  }
  for (final x in [aTail, bHead]) {
    for (final ch in x.channels) {
      if (ch.length != x.frames) {
        throw ArgumentError('同一片段的各声道长度必须一致');
      }
    }
  }
}

/// 渲染 A 尾 + B 头的一段 EQ 交叉。
///
/// - [aTail] / [bHead] 必须同采样率、同声道数（1 或 2）；长度取两者较小值。
/// - [mode]：filterSwap → [mixFilterSwap]（A 高通扫频 + B 低通扫频）；
///   beatmatchBlend → [mixEq]（LR4 三分频等功率交叉）；
///   crossfade → [mixEqualPower]（全频等功率交叉，不做分频段 EQ）。
/// - 不做 LUFS 归一：片段开头必须与正在播放的 A 同电平、结尾与 B 同电平，
///   归一化会在两个接缝处造成可闻的电平跳变。
/// - [applyLimiter] 默认 true，true-peak ceiling 默认 -1 dBTP。
/// - 输入为空 / 采样率不一致 / 声道数不是 1 或 2 / 两段声道数不一致 →
///   抛 [ArgumentError]。
EqTransitionResult renderEqTransitionSegment({
  required DecodedAudio aTail,
  required DecodedAudio bHead,
  required AutomixMode mode,
  Map<String, dynamic>? params,
  bool applyLimiter = true,
  double ceilingDbtp = -1.0,
  double limiterLookaheadMs = 6.0,
  double limiterReleaseMs = 120.0,
}) {
  _validateInputs(aTail, bHead);
  final sr = aTail.sampleRate;
  final frames = math.min(aTail.frames, bHead.frames);
  final p = _resolveParams(params);

  // 内部一律用 Float64 计算；先按 min 长度截断，输出长度即由这里确定。
  final a64 = aTail.toAudioBuffer();
  final b64 = bHead.toAudioBuffer();
  final aCut = a64.length == frames ? a64 : a64.slice(0, frames);
  final bCut = b64.length == frames ? b64 : b64.slice(0, frames);

  final dry = switch (mode) {
    AutomixMode.filterSwap => mixFilterSwap(aCut, bCut, sr, p).mix,
    AutomixMode.beatmatchBlend => mixEq(aCut, bCut, sr, p).mix,
    // crossfade：全频等功率（cos/sin）交叉，不做分频段 EQ、不做 0 长度硬切。
    AutomixMode.crossfade => mixEqualPower(aCut, bCut, sr),
  };

  LimiterResult? lim;
  var out = dry;
  if (applyLimiter) {
    lim = limiter(
      out,
      sr,
      ceilingDbtp: ceilingDbtp,
      lookaheadMs: limiterLookaheadMs,
      releaseMs: limiterReleaseMs,
    );
    out = lim.audio;
  }

  final audio = DecodedAudio.fromAudioBuffer(out);
  final report = <String, dynamic>{
    'mode': mode.json,
    'sample_rate': sr,
    'channels': audio.channelCount,
    'frames': audio.frames,
    'duration_s': roundN(audio.durationSeconds, 3),
    'peak_dbfs': roundN(samplePeakDb(out.channels), 2),
    'true_peak_dbtp': lim == null ? null : roundN(lim.truePeakDbtp, 2),
    'limiter': lim?.info ?? <String, dynamic>{'applied': false},
    'input_frames': <String, dynamic>{'a': aTail.frames, 'b': bHead.frames},
    // 片段路径不执行 WSOLA 变速，也不做拍相位样本级对齐（契约 §0）。
    'warnings': <String>['no_stretch', 'no_phase_lock'],
  };
  return EqTransitionResult(audio, report);
}
