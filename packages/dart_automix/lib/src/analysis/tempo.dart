import 'dart:math' as math;
import 'dart:typed_data';

import '../core/dsp_math.dart';
import '../core/fft.dart';
import 'mathx.dart';

/// librosa-compatible static tempo estimation, a port of
/// `librosa.feature.tempo` (tempogram autocorrelation + log-normal prior).
///
/// Returns the BPM of the winning tempogram lag (unfolded) plus the sorted
/// lag scores (raw, before the prior).
class TempogramTempo {
  final double bpm;
  final int lagFrames;
  final List<MapEntry<int, double>> topLags;
  const TempogramTempo(this.bpm, this.lagFrames, this.topLags);
}

/// `librosa.feature.tempo(onset_envelope=env, sr, hop_length=hop,
/// start_bpm=120, std_bpm=1, ac_size=8, max_tempo=320)`.
TempogramTempo tempoFromTempogram(
  Float64List env, {
  required int sampleRate,
  required int hop,
  double startBpm = 120.0,
  double stdBpm = 1.0,
  double acSizeSeconds = 8.0,
  double maxTempo = 320.0,
}) {
  final n = env.length;
  // librosa time_to_frames: int(ac_size * sr) // hop  (floor, not round)
  final winLength = ((acSizeSeconds * sampleRate).toInt()) ~/ hop;
  if (winLength < 2 || n == 0) {
    return const TempogramTempo(0.0, -1, []);
  }
  final half = winLength ~/ 2;

  // np.pad(mode='linear_ramp', end_values=[0, 0])
  final padded = Float64List(n + 2 * half);
  final x0 = env[0];
  final x1 = env[n - 1];
  for (var i = 0; i < half; i++) {
    padded[i] = x0 * i / half;
  }
  padded.setRange(half, half + n, env);
  for (var i = 0; i < half; i++) {
    padded[half + n + i] = x1 * (half - 1 - i) / half;
  }

  final win = hannPeriodic(winLength);
  final fftSize = nextPow2(2 * winLength - 1);
  final plan = FftPlan(fftSize);
  final buf = Float64x2List(fftSize);
  final acSum = Float64List(winLength);

  for (var t = 0; t < n; t++) {
    for (var i = 0; i < winLength; i++) {
      buf[i] = Float64x2(padded[t + i] * win[i], 0.0);
    }
    for (var i = winLength; i < fftSize; i++) {
      buf[i] = Float64x2.zero();
    }
    plan.forwardInPlace(buf);
    for (var k = 0; k < fftSize; k++) {
      final c = buf[k];
      buf[k] = Float64x2(c.x * c.x + c.y * c.y, 0.0);
    }
    final raw = plan.inverseRealInPlace(buf);
    var maxAbs = 0.0;
    for (var lag = 0; lag < winLength; lag++) {
      final a = raw[lag].abs();
      if (a > maxAbs) maxAbs = a;
    }
    if (maxAbs > 0) {
      for (var lag = 0; lag < winLength; lag++) {
        acSum[lag] += raw[lag] / maxAbs;
      }
    }
  }
  for (var lag = 0; lag < winLength; lag++) {
    acSum[lag] /= n;
  }

  // tempo grid: bpms[0] = inf, bpms[i] = 60*sr/(hop*i)
  final frameRate = sampleRate / hop;
  final log2Start = math.log(startBpm) / math.ln2;
  var bestLag = -1;
  var bestScore = double.negativeInfinity;
  final scores = <int, double>{};
  for (var i = 1; i < winLength; i++) {
    final bpm = 60.0 * frameRate / i;
    if (bpm >= maxTempo) continue;
    final log2Bpm = math.log(bpm) / math.ln2;
    final z = (log2Bpm - log2Start) / stdBpm;
    final logPrior = -0.5 * z * z;
    final ac = acSum[i] < 0 ? 0.0 : acSum[i];
    final score = math.log(1.0 + 1e6 * ac) + logPrior;
    scores[i] = score;
    if (score > bestScore) {
      bestScore = score;
      bestLag = i;
    }
  }
  if (bestLag < 0) return const TempogramTempo(0.0, -1, []);
  final top = scores.entries.toList()
    ..sort((a, b) => b.value.compareTo(a.value));
  final bpm = 60.0 * frameRate / bestLag;
  return TempogramTempo(bpm, bestLag, top.take(8).toList());
}

