/// Faithful port of librosa 1.0.1 constant-Q transform (the specification is
/// `librosa/core/constantq.py::vqt` with `gamma=0`, as called by
/// `librosa/feature/spectral.py::chroma_cqt` from `chroma_cens`).
///
/// The Python engine calls:
/// ```python
/// librosa.feature.chroma_cens(y, sr, hop_length=max(2048, round(0.25*sr)))
/// ```
/// with every other argument default, i.e. `fmin=None` (C1), `tuning=None`
/// (auto tuning), `n_chroma=12`, `n_octaves=7`, `bins_per_octave=36`,
/// `cqt_mode='full'`, `filter_scale=1`, `norm=1`, `sparsity=0.01`,
/// `window='hann'`, `scale=True`, `pad_mode='constant'`,
/// `res_type='soxr_hq'`.
///
/// Algorithm (Schörkhuber & Klapuri recursive sub-sampling):
///   * build the `n_octaves * bins_per_octave` geometric center frequencies,
///   * estimate tuning from `piptrack` (auto tuning) and shift `fmin`,
///   * for each octave, build the 36 windowed complex-exponential filters at
///     the current (downsampled) rate, FFT them, project the rectangular-window
///     STFT of the octave's signal onto them,
///   * decimate the signal by 2 between octaves (halving the hop as well),
///   * |response| / sqrt(filter length) is the CQT magnitude.
library;

import 'dart:math' as math;
import 'dart:typed_data';

import 'package:fftea/fftea.dart';

import '../core/dsp_math.dart';
import '../core/fft.dart';
import '../core/resample.dart';

/// `librosa.note_to_hz('C1')` = 440 * 2^((24-69)/12).
const double c1Hz = 32.703195662574829;

/// ENBW of a Hann window (`librosa.filters.WINDOW_BANDWIDTHS['hann']`).
const double _hannEnbw = 1.5;

/// Result of [cqtMagnitude].
class CqtResult {
  /// `nBins x T` magnitudes: `magnitude[b][t]`.
  final List<Float64List> magnitude;
  final int frames;

  /// Auto-estimated tuning (fractions of a CQT bin), or the override.
  final double tuning;

  /// Tuned `fmin` in Hz (`C1 * 2^(tuning / bins_per_octave)`).
  final double fmin;

  const CqtResult({
    required this.magnitude,
    required this.frames,
    required this.tuning,
    required this.fmin,
  });
}

