import 'dart:math' as math;
import 'dart:typed_data';

import '../core/audio_buffer.dart';
import '../core/biquad.dart';
import '../core/dsp_math.dart';

// LR4 三分频、分频段包络，以及两种交叉淡化策略。
//
// 对应 Python `engine/render.py` 的 crossover / band_envelopes / mix_eq /
// apply_air / sweep_filter / mix_filter_swap。所有分频都是零相位：二阶
// Butterworth 经 [sosFiltFilt] 正反向各滤一次，并在两端补 0.1 s 边缘，避免
// filtfilt 的瞬态落进接缝。LR4 互补构造保证 low + mid + high ≈ 原信号。

List<SosSection> _sos(double cutoff, int sr, String kind, {int order = 2}) {
  final nyq = sr / 2.0;
  final c = clipNum(cutoff, 10.0, nyq * 0.99);
  return butterSos(order, c / nyq, kind);
}

Float64List _lr4(List<SosSection> sos, Float64List x, int sr) {
  final pad = math.min((0.1 * sr).round(), math.max(x.length - 1, 1));
  return sosFiltFilt(sos, x, padlen: pad);
}

List<AudioBuffer> _splitPadded(
  AudioBuffer x,
  int sr,
  double lowHz,
  double midHz, {
  double padS = 0.1,
}) {
  final pad = math.max(8, (padS * sr).round());
  final xp = <Float64List>[];
  for (final ch in x.channels) {
    xp.add(padEdge(ch, pad, pad));
  }
  final bands = crossover(AudioBuffer(sr, xp), sr, lowHz: lowHz, midHz: midHz);
  final n = x.length;
  return [
    for (final b in bands)
      AudioBuffer(sr, [
        for (final ch in b.channels)
          Float64List.fromList(ch.sublist(pad, pad + n)),
      ]),
  ];
}

/// LR4 三分频：low < [lowHz]，mid 在 [lowHz]..[midHz]，high > [midHz]。
///
/// 注意低段直接从输入取，中/高段从低段的高通支路取——与 Python 参考实现
/// 完全一致，三段零相位相加可以还原输入。
List<AudioBuffer> crossover(
  AudioBuffer x,
  int sr, {
  double lowHz = 200.0,
  double midHz = 3000.0,
}) {
  final lpLow = _sos(lowHz, sr, 'lowpass');
  final hpLow = _sos(lowHz, sr, 'highpass');
  final lpMid = _sos(midHz, sr, 'lowpass');
  final hpMid = _sos(midHz, sr, 'highpass');
  final lows = <Float64List>[];
  final mids = <Float64List>[];
  final highs = <Float64List>[];
  for (final ch in x.channels) {
    final low = _lr4(lpLow, ch, sr);
    final hp = _lr4(hpLow, ch, sr);
    final mid = _lr4(lpMid, hp, sr);
    final high = _lr4(hpMid, hp, sr);
    lows.add(low);
    mids.add(mid);
    highs.add(high);
  }
  return [AudioBuffer(sr, lows), AudioBuffer(sr, mids), AudioBuffer(sr, highs)];
}

// --------------------------------------------------------------------------- //
// 包络曲线
// --------------------------------------------------------------------------- //

/// 对时间向量做 smoothstep 平滑（对应 `engine/render.py::_smoothstep`）。
Float64List smoothstep(Float64List t, double t0, double t1) {
  final out = Float64List(t.length);
  if (t1 <= t0) {
    for (var i = 0; i < t.length; i++) {
      out[i] = t[i] >= t1 ? 1.0 : 0.0;
    }
    return out;
  }
  final inv = 1.0 / (t1 - t0);
  for (var i = 0; i < t.length; i++) {
    final u = clipNum((t[i] - t0) * inv, 0.0, 1.0);
    out[i] = u * u * (3.0 - 2.0 * u);
  }
  return out;
}

double dbToLin(double db) => math.pow(10.0, db / 20.0).toDouble();

