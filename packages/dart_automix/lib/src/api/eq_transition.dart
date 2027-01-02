import 'dart:math' as math;

import '../core/audio_buffer.dart';
import '../core/dsp_math.dart';
import '../core/loudness.dart';
import '../core/tempo_curve.dart';
import '../render/crossover.dart';
import '../render/mastering.dart';
import '../render/time_stretch.dart';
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

/// 校验输入片段的结构约束：非空、同采样率、同声道数（只能是 1 或 2），
/// 且每个声道长度一致。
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
/// - [tempoCurve] 非空且 mode 为 beatmatchBlend 时，按共享逐拍 tempo curve
///   把 A 尾与 B 头都映射到同一条 output 时间线上（首拍 A 速度 → 末拍 B
///   速度）。此时输出长度由曲线决定，A / B 输入应分别覆盖曲线的
///   `a_source_s` / `b_source_s` 原生时长。未提供曲线时按 [aStretchRatio]
///   做常数变速。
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
  double aStretchRatio = 1.0,
  TempoCurve? tempoCurve,
}) {
  _validateInputs(aTail, bHead);
  if (!aStretchRatio.isFinite || aStretchRatio <= 0) {
    throw ArgumentError('aStretchRatio must be positive and finite');
  }
  final sr = aTail.sampleRate;
  final p = _resolveParams(params);

  final curve = mode == AutomixMode.beatmatchBlend ? tempoCurve : null;
  final curveActive = curve != null;
  // 没有曲线但变速比不为 1 时：交叉前把 A 尾保调拉伸到 B 的重叠长度，
  // 否则拍点会在重叠段内逐渐漂移。
  final constantStretched =
      curve == null &&
      mode == AutomixMode.beatmatchBlend &&
      (aStretchRatio - 1.0).abs() > 0.0005;
  final int frames;
  final AudioBuffer aCut;
  final AudioBuffer bCut;
  if (curve != null) {
    final a64 = aTail.toAudioBuffer();
    final b64 = bHead.toAudioBuffer();
    frames = (curve.durationSeconds * sr).round();
    if (frames <= 0) {
      throw ArgumentError('tempoCurve duration must be positive');
    }
    if (curve.isIdentity) {
      // 两条轨道已处于共享拍周期，无需重采样。
      aCut = fitFrames(a64, frames);
      bCut = fitFrames(b64, frames);
    } else {
      // 逐拍时间映射：A、B 都按共享边界伸缩（WSOLA 保调跟随变化的拍长），
      // 每拍内部为线性映射。
      aCut = stretchWsolaMapped(
        a64,
        frames,
        (outFrame) => curve.aSourceSecondsAt(outFrame / sr) * sr,
      );
      bCut = stretchWsolaMapped(
        b64,
        frames,
        (outFrame) => curve.bSourceSecondsAt(outFrame / sr) * sr,
      );
    }
  } else if (constantStretched) {
    final a64 = aTail.toAudioBuffer();
    final b64 = bHead.toAudioBuffer();
    frames = b64.length;
    aCut = stretchWsola(a64, frames);
    bCut = b64;
  } else {
    frames = math.min(aTail.frames, bHead.frames);
    // 内部一律用 Float64 计算；先按 min 长度截断，输出长度即由这里确定。
    final a64 = aTail.toAudioBuffer();
    final b64 = bHead.toAudioBuffer();
    aCut = a64.length == frames ? a64 : a64.slice(0, frames);
    bCut = b64.length == frames ? b64 : b64.slice(0, frames);
  }
  final stretched = curve != null ? !curve.isIdentity : constantStretched;

  final dry = switch (mode) {
    AutomixMode.filterSwap => mixFilterSwap(aCut, bCut, sr, p).mix,
    AutomixMode.beatmatchBlend => mixEq(aCut, bCut, sr, p).mix,
    // crossfade：全频等功率（cos/sin）交叉，不做分频段 EQ。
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
    'stretched': stretched,
    'a_stretch_ratio': stretched
        ? roundN(aTail.frames / math.max(frames, 1), 6)
        : 1.0,
    'b_stretch_ratio': curveActive
        ? roundN(bHead.frames / math.max(frames, 1), 6)
        : 1.0,
    'tempo_curve': curveActive,
    'tempo_curve_beats': curve?.beats,
    'tempo_curve_duration_s': curve == null
        ? null
        : roundN(curve.durationSeconds, 6),
    // 未做拍相位样本级对齐；逐拍时间映射 / WSOLA 变速在需要时已执行。
    'warnings': <String>[
      if (curveActive && stretched) ...<String>[
        'shared_tempo_curve',
        'a_time_stretched',
        'b_time_stretched',
      ] else if (stretched) ...<String>['a_time_stretched'] else ...<String>[
        'no_stretch',
      ],
      'no_phase_lock',
    ],
  };
  return EqTransitionResult(audio, report);
}
