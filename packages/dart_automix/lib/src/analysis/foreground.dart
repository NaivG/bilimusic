/// 立体声前景 / 人声概率分析。
///
/// 在 22.05 kHz 分析流上运行中心 / 侧向前景估计：2048 点 STFT 在 22.05 kHz
/// 下的频点间隔（10.77 Hz）与窗长（92.9 ms）等同于 44.1 kHz 下的 4096 点，
/// 因此模型系数可直接复用。
///
/// 输出逐帧前景概率：中心声道占优时取主分支，侧向占优时取宽场分支。
/// 结果按小节聚合，供规划器做前景 / 人声保护。单声道输入没有立体声证据，
/// 跳过该分支。
library;

import 'dart:math' as math;
import 'dart:typed_data';

import '../core/fft.dart';

/// 前景模型的 64 维特征权重与截距。
const List<double> _coefficients = <double>[
  0.0619217679,
  0.0529279282,
  0.0345799468,
  0.0145265077,
  0.0327563982,
  -0.0190654521,
  0.0801416886,
  0.0516329629,
  0.0119872369,
  0.0555286294,
  0.141713022,
  0.11724674,
  0.0769200655,
  0.0434602166,
  -0.00421610497,
  0.0522293172,
  0.0797819387,
  -0.0158496164,
  0.0084281613,
  0.0615140243,
  0.312007281,
  1.89088811,
  0.537762426,
  2.58021814,
  -1.20880333,
  -0.0363256164,
  -0.00874497278,
  0.0327705403,
  -0.0012366286,
  -0.0913038154,
  -0.0108994199,
  0.00562131618,
  0.0507165474,
  0.017829153,
  0.00812235936,
  -0.00475479999,
  0.0241308086,
  -0.0738791604,
  0.0487154442,
  0.0474326229,
  0.0372512559,
  0.0447568687,
  0.1783306,
  0.00954179405,
  -0.0476957126,
  -0.0289241276,
  -0.0334377483,
  0.0393748143,
  0.230381811,
  0.0537811166,
  -0.0574759324,
  0.0631374645,
  2.06255805,
  4.82125642,
  0.893294666,
  3.79046345,
  -6.17903262,
  -0.0576241111,
  -0.0277088298,
  0.0896848542,
  0.036803908,
  -0.0482303057,
  -0.011846009,
  -0.00191826195,
  12.185884,
];

const int _frameSize = 2048;

/// 22.05 kHz 下约 46.4 ms（与 44.1 kHz 下的 2048 点一致）。
const int _frameHop = 1024;

const List<double> _bandEdgesHz = <double>[
  45,
  150,
  350,
  750,
  1500,
  3000,
  5000,
  8000,
  12000,
];

/// 逐帧前景证据。帧间隔为 [_frameHop] / 22050 s，第 i 帧中心在
/// `centers[i]` 秒。
class ForegroundResult {
  final Float64List centers;

  /// 中心前景活跃概率（0..1）。
  final Float64List likelihood;

  /// 侧向占优时的前景证据；中心占优处为 0。
  final Float64List wideLikelihood;

  /// 每帧 150–5000 Hz 范围内的侧向能量占比（0 = 纯中心，1 = 纯侧向）。
  final Float64List width;

  const ForegroundResult({
    required this.centers,
    required this.likelihood,
    required this.wideLikelihood,
    required this.width,
  });

  int get frames => centers.length;

  /// 规划器使用的前景概率（中心与侧向取较大值）。
  double combinedAt(int i) {
    final a = likelihood[i];
    final b = wideLikelihood[i];
    return a >= b ? a : b;
  }
}