/// 分频段重叠包络。`t ∈ [0, 1)` 是归一化后的重叠时间。
/// 键：a_low、b_low、a_mid、b_mid、a_high、b_high。
///
/// 注意：包络本身在两端已经归零（A 关闭、B 打开），**不要**再乘 20 ms 边缘
/// 淡变——参考引擎里那样做会让 B 在重叠末端被淡到 0，与 B 未淡的尾巴之间
/// 形成阶跃，接缝导数跳变放大到 21 倍。
Map<String, Float64List> bandEnvelopes(int n, Map<String, dynamic> params) {
  final t = Float64List(n);
  for (var i = 0; i < n; i++) {
    t[i] = i / math.max(n, 1);
  }
  final sharp = (params['curve_sharpness'] as num? ?? 1.0).toDouble();
  final bs =
      (params['bass_swap'] as Map?)?.cast<String, dynamic>() ??
      const <String, dynamic>{};
  final mw =
      (params['mid_window'] as Map?)?.cast<String, dynamic>() ??
      const <String, dynamic>{};
  final hw =
      (params['high_window'] as Map?)?.cast<String, dynamic>() ??
      const <String, dynamic>{};

  Float64List fall(double t0, double t1) {
    final s = smoothstep(t, t0, t1);
    final out = Float64List(n);
    for (var i = 0; i < n; i++) {
      final v = clipNum(1.0 - s[i], 0.0, 1.0);
      out[i] = sharp == 1.0 ? v : math.pow(v, sharp).toDouble();
    }
    return out;
  }

  Float64List rise(double t0, double t1) {
    final s = smoothstep(t, t0, t1);
    final out = Float64List(n);
    for (var i = 0; i < n; i++) {
      out[i] = sharp == 1.0 ? s[i] : math.pow(s[i], sharp).toDouble();
    }
    return out;
  }

  final g = <String, Float64List>{
    'a_low': fall(
      (bs['a_out_start'] as num? ?? 0.0).toDouble(),
      (bs['a_out_end'] as num? ?? 0.35).toDouble(),
    ),
    'b_low': rise(
      (bs['b_in_start'] as num? ?? 0.40).toDouble(),
      (bs['b_in_end'] as num? ?? 0.70).toDouble(),
    ),
    'a_high': fall(
      (hw['a_out_start'] as num? ?? 0.0).toDouble(),
      (hw['a_out_end'] as num? ?? 0.45).toDouble(),
    ),
    'b_high': rise(
      (hw['b_in_start'] as num? ?? 0.05).toDouble(),
      (hw['b_in_end'] as num? ?? 0.60).toDouble(),
    ),
  };
  final uRaw = smoothstep(
    t,
    (mw['a_out_start'] as num? ?? 0.10).toDouble(),
    (mw['b_in_end'] as num? ?? 0.90).toDouble(),
  );
  final midA = Float64List(n);
  final midB = Float64List(n);
  final dipDb = (params['mid_dip_db'] as num? ?? 0.0).toDouble();
  final applyDip = dipDb.abs() > 1e-6;
  final depth = applyDip ? 1.0 - dbToLin(dipDb) : 0.0;
  for (var i = 0; i < n; i++) {
    final u = sharp == 1.0 ? uRaw[i] : math.pow(uRaw[i], sharp).toDouble();
    final a = math.cos(0.5 * math.pi * u);
    final b = math.sin(0.5 * math.pi * u);
    var dip = 1.0;
    if (applyDip) {
      final s = math.sin(math.pi * t[i]);
      dip = 1.0 - depth * s * s;
    }
    midA[i] = a * dip;
    midB[i] = b * dip;
  }
  g['a_mid'] = midA;
  g['b_mid'] = midB;
  return g;
}

// --------------------------------------------------------------------------- //
// 交叉淡化
// --------------------------------------------------------------------------- //

/// 一次交叉淡化的结果：混合信号，以及可选的各频段 stem（诊断/指标用）。
class MixStems {
  final AudioBuffer mix;
  final AudioBuffer? aLow;
  final AudioBuffer? bLow;
  final AudioBuffer? aMid;
  final AudioBuffer? bMid;
  final AudioBuffer? aHigh;
  final AudioBuffer? bHigh;
  final bool noEq;

  const MixStems({
    required this.mix,
    this.aLow,
    this.bLow,
    this.aMid,
    this.bMid,
    this.aHigh,
    this.bHigh,
    this.noEq = false,
  });
}

/// 用逐样本增益向量缩放 [x] 的所有声道。
AudioBuffer _applyGain(AudioBuffer x, Float64List g) {
  final n = math.min(x.length, g.length);
  final out = <Float64List>[];
  for (final ch in x.channels) {
    final dst = Float64List(n);
    for (var i = 0; i < n; i++) {
      dst[i] = ch[i] * g[i];
    }
    out.add(dst);
  }
  return AudioBuffer(x.sampleRate, out);
}

