import 'dart:math' as math;
import 'dart:typed_data';

import '../chroma/chroma.dart';
import '../core/audio_buffer.dart';
import '../core/dsp_math.dart';
import '../core/loudness.dart';
import '../align/period.dart';
import 'features.dart';
import 'foreground.dart';
import 'mathx.dart';
import 'onset.dart';
import 'tempo.dart';

/// 写入每份分析 JSON 的引擎版本号，缓存命中时校验；分析算法变化时同步递增。
const String engineVersion = '2.2.0-dart2';

const int hop = hopAnalysis;
const int nFft = nFftAnalysis;

/// 分析结果 JSON。
///
/// [mono22k] 是 22.05 kHz 单声道分析音频；[lufs] 可传入已测好的综合响度，
/// 为 null 时从 [mono22k] 自行测量（与 48 kHz 立体声渲染的差异小于 0.5 LU）。
/// [chromaFn] 可注入用于测试，默认 [computeChromaCens]。
typedef ChromaComputer = ChromaFeatures Function(
  Float64List y,
  int sr, {
  required int hop,
});

Map<String, dynamic> analyzePcm(
  AudioBuffer mono22k, {
  double? lufs,
  String path = '',
  String sha1 = '',
  ChromaComputer? chromaFn,
  DateTime? startedAt,
  ForegroundResult? foreground,
}) {
  final tStart = startedAt ?? DateTime.now();
  final y = mono22k.channels.isEmpty ? Float64List(0) : mono22k.channels[0];
  final sr = mono22k.sampleRate;
  final duration = y.length / sr.toDouble();

  final onsetFeat = computeOnsetFeatures(y, sr);
  final env = onsetFeat.env;
  final bands = onsetFeat.bands;

  // chroma_cens 的 hop = max(HOP*4, round(0.25*sr))；22.05 kHz 下为 5512
  // （half-to-even），奇数 hop 会关闭 CQT 的八度降采样。
  final hopC = chromaHopFor(sr);
  final chroma = (chromaFn ?? computeChromaCens)(y, sr, hop: hopC);
  final novelty = resampleFrames(chroma.novelty, chroma.hop, hop, env.length);

  final tempo = estimateTempo(env, sr, hop: hop);
  final bpmBin = tempo['bpm'] as double;

  // DP beats refined to sub-frame; only used for the anchor and residual stats
  final rawBeats = refineBeats(env, tempo['beat_frames'] as List<int>, sr);
  final rawMedian = rawBeats.length > 2
      ? medianOf(_diffs(rawBeats))
      : 60.0 / bpmBin;
  final rawFrames = tempo['beat_frames'] as List<int>;
  final rawframeMedian = rawFrames.length > 2
      ? medianOf(
              Float64List.fromList([
                for (var i = 1; i < rawFrames.length; i++)
                  (rawFrames[i] - rawFrames[i - 1]).toDouble(),
              ]),
            ) *
            hop /
            sr
      : rawMedian;

  // period: multi-window autocorrelation of the 8x up-sampled envelope
  final rp = robustPeriod(env, sr, hop, rawMedian);
  final period = rp['ok'] == true ? rp['period_s'] as double : rawMedian;
  final bpmGrid = 60.0 / period;

  // constant equal-interval grid, anchored on the first DP beat
  final anchor = rawBeats.isNotEmpty ? rawBeats[0] : 0.0;
  final k0 = (-anchor / period).floor();
  final k1 = ((duration - anchor) / period).ceil();
  final fullBeatsList = <double>[];
  for (var k = k0; k <= k1; k++) {
    final t = anchor + k * period;
    if (t >= -1e-9 && t <= duration + 1e-9) fullBeatsList.add(t);
  }
  final fullBeats = Float64List.fromList(fullBeatsList);

  double gridResidRmsMs = 0.0, gridResidMaxMs = 0.0, tailResidMs = 0.0;
  if (rawBeats.isNotEmpty && fullBeats.isNotEmpty) {
    final resid = Float64List(rawBeats.length);
    for (var i = 0; i < rawBeats.length; i++) {
      final kk = rintHalfEven((rawBeats[i] - anchor) / period);
      resid[i] = rawBeats[i] - (anchor + kk * period);
    }
    var sq = 0.0, mx = 0.0;
    for (final r in resid) {
      sq += r * r;
      final a = r.abs();
      if (a > mx) mx = a;
    }
    gridResidRmsMs = math.sqrt(sq / resid.length) * 1000.0;
    gridResidMaxMs = mx * 1000.0;
    final nTail = math.max(4, resid.length ~/ 5);
    var tailMax = 0.0;
    for (var i = resid.length - nTail; i < resid.length; i++) {
      final a = resid[i].abs();
      if (a > tailMax) tailMax = a;
    }
    tailResidMs = tailMax * 1000.0;
  }
  final rpSpread = (rp['spread'] as double?) ?? 0.0;
  final tempoDriftWarning = rp['ok'] != true || rpSpread > 0.02;
  final periodConsistent =
      (bpmGrid / math.max(bpmBin, 1e-6) - 1.0).abs() <= 0.03;
  final coreD = fullBeats.length > 2
      ? _filterIbi(_diffs(fullBeats))
      : Float64List.fromList([period]);

  // comb local period (report only)
  Map<String, dynamic>? comb;
  try {
    comb = measureLocalPeriod(
      mono22k.channels,
      mono22k.sampleRate,
      duration * 0.5,
      halfWindowS: math.min(30.0, math.max(8.0, duration * 0.4)),
      pHint: period,
      pSpan: 0.10,
    );
  } catch (_) {
    comb = null;
  }

  final periodMeas = period;
  final bpmMeas = bpmGrid;

  final feats = beatFeatures(
    {
      'env': env,
      'low': bands['low']!,
      'mid': bands['mid']!,
      'high': bands['high']!,
      'full': bands['full']!,
      'novelty': novelty,
    },
    fullBeats,
    sr,
    period: period,
  );

  // downbeat likelihood = low band + broadband onset + chroma novelty
  final strength = Float64List(fullBeats.length);
  final lowPeak = feats['low_peak'] as Float64List;
  final envPeak = feats['env_peak'] as Float64List;
  final noveltyPeak = feats['novelty_peak'] as Float64List;
  final nLow = normalize01(lowPeak);
  final nEnv = normalize01(envPeak);
  final nNov = normalize01(noveltyPeak);
  for (var i = 0; i < strength.length; i++) {
    strength[i] = 0.45 * nLow[i] + 0.30 * nEnv[i] + 0.25 * nNov[i];
  }
  final db = downbeatPhase(strength);
  var phase = db['bar_phase'] as int;
  // if the chroma novelty peak sits at phase+2, shift (harmonic change in the
  // opposite half-bar)
  var novPeakPhase = 0;
  var bestNov = double.negativeInfinity;
  for (var p = 0; p < 4; p++) {
    final v = meanStride(noveltyPeak, p, 4);
    if (v > bestNov) {
      bestNov = v;
      novPeakPhase = p;
    }
  }
  String? phaseShiftNote;
  if (novPeakPhase == (phase + 2) % 4) {
    phase = novPeakPhase;
    phaseShiftNote = 'chroma_novelty_peak_at_phase_$phase';
  }

  final downbeats = <double>[];
  for (var i = phase; i < fullBeats.length; i += 4) {
    final t = fullBeats[i];
    if (t >= -1e-6 && t <= duration + 1e-6) downbeats.add(t);
  }
  final barIdx = <int>[];
  for (var i = phase; i < fullBeats.length; i += 4) {
    final t = fullBeats[i];
    if (t >= -1e-6 && t <= duration + 1e-6) barIdx.add(i);
  }
  final twoBeat = <double>[];
  for (var i = phase % 2; i < fullBeats.length; i += 2) {
    final t = fullBeats[i];
    if (t >= -1e-6 && t <= duration + 1e-6) twoBeat.add(t);
  }
  final barPhaseUncertain = (db['downbeat_conf'] as double) < 0.5;

  final barLow = _select(feats['low'] as Float64List, barIdx);
  final barRms = _select(feats['full'] as Float64List, barIdx);
  final barHigh = _select(feats['high'] as Float64List, barIdx);
  final barMid = _select(feats['mid'] as Float64List, barIdx);
  final barOn = _select(envPeak, barIdx);

  // 逐小节色度：小节内 CENS 帧均值并做 L2 归一化，供规划器比较重叠段的
  // 局部和声，而不只依赖全局调性估计。
  final barChroma = _barChroma(chroma, downbeats, duration, period, sr);

  // 立体声前景 / 人声概率：在每拍中点采样并按小节聚合；单声道输入没有
  // 立体声证据，不生成这些特征。
  Float64List? beatVocal;
  Float64List? barVocal;
  Float64List? barVocalMax;
  Float64List? barWidth;
  if (foreground != null && foreground.frames > 0) {
    final nBeats = fullBeats.length;
    beatVocal = Float64List(nBeats);
    for (var i = 0; i < nBeats; i++) {
      final center = fullBeats[i] + 0.5 * period;
      final primary = foregroundAt(foreground, foreground.likelihood, center);
      final wide = foregroundAt(foreground, foreground.wideLikelihood, center);
      beatVocal[i] = primary >= wide ? primary : wide;
    }
    barVocal = Float64List(barIdx.length);
    barVocalMax = Float64List(barIdx.length);
    for (var j = 0; j < barIdx.length; j++) {
      final start = barIdx[j];
      var sum = 0.0;
      var mx = 0.0;
      var cnt = 0;
      for (var k = start; k < start + 4 && k < beatVocal.length; k++) {
        final v = beatVocal[k];
        sum += v;
        if (v > mx) mx = v;
        cnt++;
      }
      barVocal[j] = cnt == 0 ? 0.0 : sum / cnt;
      barVocalMax[j] = mx;
    }
    barWidth = Float64List(downbeats.length);
    for (var j = 0; j < downbeats.length; j++) {
      final end = (j + 1 < downbeats.length)
          ? downbeats[j + 1]
          : math.min(duration, downbeats[j] + 4.0 * period);
      final span = math.max(end - downbeats[j], 1e-6);
      var sum = 0.0;
      for (final f in const [0.25, 0.5, 0.75]) {
        sum += foregroundAt(
          foreground,
          foreground.width,
          downbeats[j] + span * f,
        );
      }
      barWidth[j] = sum / 3.0;
    }
  }

  // 对齐到 downbeat 网格的逐拍特征（每小节 4 个），供规划器的共享
  // tempo curve 在唱句与共同强重音处降低灵活性。
  final beatAccentAligned = Float64List(barIdx.length * 4);
  final beatVocalAligned = beatVocal == null
      ? null
      : Float64List(barIdx.length * 4);
  for (var j = 0; j < barIdx.length; j++) {
    final start = barIdx[j];
    for (var k = 0; k < 4; k++) {
      final src = start + k;
      final dst = j * 4 + k;
      if (src >= 0 && src < strength.length) {
        beatAccentAligned[dst] = strength[src];
      }
      if (beatVocal != null &&
          beatVocalAligned != null &&
          src >= 0 &&
          src < beatVocal.length) {
        beatVocalAligned[dst] = beatVocal[src];
      }
    }
  }

  final lowMedian = medianOf(feats['low'] as Float64List);
  final fullMedian = medianOf(feats['full'] as Float64List);
  final introEnd = estimateIntroEnd(
    fullBeats,
    feats['low'] as Float64List,
    lowMedian,
  );
  final outroStart = estimateOutroStart(
    fullBeats,
    feats['full'] as Float64List,
    duration,
    fullMedian,
  );

  final keyInfo = estimateKeyFields(chroma);

  // beat confidence: onset hit ratio + inter-beat-interval stability
  final ibi = rawBeats.length > 2
      ? _filterIbi(_diffs(rawBeats))
      : Float64List.fromList([period]);
  final cv = ibi.isNotEmpty ? stdDdof0(ibi) / (medianOf(ibi) + 1e-9) : 1.0;
  final stability = clipNum(1.0 - cv / 0.06, 0.0, 1.0);
  final hitRatio = tempo['beat_hit_ratio'] as double;
  final hitTerm = clipNum(
    1.0 - math.exp(-math.max(0.0, hitRatio - 1.0)),
    0.0,
    1.0,
  );
  final beatConf = clipNum(0.75 * hitTerm + 0.25 * stability, 0.0, 1.0);

  // 综合响度：调用方给就用（播放器侧的 LoudnessScan 更准），否则就地测
  // 单声道 22.05 kHz 版本——与 48 kHz 立体声渲染的差异 < 0.5 LU。
  var lufsOut = -23.0;
  if (lufs != null && lufs.isFinite) {
    lufsOut = lufs;
  } else {
    try {
      final v = measureLufs(mono22k.channels, mono22k.sampleRate);
      if (v.isFinite) lufsOut = v;
    } catch (_) {
      lufsOut = -23.0;
    }
  }

  final out = <String, dynamic>{
    'version': '2.0',
    'engine_version': engineVersion,
    'path': path,
    'sha1': sha1,
    'duration_s': roundN(duration, 4),
    'bpm': roundN(bpmBin, 4),
    'bpm_from_grid': roundN(bpmGrid, 4),
    'beat_period_s': roundN(period, 6),
    'beat_period_measured_s': roundN(periodMeas, 6),
    'bpm_measured': roundN(bpmMeas, 4),
    'bpm_comb': comb == null ? null : roundN(comb['bpm'] as double, 4),
    'period_comb': comb == null
        ? null
        : {
            'window_s': [
              for (final v in (comb['window_s'] as List).cast<num>())
                v.toDouble(),
            ],
            'score': roundN(comb['score'] as double, 3),
            'n_beats': comb['n_beats'],
          },
    'beat_period_dp_median_s': roundN(rawMedian, 6),
    'beat_period_rawframe_median_s': roundN(rawframeMedian, 6),
    'beats_median_diff_s': roundN(
      coreD.isNotEmpty ? medianOf(coreD) : period,
      6,
    ),
    'beat_period_consistent': periodConsistent,
    'beat_grid': {
      'type': 'constant',
      'period_s': roundN(period, 6),
      'anchor_s': roundN(anchor, 6),
      'ac_period_s': roundN((rp['period_s'] as double?) ?? period, 6),
      'ac_value': roundN((rp['ac'] as double?) ?? 0.0, 4),
      'ac_windows': rp['n_windows'] ?? 0,
      'ac_spread': rp['spread'],
      'ac_ok': rp['ok'] == true,
      'residual_vs_raw_rms_ms': roundN(gridResidRmsMs, 2),
      'residual_vs_raw_max_ms': roundN(gridResidMaxMs, 2),
      'tail_residual_ms': roundN(tailResidMs, 2),
      'tempo_drift_warning': tempoDriftWarning,
    },
    'beat_conf': roundN(beatConf, 4),
    'tempo_conf': tempo['tempo_conf'],
    'tempo_ambiguous': tempo['ambiguous'],
    'beats_s': [for (final t in fullBeats) roundN(t, 4)],
    'downbeats_s': [for (final t in downbeats) roundN(t, 4)],
    'downbeats_2beat_s': [for (final t in twoBeat) roundN(t, 4)],
    'bar_phase': phase,
    'bar_phase_uncertain': barPhaseUncertain,
    'bar_phase_shift': phaseShiftNote,
    'downbeat_conf': roundN(db['downbeat_conf'] as double, 4),
    'downbeat_scores': [
      for (final x in (db['scores'] as List).cast<double>()) roundN(x, 4),
    ],
    'downbeat_strength': [for (final x in strength) roundN(x, 4)],
    'key': keyInfo['key'],
    'camelot': keyInfo['camelot'],
    'key_corr': keyInfo['key_corr'],
    'key_top2': keyInfo['key_top2'],
    'key_tonic_pc': keyInfo['key_tonic_pc'],
    'key_mode': keyInfo['key_mode'],
    'key_relative': keyInfo['key_relative'],
    'key_relative_pair_top2': keyInfo['key_relative_pair_top2'],
    'lufs': roundN(lufsOut, 3),
    'energy': {
      'rms_median': roundN(medianOf(feats['full'] as Float64List), 6),
      'low_median': roundN(lowMedian, 6),
      'mid_median': roundN(medianOf(feats['mid'] as Float64List), 6),
      'high_median': roundN(medianOf(feats['high'] as Float64List), 6),
      'full_median': roundN(fullMedian, 6),
      'beat_hit_ratio': roundN(hitRatio, 4),
      'intro_end_s': roundN(introEnd, 4),
      'outro_start_s': roundN(outroStart, 4),
      'bar_low': [for (final x in barLow) roundN(x, 6)],
      'bar_rms': [for (final x in barRms) roundN(x, 6)],
      'bar_mid': [for (final x in barMid) roundN(x, 6)],
      'bar_high': [for (final x in barHigh) roundN(x, 6)],
      'bar_on': [for (final x in barOn) roundN(x, 6)],
      'bar_chroma': [
        for (final row in barChroma) [for (final v in row) roundN(v, 4)],
      ],
      'beat_accent': [for (final x in beatAccentAligned) roundN(x, 4)],
      if (barVocal != null)
        'bar_vocal': [for (final x in barVocal) roundN(x, 4)],
      if (barVocalMax != null)
        'bar_vocal_max': [for (final x in barVocalMax) roundN(x, 4)],
      if (beatVocalAligned != null)
        'beat_vocal': [for (final x in beatVocalAligned) roundN(x, 4)],
      if (barWidth != null)
        'bar_width': [for (final x in barWidth) roundN(x, 4)],
    },
    'sections': sectionsFromBars(
      downbeats,
      barRms,
      barLow: barLow,
      barMid: barMid,
      barHigh: barHigh,
      barChroma: barChroma,
      barVocal: barVocal,
    ),
    'meta': {
      'sample_rate_analysis': sr,
      'hop_length': hop,
      'n_fft': nFft,
      'n_beats': fullBeats.length,
      'n_beats_core': rawBeats.length,
      'core_diff_p10': coreD.isNotEmpty
          ? roundN(percentileOf(coreD, 10.0), 5)
          : null,
      'core_diff_p90': coreD.isNotEmpty
          ? roundN(percentileOf(coreD, 90.0), 5)
          : null,
      'n_downbeats': downbeats.length,
      'ibi_cv': roundN(cv, 5),
      'beat_stability': roundN(stability, 4),
      'tempo_candidates': tempo['candidates'],
      'tempo_ambiguity_candidates': tempo['ambiguity_candidates'],
      'octave_fold': tempo['octave_fold'],
      'foreground': foreground != null && foreground.frames > 0,
      'foreground_frames': foreground?.frames ?? 0,
      'analysis_s': roundN(
        DateTime.now().difference(tStart).inMicroseconds / 1e6,
        3,
      ),
      'cache_hit': false,
    },
  };

  return out;
}

