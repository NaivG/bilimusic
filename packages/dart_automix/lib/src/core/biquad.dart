import 'dart:math' as math;
import 'dart:typed_data';

/// Second-order section, scipy `sos` row: [b0, b1, b2, a0, a1, a2].
class SosSection {
  final double b0, b1, b2, a0, a1, a2;

  const SosSection(this.b0, this.b1, this.b2, this.a0, this.a1, this.a2);

  SosSection normalized() {
    final ia = 1.0 / a0;
    return SosSection(b0 * ia, b1 * ia, b2 * ia, 1.0, a1 * ia, a2 * ia);
  }

  List<double> toList() => [b0, b1, b2, a0, a1, a2];
}

/// scipy.signal.butter(order, wn, btype='lowpass'|'highpass', fs=2) as SOS.
///
/// `wn` is normalised to Nyquist (0..1), i.e. `fc / (fs/2)`.
/// Only order 2 is implemented (that is all the engine uses for LR4 splits).
List<SosSection> butterSos(int order, double wn, String type) {
  if (order != 2) {
    throw ArgumentError('butterSos: only order=2 is implemented (got $order)');
  }
  final w0 = math.pi * wn.clamp(1e-9, 0.999999);
  final cw = math.cos(w0);
  final sw = math.sin(w0);
  const q = 0.7071067811865476; // 1/sqrt(2)
  final alpha = sw / (2.0 * q);
  final a0 = 1.0 + alpha;
  if (type == 'lowpass') {
    final b0 = (1.0 - cw) / 2.0;
    final b1 = 1.0 - cw;
    final b2 = (1.0 - cw) / 2.0;
    return [SosSection(b0, b1, b2, a0, -2.0 * cw, 1.0 - alpha).normalized()];
  }
  if (type == 'highpass') {
    final b0 = (1.0 + cw) / 2.0;
    final b1 = -(1.0 + cw);
    final b2 = (1.0 + cw) / 2.0;
    return [SosSection(b0, b1, b2, a0, -2.0 * cw, 1.0 - alpha).normalized()];
  }
  throw ArgumentError('butterSos: unsupported type $type');
}

/// scipy.signal.butter(order, [lo, hi], btype='band', fs=2) as SOS.
///
/// Pole/zero design: analog Butterworth LP prototype -> analog bandpass
/// (s -> (s^2 + W0^2) / (BW s)) -> bilinear transform. Overall gain is
/// normalised to 1 at the geometric centre frequency (the engine only uses
/// this for onset envelopes, where a global scale cancels out anyway).
List<SosSection> butterBandSos(int order, double wnLo, double wnHi) {
  final w1 = math.tan(math.pi * wnLo.clamp(1e-9, 0.999999) / 2.0);
  final w2 = math.tan(math.pi * wnHi.clamp(1e-9, 0.999999) / 2.0);
  final w0 = math.sqrt(w1 * w2);
  final bw = w2 - w1;
  // Analog LP prototype poles (left half plane), all of them.
  final poles = <List<double>>[]; // [re, im]
  for (var k = 0; k < order; k++) {
    final theta = math.pi * (2 * k + 1 + order) / (2 * order);
    final re = math.cos(theta);
    final im = math.sin(theta);
    // BP pole equation: s^2 - BW*p*s + W0^2 = 0 (complex coefficients).
    final roots = _quadratic(1.0, 0.0, -bw * re, -bw * im, w0 * w0, 0.0);
    poles.addAll(roots);
  }
  // Analog poles -> digital via bilinear z = (1 + s) / (1 - s) (fs = 2).
  final digital = <List<double>>[];
  for (final p in poles) {
    if (p[1] < -1e-9) continue; // upper half only (z-domain)
    final numRe = 1.0 + p[0];
    final numIm = p[1];
    final denRe = 1.0 - p[0];
    final denIm = -p[1];
    final den2 = denRe * denRe + denIm * denIm;
    final zr = (numRe * denRe + numIm * denIm) / den2;
    final zi = (numIm * denRe - numRe * denIm) / den2;
    digital.add([zr, zi]);
    if (zi > 1e-9) {
      digital.add([zr, -zi]);
    }
  }
  // Pair conjugate poles into biquads. Analog BP has zeros at z=+1 and z=-1
  // for every pole pair (N zeros at each from the bandpass transform).
  final sections = <SosSection>[];
  final seen = <int>{};
  for (var i = 0; i < digital.length; i++) {
    if (seen.contains(i)) continue;
    final pa = digital[i];
    // find matching conjugate
    var j = -1;
    for (var k = i + 1; k < digital.length; k++) {
      if (seen.contains(k)) continue;
      if ((digital[k][0] - pa[0]).abs() < 1e-9 &&
          (digital[k][1] + pa[1]).abs() < 1e-9) {
        j = k;
        break;
      }
    }
    seen.add(i);
    if (j >= 0) seen.add(j);
    final re = pa[0];
    final im = pa[1].abs();
    final a1 = -2.0 * re;
    final a2 = re * re + im * im;
    // zeros at z=1 and z=-1 -> (1 - z^-1)(1 + z^-1) = 1 - z^-2
    sections.add(SosSection(1.0, 0.0, -1.0, 1.0, a1, a2));
  }
  if (sections.isEmpty) {
    throw StateError('butterBandSos: no sections');
  }
  // Normalise the cascade to unity gain at the digital centre frequency.
  final wc = math.pi * (wnLo + wnHi) / 2.0;
  final mag = _cascadeMag(sections, wc);
  if (mag > 1e-12) {
    final first = sections[0];
    final g = 1.0 / mag;
    sections[0] = SosSection(
      first.b0 * g,
      first.b1 * g,
      first.b2 * g,
      first.a0,
      first.a1,
      first.a2,
    );
  }
  return sections;
}