// --------------------------------------------------------------------------- //
// Tuning estimation (librosa.core.pitch.estimate_tuning + piptrack)
// --------------------------------------------------------------------------- //
/// `librosa.estimate_tuning(y=y, sr=sr, bins_per_octave=binsPerOctave)`.
///
/// piptrack: Hann-windowed STFT (n_fft=2048, hop=512, centered, zero padded),
/// local maxima with `S[k] > 0.1 * max_frame`, parabolic interpolation in
/// magnitude; then the histogram peak of the bin residuals.
double estimateTuning(
  Float64List y,
  int sr, {
  int nFft = 2048,
  int hop = 512,
  int binsPerOctave = 36,
  double resolution = 0.01,
  double fmin = 150.0,
  double fmax = 4000.0,
  double threshold = 0.1,
}) {
  final nBins = nFft ~/ 2 + 1;
  final fmaxEff = math.min(fmax, sr / 2.0);
  final nFrames = y.isEmpty ? 0 : 1 + y.length ~/ hop;
  if (nFrames == 0) return 0.0;

  // Frequency range used for pitch candidates (`(fmin <= f) & (f < fmax)`).
  var kMin = nBins;
  var kMax = -1;
  for (var k = 0; k < nBins; k++) {
    final f = k * sr / nFft;
    if (f >= fmin && f < fmaxEff) {
      if (k < kMin) kMin = k;
      if (k > kMax) kMax = k;
    }
  }
  if (kMax < 0) return 0.0;

  final plan = FftPlan(nFft);
  final win = hannPeriodic(nFft);
  final frame = Float64List(nFft);
  final half = nFft ~/ 2;
  final col = Float64List(nBins);
  final pitches = <double>[];
  final mags = <double>[];
  final lo = math.max(kMin, 1);
  final hi = math.min(kMax, nBins - 2);
  for (var t = 0; t < nFrames; t++) {
    final start = t * hop - half;
    for (var i = 0; i < nFft; i++) {
      final idx = start + i;
      frame[i] = (idx >= 0 && idx < y.length) ? y[idx] * win[i] : 0.0;
    }
    final spec = plan.forwardReal(frame);
    var maxMag = 0.0;
    for (var k = 0; k < nBins; k++) {
      final c = spec[k];
      final m = math.sqrt(c.x * c.x + c.y * c.y);
      col[k] = m;
      if (m > maxMag) maxMag = m;
    }
    final ref = threshold * maxMag;
    for (var k = lo; k <= hi; k++) {
      final v = col[k];
      if (!(v > col[k - 1] && v >= col[k + 1])) continue;
      if (!(v > ref)) continue;
      final a = col[k + 1] + col[k - 1] - 2.0 * v;
      final b = 0.5 * (col[k + 1] - col[k - 1]);
      final shift = b.abs() < a.abs() ? -b / a : 0.0;
      pitches.add((k + shift) * sr / nFft);
      mags.add(v + 0.5 * b * shift);
    }
  }
  if (pitches.isEmpty) return 0.0;

  final magThreshold = medianOfList(mags);
  final residuals = <double>[];
  for (var i = 0; i < pitches.length; i++) {
    if (mags[i] < magThreshold) continue;
    final f = pitches[i];
    if (!(f > 0.0)) continue;
    var r = (binsPerOctave * (math.log(f / 27.5) / math.ln2)) % 1.0;
    if (r >= 0.5) r -= 1.0;
    residuals.add(r);
  }
  if (residuals.isEmpty) return 0.0;

  // np.histogram(residual, np.linspace(-0.5, 0.5, ceil(1/resolution)+1))
  final nEdges = (1.0 / resolution).ceil() + 1;
  final nHist = nEdges - 1;
  final counts = List<int>.filled(nHist, 0);
  for (final r in residuals) {
    var bin = ((r + 0.5) / resolution).floor();
    if (bin < 0) bin = 0;
    if (bin >= nHist) bin = nHist - 1;
    counts[bin]++;
  }
  var best = 0;
  var bestCount = -1;
  for (var i = 0; i < nHist; i++) {
    if (counts[i] > bestCount) {
      bestCount = counts[i];
      best = i;
    }
  }
  // np.linspace(-0.5, 0.5, nEdges)[best] — left edge of the peak bin.
  final step = 1.0 / (nEdges - 1);
  return -0.5 + step * best;
}

// --------------------------------------------------------------------------- //
// Wavelet basis
// --------------------------------------------------------------------------- //
/// librosa `filters._relative_bandwidth` for a geometric frequency set.
Float64List _relativeBandwidth(Float64List freqs) {
  final n = freqs.length;
  final out = Float64List(n);
  if (n <= 1) {
    out[0] = 1.0;
    return out;
  }
  final logf = Float64List(n);
  for (var i = 0; i < n; i++) {
    logf[i] = math.log(freqs[i]) / math.ln2;
  }
  final bpo = Float64List(n);
  bpo[0] = 1.0 / (logf[1] - logf[0]);
  bpo[n - 1] = 1.0 / (logf[n - 1] - logf[n - 2]);
  for (var i = 1; i < n - 1; i++) {
    bpo[i] = 2.0 / (logf[i + 1] - logf[i - 1]);
  }
  for (var i = 0; i < n; i++) {
    final x = math.pow(2.0, 2.0 / bpo[i]);
    out[i] = (x - 1.0) / (x + 1.0);
  }
  return out;
}

class _WaveletLengths {
  final Float64List lengths;
  final double fCutoff;
  const _WaveletLengths(this.lengths, this.fCutoff);
}

/// librosa `filters.wavelet_lengths` (gamma = 0).
_WaveletLengths _waveletLengths(
  Float64List freqs,
  double sr,
  Float64List alpha, {
  double filterScale = 1.0,
  double gamma = 0.0,
}) {
  final n = freqs.length;
  final lengths = Float64List(n);
  var fc = 0.0;
  for (var k = 0; k < n; k++) {
    final q = filterScale / alpha[k];
    lengths[k] = q * sr / (freqs[k] + gamma / alpha[k]);
    final v = freqs[k] * (1.0 + 0.5 * _hannEnbw / q) + 0.5 * gamma;
    if (v > fc) fc = v;
  }
  return _WaveletLengths(lengths, fc);
}

/// Frequency-domain filter basis for one octave.
class FilterBasis {
  final int nFft;
  final int nHalf; // nFft ~/ 2 + 1
  final int nFilters;
  final Float64List re;
  final Float64List im;

  /// Per-filter nonzero span `[spanStart[k], spanEnd[k])` in the half
  /// spectrum (empty when spanEnd <= spanStart).  After `sparsify_rows` the
  /// basis rows are confined to a few dozen bins, so the projection only walks
  /// those.
  final Int32List spanStart;
  final Int32List spanEnd;

