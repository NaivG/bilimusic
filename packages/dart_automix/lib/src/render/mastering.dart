import 'dart:math' as math;
import 'dart:typed_data';

import '../core/audio_buffer.dart';
import '../core/dsp_math.dart';
import '../core/loudness.dart';
import '../core/resample.dart';

// look-ahead true-peak limiter（对应 Python `engine/render.py::limiter`）。
// 这里**不含** `normalize_lufs`：EQ 过渡片段必须与 A/B 两端保持同电平，
// 片段路径不做 LUFS 归一。
//
// limiter 用 4 倍多相过采样检测 inter-sample 峰值，再由所需增益构造增益曲线：
// 先对 look-ahead 窗口取滑动最小值，再对 hold 窗口取滑动最小值，高斯平滑，
// 延迟补偿，最后用 tanh 软削波兜底。最多迭代三轮；残余的真峰超出量用一次
// 全局缩放修正，保证 ceiling 一定成立。

class LimiterResult {
  final AudioBuffer audio;
  final Map<String, dynamic> info;

  /// 未四舍五入的真峰（dBTP），供调试/报告复用。
  final double truePeakDbtp;

  const LimiterResult(this.audio, this.info, this.truePeakDbtp);
}

double _dbToLin(double db) => math.pow(10.0, db / 20.0).toDouble();

/// 4 倍过采样的逐样本峰值包络（跨声道取最大值），即 limiter 增益计算机
/// 使用的信号（对应 `scipy.signal.resample_poly` 4 倍上采样）。
Float64List truePeakEnvelope(AudioBuffer x, {int oversample = 4}) {
  final n = x.length;
  final env = Float64List(n); // 跨声道最大值
  for (final ch in x.channels) {
    final up = resamplePoly(ch, oversample, 1);
    final k = math.min(up.length ~/ oversample, n);
    var last = 0.0;
    for (var i = 0; i < k; i++) {
      var pk = 0.0;
      final base = i * oversample;
      for (var j = 0; j < oversample; j++) {
        final a = up[base + j].abs();
        if (a > pk) pk = a;
      }
      if (pk > env[i]) env[i] = pk;
      last = pk;
    }
    if (k < n) {
      for (var i = k; i < n; i++) {
        if (last > env[i]) env[i] = last;
      }
    }
  }
  return env;
}

/// `scipy.ndimage.minimum_filter1d(x, size, mode='nearest')`，用单调队列实现
/// 的 O(n) 滑动最小值（scipy 内部也是同样的策略）。
Float64List minimumFilter1d(Float64List x, int size) {
  final n = x.length;
  if (n == 0 || size <= 1) return Float64List.fromList(x);
  final left = size ~/ 2;
  final right = size - 1 - left;
  final out = Float64List(n);
  final cap = size + 2;
  final dq = Int32List(cap);
  var head = 0;
  var len = 0;
  double ev(int j) => x[j < 0 ? 0 : (j >= n ? n - 1 : j)];
  for (var j = -left; j <= n - 1 + right; j++) {
    final v = ev(j);
    while (len > 0 && ev(dq[(head + len - 1) % cap]) >= v) {
      len--;
    }
    dq[(head + len) % cap] = j;
    len++;
    final minPos = j - size + 1;
    while (len > 0 && dq[head] < minPos) {
      head = (head + 1) % cap;
      len--;
    }
    final i = j - right;
    if (i >= 0 && i < n) {
      out[i] = ev(dq[head]);
    }
  }
  return out;
}

/// `scipy.ndimage.gaussian_filter1d(x, sigma, mode='nearest')`，采用 scipy
/// 默认的 `truncate=4.0`：半径 = int(4*sigma + 0.5)，权重
/// exp(-0.5*(i/sigma)^2) 在截断核内归一化，边缘按最近值延拓。
Float64List gaussianFilter1d(
  Float64List x,
  double sigma, {
  double truncate = 4.0,
}) {
  final n = x.length;
  if (n == 0) return Float64List(0);
  if (sigma <= 0) return Float64List.fromList(x);
  final radius = (truncate * sigma + 0.5).floor();
  final weights = Float64List(2 * radius + 1);
  var sum = 0.0;
  for (var i = -radius; i <= radius; i++) {
    final t = i / sigma;
    final w = math.exp(-0.5 * t * t);
    weights[i + radius] = w;
    sum += w;
  }
  if (sum > 0) {
    final inv = 1.0 / sum;
    for (var i = 0; i < weights.length; i++) {
      weights[i] *= inv;
    }
  }
  final out = Float64List(n);
  for (var i = 0; i < n; i++) {
    var acc = 0.0;
    final lo = i - radius;
    final hi = i + radius;
    if (lo < 0 || hi >= n) {
      // 最近值延拓
      for (var k = -radius; k <= radius; k++) {
        var j = i + k;
        if (j < 0) j = 0;
        if (j >= n) j = n - 1;
        acc += x[j] * weights[k + radius];
      }
    } else {
      for (var k = 0; k < weights.length; k++) {
        acc += x[lo + k] * weights[k];
      }
    }
    out[i] = acc;
  }
  return out;
}