/// 从两个等长声道中提取立体声前景证据（[sampleRate] 为 22.05 kHz）。
/// 输入过短、声道不等长或采样率非法时返回 null。
ForegroundResult? extractForeground(
  Float32List left,
  Float32List right,
  int sampleRate,
) {
  if (sampleRate <= 0 || left.length != right.length) return null;
  final n = left.length;
  if (n < _frameSize) return null;
  final frames = 1 + (n - _frameSize) ~/ _frameHop;
  if (frames < 2) return null;

  final window = Float64List(_frameSize);
  var windowEnergy = 0.0;
  for (var i = 0; i < _frameSize; i++) {
    // 对称 Hann 窗（分母 N - 1），与 onset STFT 使用的周期 Hann 不同。
    final w = 0.5 - 0.5 * math.cos(2.0 * math.pi * i / (_frameSize - 1));
    window[i] = w;
    windowEnergy += w * w;
  }
  final scale = 2.0 / (_frameSize * windowEnergy + 1e-12);

  final nBins = 1 + _frameSize ~/ 2;
  final binHz = sampleRate / _frameSize;
  final freq = Float64List(nBins);
  for (var k = 0; k < nBins; k++) {
    freq[k] = k * binHz;
  }
  // 按频段边界做左侧二分查找（与 searchsorted 一致）。
  final limits = Int32List(_bandEdgesHz.length);
  var search = 0;
  for (var e = 0; e < _bandEdgesHz.length; e++) {
    final target = _bandEdgesHz[e];
    while (search < nBins && freq[search] < target) {
      search++;
    }
    limits[e] = search;
  }
  // 频段数组截到最后一个边界（12000 Hz）；22.05 kHz 下 Nyquist 为
  // 11025 Hz，因此夹到 nBins。特征只读取前 7 段（到 8000 Hz），保留 8 段。
  final bandStarts = Int32List(8);
  for (var b = 0; b < 8; b++) {
    bandStarts[b] = limits[b].clamp(0, nBins);
  }
  final bandEnds = Int32List(8);
  for (var b = 0; b < 8; b++) {
    final end = limits[b + 1];
    bandEnds[b] = (end > nBins ? nBins : end).clamp(bandStarts[b], nBins);
  }
  final lastBin = bandEnds[7];

  final plan = FftPlan(_frameSize);
  final bufL = Float64x2List(_frameSize);
  final bufR = Float64x2List(_frameSize);
  final mid = Float64List(lastBin);
  final side = Float64List(lastBin);

  // 每帧每分支 6 种度量 × 8 个频段 = 48 个特征。
  final primary = Float64List(frames * 48);
  final alternate = Float64List(frames * 48);
  final width = Float64List(frames);
  final centers = Float64List(frames);

  final prevCenterPrim = Float64List(lastBin);
  final prevCenterAlt = Float64List(lastBin);
  final centerBuf = Float64List(lastBin);
  final peaksBuf = Float64List(lastBin);
  final motionBuf = Float64List(lastBin);
  final smoothBuf = Float64List(lastBin);

  for (var t = 0; t < frames; t++) {
    final base = t * _frameHop;
    for (var i = 0; i < _frameSize; i++) {
      final w = window[i];
      bufL[i] = Float64x2(left[base + i] * w, 0.0);
      bufR[i] = Float64x2(right[base + i] * w, 0.0);
    }
    plan.forwardInPlace(bufL);
    plan.forwardInPlace(bufR);
    for (var k = 0; k < lastBin; k++) {
      final l = bufL[k];
      final r = bufR[k];
      final mr = 0.5 * (l.x + r.x);
      final mi = 0.5 * (l.y + r.y);
      final sr = 0.5 * (l.x - r.x);
      final si = 0.5 * (l.y - r.y);
      mid[k] = math.sqrt(mr * mr + mi * mi);
      side[k] = math.sqrt(sr * sr + si * si);
    }

    // 主分支：中心为前景，侧向为背景。
    _profileFrame(
      mid,
      side,
      scale,
      bandStarts,
      bandEnds,
      lastBin,
      prevCenterPrim,
      centerBuf,
      peaksBuf,
      motionBuf,
      smoothBuf,
      primary,
      t * 48,
      t == 0,
    );
    // 备选分支：宽场为前景（侧向占优），中心为背景。
    _profileFrame(
      side,
      mid,
      scale,
      bandStarts,
      bandEnds,
      lastBin,
      prevCenterAlt,
      centerBuf,
      peaksBuf,
      motionBuf,
      smoothBuf,
      alternate,
      t * 48,
      t == 0,
    );

    // 中频段（第 1..5 段：150–5000 Hz）的侧向能量占比。
    var midBand = 0.0;
    var sideBand = 0.0;
    for (var k = bandStarts[1]; k < bandEnds[5]; k++) {
      final m = mid[k];
      final s = side[k];
      midBand += m * m;
      sideBand += s * s;
    }
    width[t] = sideBand / math.max(midBand + sideBand, 1e-12);
    centers[t] = (t * _frameHop + _frameSize / 2.0) / sampleRate;
  }

  final predPrimary = _predict(primary, frames);
  final predAlternate = _predict(alternate, frames);

  // 仅当侧向能量在 150–5000 Hz 占优时采信备选分支；它只能标记重叠，
  // 不会清除前景。
  final midSum = Float64List(frames);
  final sideSum = Float64List(frames);
  for (var t = 0; t < frames; t++) {
    final o = t * 48;
    var m = 0.0;
    var s = 0.0;
    for (var b = 1; b < 6; b++) {
      m += primary[o + b];
      s += primary[o + 8 + b];
    }
    midSum[t] = m;
    sideSum[t] = s;
  }
  final midSmooth = _uniformFilter1d(midSum, 11);
  final sideSmooth = _uniformFilter1d(sideSum, 11);
  final wide = Float64List(frames);
  for (var t = 0; t < frames; t++) {
    if (sideSmooth[t] > midSmooth[t] && sideSmooth[t] > 1e-4) {
      wide[t] = predAlternate[t];
    }
  }

  return ForegroundResult(
    centers: centers,
    likelihood: predPrimary,
    wideLikelihood: wide,
    width: width,
  );
}