  const FilterBasis(
    this.nFft,
    this.nHalf,
    this.nFilters,
    this.re,
    this.im,
    this.spanStart,
    this.spanEnd,
  );

  int get supportSize {
    var s = 0;
    for (var k = 0; k < nFilters; k++) {
      s += spanEnd[k] - spanStart[k];
    }
    return s;
  }
}

/// librosa `core.constantq.__vqt_filter_fft` with window='hann', gamma=0.
///
/// [fftScale] is the `sqrt(sr / my_sr)` downsampling compensation applied by
/// `vqt` to the finished basis.
///
/// [sparsity] mirrors `librosa.util.sparsify_rows(quantile=sparsity)`: in each
/// filter row, coefficients below the magnitude that carries `sparsity` of the
/// row's total are set to zero.  This is not cosmetic: those coefficients
/// dominate the far-out-of-window leakage, which sets the CENS values of the
/// (mostly silent) first/last frames.
FilterBasis vqtFilterFft(
  Float64List freqs,
  double sr,
  Float64List alpha, {
  double filterScale = 1.0,
  double gamma = 0.0,
  double fftScale = 1.0,
  double sparsity = 0.01,
}) {
  final wl = _waveletLengths(
    freqs,
    sr,
    alpha,
    filterScale: filterScale,
    gamma: gamma,
  );
  final lengths = wl.lengths;
  var maxLen = 0.0;
  for (final l in lengths) {
    if (l > maxLen) maxLen = l;
  }
  var nFft = 1;
  while (nFft < maxLen) {
    nFft <<= 1;
  }
  final nf = freqs.length;
  final nHalf = nFft ~/ 2 + 1;
  final re = Float64List(nf * nHalf);
  final im = Float64List(nf * nHalf);
  final spanStart = Int32List(nf);
  final spanEnd = Int32List(nf);
  final fft = FFT(nFft);
  final buf = Float64x2List(nFft);
  for (var k = 0; k < nf; k++) {
    final len = lengths[k];
    final halfLen = len / 2.0;
    final start = -halfLen.ceil();
    final n = halfLen.floor() + halfLen.ceil();
    // `__float_window('hann')`: periodic Hann of the (integer) filter length.
    final win = n > 1 ? hannPeriodic(n) : Float64List(n);
    var wsum = 0.0;
    for (final v in win) {
      wsum += v;
    }
    // L1 normalization (norm=1) folded together with `basis *= lengths/n_fft`.
    final g = wsum > 0.0 ? (len / nFft) / wsum : 0.0;
    final lpad = (nFft - n) ~/ 2;
    for (var i = 0; i < nFft; i++) {
      buf[i] = Float64x2(0.0, 0.0);
    }
    final twoPiF = 2.0 * math.pi * freqs[k] / sr;
    for (var i = 0; i < n; i++) {
      final t = start + i;
      final ang = twoPiF * t;
      final w = win[i] * g;
      buf[lpad + i] = Float64x2(w * math.cos(ang), w * math.sin(ang));
    }
    fft.inPlaceFft(buf);
    final off = k * nHalf;
    for (var f = 0; f < nHalf; f++) {
      final c = buf[f];
      re[off + f] = c.x * fftScale;
      im[off + f] = c.y * fftScale;
    }
    // librosa.util.sparsify_rows(quantile=sparsity) on the finished row.
    if (sparsity > 0.0) {
      final mags = Float64List(nHalf);
      var total = 0.0;
      for (var f = 0; f < nHalf; f++) {
        final m = math.sqrt(
          re[off + f] * re[off + f] + im[off + f] * im[off + f],
        );
        mags[f] = m;
        total += m;
      }
      if (total > 0.0) {
        final sorted = Float64List.fromList(mags)..sort();
        var cumulative = 0.0;
        var threshIdx = 0; // np.argmin(all-False) == 0
        for (var f = 0; f < nHalf; f++) {
          cumulative += sorted[f] / total;
          if (cumulative >= sparsity) {
            threshIdx = f;
            break;
          }
        }
        final thresh = sorted[threshIdx];
        for (var f = 0; f < nHalf; f++) {
          if (mags[f] < thresh) {
            re[off + f] = 0.0;
            im[off + f] = 0.0;
          }
        }
      }
    }
    // Track the first/last nonzero bin of the row so the projection can skip
    // the (large) empty spectrum outside the filter's support.
    var s0 = nHalf;
    var s1 = 0;
    for (var f = 0; f < nHalf; f++) {
      if (re[off + f] != 0.0 || im[off + f] != 0.0) {
        if (f < s0) s0 = f;
        s1 = f + 1;
      }
    }
    spanStart[k] = s0 < s1 ? s0 : 0;
    spanEnd[k] = s0 < s1 ? s1 : 0;
  }
  return FilterBasis(nFft, nHalf, nf, re, im, spanStart, spanEnd);
}