/// `engine/render.py::mix_eq` —— beatmatch_blend 的分频段 EQ 交叉。
///
/// [noEq] 为 true 时退化成全频等功率（cos/sin）交叉，但仍会分频段，因为
/// 播放链路的指标需要低段 stem 计算 `low_exclusivity`。
MixStems mixEq(
  AudioBuffer aOvl,
  AudioBuffer bOvl,
  int sr,
  Map<String, dynamic> params, {
  bool noEq = false,
}) {
  final n = math.min(aOvl.length, bOvl.length);
  final a = n == aOvl.length ? aOvl : aOvl.slice(0, n);
  final b = n == bOvl.length ? bOvl : bOvl.slice(0, n);
  final lowHz = (params['low_hz'] as num? ?? 200.0).toDouble();
  final midHz = (params['mid_hz'] as num? ?? 3000.0).toDouble();
  final aBands = _splitPadded(a, sr, lowHz, midHz);
  final bBands = _splitPadded(b, sr, lowHz, midHz);
  final aLow = aBands[0];
  final aMid = aBands[1];
  final aHigh = aBands[2];
  final bLow = bBands[0];
  final bMid = bBands[1];
  final bHigh = bBands[2];

  if (noEq) {
    final ga = Float64List(n);
    final gb = Float64List(n);
    for (var i = 0; i < n; i++) {
      final tt = i / math.max(n, 1);
      ga[i] = math.cos(0.5 * math.pi * tt);
      gb[i] = math.sin(0.5 * math.pi * tt);
    }
    final aG = _applyGain(a, ga);
    final bG = _applyGain(b, gb);
    final mix = _sum([aG, bG], n, sr);
    return MixStems(
      mix: mix,
      aLow: _applyGain(aLow, ga),
      bLow: _applyGain(bLow, gb),
      noEq: true,
    );
  }

  final g = bandEnvelopes(n, params);
  final air = dbToLin((params['high_air_db'] as num? ?? 0.0).toDouble());
  final aLowG = _applyGain(aLow, g['a_low']!);
  final aMidG = _applyGain(aMid, g['a_mid']!);
  final aHighG = _applyGain(aHigh, g['a_high']!);
  final bLowG = _applyGain(bLow, g['b_low']!);
  final bMidG = _applyGain(bMid, g['b_mid']!);
  final bHighG = _applyGain(bHigh, g['b_high']!);
  if (air != 1.0) {
    for (final ch in bHighG.channels) {
      for (var i = 0; i < ch.length; i++) {
        ch[i] *= air;
      }
    }
  }
  final mix = _sum([aLowG, aMidG, aHighG, bLowG, bMidG, bHighG], n, sr);
  return MixStems(
    mix: mix,
    aLow: aLowG,
    bLow: bLowG,
    aMid: aMidG,
    bMid: bMidG,
    aHigh: aHighG,
    bHigh: bHighG,
  );
}

AudioBuffer _sum(List<AudioBuffer> parts, int n, int sr) {
  final nch = parts.isEmpty ? 2 : parts.first.nChannels;
  final out = List<Float64List>.generate(nch, (_) => Float64List(n));
  final m = math.max(0, n);
  for (final p in parts) {
    for (var ch = 0; ch < nch && ch < p.nChannels; ch++) {
      final dst = out[ch];
      final src = p.channels[ch];
      final lim = math.min(m, src.length);
      for (var i = 0; i < lim; i++) {
        dst[i] += src[i];
      }
    }
  }
  return AudioBuffer(sr, out);
}

/// 全频等功率交叉（cos/sin 曲线），供 crossfade 片段使用。
///
/// [mixEq] 的 `noEq` 分支也会产出同样的混合，但它为了指标需要先把两段各做
/// 一次 LR4 三分频；片段路径不需要 stem，所以这里直接全频混合，避免白算。
AudioBuffer mixEqualPower(AudioBuffer aOvl, AudioBuffer bOvl, int sr) {
  final n = math.min(aOvl.length, bOvl.length);
  final a = n == aOvl.length ? aOvl : aOvl.slice(0, n);
  final b = n == bOvl.length ? bOvl : bOvl.slice(0, n);
  final ga = Float64List(n);
  final gb = Float64List(n);
  for (var i = 0; i < n; i++) {
    final t = i / math.max(n, 1);
    ga[i] = math.cos(0.5 * math.pi * t);
    gb[i] = math.sin(0.5 * math.pi * t);
  }
  final aG = _applyGain(a, ga);
  final bG = _applyGain(b, gb);
  return _sum([aG, bG], n, sr);
}

