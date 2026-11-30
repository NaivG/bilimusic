import 'dart:math' as math;
import 'dart:typed_data';

import '../chroma/chroma.dart';
import '../core/audio_buffer.dart';
import '../core/dsp_math.dart';
import '../core/loudness.dart';
import '../align/period.dart';
import 'features.dart';
import 'mathx.dart';
import 'onset.dart';
import 'tempo.dart';

/// Engine version written into every analysis JSON (and validated on cache
/// hits). The Python engine writes `2.1.0`; the Dart port is distinguishable.
const String engineVersion = '2.1.0-dart2';

const int hop = hopAnalysis;
const int nFft = nFftAnalysis;

/// Same shape as `engine/analysis.py::analyze_file`'s JSON.
///
/// [mono22k] is the 22.05 kHz mono analysis audio. [lufs] optionally supplies
/// an already-measured integrated loudness (e.g. from the player's loudness
/// scanner); when null it is measured from [mono22k] itself — the original
/// engine measured it on the 48 kHz stereo render, which this library build
/// deliberately does not carry (it cost 184 MB per track and changed the
/// result by < 0.5 LU). [chromaFn] is injectable for tests; it defaults to
/// [computeChromaCens].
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
}) {
  final tStart = startedAt ?? DateTime.now();
  final y = mono22k.channels.isEmpty ? Float64List(0) : mono22k.channels[0];
  final sr = mono22k.sampleRate;
  final duration = y.length / sr.toDouble();

  final onsetFeat = computeOnsetFeatures(y, sr);
  final env = onsetFeat.env;
  final bands = onsetFeat.bands;

  // chroma_cens (hop = max(HOP*4, round(0.25*sr)) with Python half-to-even
  // rounding -> 5512 at 22.05 kHz; an odd hop would disable librosa's octave
  // decimation in the CQT path)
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
    },
    'sections': sectionsFromBars(downbeats, barRms),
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
      'analysis_s': roundN(
        DateTime.now().difference(tStart).inMicroseconds / 1e6,
        3,
      ),
      'cache_hit': false,
    },
  };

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