/// librosa `core.constantq.__cqt_response`: rectangular-window STFT of [y]
/// projected onto [basis].  Returns one magnitude row per filter.
List<Float64List> cqtResponse(
  Float64List y,
  int hop,
  FilterBasis basis,
  int? frames,
) {
  final nFrames = frames ?? (y.isEmpty ? 0 : 1 + y.length ~/ hop);
  final out = List<Float64List>.generate(
    basis.nFilters,
    (_) => Float64List(nFrames),
  );
  if (nFrames == 0) return out;
  final nFft = basis.nFft;
  final nHalf = basis.nHalf;
  final plan = FftPlan(nFft);
  final half = nFft ~/ 2;
  final frame = Float64List(nFft);
  final dre = Float64List(nHalf);
  final dim = Float64List(nHalf);
  final bre = basis.re;
  final bim = basis.im;
  final nFilters = basis.nFilters;
  final yLen = y.length;
  for (var t = 0; t < nFrames; t++) {
    final start = t * hop - half;
    // Only fill the overlapping part, zero elsewhere.
    final from = math.max(0, -start);
    final to = math.min(nFft, yLen - start);
    if (from > 0 || to < nFft) {
      for (var i = 0; i < nFft; i++) {
        frame[i] = 0.0;
      }
    }
    for (var i = from; i < to; i++) {
      frame[i] = y[start + i];
    }
    final spec = plan.forwardReal(frame);
    for (var f = 0; f < nHalf; f++) {
      final c = spec[f];
      dre[f] = c.x;
      dim[f] = c.y;
    }
    for (var k = 0; k < nFilters; k++) {
      final off = k * nHalf;
      final s0 = basis.spanStart[k];
      final s1 = basis.spanEnd[k];
      var ar = 0.0;
      var ai = 0.0;
      for (var f = s0; f < s1; f++) {
        final br = bre[off + f];
        final bi = bim[off + f];
        final dr = dre[f];
        final di = dim[f];
        ar += br * dr - bi * di;
        ai += br * di + bi * dr;
      }
      out[k][t] = math.sqrt(ar * ar + ai * ai);
    }
  }
  return out;
}

int _numTwoFactors(int x) {
  if (x <= 0) return 0;
  var n = 0;
  while (x % 2 == 0) {
    n++;
    x ~/= 2;
  }
  return n;
}

int _earlyDownsampleCount(
  double nyquist,
  double filterCutoff,
  int hop,
  int nOctaves,
) {
  final count1 = math.max(
    0,
    (math.log(nyquist / filterCutoff) / math.ln2).ceil() - 1 - 1,
  );
  final numTwos = _numTwoFactors(hop);
  final count2 = math.max(0, numTwos - nOctaves + 1);
  return math.min(count1, count2);
}

/// Decimate by two exactly like `librosa.resample(..., 2, 1, scale=True)`:
/// amplitude-preserving anti-aliased decimation times `sqrt(2)`.
Float64List _decimate2(Float64List x) {
  final d = resamplePoly(x, 1, 2);
  const sqrt2 = 1.4142135623730951;
  for (var i = 0; i < d.length; i++) {
    d[i] *= sqrt2;
  }
  return d;
}