/// Round to the nearest float32 value (Python's onset envelope and all librosa
/// `__beat_tracker` work arrays are float32). The distinction matters: near
/// silence the float32 localscore underflows to exactly 0.0, which is what
/// `__trim_beats(trim=False)` uses to drop spurious leading beats.
double _f32(double v) {
  _f32Buf[0] = v;
  return _f32Buf[0];
}

final Float32List _f32Buf = Float32List(1);

/// Port of `librosa.beat.__beat_tracker` (Ellis dynamic programming).
///
/// [trim] maps to librosa's `trim` argument; the engine calls it with
/// `trim=False`.
List<int> trackBeats(
  Float64List env,
  double bpm, {
  required int sampleRate,
  required int hop,
  double tightness = 100.0,
  bool trim = false,
}) {
  final n = env.length;
  if (n == 0 || bpm <= 0) return <int>[];
  final fps = math.max(1, rintHalfEven(sampleRate / hop * 60.0 / bpm));
  final fpb = fps.toDouble();

  // __normalize_onsets: divide by the sample std (ddof=1), float32 result
  final std = stdDdof1(env);
  const tiny32 = 1.1754943508222875e-38; // np.finfo(np.float32).tiny
  final norm = Float64List(n);
  final denom = _f32(std + tiny32);
  for (var i = 0; i < n; i++) {
    norm[i] = _f32(env[i] / denom);
  }

  // localscore: same-mode convolution with a Gaussian (sigma = fpb/32),
  // accumulated in float64 and stored back as float32 like librosa
  final k = 2 * fps + 1;
  final window = Float64List(k);
  for (var j = 0; j < k; j++) {
    final off = (j - fps) * 32.0 / fpb;
    window[j] = math.exp(-0.5 * off * off);
  }
  final local = Float64List(n);
  var localMax = 0.0;
  final halfK = k ~/ 2;
  for (var i = 0; i < n; i++) {
    var acc = 0.0;
    final lo = math.max(0, i + halfK - n + 1);
    final hi = math.min(i + halfK, k);
    for (var kk = lo; kk < hi; kk++) {
      acc = _f32(acc + window[kk] * norm[i + halfK - kk]);
    }
    local[i] = acc;
    if (acc > localMax) localMax = acc;
  }

  // __beat_track_dp (cumscore is float32 like the input envelope)
  final backlink = Int32List(n)..fillRange(0, n, -1);
  final cumscore = Float64List(n);
  final scoreThresh = 0.01 * localMax;
  final halfFpb = rintHalfEven(fpb / 2.0);
  final logFpb = math.log(fpb);
  var firstBeat = true;
  backlink[0] = -1;
  cumscore[0] = local[0];
  for (var i = 0; i < n; i++) {
    var bestScore = double.negativeInfinity;
    var beatLoc = -1;
    final start = i - halfFpb;
    final stop = (i - 2 * fpb - 1).truncate();
    for (var loc = start; loc > stop; loc--) {
      if (loc < 0) break;
      final diff = math.log((i - loc).toDouble()) - logFpb;
      final score = cumscore[loc] - tightness * diff * diff;
      if (score > bestScore) {
        bestScore = score;
        beatLoc = loc;
      }
    }
    if (beatLoc >= 0) {
      cumscore[i] = _f32(local[i] + bestScore);
    } else {
      cumscore[i] = local[i];
    }
    if (firstBeat && local[i] < scoreThresh) {
      backlink[i] = -1;
    } else {
      backlink[i] = beatLoc;
      firstBeat = false;
    }
  }

  // __last_beat: last local maximum above half the median of local maxima
  final isMax = List<bool>.filled(n, false);
  for (var i = 1; i < n - 1; i++) {
    isMax[i] = cumscore[i] > cumscore[i - 1] && cumscore[i] >= cumscore[i + 1];
  }
  if (n >= 2) isMax[n - 1] = cumscore[n - 1] > cumscore[n - 2];
  final maxima = <double>[];
  for (var i = 0; i < n; i++) {
    if (isMax[i]) maxima.add(cumscore[i]);
  }
  final med = maxima.isEmpty ? 0.0 : medianOfList(maxima);
  final threshold = 0.5 * med;
  var tail = n - 1;
  for (var i = n - 1; i >= 0; i--) {
    if (isMax[i] && cumscore[i] >= threshold) {
      tail = i;
      break;
    }
  }

  final beats = List<bool>.filled(n, false);
  var cursor = tail;
  while (cursor >= 0) {
    beats[cursor] = true;
    cursor = backlink[cursor];
  }

  // __trim_beats
  var trimThreshold = 0.0;
  if (trim) {
    final idx = <int>[];
    for (var i = 0; i < n; i++) {
      if (beats[i]) idx.add(i);
    }
    if (idx.isNotEmpty) {
      // smooth_boe = np.convolve(localscore[beats], hanning(5))
      //              [2 : len(localscore)+2]
      final w = hannSymmetric(5);
      final convLen = idx.length + 4;
      final conv = Float64List(convLen);
      for (var a = 0; a < idx.length; a++) {
        final la = local[idx[a]];
        for (var b = 0; b < 5; b++) {
          conv[a + b] += la * w[b];
        }
      }
      final end = math.min(convLen, n + 2);
      var acc = 0.0;
      var cnt = 0;
      for (var i = 2; i < end; i++) {
        acc += conv[i] * conv[i];
        cnt++;
      }
      trimThreshold = cnt == 0 ? 0.0 : 0.5 * math.sqrt(acc / cnt);
    }
  }
  var i = 0;
  while (i < n && local[i] <= trimThreshold) {
    beats[i] = false;
    i++;
  }
  var j = n - 1;
  while (j >= 0 && local[j] <= trimThreshold) {
    beats[j] = false;
    j--;
  }

  final frames = <int>[];
  for (var i = 0; i < n; i++) {
    if (beats[i]) frames.add(i);
  }
  return frames;
}

