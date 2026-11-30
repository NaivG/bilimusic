import 'dart:math' as math;
import 'dart:typed_data';

import 'package:fftea/fftea.dart';

import 'dsp_math.dart';

/// Thin wrapper over fftea's [FFT] with the conventions used by the port.
class FftPlan {
  final FFT _fft;
  final int size;

  FftPlan(this.size) : _fft = FFT(size);

  /// In-place forward FFT of a complex buffer (length [size]).
  void forwardInPlace(Float64x2List buf) {
    if (buf.length != size) {
      throw ArgumentError(
        'FftPlan.forwardInPlace: expected $size, got ${buf.length}',
      );
    }
    _fft.inPlaceFft(buf);
  }

  /// In-place-ish inverse: fftea's real inverse mutates [buf] and returns the
  /// real part (length [size]).
  Float64List inverseRealInPlace(Float64x2List buf) {
    if (buf.length != size) {
      throw ArgumentError(
        'FftPlan.inverseRealInPlace: expected $size, got ${buf.length}',
      );
    }
    return _fft.realInverseFft(buf);
  }

  /// Real input (length [size]) -> full complex spectrum (length [size],
  /// conjugate-symmetric part included).
  Float64x2List forwardReal(Float64List x) {
    final buf = Float64x2List(size);
    final n = x.length < size ? x.length : size;
    for (var i = 0; i < n; i++) {
      buf[i] = Float64x2(x[i], 0.0);
    }
    _fft.inPlaceFft(buf);
    return buf;
  }

  /// Full complex spectrum -> real signal (fftea applies the 1/N scale).
  Float64List inverseRealFromFull(Float64x2List spec) =>
      _fft.realInverseFft(spec);

  /// Magnitude of the first `1 + size/2` bins of a real frame.
  Float64List magnitudeSpectrum(Float64List frame) {
    final spec = forwardReal(frame);
    final bins = 1 + size ~/ 2;
    final out = Float64List(bins);
    for (var k = 0; k < bins; k++) {
      final c = spec[k];
      out[k] = math.sqrt(c.x * c.x + c.y * c.y);
    }
    return out;
  }

  /// Power of the first `1 + size/2` bins of a real frame.
  Float64List powerSpectrum(Float64List frame) {
    final spec = forwardReal(frame);
    final bins = 1 + size ~/ 2;
    final out = Float64List(bins);
    for (var k = 0; k < bins; k++) {
      final c = spec[k];
      out[k] = c.x * c.x + c.y * c.y;
    }
    return out;
  }
}

/// numpy.fftconvolve(a, b, mode='full') for real 1-D arrays.
Float64List fftConvolveFull(Float64List a, Float64List b) {
  if (a.isEmpty || b.isEmpty) return Float64List(0);
  final outLen = a.length + b.length - 1;
  if (a.length <= 32 || b.length <= 32) {
    // Direct convolution is faster for tiny kernels.
    final out = Float64List(outLen);
    for (var i = 0; i < a.length; i++) {
      final ai = a[i];
      for (var j = 0; j < b.length; j++) {
        out[i + j] += ai * b[j];
      }
    }
    return out;
  }
  final n = nextPow2(outLen);
  final plan = FftPlan(n);
  final fa = plan.forwardReal(a);
  final fb = plan.forwardReal(b);
  for (var i = 0; i < n; i++) {
    final x = fa[i];
    final y = fb[i];
    fa[i] = Float64x2(x.x * y.x - x.y * y.y, x.x * y.y + x.y * y.x);
  }
  final raw = plan.inverseRealFromFull(fa);
  final out = Float64List(outLen);
  for (var i = 0; i < outLen; i++) {
    out[i] = raw[i];
  }
  return out;
}

/// Autocorrelation of [x] using FFT: `ac[k] = sum_t x[t] * x[t+k]`,
/// returned for k = 0 .. x.length-1.
Float64List autocorrelate(Float64List x) {
  final n = x.length;
  if (n == 0) return Float64List(0);
  final fftSize = nextPow2(2 * n - 1);
  final plan = FftPlan(fftSize);
  final f = plan.forwardReal(x);
  for (var i = 0; i < fftSize; i++) {
    final c = f[i];
    f[i] = Float64x2(c.x * c.x + c.y * c.y, 0.0);
  }
  final raw = plan.inverseRealFromFull(f);
  final out = Float64List(n);
  for (var i = 0; i < n; i++) {
    out[i] = raw[i];
  }
  return out;
}