/// librosa `cqt(y, sr, hop_length, fmin, bins_per_octave, n_bins, tuning)` →
/// magnitudes (abs of the complex CQT), as `nBins x T`.
CqtResult cqtMagnitude(
  Float64List y,
  int sr, {
  required int hop,
  double? fmin,
  double? tuning,
  int binsPerOctave = 36,
  int nOctaves = 7,
  double filterScale = 1.0,
  double sparsity = 0.01,
  void Function(String)? trace,
}) {
  final srOrig = sr.toDouble();
  final tune = tuning ?? estimateTuning(y, sr, binsPerOctave: binsPerOctave);
  final fminBase = fmin ?? c1Hz;
  final fminV = fminBase * math.pow(2.0, tune / binsPerOctave);
  final nBins = nOctaves * binsPerOctave;

  // librosa.interval_frequencies(intervals='equal', tuning=0)
  final freqs = Float64List(nBins);
  var idx = 0;
  for (var o = 0; o < nOctaves; o++) {
    final oct = math.pow(2.0, o.toDouble());
    for (var j = 0; j < binsPerOctave; j++) {
      freqs[idx++] = fminV * oct * math.pow(2.0, j / binsPerOctave);
    }
  }
  final alpha = _relativeBandwidth(freqs);
  final wlFull = _waveletLengths(
    freqs,
    srOrig,
    alpha,
    filterScale: filterScale,
  );

  // __early_downsample
  var curY = y;
  var curSr = srOrig;
  var curHop = hop;
  final dsCount = _earlyDownsampleCount(
    srOrig / 2.0,
    wlFull.fCutoff,
    hop,
    nOctaves,
  );
  if (dsCount > 0) {
    final factor = 1 << dsCount;
    if (y.length < factor) {
      throw ArgumentError(
        'input length=${y.length} too short for $nOctaves-octave CQT',
      );
    }
    curHop ~/= factor;
    for (var i = 0; i < dsCount; i++) {
      curY = _decimate2(curY);
    }
    curSr = srOrig / factor;
  }

  final srPostEarly = curSr;
  final nOct = (nBins / binsPerOctave).ceil();
  final nFilters = math.min(binsPerOctave, nBins);
  final responses = <List<Float64List>>[];
  final rowStarts = <int>[];

  for (var i = 0; i < nOct; i++) {
    final int lo;
    final int hi;
    if (i == 0) {
      lo = nBins - nFilters;
      hi = nBins;
    } else {
      lo = nBins - nFilters * (i + 1);
      hi = nBins - nFilters * i;
    }
    final subFreqs = Float64List.fromList(freqs.sublist(lo, hi));
    final subAlpha = Float64List.fromList(alpha.sublist(lo, hi));
    final swOct = Stopwatch()..start();
    // vqt: fft_basis *= sqrt(sr / my_sr) where `sr` is the (possibly early
    // downsampled) sample rate shared by all octaves.
    final basis = vqtFilterFft(
      subFreqs,
      curSr,
      subAlpha,
      filterScale: filterScale,
      fftScale: math.sqrt(srPostEarly / curSr),
      sparsity: sparsity,
    );
    final basisMs = swOct.elapsedMilliseconds;
    swOct.reset();
    final resp = cqtResponse(curY, curHop, basis, null);
    final respMs = swOct.elapsedMilliseconds;
    trace?.call(
      'oct i=$i rows=$lo..${hi - 1} sr=${curSr.toStringAsFixed(2)} '
      'hop=$curHop yLen=${curY.length} nFft=${basis.nFft} '
      'frames=${resp.isEmpty ? 0 : resp[0].length} '
      'support=${(basis.supportSize / basis.nFilters).toStringAsFixed(1)}bins '
      'basisMs=$basisMs respMs=$respMs',
    );
    responses.add(resp);
    rowStarts.add(lo);

    if (i < nOct - 1) {
      final fMaxNext = freqs[lo - 1];
      if (curHop % 2 == 0 && fMaxNext <= curSr / 5.0) {
        curHop ~/= 2;
        curSr /= 2.0;
        curY = _decimate2(curY);
        trace?.call(
          '  decimate -> sr=${curSr.toStringAsFixed(2)} hop=$curHop '
          'yLen=${curY.length}',
        );
      }
    }
  }

  // __trim_stack: trim every octave to the shortest column count.
  var frames = responses.isEmpty ? 0 : responses.first[0].length;
  for (final r in responses) {
    if (r[0].length < frames) frames = r[0].length;
  }

  // if scale: V /= sqrt(lengths) recomputed at the (post-early-downsample) sr.
  // vqt divides by sqrt(lengths) with lengths computed at the rate AFTER
  // early downsampling (sr is not updated by the per-octave loop).
  final lengthsFull = _waveletLengths(
    freqs,
    srPostEarly,
    alpha,
    filterScale: filterScale,
  ).lengths;
  final mags = List<Float64List>.generate(nBins, (_) => Float64List(frames));
  for (var i = 0; i < responses.length; i++) {
    final r = responses[i];
    final lo = rowStarts[i];
    for (var k = 0; k < r.length; k++) {
      final b = lo + k;
      final scale = 1.0 / math.sqrt(lengthsFull[b]);
      final dst = mags[b];
      final src = r[k];
      for (var t = 0; t < frames; t++) {
        dst[t] = src[t] * scale;
      }
    }
  }
  return CqtResult(magnitude: mags, frames: frames, tuning: tune, fmin: fminV);
}