/// Port of `engine/analysis.py::estimate_tempo`.
///
/// DP beat tracker (Ellis) BPM plus octave/half-octave disambiguation folded
/// into [minBpm]..[maxBpm], with "triplet / dotted" ambiguity reporting.
Map<String, dynamic> estimateTempo(
  Float64List env,
  int sr, {
  int hop = 512,
  double minBpm = 70.0,
  double maxBpm = 180.0,
}) {
  final tg = tempoFromTempogram(env, sampleRate: sr, hop: hop);
  final bpmRaw = tg.bpm;
  final beatFrames = trackBeats(
    env,
    bpmRaw,
    sampleRate: sr,
    hop: hop,
    tightness: 100.0,
    trim: false,
  );

  final cands = <double, double>{};
  for (final mult in const [0.25, 0.5, 1.0, 2.0, 4.0]) {
    var b = bpmRaw * mult;
    if (b <= 0) continue;
    var fold = 1.0;
    while (b < minBpm) {
      b *= 2.0;
      fold *= 0.5;
    }
    while (b > maxBpm) {
      b /= 2.0;
      fold *= 0.5;
    }
    final key = roundN(b, 6);
    cands[key] = math.max(cands[key] ?? 0.0, fold);
  }

  // global onset autocorrelation (unbounded), lag in frames
  var envMean = 0.0;
  for (final v in env) {
    envMean += v;
  }
  envMean /= env.length;
  final e = Float64List(env.length);
  for (var i = 0; i < env.length; i++) {
    e[i] = env[i] - envMean;
  }
  final ac = autocorrelate(e);
  final ac0 = ac[0] + 1e-12;

  double acAt(double bpm) {
    final lag = rintHalfEven(60.0 * sr / (hop * bpm));
    if (lag <= 0 || lag >= ac.length) return 0.0;
    return ac[lag] / ac0;
  }

  final scored = <List<double>>[];
  for (final entry in cands.entries) {
    scored.add([entry.value * acAt(entry.key), entry.key]);
  }
  scored.sort((a, b) {
    final c = b[0].compareTo(a[0]);
    return c != 0 ? c : b[1].compareTo(a[1]);
  });
  final bestScore = scored.isEmpty ? 1e-12 : scored[0][0] + 1e-12;
  var bpm = scored.isEmpty ? bpmRaw : scored[0][1];
  while (bpm < minBpm) {
    bpm *= 2.0;
  }
  while (bpm > maxBpm) {
    bpm /= 2.0;
  }

  // non-octave competing interpretations (only reported)
  final ambiguity = <Map<String, dynamic>>[];
  for (final nd in const [
    [4, 3],
    [3, 2],
    [3, 4],
    [2, 3],
    [5, 4],
    [4, 5],
  ]) {
    var b = bpmRaw * nd[0] / nd[1];
    while (b < minBpm) {
      b *= 2.0;
    }
    while (b > maxBpm) {
      b /= 2.0;
    }
    if ((b - bpm).abs() < 1e-6) continue;
    final s = acAt(b);
    ambiguity.add({
      'bpm': roundN(b, 4),
      'ratio': roundN(nd[0] / nd[1], 4),
      'ac': roundN(s, 4),
      'vs_best': roundN(s / bestScore, 3),
    });
  }
  ambiguity.sort((a, b) => (b['ac'] as double).compareTo(a['ac'] as double));
  final topAmb = ambiguity.isEmpty ? null : ambiguity[0];
  var tempoConf = 1.0;
  if (topAmb != null) {
    tempoConf = clipNum(1.0 - (topAmb['vs_best'] as double), 0.0, 1.0);
  }
  final ambiguous = topAmb != null && (topAmb['vs_best'] as double) > 0.85;

  double hit;
  if (beatFrames.isNotEmpty) {
    var sum = 0.0;
    for (final f in beatFrames) {
      final idx = f < 0 ? 0 : (f >= env.length ? env.length - 1 : f);
      sum += env[idx];
    }
    hit = (sum / beatFrames.length) / (envMean + 1e-9);
  } else {
    hit = 0.0;
  }

  return {
    'bpm': bpm,
    'bpm_beat_track': bpmRaw,
    'beat_hit_ratio': hit,
    'candidates': [
      for (final s in scored.take(4)) {'bpm': s[1], 'score': s[0]},
    ],
    'ambiguity_candidates': ambiguity.take(4).toList(),
    'tempo_conf': roundN(tempoConf, 4),
    'ambiguous': ambiguous,
    'octave_fold': (bpm - bpmRaw).abs() > 1e-6,
    'beat_frames': beatFrames,
  };
}

