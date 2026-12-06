import 'dart:math' as math;
import 'dart:typed_data';

import '../core/audio_buffer.dart';
import '../core/biquad.dart';
import '../core/dsp_math.dart';
import '../core/resample.dart';

/// Alignment helpers ported from `engine/align.py` (the subset the renderer
/// uses; the tempo/period search lives in `period.dart`, owned by analysis).
///
/// Conventions:
///   * the 30–120 Hz band is filtered **per channel** and then averaged to mono
///     (same as the Python reference);
///   * all onsets are 1 ms-hop energy slopes, `onset[i]` at `i * dt` seconds;
///   * `snapToOnset` / `snapBeats` only use single-track information — never
///     cross-track waveform correlation.

const double lowLo = 30.0;
const double lowHi = 120.0;
const int lagFs = 1000; // working sample rate of the 1 kHz low band

/// scipy.signal.butter(order, [lo, hi], btype='band', output='sos') +
/// sosfiltfilt (zero-phase). Returns the same shape as [x].
AudioBuffer bandpass(
  AudioBuffer x,
  int sr, {
  double lo = lowLo,
  double hi = lowHi,
  int order = 4,
}) {
  final nyq = sr / 2.0;
  final h = math.min(hi, nyq * 0.99);
  final sos = butterBandSos(order, lo / nyq, h / nyq);
  final out = <Float64List>[];
  for (final ch in x.channels) {
    out.add(sosFiltFilt(sos, ch));
  }
  return AudioBuffer(sr, out);
}

/// 30–120 Hz band-pass + mono + resample to [targetSr] (1000 Hz by default):
/// the working signal for fine lag / drift style alignment.
Float64List lowMono1k(AudioBuffer x, int sr, {int targetSr = lagFs}) {
  var y = bandpass(x, sr).mono;
  if (sr != targetSr) {
    final g = _gcd(targetSr, sr);
    y = resamplePoly(y, targetSr ~/ g, sr ~/ g);
  }
  return y;
}

/// 30–120 Hz energy envelope + positive-difference onset (1 ms hop).
class LowOnsetSeries {
  final Float64List onset;
  final Float64List energy;
  final double dt;

  const LowOnsetSeries(this.onset, this.energy, this.dt);

  int get length => onset.length;
}

/// `engine/align.py::low_energy_onsets`: band-pass, mono, frame RMS, positive
/// diff, 3-tap `[0.25, 0.5, 0.25]` smoothing.
LowOnsetSeries lowEnergyOnsets(AudioBuffer x, int sr, {double hopMs = 1.0}) {
  final y = bandpass(x, sr).mono;
  final hop = math.max(1, (hopMs * sr / 1000.0).round());
  final n = y.length ~/ hop;
  if (n < 8) {
    final m = math.max(n, 1);
    return LowOnsetSeries(Float64List(m), Float64List(m), hop / sr);
  }
  final energy = Float64List(n);
  for (var i = 0; i < n; i++) {
    var acc = 0.0;
    final base = i * hop;
    for (var j = 0; j < hop; j++) {
      final v = y[base + j];
      acc += v * v;
    }
    energy[i] = math.sqrt(acc / hop);
  }
  // np.diff(energy, prepend=energy[0]) -> onset[0] == 0
  final onset = Float64List(n);
  for (var i = 1; i < n; i++) {
    final d = energy[i] - energy[i - 1];
    onset[i] = d > 0.0 ? d : 0.0;
  }
  final kernel = Float64List.fromList(const [0.25, 0.5, 0.25]);
  final sm = convolveSame(onset, kernel);
  return LowOnsetSeries(sm, energy, hop / sr);
}

/// 30–120 Hz onset envelope with a 5 ms hop (coarse-lag helper; not used by
/// render, kept for parity with the reference module).
Float64List lowOnsetEnvelope(AudioBuffer x, int sr, {double hopMs = 5.0}) {
  final y = bandpass(x, sr).mono;
  final hop = math.max(1, (hopMs * sr / 1000.0).round());
  final n = y.length ~/ hop;
  if (n < 4) return Float64List(math.max(n, 1));
  final energy = Float64List(n);
  for (var i = 0; i < n; i++) {
    var acc = 0.0;
    final base = i * hop;
    for (var j = 0; j < hop; j++) {
      final v = y[base + j];
      acc += v * v;
    }
    energy[i] = math.sqrt(acc / hop);
  }
  final env = Float64List(n);
  for (var i = 1; i < n; i++) {
    final d = energy[i] - energy[i - 1];
    env[i] = d > 0.0 ? d : 0.0;
  }
  final kernel = Float64List(5)..fillRange(0, 5, 0.2);
  return convolveSame(env, kernel);
}

