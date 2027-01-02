/// 常数 Q 变换（CQT）。
///
/// 参数：自动 tuning、C1（`fmin` 可覆盖）、`n_chroma=12`、`n_octaves=7`、
/// `bins_per_octave=36`、`filter_scale=1`、L1 归一化、`sparsity=0.01`、
/// Hann 窗、`pad_mode='constant'`。
///
/// 算法（Schörkhuber & Klapuri 递归降采样）：
///   * 构造 `n_octaves * bins_per_octave` 个几何中心频率；
///   * 用 `piptrack` 估计 tuning 并平移 `fmin`；
///   * 每个八度在当前（降采样后的）采样率构造 36 个加窗复指数滤波器，
///     做 FFT 后与矩形窗 STFT 投影；
///   * 八度之间按 2 降采样（hop 同步减半）；
///   * |响应| / sqrt(滤波器长度) 即 CQT 幅值。
library;

import 'dart:math' as math;
import 'dart:typed_data';

import 'package:fftea/fftea.dart';

import '../core/dsp_math.dart';
import '../core/fft.dart';
import '../core/resample.dart';

/// 中央 C 下方四个八度的频率：440 * 2^((24-69)/12)。
const double c1Hz = 32.703195662574829;

/// Hann 窗的等效噪声带宽。
const double _hannEnbw = 1.5;

/// [cqtMagnitude] 的结果。
class CqtResult {
  /// `nBins x T` 幅值矩阵：`magnitude[b][t]`。
  final List<Float64List> magnitude;
  final int frames;

  /// 自动估计的 tuning（CQT bin 的小数部分），或调用方覆盖值。
  final double tuning;

  /// 校准后的 `fmin`（Hz）：`C1 * 2^(tuning / bins_per_octave)`。
  final double fmin;

  const CqtResult({
    required this.magnitude,
    required this.frames,
    required this.tuning,
    required this.fmin,
  });
}

// --------------------------------------------------------------------------- //
// Tuning 估计
// --------------------------------------------------------------------------- //
/// 估计 tuning：Hann 窗 STFT（n_fft=2048，hop=512，居中、补零），对
/// `S[k] > 0.1 * max_frame` 的局部极大值做幅值抛物线插值，再取 bin 残差
/// 直方图的峰值。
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

  // 残差在 [-0.5, 0.5] 上按 resolution 分箱统计直方图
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
  // 峰值所在箱的左边界
  final step = 1.0 / (nEdges - 1);
  return -0.5 + step * best;
}

// --------------------------------------------------------------------------- //
// 小波基
// --------------------------------------------------------------------------- //
/// 几何频率集合的相对带宽。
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

/// 各频率的小波长度（gamma = 0）。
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

/// 单个八度的频域滤波器基。
class FilterBasis {
  final int nFft;
  final int nHalf; // nFft ~/ 2 + 1
  final int nFilters;
  final Float64List re;
  final Float64List im;

  /// 每个滤波器在半谱中的非零范围 `[spanStart[k], spanEnd[k])`（空集时
  /// spanEnd <= spanStart）。稀疏化后每行只覆盖几十个 bin，投影只遍历这些 bin。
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

/// 构造单个八度的频域滤波器基（Hann 窗，gamma=0）。
///
/// [fftScale] 是降采样补偿系数 `sqrt(sr / my_sr)`。
///
/// [sparsity] 稀疏化：每行把幅值低于累计占比 `sparsity` 阈值的系数置零。
/// 这些系数决定窗外泄漏，会影响首尾近静音帧的 CENS 值。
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
    // 周期 Hann 窗，长度取整数滤波器长度。
    final win = n > 1 ? hannPeriodic(n) : Float64List(n);
    var wsum = 0.0;
    for (final v in win) {
      wsum += v;
    }
    // L1 归一化与 `basis *= lengths/n_fft` 合并计算。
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
    // 对完成的行做稀疏化。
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
        var threshIdx = 0;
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
    // 记录行内首尾非零 bin，投影时跳过滤波器支撑外的空白区域。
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

/// 对 [y] 做矩形窗 STFT 并投影到 [basis]，每个滤波器返回一行幅值。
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
    // 只填充重叠部分，其余置零。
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

/// 2 倍抗混叠降采样并乘 `sqrt(2)` 保持幅值。
Float64List _decimate2(Float64List x) {
  final d = resamplePoly(x, 1, 2);
  const sqrt2 = 1.4142135623730951;
  for (var i = 0; i < d.length; i++) {
    d[i] *= sqrt2;
  }
  return d;
}

/// 计算 CQT 幅值（复 CQT 的绝对值），形状为 `nBins x T`。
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

  // 等间隔（按八度几何分布）频率网格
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

  // 提前降采样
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
    // vqt：fft_basis *= sqrt(sr / my_sr)，sr 为所有八度共享的（可能已提前
    // 降采样的）采样率。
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

  // 把所有八度裁剪到最短列数。
  var frames = responses.isEmpty ? 0 : responses.first[0].length;
  for (final r in responses) {
    if (r[0].length < frames) frames = r[0].length;
  }

  // 按提前降采样后的采样率重新计算 lengths，并除以 sqrt(lengths)。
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