/// Complex quadratic a s^2 + b s + c = 0 with complex coefficients.
List<List<double>> _quadratic(
  double are,
  double aim,
  double bre,
  double bim,
  double cre,
  double cim,
) {
  // discriminant = b^2 - 4 a c
  final b2r = bre * bre - bim * bim;
  final b2i = 2.0 * bre * bim;
  final acr = are * cre - aim * cim;
  final aci = are * cim + aim * cre;
  final discRe = b2r - 4.0 * acr;
  final discIm = b2i - 4.0 * aci;
  final sq = _complexSqrt(discRe, discIm);
  final twoA = 2.0 * are;
  // root = (-b +- sqrt(disc)) / (2a)
  final r1r = (-bre + sq[0]) / twoA;
  final r1i = (-bim + sq[1]) / twoA;
  final r2r = (-bre - sq[0]) / twoA;
  final r2i = (-bim - sq[1]) / twoA;
  return [
    [r1r, r1i],
    [r2r, r2i],
  ];
}

List<double> _complexSqrt(double re, double im) {
  final r = math.sqrt(math.sqrt(re * re + im * im));
  final theta = math.atan2(im, re) / 2.0;
  return [r * math.cos(theta), r * math.sin(theta)];
}

double _cascadeMag(List<SosSection> sos, double w) {
  final cw = math.cos(w);
  final sw = math.sin(w);
  // e^{-jw} powers
  final z1r = cw, z1i = -sw;
  final z2r = math.cos(2 * w), z2i = -math.sin(2 * w);
  var mag = 1.0;
  for (final s in sos) {
    final nr = s.b0 + s.b1 * z1r + s.b2 * z2r;
    final ni = s.b1 * z1i + s.b2 * z2i;
    final dr = s.a0 + s.a1 * z1r + s.a2 * z2r;
    final di = s.a1 * z1i + s.a2 * z2i;
    final num = math.sqrt(nr * nr + ni * ni);
    final den = math.sqrt(dr * dr + di * di);
    mag *= num / (den + 1e-300);
  }
  return mag;
}

/// scipy.signal.sosfilt(sos, x), zero initial state.
Float64List sosFilt(List<SosSection> sos, Float64List x) {
  var y = Float64List.fromList(x);
  for (final s in sos) {
    final out = Float64List(y.length);
    var z1 = 0.0;
    var z2 = 0.0;
    final ia = 1.0 / s.a0;
    final b0 = s.b0 * ia, b1 = s.b1 * ia, b2 = s.b2 * ia;
    final a1 = s.a1 * ia, a2 = s.a2 * ia;
    for (var i = 0; i < y.length; i++) {
      final inp = y[i];
      final v = inp - a1 * z1 - a2 * z2;
      out[i] = b0 * v + b1 * z1 + b2 * z2;
      z2 = z1;
      z1 = v;
    }
    y = out;
  }
  return y;
}

/// scipy.signal.sosfiltfilt(sos, x, padlen=...). Odd-reflection padding, then
/// forward + backward pass, exactly like scipy's implementation.
Float64List sosFiltFilt(List<SosSection> sos, Float64List x, {int? padlen}) {
  final n = x.length;
  if (n == 0) return Float64List(0);
  var pad = padlen ?? 3 * (2 * sos.length + 1);
  if (pad < 1) {
    pad = 1;
  }
  if (pad > n - 1) {
    pad = n - 1;
  }
  if (pad <= 0) return sosFilt(sos, Float64List.fromList(x));
  final ext = Float64List(n + 2 * pad);
  // odd: xp[i] = 2*x[0] - x[pad - i] for i < pad
  for (var i = 0; i < pad; i++) {
    ext[i] = 2.0 * x[0] - x[pad - i];
  }
  ext.setRange(pad, pad + n, x);
  for (var i = 0; i < pad; i++) {
    ext[pad + n + i] = 2.0 * x[n - 1] - x[n - 2 - i];
  }
  var y = sosFilt(sos, ext);
  y = _reverse(y);
  y = sosFilt(sos, y);
  y = _reverse(y);
  return Float64List.sublistView(y, pad, pad + n);
}

Float64List _reverse(Float64List x) {
  final out = Float64List(x.length);
  for (var i = 0; i < x.length; i++) {
    out[i] = x[x.length - 1 - i];
  }
  return out;
}

/// scipy.signal.lfilter(b, a, x), zero initial state.
Float64List lfilter(List<double> b, List<double> a, Float64List x) {
  final out = Float64List(x.length);
  final nb = b.length;
  final na = a.length;
  final a0 = a[0];
  if (a0 == 0) throw ArgumentError('lfilter: a[0] must be non-zero');
  final bn = [for (final v in b) v / a0];
  final an = [for (var i = 1; i < na; i++) a[i] / a0];
  final xh = Float64List(math.max(nb, na));
  final yh = Float64List(math.max(nb, na));
  for (var i = 0; i < x.length; i++) {
    // x history: xh[k] = x[i-k]
    for (var k = xh.length - 1; k > 0; k--) {
      xh[k] = xh[k - 1];
    }
    xh[0] = x[i];
    var acc = 0.0;
    for (var k = 0; k < nb && k < xh.length; k++) {
      acc += bn[k] * xh[k];
    }
    // y history: yh[k] = y[i-1-k]
    for (var k = 0; k < an.length && k < yh.length; k++) {
      acc -= an[k] * yh[k];
    }
    for (var k = yh.length - 1; k > 0; k--) {
      yh[k] = yh[k - 1];
    }
    yh[0] = acc;
    out[i] = acc;
  }
  return out;
}
