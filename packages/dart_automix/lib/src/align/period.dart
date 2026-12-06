import 'dart:math' as math;
import 'dart:typed_data';

import '../core/biquad.dart';
import '../core/dsp_math.dart';
import '../core/fft.dart';

/// numpy `np.rint` (round half to even).
int _rintHalfEven(double v) {
  final f = v.floorToDouble();
  final diff = v - f;
  if (diff < 0.5) return f.toInt();
  if (diff > 0.5) return f.toInt() + 1;
  final fi = f.toInt();
  return fi.isEven ? fi : fi + 1;
}

/// Symmetric Kaiser window, matching `np.kaiser(n, beta)`.
Float64List _kaiserWindow(int n, double beta) {
  final w = Float64List(n);
  if (n == 1) {
    w[0] = 1.0;
    return w;
  }
  final den = _besselI0(beta);
  for (var i = 0; i < n; i++) {
    final r = 2.0 * i / (n - 1) - 1.0;
    final v = 1.0 - r * r;
    w[i] = v <= 0 ? 0.0 : _besselI0(beta * math.sqrt(v)) / den;
  }
  return w;
}

double _besselI0(double x) {
  final ax = x.abs();
  var sum = 1.0;
  var term = 1.0;
  final y = ax * ax / 4.0;
  for (var k = 1; k < 60; k++) {
    term *= y / (k * k);
    sum += term;
    if (term < 1e-18 * sum) break;
  }
  return sum;
}

/// `scipy.signal.firwin(numTaps, cutoff, window=('kaiser', 5.0), scale=True)`
/// for a low-pass filter (`cutoff` normalised to the Nyquist frequency).
Float64List _firwinLowpass(int numTaps, double cutoff) {
  final win = _kaiserWindow(numTaps, 5.0);
  final h = Float64List(numTaps);
  final alpha = 0.5 * (numTaps - 1);
  var sum = 0.0;
  for (var i = 0; i < numTaps; i++) {
    final m = i - alpha;
    final arg = math.pi * m * cutoff;
    final s = m == 0.0 ? 1.0 : math.sin(arg) / arg;
    h[i] = s * win[i];
    sum += h[i];
  }
  if (sum != 0.0) {
    for (var i = 0; i < numTaps; i++) {
      h[i] /= sum;
    }
  }
  return h;
}

/// Exact port of `scipy.signal.resample_poly(x, up, 1, window=('kaiser', 5.0),
/// padtype='constant')` (the call `engine/align.py::period_by_ac` makes).
///
/// A generic windowed-sinc resampler is *not* good enough here: the AC of the
/// up-sampled onset envelope is smoothed by the filter's own autocorrelation,
/// and the engine's numbers depend on the exact 161-tap Kaiser(beta=5) kernel.
Float64List resamplePolyUp(Float64List x, int up) {
  final n = x.length;
  if (up <= 1 || n == 0) return Float64List.fromList(x);
  const halfLen = 80; // 10 * max(up, down) for up=8
  final taps = 2 * halfLen + 1;
  final fir = _firwinLowpass(taps, 1.0 / up);
  // resample_poly: n_pre_pad = down - half_len % down = 1, n_pre_remove = 81
  const nPrePad = 1;
  const nPreRemove = halfLen + nPrePad; // down = 1
  final h = Float64List(taps + nPrePad);
  for (var i = 0; i < taps; i++) {
    h[i + nPrePad] = fir[i] * up;
  }
  final hTaps = taps + nPrePad; // 162
  final nOut = n * up;
  final out = Float64List(nOut);
  for (var k = 0; k < nOut; k++) {
    // y[k] = sum_i h[k + nPreRemove - up*i] * x[i]
    final int base = k + nPreRemove;
    var iLo = ((base - hTaps + 1) / up).ceil();
    if (iLo < 0) iLo = 0;
    var iHi = (base / up).floor();
    if (iHi > n - 1) iHi = n - 1;
    var acc = 0.0;
    for (var i = iLo; i <= iHi; i++) {
      acc += h[base - up * i] * x[i];
    }
    out[k] = acc;
  }
  return out;
}