/// 累加一帧的 48 维特征行。
void _profileFrame(
  Float64List near, // "mid" magnitude for this view
  Float64List far, // "side" magnitude for this view
  double scale,
  Int32List bandStarts,
  Int32List bandEnds,
  int lastBin,
  Float64List prevCenter,
  Float64List centerBuf,
  Float64List peaksBuf,
  Float64List motionBuf,
  Float64List smoothBuf,
  Float64List out,
  int offset,
  bool firstFrame,
) {
  for (var k = 0; k < lastBin; k++) {
    var c = near[k] - 1.8 * far[k];
    if (c < 0) c = 0;
    centerBuf[k] = c;
    if (firstFrame) {
      motionBuf[k] = 0.0;
    } else {
      final diff = c - prevCenter[k];
      motionBuf[k] = diff > 0 ? diff : 0;
    }
  }
  // 沿频率轴做 11 点滑动平均（边缘反射）。
  _uniformAlongBins(centerBuf, smoothBuf, lastBin, 11);
  for (var k = 0; k < lastBin; k++) {
    final p = centerBuf[k] - smoothBuf[k];
    peaksBuf[k] = p > 0 ? p : 0;
  }
  for (var k = 0; k < lastBin; k++) {
    prevCenter[k] = centerBuf[k];
  }

  for (var b = 0; b < 8; b++) {
    final lo = bandStarts[b];
    final hi = bandEnds[b];
    var pMid = 0.0;
    var pSide = 0.0;
    var pCenter = 0.0;
    var pPeaks = 0.0;
    var pCenter4 = 0.0;
    var pMotion = 0.0;
    for (var k = lo; k < hi; k++) {
      final m = near[k];
      final s = far[k];
      final c = centerBuf[k];
      final pk = peaksBuf[k];
      final mo = motionBuf[k];
      pMid += m * m;
      pSide += s * s;
      pCenter += c * c;
      pPeaks += pk * pk;
      final c2 = c * c;
      pCenter4 += c2 * c2;
      pMotion += mo * mo;
    }
    // 布局：6 种度量 × 8 个频段。集中度用未缩放的功率比计算，其余度量乘 scale。
    out[offset + b] = pMid * scale;
    out[offset + 8 + b] = pSide * scale;
    out[offset + 16 + b] = pCenter * scale;
    out[offset + 24 + b] = pPeaks * scale;
    out[offset + 32 + b] = pCenter4 / (1e-8 + pCenter * pCenter);
    out[offset + 40 + b] = pMotion * scale;
  }
}

/// 一维数组的滑动平均（边界反射）。
void _uniformAlongBins(Float64List x, Float64List out, int n, int size) {
  final half = size ~/ 2;
  final inv = 1.0 / size;
  final period = 2 * n;
  int reflect(int j) {
    var k = j % period;
    if (k < 0) k += period;
    if (k >= n) k = period - 1 - k;
    return k;
  }

  for (var i = 0; i < n; i++) {
    var sum = 0.0;
    for (var d = -half; d <= half; d++) {
      sum += x[reflect(i + d)];
    }
    out[i] = sum * inv;
  }
}