/// Port of `engine/analysis.py::refine_beats`: parabolic interpolation of the
/// onset envelope around each DP beat frame (+-1 frame), returns seconds.
Float64List refineBeats(
  Float64List env,
  List<int> beatFrames,
  int sr, {
  int hop = 512,
}) {
  final n = env.length;
  final out = Float64List(beatFrames.length);
  for (var i = 0; i < beatFrames.length; i++) {
    final f = beatFrames[i];
    var off = 0.0;
    if (f >= 1 && f <= n - 2) {
      final a = env[f - 1], b = env[f], c = env[f + 1];
      final denom = a - 2.0 * b + c;
      if (denom.abs() > 1e-12) {
        off = clipNum(0.5 * (a - c) / denom, -0.5, 0.5);
      }
    }
    out[i] = (f + off) * hop / sr.toDouble();
  }
  return out;
}

/// Port of `engine/analysis.py::extrapolate_beats`: extend a beat grid to
/// [0, duration] using the local period at each end.
Float64List extrapolateBeats(
  Float64List beatsS,
  double duration,
  double period,
) {
  if (beatsS.isEmpty) return Float64List(0);
  final core = Float64List.fromList(beatsS);
  final d = <double>[];
  for (var i = 1; i < core.length; i++) {
    final v = core[i] - core[i - 1];
    if (v > 0.15 && v < 1.5) d.add(v);
  }
  double prePeriod, postPeriod;
  if (d.length >= 2) {
    final head = d.take(8).toList();
    final tail = d.sublist(math.max(0, d.length - 8));
    prePeriod = medianOfList(head);
    postPeriod = medianOfList(tail);
  } else {
    prePeriod = period;
    postPeriod = period;
  }
  prePeriod = math.max(prePeriod, 1e-3);
  postPeriod = math.max(postPeriod, 1e-3);

  final pre = <double>[];
  var t = core[0] - prePeriod;
  while (t >= -1e-6) {
    pre.add(t);
    t -= prePeriod;
  }
  final post = <double>[];
  t = core[core.length - 1] + postPeriod;
  while (t <= duration + 1e-6) {
    post.add(t);
    t += postPeriod;
  }
  final out = Float64List(pre.length + core.length + post.length);
  var o = 0;
  for (var i = pre.length - 1; i >= 0; i--) {
    out[o++] = pre[i];
  }
  out.setRange(o, o + core.length, core);
  o += core.length;
  for (final v in post) {
    out[o++] = v;
  }
  return out;
}