/// scipy.signal.resample_poly(x, up, 1) replacement (only the integer
/// up-sampling case is needed by `periodByAc`).
Float64List _resampleUp(Float64List x, int up) {
  if (up <= 1 || x.isEmpty) return Float64List.fromList(x);
  return resamplePolyUp(x, up);
}

/// Port of `engine/align.py::period_by_ac`.
///
/// Autocorrelation period estimate on an 8x up-sampled onset envelope
/// (23 ms frame quantization would otherwise snap the AC peak to whole
/// frames, i.e. +-2.4 BPM), refined by parabolic interpolation. Also checks
/// the 2x lag for a half-tempo subharmonic.
Map<String, dynamic> periodByAc(
  Float64List onset,
  double dt,
  double pHint, {
  double span = 0.15,
  int up = 8,
}) {
  var e = Float64List.fromList(onset);
  if (e.length < 64 || dt <= 0) {
    return {'period_s': pHint, 'ac': 0.0, 'confidence': 0.0, 'ok': false};
  }
  final u = math.max(1, up);
  var dt2 = dt;
  final mean = meanOf(e);
  final centred = Float64List(e.length);
  for (var i = 0; i < e.length; i++) {
    centred[i] = e[i] - mean;
  }
  if (u > 1) {
    e = _resampleUp(centred, u);
    dt2 = dt / u;
  } else {
    e = centred;
  }

  // fftconvolve(e, e[::-1], 'full')[len(e)-1:]  ==  autocorrelation k=0..n-1
  final ac = autocorrelate(e);
  final ac0 = ac[0] + 1e-12;
  for (var i = 0; i < ac.length; i++) {
    ac[i] = ac[i] / ac0;
  }

  // (period_s, ac_value) or null
  List<double>? peakIn(double lo, double hi) {
    if (ac.length <= 2) return null;
    var bestK = -1;
    var bestV = double.negativeInfinity;
    for (var k = 2; k < ac.length; k++) {
      final lag = k * dt2;
      if (lag < lo) continue;
      if (lag > hi) break;
      if (ac[k] > bestV) {
        bestV = ac[k];
        bestK = k;
      }
    }
    if (bestK < 0) return null;
    var frac = 0.0;
    final k = bestK;
    if (k > 0 && k < ac.length - 1) {
      final den = ac[k - 1] - 2.0 * ac[k] + ac[k + 1];
      if (den.abs() > 1e-12) {
        frac = clipNum(0.5 * (ac[k - 1] - ac[k + 1]) / den, -0.5, 0.5);
      }
    }
    return [(k + frac) * dt2, ac[k]];
  }

  final r1 = peakIn(pHint * (1 - span), pHint * (1 + span));
  final r2 = peakIn(2 * pHint * (1 - span), 2 * pHint * (1 + span));
  if (r1 == null) {
    return {'period_s': pHint, 'ac': 0.0, 'confidence': 0.0, 'ok': false};
  }
  final p1 = r1[0], a1 = r1[1];
  final p2 = r2 != null ? r2[0] : 0.0;
  final a2 = r2 != null ? r2[1] : 0.0;
  if (a2 > a1 * 1.6) {
    return {
      'period_s': p2,
      'ac': a2,
      'confidence': clipNum(a2, 0.0, 1.0),
      'subharmonic': true,
      'ok': true,
    };
  }
  return {
    'period_s': p1,
    'ac': a1,
    'confidence': clipNum(a1, 0.0, 1.0),
    'subharmonic': false,
    'ok': true,
  };
}