/// 每帧 64 维特征：来自 11 帧与 41 帧两种时间池化尺度。
Float64List _featureMatrix(Float64List framesFeatures, int frames) {
  final out = Float64List(frames * 64);
  // 度量：0 = mid²，1 = side²，2 = center²，3 = peaks²，4 = 集中度，5 = motion²。
  Float64List sliceMeasure(int measure) {
    final m = Float64List(frames * 8);
    for (var t = 0; t < frames; t++) {
      final src = t * 48 + measure * 8;
      final dst = t * 8;
      for (var b = 0; b < 8; b++) {
        m[dst + b] = framesFeatures[src + b];
      }
    }
    return m;
  }

  final measures = <Float64List>[for (var m = 0; m < 6; m++) sliceMeasure(m)];

  void writeProfile(int count, int colBase) {
    Float64List pool(Float64List x) => _uniformFilter1d(x, count);
    final midP = pool(measures[0]);
    final sideP = pool(measures[1]);
    final centerP = pool(measures[2]);
    final peaksP = pool(measures[3]);
    final concP = pool(measures[4]);
    final motionP = pool(measures[5]);

    const floor = 1e-8;
    double db(double p) => 10.0 * math.log(p > floor ? p : floor) / math.ln10;

    final band = Float64List(frames * 8);
    final voice = Float64List(frames * 8);
    final level = Float64List(frames * 8);
    final peakTerm = Float64List(frames * 8);
    final motionTerm = Float64List(frames * 8);
    final deviation = Float64List(frames * 8);

    for (var t = 0; t < frames; t++) {
      for (var b = 0; b < 8; b++) {
        final i = t * 8 + b;
        final bandP = midP[i] + sideP[i];
        final centerPw = centerP[i];
        final lv = db(measures[2][i]);
        band[i] = db(bandP);
        voice[i] = db(centerPw);
        level[i] = lv;
        peakTerm[i] = db(peaksP[i]) - voice[i];
        motionTerm[i] = db(motionP[i]) - voice[i];
      }
    }
    // 标准差：sqrt(max(pool(level²) - pool(level)², 0))
    final level2 = Float64List(frames * 8);
    for (var i = 0; i < level2.length; i++) {
      level2[i] = level[i] * level[i];
    }
    final poolLevel = _uniformFilter1d(level, count);
    final poolLevel2 = _uniformFilter1d(level2, count);
    for (var i = 0; i < deviation.length; i++) {
      final v = poolLevel2[i] - poolLevel[i] * poolLevel[i];
      deviation[i] = v > 0 ? math.sqrt(v) : 0.0;
    }

    // 特征列：各度量的第 1..5 段 + 总频段与高频段两个值。
    final measuresOut = <Float64List>[
      voice,
      Float64List(frames * 8),
      peakTerm,
      motionTerm,
      concP,
      deviation,
    ];
    for (var i = 0; i < measuresOut[1].length; i++) {
      measuresOut[1][i] = voice[i] - band[i];
    }
    for (var t = 0; t < frames; t++) {
      var col = colBase;
      for (final arr in measuresOut) {
        for (var b = 1; b < 6; b++) {
          out[t * 64 + col++] = arr[t * 8 + b];
        }
      }
      out[t * 64 + col++] = band[t * 8 + 0];
      out[t * 64 + col++] = band[t * 8 + 6];
    }
  }

  writeProfile(11, 0);
  writeProfile(41, 32);
  return out;
}

/// 对 `[frames x stride]` 矩阵按行做滑动平均，边界按半样本对称反射。
Float64List _uniformFilter1d(Float64List x, int size) {
  final frames = x.length ~/ 8;
  final out = Float64List(x.length);
  if (frames == 0) return out;
  if (frames == 1) return Float64List.fromList(x);
  final half = size ~/ 2;
  final inv = 1.0 / size;
  final period = 2 * frames;
  int reflect(int j) {
    var k = j % period;
    if (k < 0) k += period;
    if (k >= frames) k = period - 1 - k;
    return k;
  }

  // 滑动窗口；边界半样本对称反射（d c b a | a b c d）。
  for (var t = 0; t < frames; t++) {
    for (var b = 0; b < 8; b++) {
      var sum = 0.0;
      for (var d = -half; d <= half; d++) {
        sum += x[reflect(t + d) * 8 + b];
      }
      out[t * 8 + b] = sum * inv;
    }
  }
  return out;
}

Float64List _predict(Float64List framesFeatures, int frames) {
  final feats = _featureMatrix(framesFeatures, frames);
  final out = Float64List(frames);
  for (var t = 0; t < frames; t++) {
    var z = _coefficients[64];
    final base = t * 64;
    for (var j = 0; j < 64; j++) {
      z += feats[base + j] * _coefficients[j];
    }
    out[t] = 1.0 / (1.0 + math.exp(-z.clamp(-30.0, 30.0)));
  }
  return out;
}

/// 在 [time] 秒处对逐帧序列做线性插值。
double foregroundAt(ForegroundResult fg, Float64List likelihood, double time) {
  final n = fg.centers.length;
  if (n == 0) return 0.0;
  if (time <= fg.centers[0]) return likelihood[0];
  if (time >= fg.centers[n - 1]) return likelihood[n - 1];
  var lo = 0;
  var hi = n - 1;
  while (hi - lo > 1) {
    final mid = (lo + hi) >> 1;
    if (fg.centers[mid] <= time) {
      lo = mid;
    } else {
      hi = mid;
    }
  }
  final span = fg.centers[hi] - fg.centers[lo];
  final u = span > 1e-9 ? (time - fg.centers[lo]) / span : 0.0;
  return likelihood[lo] * (1.0 - u) + likelihood[hi] * u;
}