/// `engine/render.py::limiter`（算法见本文件顶部说明）。
///
/// - [ceilingDbtp]：真峰上限（dBTP），默认 -1.0；
/// - [lookaheadMs] / [releaseMs]：look-ahead 与释放时间；
/// - [oversample]：真峰检测的过采样倍数。
LimiterResult limiter(
  AudioBuffer x,
  int sr, {
  double ceilingDbtp = -1.0,
  double lookaheadMs = 6.0,
  double releaseMs = 120.0,
  int oversample = 4,
}) {
  final ceilLin = _dbToLin(ceilingDbtp);
  final la = math.max(1, (lookaheadMs / 1000.0 * sr).round());
  final hold = math.max(la, (releaseMs / 1000.0 * sr).round());
  final n = x.length;

  final y = x.copy();
  var peakBefore = 0.0;
  for (final ch in y.channels) {
    for (final v in ch) {
      final a = v.abs();
      if (a > peakBefore) peakBefore = a;
    }
  }
  peakBefore += 1e-12;
  var grDb = 0.0;

  // 快路径：样本峰明显低于 ceiling，只复核真峰，若仍超出就整体缩放。
  if (20.0 * math.log(peakBefore) / math.ln10 < ceilingDbtp - 0.5) {
    var tp = truePeakDb(y.channels, sr, oversample: oversample);
    if (tp > ceilingDbtp + 0.05) {
      y.scale(_dbToLin(ceilingDbtp - tp));
      tp = truePeakDb(y.channels, sr, oversample: oversample);
    }
    final info = <String, dynamic>{
      'limiter_gr_db': 0.0,
      'limiter_peak_in_dbfs': _round2(20.0 * math.log(peakBefore) / math.ln10),
      'limiter_true_peak_out_dbtp': _round2(tp),
      'limiter_passthrough': true,
    };
    return LimiterResult(y, info, tp);
  }

  for (var it = 0; it < 3; it++) {
    final env = truePeakEnvelope(y, oversample: oversample);
    final gReq = Float64List(n);
    var gMin = double.infinity;
    for (var i = 0; i < n; i++) {
      final e = math.max(env[i], 1e-9);
      final g = math.min(1.0, ceilLin / e);
      gReq[i] = g;
      if (g < gMin) gMin = g;
    }
    if (gMin >= 0.999) break;
    var g = minimumFilter1d(gReq, la + 1);
    g = minimumFilter1d(g, hold + 1);
    g = gaussianFilter1d(g, math.max(1.0, la / 2.0));
    for (var i = 0; i < n; i++) {
      g[i] = g[i].clamp(0.0, 1.0);
    }
    final shift = la ~/ 2;
    final gDelayed = Float64List(n)..fillRange(0, n, 1.0);
    if (shift > 0) {
      for (var i = shift; i < n; i++) {
        gDelayed[i] = g[i - shift];
      }
    } else {
      gDelayed.setAll(0, g);
    }
    var gMinDelayed = double.infinity;
    for (var i = 0; i < n; i++) {
      if (gDelayed[i] < gMinDelayed) gMinDelayed = gDelayed[i];
    }
    grDb = math.max(
      grDb,
      -20.0 * math.log(math.max(gMinDelayed, 1e-9)) / math.ln10,
    );
    for (final ch in y.channels) {
      for (var i = 0; i < n; i++) {
        ch[i] *= gDelayed[i];
      }
    }
    // 只有在样本峰仍超过 ceiling 时才启用软削波兜底。
    var pk = 0.0;
    for (final ch in y.channels) {
      for (final v in ch) {
        final a = v.abs();
        if (a > pk) pk = a;
      }
    }
    if (pk > ceilLin) {
      final k = ceilLin / pk;
      final scale = k / ceilLin; // y * k / ceil_lin
      for (final ch in y.channels) {
        for (var i = 0; i < n; i++) {
          ch[i] = _tanh(ch[i] * scale) * ceilLin;
        }
      }
    }
  }

  var tp = truePeakDb(y.channels, sr, oversample: oversample);
  if (tp > ceilingDbtp + 0.05) {
    y.scale(_dbToLin(ceilingDbtp - tp));
    tp = truePeakDb(y.channels, sr, oversample: oversample);
  }
  final info = <String, dynamic>{
    'limiter_gr_db': _round2(grDb),
    'limiter_peak_in_dbfs': _round2(20.0 * math.log(peakBefore) / math.ln10),
    'limiter_true_peak_out_dbtp': _round2(tp),
  };
  return LimiterResult(y, info, tp);
}

double _tanh(double v) {
  // dart:math 没有 tanh；用 exp 形式并加饱和保护。
  if (v > 20.0) return 1.0;
  if (v < -20.0) return -1.0;
  final e = math.exp(2.0 * v);
  return (e - 1.0) / (e + 1.0);
}

double _round2(double v) => roundN(v, 2);