/// Snap a time point to a local peak of this track's 30–120 Hz onset
/// (± [radiusMs]). Returns `{t, delta_ms, snapped, strength}`.
Map<String, dynamic> snapToOnset(
  AudioBuffer x,
  int sr,
  double t, {
  double radiusMs = 25.0,
  double minStrength = 1.5,
  double hopMs = 1.0,
  LowOnsetSeries? series,
}) {
  final s = series ?? lowEnergyOnsets(x, sr, hopMs: hopMs);
  final onset = s.onset;
  final dt = s.dt;
  final i = _rint(t / dt);
  final r = math.max(1, (radiusMs / 1000.0 / dt).round());
  final lo = math.max(1, i - r);
  final hi = math.min(onset.length - 2, i + r);
  if (hi <= lo) {
    return {'t': t, 'delta_ms': 0.0, 'snapped': false, 'strength': 0.0};
  }
  var k = lo;
  var best = onset[lo];
  for (var j = lo + 1; j <= hi; j++) {
    if (onset[j] > best) {
      best = onset[j];
      k = j;
    }
  }
  final edge = (k <= lo) || (k >= hi);
  final den = onset[k - 1] - 2.0 * onset[k] + onset[k + 1];
  final frac = den.abs() > 1e-12
      ? clipNum(0.5 * (onset[k - 1] - onset[k + 1]) / den, -0.5, 0.5)
      : 0.0;
  final med = medianOf(onset.sublist(lo, hi + 1)) + 1e-12;
  final strength = onset[k] / med;
  final snapped = (!edge) && strength >= minStrength;
  var delta = snapped ? (k + frac - i) * dt : 0.0;
  delta = clipNum(delta, -radiusMs / 1000.0, radiusMs / 1000.0);
  return {
    't': t + delta,
    'delta_ms': delta * 1000.0,
    'snapped': snapped,
    'strength': strength,
  };
}

/// Snap every beat of a beat list to this track's own 30–120 Hz onset peaks.
Map<String, dynamic> snapBeats(
  AudioBuffer x,
  int sr,
  List<double> beats, {
  double radiusMs = 25.0,
  double minStrength = 1.5,
  double hopMs = 1.0,
  LowOnsetSeries? series,
}) {
  if (beats.isEmpty) {
    return {'beats': <double>[], 'n_snapped': 0, 'median_abs_delta_ms': 0.0};
  }
  final s = series ?? lowEnergyOnsets(x, sr, hopMs: hopMs);
  final onset = s.onset;
  final dt = s.dt;
  final r = math.max(1, (radiusMs / 1000.0 / dt).round());
  final out = List<double>.from(beats);
  final deltas = <double>[];
  var nSnap = 0;
  for (var idx = 0; idx < beats.length; idx++) {
    final t = beats[idx];
    final j = _rint(t / dt);
    final lo = math.max(1, j - r);
    final hi = math.min(onset.length - 2, j + r);
    if (hi <= lo + 1) continue;
    var k = lo;
    var best = onset[lo];
    for (var u = lo + 1; u <= hi; u++) {
      if (onset[u] > best) {
        best = onset[u];
        k = u;
      }
    }
    if (k <= lo || k >= hi) continue;
    final med = medianOf(onset.sublist(lo, hi + 1)) + 1e-12;
    if (onset[k] / med < minStrength) continue;
    final den = onset[k - 1] - 2.0 * onset[k] + onset[k + 1];
    final frac = den.abs() > 1e-12
        ? clipNum(0.5 * (onset[k - 1] - onset[k + 1]) / den, -0.5, 0.5)
        : 0.0;
    var d = (k + frac - j) * dt;
    d = clipNum(d, -radiusMs / 1000.0, radiusMs / 1000.0);
    out[idx] = t + d;
    deltas.add(d * 1000.0);
    nSnap++;
  }
  return {
    'beats': out,
    'n_snapped': nSnap,
    'median_abs_delta_ms': deltas.isEmpty
        ? 0.0
        : roundN(medianOfList(deltas.map((d) => d.abs()).toList()), 2),
    'max_abs_delta_ms': deltas.isEmpty
        ? 0.0
        : roundN(deltas.map((d) => d.abs()).reduce(math.max), 2),
  };
}

/// Broadband (mono) energy onset envelope, 1 ms hop. Returns `(onset, dt)`.
class BroadbandOnset {
  final Float64List onset;
  final double dt;