/// Port of `engine/align.py::robust_period`.
///
/// Median period across the whole song plus 20 s windows (step 10 s), with a
/// spread test that flags genuine tempo drift.
Map<String, dynamic> robustPeriod(
  Float64List env,
  int sr,
  int hop,
  double pHint, {
  double winS = 20.0,
  double stepS = 10.0,
  double span = 0.12,
  double minAc = 0.12,
}) {
  final dt = hop / sr.toDouble();
  final n = env.length;
  final win = _rintHalfEven(winS / dt);
  final step = math.max(1, _rintHalfEven(stepS / dt));
  final periods = <double>[];
  final acs = <double>[];

  final full = periodByAc(env, dt, pHint, span: span);
  if (full['ok'] == true && (full['ac'] as double) >= minAc) {
    periods.add(full['period_s'] as double);
    acs.add(full['ac'] as double);
  }
  if (n > win + step) {
    for (var s = 0; s <= n - win; s += step) {
      final r = periodByAc(
        Float64List.sublistView(env, s, s + win),
        dt,
        pHint,
        span: span,
      );
      if (r['ok'] == true && (r['ac'] as double) >= minAc) {
        periods.add(r['period_s'] as double);
        acs.add(r['ac'] as double);
      }
    }
  }
  if (periods.length < 2) {
    return {
      'ok': false,
      'period_s': pHint,
      'ac': 0.0,
      'n_windows': periods.length,
      'spread': 1.0,
    };
  }
  final p = Float64List.fromList(periods);
  var med = medianOf(p);
  final keep = <double>[];
  for (final v in periods) {
    if ((v / med - 1.0).abs() <= 0.01) keep.add(v);
  }
  if (keep.length >= 2) {
    med = medianOfList(keep);
  }
  double spread;
  if (keep.length >= 2) {
    var lo = keep[0], hi = keep[0];
    for (final v in keep) {
      if (v < lo) lo = v;
      if (v > hi) hi = v;
    }
    spread = (hi - lo) / med;
  } else {
    spread = 1.0;
  }
  return {
    'ok': spread <= 0.03,
    'period_s': med,
    'ac': medianOfList(acs),
    'n_windows': periods.length,
    'spread': roundN(spread, 5),
    'periods': [for (final x in periods) roundN(x, 5)],
  };
}

// --------------------------------------------------------------------------- //
// comb search (engine/align.py::measure_local_period + low_energy_onsets)
// --------------------------------------------------------------------------- //

const double _lowLo = 30.0;
const double _lowHi = 120.0;

/// `engine/align.py::bandpass` for a planar channel list: 30-120 Hz
/// zero-phase Butterworth order 4, then channel mean.
Float64List _bandpassMono(List<Float64List> channels, int sr) {
  final nyq = sr / 2.0;
  final hi = math.min(_lowHi, nyq * 0.99);
  final sos = butterBandSos(4, _lowLo / nyq, hi / nyq);
  final n = channels.isEmpty ? 0 : channels[0].length;
  if (channels.length == 1) {
    return sosFiltFilt(sos, channels[0]);
  }
  final out = Float64List(n);
  for (final ch in channels) {
    final y = sosFiltFilt(sos, ch);
    for (var i = 0; i < n; i++) {
      out[i] += y[i];
    }
  }
  final inv = 1.0 / channels.length;
  for (var i = 0; i < n; i++) {
    out[i] *= inv;
  }
  return out;
}