/// `engine/render.py::apply_air` —— 对 B 未被交叉覆盖的尾巴施加 high-air
/// 增益，保证接缝处电平连续。
AudioBuffer applyAir(AudioBuffer x, int sr, Map<String, dynamic> params) {
  final airDb = (params['high_air_db'] as num? ?? 0.0).toDouble();
  if (airDb.abs() < 1e-6) return x;
  final lowHz = (params['low_hz'] as num? ?? 200.0).toDouble();
  final midHz = (params['mid_hz'] as num? ?? 3000.0).toDouble();
  final bands = _splitPadded(x, sr, lowHz, midHz);
  final air = dbToLin(airDb);
  final out = <Float64List>[];
  final n = x.length;
  for (var ch = 0; ch < x.nChannels; ch++) {
    final dst = Float64List(n);
    final lo = bands[0].channels[ch];
    final mid = bands[1].channels[ch];
    final hi = bands[2].channels[ch];
    for (var i = 0; i < n; i++) {
      dst[i] = lo[i] + mid[i] + hi[i] * air;
    }
    out.add(dst);
  }
  return AudioBuffer(sr, out);
}

// --------------------------------------------------------------------------- //
// filter_swap 扫频
// --------------------------------------------------------------------------- //

class _BiquadState {
  double z1 = 0.0;
  double z2 = 0.0;
}

/// 时变二阶滤波器：每 [blockS] 秒更新一次系数，滤波器状态跨块连续。
///
/// 使用 direct-form-II-transposed，对应 `scipy.signal.sosfilt(..., zi=...)`。
AudioBuffer sweepFilter(
  AudioBuffer x,
  int sr,
  double fStart,
  double fEnd,
  String kind,
  int nOut, {
  double blockS = 0.02,
}) {
  final n = x.length;
  final m = math.min(nOut, n);
  final blk = math.max(64, (blockS * sr).round());
  final out = <Float64List>[];
  for (final ch in x.channels) {
    out.add(Float64List(ch.length));
  }
  final states = List<_BiquadState>.generate(
    x.nChannels,
    (_) => _BiquadState(),
  );
  for (var s = 0; s < m; s += blk) {
    final e = math.min(s + blk, m);
    final frac = s / math.max(m, 1);
    final fc = fStart + (fEnd - fStart) * frac;
    final sec = _sos(fc, sr, kind)[0].normalized();
    final b0 = sec.b0, b1 = sec.b1, b2 = sec.b2;
    final a1 = sec.a1, a2 = sec.a2;
    for (var ch = 0; ch < x.nChannels; ch++) {
      final src = x.channels[ch];
      final dst = out[ch];
      final st = states[ch];
      var z1 = st.z1;
      var z2 = st.z2;
      for (var i = s; i < e; i++) {
        final inp = src[i];
        final y = b0 * inp + z1;
        z1 = b1 * inp - a1 * y + z2;
        z2 = b2 * inp - a2 * y;
        dst[i] = y;
      }
      st.z1 = z1;
      st.z2 = z2;
    }
  }
  return AudioBuffer(sr, out);
}

/// `engine/render.py::mix_filter_swap` —— A 的高通向上扫，B 的低通打开。
MixStems mixFilterSwap(
  AudioBuffer aOvl,
  AudioBuffer bOvl,
  int sr,
  Map<String, dynamic> params,
) {
  final n = math.min(aOvl.length, bOvl.length);
  final a = n == aOvl.length ? aOvl : aOvl.slice(0, n);
  final b = n == bOvl.length ? bOvl : bOvl.slice(0, n);
  final fs =
      (params['filter_swap'] as Map?)?.cast<String, dynamic>() ??
      const <String, dynamic>{};
  final aHp = sweepFilter(
    a,
    sr,
    (fs['a_hpf_start_hz'] as num? ?? 80.0).toDouble(),
    (fs['a_hpf_end_hz'] as num? ?? 4500.0).toDouble(),
    'highpass',
    n,
  );
  final bLp = sweepFilter(
    b,
    sr,
    (fs['b_lpf_start_hz'] as num? ?? 320.0).toDouble(),
    (fs['b_lpf_end_hz'] as num? ?? 18000.0).toDouble(),
    'lowpass',
    n,
  );
  final t = Float64List(n);
  for (var i = 0; i < n; i++) {
    t[i] = i / math.max(n, 1);
  }
  final sweepEnd = (fs['sweep_end'] as num? ?? 0.55).toDouble();
  final gEnd = math.min(0.95, sweepEnd + 0.25);
  final ga = Float64List(n);
  final gb = Float64List(n);
  final gaSS = smoothstep(t, 0.0, gEnd);
  final gbSS = smoothstep(t, 0.05, gEnd);
  for (var i = 0; i < n; i++) {
    ga[i] = clipNum(1.0 - gaSS[i], 0.0, 1.0);
    gb[i] = gbSS[i];
  }
  final aG = _applyGain(aHp, ga);
  final bG = _applyGain(bLp, gb);
  final mix = _sum([aG, bG], n, sr);
  return MixStems(mix: mix, aLow: aG, bLow: bG, aMid: aG, bMid: bG);
}