List<List<double>> _barChroma(
  ChromaFeatures chroma,
  List<double> downbeats,
  double duration,
  double period,
  int sr,
) {
  final out = <List<double>>[];
  if (downbeats.isEmpty) return out;
  final frames = chroma.frames;
  final hop = chroma.hop;
  for (var j = 0; j < downbeats.length; j++) {
    final start = downbeats[j];
    final end = (j + 1 < downbeats.length)
        ? downbeats[j + 1]
        : math.min(duration, start + 4.0 * period);
    final row = List<double>.filled(12, 0.0);
    if (frames > 0 && end > start) {
      var f0 = (start * sr / hop).round();
      var f1 = (end * sr / hop).round();
      if (f0 < 0) f0 = 0;
      if (f1 > frames) f1 = frames;
      if (f1 <= f0) f1 = math.min(frames, f0 + 1);
      final cnt = f1 - f0;
      if (cnt > 0) {
        for (var c = 0; c < 12; c++) {
          final src = chroma.chroma[c];
          var sum = 0.0;
          for (var k = f0; k < f1; k++) {
            sum += src[k];
          }
          row[c] = sum / cnt;
        }
      }
    }
    var norm = 0.0;
    for (final v in row) {
      norm += v * v;
    }
    norm = math.sqrt(norm);
    if (norm > 1e-9) {
      for (var c = 0; c < 12; c++) {
        row[c] /= norm;
      }
    } else {
      for (var c = 0; c < 12; c++) {
        row[c] = 0.0;
      }
    }
    out.add(row);
  }
  return out;
}

Float64List _diffs(Float64List x) {
  if (x.length < 2) return Float64List(0);
  final out = Float64List(x.length - 1);
  for (var i = 1; i < x.length; i++) {
    out[i - 1] = x[i] - x[i - 1];
  }
  return out;
}

Float64List _filterIbi(Float64List d) {
  final out = <double>[];
  for (final v in d) {
    if (v > 0.15 && v < 1.5) out.add(v);
  }
  return Float64List.fromList(out);
}

Float64List _select(Float64List x, List<int> idx) {
  final out = Float64List(idx.length);
  for (var i = 0; i < idx.length; i++) {
    out[i] = x[idx[i]];
  }
  return out;
}