  const BroadbandOnset(this.onset, this.dt);
}

BroadbandOnset broadbandOnset(AudioBuffer x, int sr, {double hopMs = 1.0}) {
  final y = x.mono;
  final hop = math.max(1, (hopMs * sr / 1000.0).round());
  final n = y.length ~/ hop;
  if (n < 8) {
    return BroadbandOnset(Float64List(math.max(n, 1)), hop / sr);
  }
  final energy = Float64List(n);
  for (var i = 0; i < n; i++) {
    var acc = 0.0;
    final base = i * hop;
    for (var j = 0; j < hop; j++) {
      final v = y[base + j];
      acc += v * v;
    }
    energy[i] = math.sqrt(acc / hop);
  }
  final onset = Float64List(n);
  for (var i = 1; i < n; i++) {
    final d = energy[i] - energy[i - 1];
    onset[i] = d > 0.0 ? d : 0.0;
  }
  final kernel = Float64List.fromList(const [0.25, 0.5, 0.25]);
  return BroadbandOnset(convolveSame(onset, kernel), hop / sr);
}

/// Find the offset δ (within ±[searchMs]) that makes [onset] strongest at
/// [times]; `contrast` compares that score with the half-period-shifted one.
Map<String, dynamic> phaseLock(
  Float64List onset,
  double dt,
  List<double> times, {
  double searchMs = 30.0,
  double? halfPeriod,
}) {
  if (times.length < 2 || onset.isEmpty) {
    return {'lag_ms': 0.0, 'score': 0.0, 'contrast': 0.0, 'n': times.length};
  }

  double scoreAt(double d) {
    var sum = 0.0;
    var cnt = 0;
    for (final t in times) {
      final k = _rint((t + d) / dt);
      if (k < 0 || k >= onset.length) continue;
      sum += onset[k];
      cnt++;
    }
    if (cnt < 2) return 0.0;
    return sum / cnt;
  }

  var bestD = 0.0;
  var bestS = -1.0;
  // np.arange(-search_ms, search_ms + 0.5, 1.0)
  final nSteps = (searchMs * 2.0 + 0.5 + 1e-9).floor();
  for (var i = 0; i <= nSteps; i++) {
    final dMs = -searchMs + i.toDouble();
    final s = scoreAt(dMs / 1000.0);
    if (s > bestS) {
      bestS = s;
      bestD = dMs / 1000.0;
    }
  }
  var contrast = 0.0;
  if (halfPeriod != null && halfPeriod > 0) {
    final off = scoreAt(bestD + halfPeriod / 2.0);
    contrast = bestS / (off + 1e-12);
  }
  return {
    'lag_ms': roundN(bestD * 1000.0, 2),
    'score': roundN(bestS, 5),
    'contrast': roundN(contrast, 3),
    'n': times.length,
  };
}

/// Split [times] into [nSeg] segments and phase-lock each (drift report).
Map<String, dynamic> phaseLockSegments(
  Float64List onset,
  double dt,
  List<double> times, {
  int nSeg = 4,
  double searchMs = 30.0,
  double? halfPeriod,
}) {
  if (times.length < nSeg * 2) {
    return {'lags_ms': <double>[], 'drift_ms': 0.0};
  }
  final lags = <double>[];
  for (var i = 0; i < nSeg; i++) {
    final seg = times.sublist(
      i * times.length ~/ nSeg,
      (i + 1) * times.length ~/ nSeg,
    );
    if (seg.length < 2) continue;
    final r = phaseLock(
      onset,
      dt,
      seg,
      searchMs: searchMs,
      halfPeriod: halfPeriod,
    );
    lags.add((r['lag_ms'] as num).toDouble());
  }
  if (lags.length < 2) return {'lags_ms': lags, 'drift_ms': 0.0};
  return {
    'lags_ms': lags,
    'drift_ms': roundN(lags.reduce(math.max) - lags.reduce(math.min), 2),
  };
}

/// Python/numpy `round` (banker's rounding, ties to even) as an int.
int _rint(double v) {
  if (!v.isFinite) return 0;
  final f = v.floorToDouble();
  final diff = v - f;
  if (diff < 0.5) return f.toInt();
  if (diff > 0.5) return (f + 1.0).toInt();
  // tie: round to even
  return (f.toInt().isEven) ? f.toInt() : (f + 1.0).toInt();
}

int _gcd(int a, int b) {
  var x = a;
  var y = b;
  while (y != 0) {
    final t = x % y;
    x = y;
    y = t;
  }
  return x == 0 ? 1 : x;
}
