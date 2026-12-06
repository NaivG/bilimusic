import 'dart:math' as math;
import 'dart:typed_data';

/// Rational polyphase resampler (windowed-sinc lowpass), a port of
/// `scipy.signal.resample_poly(x, up, down)` with scipy's defaults:
///
///   * low-pass cutoff `1 / max(up, down)` (relative to the upsampled Nyquist)
///   * Kaiser window, beta = 5
///   * half-length `10 * max(up, down)` samples in the upsampled domain
///   * output length `ceil(x.length * up / down)`
///
/// This matters for parity with the Python engine: `audio_io.true_peak_db`
/// and the look-ahead limiter both use `resample_poly(..., 4, 1)` defaults.
///
/// Also used for 48 kHz -> 22.05 kHz analysis audio, 30–120 Hz alignment
/// working signal at 1 kHz, and CQT octave downsampling.
Float64List resamplePoly(Float64List x, int up, int down, {int halfTaps = 10}) {
  if (up <= 0 || down <= 0) {
    throw ArgumentError('resamplePoly: up/down must be positive');
  }
  if (x.isEmpty) return Float64List(0);
  var u = up;
  var d = down;
  final g = _gcd(u, d);
  u ~/= g;
  d ~/= g;
  if (u == d) return Float64List.fromList(x);
  final outLen = (x.length * u + d - 1) ~/ d;
  final maxUd = math.max(u, d);
  final half = halfTaps * maxUd;
  final taps = 2 * half + 1;
  final h = Float64List(taps);
  var sum = 0.0;
  for (var i = 0; i < taps; i++) {
    final t = (i - half) / maxUd;
    final s = t == 0.0 ? 1.0 : math.sin(math.pi * t) / (math.pi * t);
    final w = _kaiser(i, taps, 5.0);
    h[i] = s / maxUd * w;
    sum += h[i];
  }
  if (sum.abs() > 1e-12) {
    final k = u / sum; // DC gain 1 after polyphase decimation
    for (var i = 0; i < taps; i++) {
      h[i] *= k;
    }
  }
  // Per-phase kernels: phases[r][tt + centerTaps] = h[r + half - u*tt].
  final centerTaps = (half + u - 1) ~/ u;
  final phaseTaps = 2 * centerTaps + 1;
  final phases = List<Float64List>.generate(u, (_) => Float64List(phaseTaps));
  for (var r = 0; r < u; r++) {
    for (var t = 0; t < phaseTaps; t++) {
      final tt = t - centerTaps;
      final j = r + half - u * tt;
      phases[r][t] = (j >= 0 && j < taps) ? h[j] : 0.0;
    }
  }
  final out = Float64List(outLen);
  final n = x.length;
  for (var k = 0; k < outLen; k++) {
    final m = k * d;
    final q = m ~/ u;
    final r = m - q * u;
    final p = phases[r];
    final base = q - centerTaps;
    var acc = 0.0;
    if (base >= 0 && base + phaseTaps <= n) {
      for (var t = 0; t < phaseTaps; t++) {
        acc += x[base + t] * p[t];
      }
    } else {
      for (var t = 0; t < phaseTaps; t++) {
        final idx = base + t;
        if (idx >= 0 && idx < n) acc += x[idx] * p[t];
      }
    }
    out[k] = acc;
  }
  return out;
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

double _kaiser(int i, int n, double beta) {
  if (n <= 1) return 1.0;
  final r = 2.0 * i / (n - 1) - 1.0;
  final v = 1.0 - r * r;
  if (v <= 0) return 0.0;
  final num = _besselI0(beta * math.sqrt(v));
  final den = _besselI0(beta);
  return den == 0 ? 1.0 : num / den;
}

/// Modified Bessel function of the first kind, order 0 (power series).
double _besselI0(double x) {
  final ax = x.abs();
  var sum = 1.0;
  var term = 1.0;
  final y = (ax * ax) / 4.0;
  for (var k = 1; k < 40; k++) {
    term *= y / (k * k);
    sum += term;
    if (term < 1e-18 * sum) break;
  }
  return sum;
}

/// Downsample by an integer factor (kept for CQT octave recursion).
Float64List downsampleBy(Float64List x, int factor, {int halfTaps = 10}) {
  if (factor <= 1) return Float64List.fromList(x);
  return resamplePoly(x, 1, factor, halfTaps: halfTaps);
}

/// Upsample by an integer factor.
Float64List upsampleBy(Float64List x, int factor, {int halfTaps = 10}) {
  if (factor <= 1) return Float64List.fromList(x);
  return resamplePoly(x, factor, 1, halfTaps: halfTaps);
}