/// `engine/align.py::low_onset_envelope` with hop_ms=1: RMS energy per 1 ms
/// frame, half-wave rectified first difference, 5-tap boxcar smoothing.
({Float64List onset, double dt, Float64List energy}) _lowEnergyOnsets(
  List<Float64List> channels,
  int sr, {
  double hopMs = 1.0,
}) {
  final y = _bandpassMono(channels, sr);
  final hop = math.max(1, _rintHalfEven(hopMs * sr / 1000.0));
  final n = y.length ~/ hop;
  final dt = hop / sr.toDouble();
  if (n < 4) {
    final env = Float64List(math.max(n, 1));
    return (onset: env, dt: dt, energy: Float64List(math.max(n, 1)));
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
  final env = Float64List(n);
  for (var i = 0; i < n; i++) {
    final d = i == 0 ? energy[0] : energy[i] - energy[i - 1];
    env[i] = d > 0 ? d : 0.0;
  }
  const k = 5;
  if (n >= k) {
    final kernel = Float64List(k);
    for (var i = 0; i < k; i++) {
      kernel[i] = 1.0 / k;
    }
    final smooth = convolveSame(env, kernel);
    return (onset: smooth, dt: dt, energy: energy);
  }
  return (onset: env, dt: dt, energy: energy);
}

/// Port of `engine/align.py::measure_local_period`.
///
/// Comb search for the most likely beat period inside
/// `tCenter +- halfWindowS`: for each candidate period P and phase phi,
/// average the 1 ms low-band onset envelope at `phi + k*P`; keep the best.
/// Much finer than the `60*sr/(hop*lag)` BPM grid.
Map<String, dynamic> measureLocalPeriod(
  List<Float64List> x,
  int sr,
  double tCenter, {
  double halfWindowS = 15.0,
  double pHint = 0.45,
  double pSpan = 0.06,
  double hopMs = 1.0,
  int nP = 220,
  int nPhi = 8,
}) {
  final len = x.isEmpty ? 0 : x[0].length;
  final dur = len / sr.toDouble();
  var lo = math.max(0.0, tCenter - halfWindowS);
  final hi = math.min(dur, tCenter + halfWindowS);
  if (hi - lo < 4.0) {
    lo = math.max(0.0, hi - 4.0);
  }
  final i0 = (lo * sr).toInt();
  final i1 = (hi * sr).toInt();
  final seg = [
    for (final ch in x)
      Float64List.sublistView(
        ch,
        i0.clamp(0, ch.length).toInt(),
        i1.clamp(0, ch.length).toInt(),
      ),
  ];
  final r = _lowEnergyOnsets(seg, sr, hopMs: hopMs);
  final onset = r.onset;
  final dt = r.dt;
  final winS = [roundN(lo, 3), roundN(hi, 3)];
  if (onset.length < 64) {
    return {
      'period_s': pHint,
      'bpm': 60.0 / pHint,
      'phase_s': 0.0,
      'score': 0.0,
      'window_s': winS,
      'n_beats': 0,
    };
  }
  final pmin = pHint * (1.0 - pSpan);
  final pmax = pHint * (1.0 + pSpan);
  final totalT = onset.length * dt;
  var bestScore = -1.0;
  var bestP = pHint;
  var bestPhase = 0.0;
  final grid = linspace(pmin, pmax, nP);
  final counts = Int32List(nPhi);
  final sums = Float64List(nPhi);
  for (final p in grid) {
    final k = (totalT / p).truncate();
    if (k < 6) continue;
    var minCnt = 1 << 30;
    for (var ph = 0; ph < nPhi; ph++) {
      final phase = ph * (p / nPhi);
      var cnt = 0;
      var sum = 0.0;
      for (var j = 0; j < k; j++) {
        final kk = _rintHalfEven((phase + j * p) / dt);
        if (kk < 0 || kk >= onset.length) continue;
        sum += onset[kk];
        cnt++;
      }
      counts[ph] = cnt;
      sums[ph] = sum;
      if (cnt < minCnt) minCnt = cnt;
    }
    if (minCnt < 6) continue;
    for (var ph = 0; ph < nPhi; ph++) {
      final score = sums[ph] / counts[ph];
      if (score > bestScore) {
        bestScore = score;
        bestP = p;
        bestPhase = ph * (p / nPhi);
      }
    }
  }
  return {
    'period_s': bestP,
    'bpm': 60.0 / bestP,
    'phase_s': bestPhase,
    'score': bestScore,
    'window_s': winS,
    'n_beats': (hi - lo) ~/ bestP,
  };
}