/// Port of `engine/analysis.py::regularize_beats`: robust weighted least
/// squares fit `t_i ~= t0 + P*i` (5 IRLS iterations), with rejection if the
/// fitted period deviates or the residuals are large.
Map<String, dynamic> regularizeBeats(
  Float64List beatsS,
  double periodHint, {
  double maxDevRatio = 0.03,
}) {
  final t = Float64List.fromList(beatsS);
  if (t.length < 16) {
    return {
      'beats': t,
      'regularized': false,
      'reason': 'too_few_beats',
      'period_s': periodHint,
      'residual_rms_ms': 0.0,
      'max_dev_ms': 0.0,
    };
  }
  final n = t.length;
  final idx = Float64List(n);
  for (var i = 0; i < n; i++) {
    idx[i] = i.toDouble();
  }
  final w = Float64List(n)..fillRange(0, n, 1.0);
  var p = periodHint;
  var t0 = t[0];
  for (var it = 0; it < 5; it++) {
    // weighted least squares for [P, t0]: minimise sum w^2 (t_i - P*i - t0)^2
    var sw = 0.0, swx = 0.0, swy = 0.0, swxx = 0.0, swxy = 0.0;
    for (var i = 0; i < n; i++) {
      final wi = w[i] * w[i];
      final x = idx[i], y = t[i];
      sw += wi;
      swx += wi * x;
      swy += wi * y;
      swxx += wi * x * x;
      swxy += wi * x * y;
    }
    final det = sw * swxx - swx * swx;
    if (det.abs() < 1e-300) break;
    p = (sw * swxy - swx * swy) / det;
    t0 = (swxx * swy - swx * swxy) / det;
    if (!p.isFinite || p.abs() < 1e-3) break;
    final res = Float64List(n);
    for (var i = 0; i < n; i++) {
      res[i] = t[i] - (t0 + p * idx[i]);
    }
    final med = medianOf(res);
    final absDev = Float64List(n);
    for (var i = 0; i < n; i++) {
      absDev[i] = (res[i] - med).abs();
    }
    final mad = medianOf(absDev) + 1e-6;
    for (var i = 0; i < n; i++) {
      w[i] = clipNum((res[i] - med).abs() < 3.0 * mad ? 1.0 : 0.0, 0.05, 1.0);
    }
  }
  final out = Float64List(n);
  var sq = 0.0;
  var maxDev = 0.0;
  for (var i = 0; i < n; i++) {
    out[i] = t0 + p * idx[i];
    final r = t[i] - out[i];
    sq += r * r;
    final a = r.abs();
    if (a > maxDev) maxDev = a;
  }
  final rmsMs = math.sqrt(sq / n) * 1000.0;
  final maxDevMs = maxDev * 1000.0;
  final ok =
      (p / math.max(periodHint, 1e-6) - 1.0).abs() <= maxDevRatio &&
      maxDevMs <= 120.0 &&
      rmsMs <= 40.0;
  return {
    'beats': ok ? out : t,
    'regularized': ok,
    'period_s': p,
    't0': t0,
    'residual_rms_ms': roundN(rmsMs, 2),
    'max_dev_ms': roundN(maxDevMs, 2),
    'reason': ok ? null : 'residual_too_large',
  };
}

/// Port of `engine/analysis.py::beat_period` (median inter-beat interval).
double beatPeriod(Float64List beatsS) {
  if (beatsS.length < 2) return 0.5;
  final d = <double>[];
  for (var i = 1; i < beatsS.length; i++) {
    final v = beatsS[i] - beatsS[i - 1];
    if (v > 0.15 && v < 1.5) d.add(v);
  }
  if (d.isEmpty) return 0.5;
  return medianOfList(d);
}
