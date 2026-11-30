import 'dart:math' as math;
import 'dart:typed_data';

import '../core/dsp_math.dart';
import 'mathx.dart';

/// Port of `engine/analysis.py::beat_features`.
///
/// Aggregates frame envelopes onto beats. For every input envelope it emits:
///   * `<name>`      - mean over the beat interval (energy / structure)
///   * `<name>_peak` - max over `beat +- peakRadius` frames (transients,
///     tolerating the +-23 ms frame quantisation of the grid)
Map<String, dynamic> beatFeatures(
  Map<String, Float64List> envs,
  Float64List beatsS,
  int sr, {
  int hop = 512,
  double period = 0.5,
  int peakRadius = 2,
}) {
  if (beatsS.isEmpty || envs.isEmpty) return <String, dynamic>{};
  final n = envs.values.first.length;
  final m = beatsS.length;
  final f = Int32List(m);
  for (var i = 0; i < m; i++) {
    var v = rintHalfEven(beatsS[i] * sr / hop);
    if (v < 0) v = 0;
    if (v > n - 1) v = n - 1;
    f[i] = v;
  }
  final fNext = Int32List(m);
  for (var i = 0; i < m - 1; i++) {
    fNext[i] = f[i + 1];
  }
  final step = math.max(1, rintHalfEven(period * sr / hop));
  fNext[m - 1] = math.min(n - 1, f[m - 1] + step);

  final out = <String, dynamic>{};
  for (final entry in envs.entries) {
    final x = entry.value;
    final vals = Float64List(m);
    for (var i = 0; i < m; i++) {
      final a = f[i];
      final b = math.max(fNext[i], a + 1);
      var sum = 0.0;
      var cnt = 0;
      for (var j = a; j < b; j++) {
        sum += x[j];
        cnt++;
      }
      vals[i] = cnt == 0 ? 0.0 : sum / cnt;
    }
    out[entry.key] = vals;
    final peaks = Float64List(m);
    for (var i = 0; i < m; i++) {
      var best = double.negativeInfinity;
      for (var d = -peakRadius; d <= peakRadius; d++) {
        var j = f[i] + d;
        if (j < 0) j = 0;
        if (j > n - 1) j = n - 1;
        if (x[j] > best) best = x[j];
      }
      peaks[i] = best;
    }
    out['${entry.key}_peak'] = peaks;
  }
  out['frame_idx'] = f;
  out['frame_idx_next'] = fNext;
  return out;
}

/// Port of `engine/analysis.py::normalize01`: 5th/95th percentile
/// normalisation with clipping.
Float64List normalize01(Float64List x) {
  final out = Float64List(x.length);
  if (x.isEmpty) return out;
  final lo = percentileOf(x, 5.0);
  final hi = percentileOf(x, 95.0);
  final den = hi - lo + 1e-12;
  for (var i = 0; i < x.length; i++) {
    out[i] = clipNum((x[i] - lo) / den, 0.0, 1.0);
  }
  return out;
}

/// Port of `engine/analysis.py::downbeat_phase`.
///
/// 4/4 assumption: score each of the 4 phases by the mean strength at its
/// downbeat positions; `conf = (S* - median) / (max - min)` clipped to 0..1.
Map<String, dynamic> downbeatPhase(Float64List strength) {
  final scores = Float64List(4);
  for (var p = 0; p < 4; p++) {
    var sum = 0.0;
    var cnt = 0;
    for (var i = p; i < strength.length; i += 4) {
      sum += strength[i];
      cnt++;
    }
    scores[p] = cnt == 0 ? 0.0 : sum / cnt;
  }
  var best = 0;
  for (var p = 1; p < 4; p++) {
    if (scores[p] > scores[best]) best = p;
  }
  final med = medianOf(scores);
  var mx = scores[0], mn = scores[0];
  for (var p = 1; p < 4; p++) {
    if (scores[p] > mx) mx = scores[p];
    if (scores[p] < mn) mn = scores[p];
  }
  final rng = mx - mn;
  final conf = clipNum((scores[best] - med) / (rng + 1e-12), 0.0, 1.0);
  return {
    'bar_phase': best,
    'scores': [for (final v in scores) v],
    'downbeat_conf': conf,
  };
}

/// Port of `engine/analysis.py::smooth_series` (median filter, size clamped to
/// the series length and forced odd).
Float64List smoothSeries(Float64List x, int k) {
  if (k <= 1 || x.length < 3) return Float64List.fromList(x);
  var size = math.min(k, (x.length ~/ 2) * 2 + 1);
  if (size.isEven) size += 1;
  return medianFilter1d(x, size);
}

/// Port of `engine/analysis.py::estimate_intro_end`: first run of 8
/// consecutive beats whose low band is above half the low median.
double estimateIntroEnd(Float64List beatsS, Float64List low, double lowMedian) {
  if (beatsS.isEmpty) return 0.0;
  final thr = 0.5 * math.max(lowMedian, 1e-9);
  const run = 8;
  final limit = math.max(0, low.length - run + 1);
  for (var i = 0; i < limit; i++) {
    var all = true;
    for (var j = 0; j < run; j++) {
      if (!(low[i + j] > thr)) {
        all = false;
        break;
      }
    }
    if (all) return beatsS[i];
  }
  return 0.0;
}

/// Port of `engine/analysis.py::estimate_outro_start`: start of the trailing
/// energy decay (smoothed full-band envelope below 0.72x median).
double estimateOutroStart(
  Float64List beatsS,
  Float64List full,
  double duration,
  double fullMedian,
) {
  if (beatsS.length < 8) return math.max(0.0, duration * 0.85);
  final smooth = smoothSeries(full, 9);
  final thr = 0.72 * math.max(fullMedian, 1e-9);
  var idx = -1;
  for (var i = smooth.length - 1; i >= 0; i--) {
    if (!(smooth[i] < thr)) {
      idx = i;
      break;
    }
  }
  if (idx < 0) return beatsS[0];
  final start = math.min(beatsS.length - 1, idx + 1);
  return beatsS[start];
}

/// Port of `engine/analysis.py::sections_from_bars`: light Foote-style
/// segmentation from bar-level log-RMS novelty peaks.
List<Map<String, dynamic>> sectionsFromBars(
  List<double> barsS,
  Float64List barFull,
) {
  if (barFull.length < 9) return <Map<String, dynamic>>[];
  final x = Float64List(barFull.length);
  for (var i = 0; i < barFull.length; i++) {
    x[i] = math.log(1.0 + barFull[i]);
  }
  final sm = smoothSeries(x, 3);
  final d = Float64List(sm.length - 1);
  var dMax = 0.0;
  for (var i = 0; i < d.length; i++) {
    d[i] = (sm[i + 1] - sm[i]).abs();
    if (d[i] > dMax) dMax = d[i];
  }
  if (dMax <= 1e-9) return <Map<String, dynamic>>[];
  final thr = percentileOf(d, 85.0);
  final cuts = <int>[];
  for (var i = 2; i < d.length - 2; i++) {
    if (d[i] >= thr && d[i] >= d[i - 1] && d[i] >= d[i + 1]) {
      if (cuts.isEmpty || (i - cuts.last) >= 4) cuts.add(i);
    }
  }
  final out = <Map<String, dynamic>>[];
  for (final i in cuts) {
    final j = math.min(barsS.length - 1, i + 1);
    out.add({
      'time_s': roundN(barsS[j], 3),
      'strength': roundN(d[i] / (dMax + 1e-12), 3),
    });
  }
  return out;
}
