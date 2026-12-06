import 'dart:math' as math;
import 'dart:typed_data';

/// Python `round(x, n)` 口径（half-even 与 half-away 的差异只在 x.5 末位，比较时用容差）。
double roundN(double v, int n) {
  if (!v.isFinite) return v;
  var f = 1.0;
  for (var i = 0; i < n; i++) {
    f *= 10.0;
  }
  return (v * f).roundToDouble() / f;
}

double medianOf(Float64List x) {
  if (x.isEmpty) return 0.0;
  final c = Float64List.fromList(x)..sort();
  final mid = c.length ~/ 2;
  if (c.length.isOdd) return c[mid];
  return 0.5 * (c[mid - 1] + c[mid]);
}

double medianOfList(List<double> x) {
  if (x.isEmpty) return 0.0;
  final c = List<double>.from(x)..sort();
  final mid = c.length ~/ 2;
  if (c.length.isOdd) return c[mid];
  return 0.5 * (c[mid - 1] + c[mid]);
}

/// numpy percentile linear interpolation, `q` in [0, 100].
double percentileOf(Float64List x, double q) {
  if (x.isEmpty) return 0.0;
  final c = Float64List.fromList(x)..sort();
  if (c.length == 1) return c[0];
  final pos = (q / 100.0) * (c.length - 1);
  final lo = pos.floor();
  final hi = pos.ceil();
  if (lo == hi) return c[lo];
  final t = pos - lo;
  return c[lo] * (1.0 - t) + c[hi] * t;
}

double meanOf(Float64List x) {
  if (x.isEmpty) return 0.0;
  var s = 0.0;
  for (final v in x) {
    s += v;
  }
  return s / x.length;
}

double meanOfList(List<double> x) {
  if (x.isEmpty) return 0.0;
  var s = 0.0;
  for (final v in x) {
    s += v;
  }
  return s / x.length;
}

/// scipy.ndimage.median_filter(x, size, mode='nearest') for 1-D float arrays.
Float64List medianFilter1d(Float64List x, int size) {
  final n = x.length;
  if (n == 0 || size <= 1) return Float64List.fromList(x);
  var sz = size;
  if (sz % 2 == 0) sz += 1;
  final half = sz ~/ 2;
  final out = Float64List(n);
  final win = Float64List(sz);
  for (var i = 0; i < n; i++) {
    for (var k = -half; k <= half; k++) {
      var j = i + k;
      if (j < 0) j = 0;
      if (j >= n) j = n - 1;
      win[k + half] = x[j];
    }
    win.sort();
    out[i] = win[half];
  }
  return out;
}

/// numpy.convolve(x, k, mode='same') (k shorter than x; zero padded edges).
Float64List convolveSame(Float64List x, Float64List k) {
  final n = x.length;
  final m = k.length;
  final out = Float64List(n);
  if (n == 0 || m == 0) return out;
  final start = (m - 1) ~/ 2;
  for (var i = 0; i < n; i++) {
    var s = 0.0;
    for (var j = 0; j < m; j++) {
      final idx = i + j - start;
      if (idx >= 0 && idx < n) s += x[idx] * k[j];
    }
    out[i] = s;
  }
  return out;
}

/// `0.5 - 0.5*cos(2*pi*i/n)` (periodic / fftbins=True).
Float64List hannPeriodic(int n) {
  final w = Float64List(n);
  for (var i = 0; i < n; i++) {
    w[i] = 0.5 - 0.5 * math.cos(2.0 * math.pi * i / n);
  }
  return w;
}

/// scipy.signal.get_window('hann', n, fftbins=False): symmetric Hann.
Float64List hannSymmetric(int n) {
  final w = Float64List(n);
  if (n == 1) {
    w[0] = 1.0;
    return w;
  }
  for (var i = 0; i < n; i++) {
    w[i] = 0.5 - 0.5 * math.cos(2.0 * math.pi * i / (n - 1));
  }
  return w;
}

int nextPow2(int n) {
  var p = 1;
  while (p < n) {
    p <<= 1;
  }
  return p;
}

Float64List padEdge(Float64List x, int left, int right) {
  final out = Float64List(x.length + left + right);
  if (x.isNotEmpty) {
    for (var i = 0; i < left; i++) {
      out[i] = x[0];
    }
    out.setRange(left, left + x.length, x);
    for (var i = 0; i < right; i++) {
      out[left + x.length + i] = x[x.length - 1];
    }
  }
  return out;
}

Float64List padZero(Float64List x, int left, int right, {double value = 0.0}) {
  final out = Float64List(x.length + left + right);
  if (value != 0.0) {
    for (var i = 0; i < out.length; i++) {
      out[i] = value;
    }
  }
  out.setRange(left, left + x.length, x);
  return out;
}

/// Linear interpolation of a uniformly sampled 1-D signal at continuous index.
double interpAt(Float64List x, double pos) {
  if (x.isEmpty) return 0.0;
  if (pos <= 0) return x[0];
  if (pos >= x.length - 1) return x[x.length - 1];
  final i = pos.floor();
  final t = pos - i;
  return x[i] * (1.0 - t) + x[i + 1] * t;
}

/// numpy.interp over equally spaced samples: output j maps to
/// `idx = clip(j * (hopDst/hopSrc), 0, len-1)`.
Float64List resampleFrames(Float64List x, int hopSrc, int hopDst, int nDst) {
  if (x.isEmpty) return Float64List(nDst);
  final out = Float64List(nDst);
  final step = hopDst / hopSrc;
  for (var j = 0; j < nDst; j++) {
    out[j] = interpAt(x, j * step);
  }
  return out;
}

/// numpy.clip without clamping NaN (numpy.clip(nan)=nan, Dart's clamp throws on NaN).
double clipNum(double v, double lo, double hi) {
  if (v.isNaN) return v;
  if (v < lo) return lo;
  if (v > hi) return hi;
  return v;
}

/// numpy linspace: n points from a to b inclusive.
Float64List linspace(double a, double b, int n) {
  final out = Float64List(n);
  if (n == 0) return out;
  if (n == 1) {
    out[0] = a;
    return out;
  }
  final step = (b - a) / (n - 1);
  for (var i = 0; i < n; i++) {
    out[i] = a + step * i;
  }
  return out;
}

/// Smallest / largest helpers used all over the port.
double pyMax(Float64List x) {
  var m = double.negativeInfinity;
  for (final v in x) {
    if (v > m) m = v;
  }
  return m;
}

double pyMin(Float64List x) {
  var m = double.infinity;
  for (final v in x) {
    if (v < m) m = v;
  }
  return m;
}
