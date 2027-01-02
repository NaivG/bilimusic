import 'dart:math' as math;
import 'dart:typed_data';

import '../core/dsp_math.dart';
import 'mathx.dart';

/// 把帧包络聚合到拍上。每个输入包络同时输出：
///   * `<name>`      - 拍区间内的均值（能量 / 结构）
///   * `<name>_peak` - `beat +- peakRadius` 帧内的最大值（瞬态，容忍拍网格
///     ±23 ms 的帧量化误差）
Map<String, dynamic> beatFeatures(
  Map<String, Float64List> envs,
  Float64List beatsS,
  int sr, {
  int hop = 512,
  double period = 0.5,
  int peakRadius = 2,
}) {
  if (beatsS.isEmpty || envs.isEmpty) return <String, dynamic>{};
  final n = envs.values.first.length;
  final m = beatsS.length;
  final f = Int32List(m);
  for (var i = 0; i < m; i++) {
    var v = rintHalfEven(beatsS[i] * sr / hop);
    if (v < 0) v = 0;
    if (v > n - 1) v = n - 1;
    f[i] = v;
  }
  final fNext = Int32List(m);
  for (var i = 0; i < m - 1; i++) {
    fNext[i] = f[i + 1];
  }
  final step = math.max(1, rintHalfEven(period * sr / hop));
  fNext[m - 1] = math.min(n - 1, f[m - 1] + step);

  final out = <String, dynamic>{};
  for (final entry in envs.entries) {
    final x = entry.value;
    final vals = Float64List(m);
    for (var i = 0; i < m; i++) {
      final a = f[i];
      final b = math.max(fNext[i], a + 1);
      var sum = 0.0;
      var cnt = 0;
      for (var j = a; j < b; j++) {
        sum += x[j];
        cnt++;
      }
      vals[i] = cnt == 0 ? 0.0 : sum / cnt;
    }
    out[entry.key] = vals;
    final peaks = Float64List(m);
    for (var i = 0; i < m; i++) {
      var best = double.negativeInfinity;
      for (var d = -peakRadius; d <= peakRadius; d++) {
        var j = f[i] + d;
        if (j < 0) j = 0;
        if (j > n - 1) j = n - 1;
        if (x[j] > best) best = x[j];
      }
      peaks[i] = best;
    }
    out['${entry.key}_peak'] = peaks;
  }
  out['frame_idx'] = f;
  out['frame_idx_next'] = fNext;
  return out;
}

/// 按 5% / 95% 分位数归一化并截断到 0..1。
Float64List normalize01(Float64List x) {
  final out = Float64List(x.length);
  if (x.isEmpty) return out;
  final lo = percentileOf(x, 5.0);
  final hi = percentileOf(x, 95.0);
  final den = hi - lo + 1e-12;
  for (var i = 0; i < x.length; i++) {
    out[i] = clipNum((x[i] - lo) / den, 0.0, 1.0);
  }
  return out;
}

/// 4/4 拍下为 4 个相位打分：取各相位 downbeat 位置强度的均值，
/// `conf = (S* - median) / (max - min)` 并夹到 0..1。
Map<String, dynamic> downbeatPhase(Float64List strength) {
  final scores = Float64List(4);
  for (var p = 0; p < 4; p++) {
    var sum = 0.0;
    var cnt = 0;
    for (var i = p; i < strength.length; i += 4) {
      sum += strength[i];
      cnt++;
    }
    scores[p] = cnt == 0 ? 0.0 : sum / cnt;
  }
  var best = 0;
  for (var p = 1; p < 4; p++) {
    if (scores[p] > scores[best]) best = p;
  }
  final med = medianOf(scores);
  var mx = scores[0], mn = scores[0];
  for (var p = 1; p < 4; p++) {
    if (scores[p] > mx) mx = scores[p];
    if (scores[p] < mn) mn = scores[p];
  }
  final rng = mx - mn;
  final conf = clipNum((scores[best] - med) / (rng + 1e-12), 0.0, 1.0);
  return {
    'bar_phase': best,
    'scores': [for (final v in scores) v],
    'downbeat_conf': conf,
  };
}

/// 中值滤波，窗口大小按序列长度夹取并强制为奇数。
Float64List smoothSeries(Float64List x, int k) {
  if (k <= 1 || x.length < 3) return Float64List.fromList(x);
  var size = math.min(k, (x.length ~/ 2) * 2 + 1);
  if (size.isEven) size += 1;
  return medianFilter1d(x, size);
}

/// 前奏结束点：连续 8 拍低频能量高于低频中位数一半的第一段。
double estimateIntroEnd(Float64List beatsS, Float64List low, double lowMedian) {
  if (beatsS.isEmpty) return 0.0;
  final thr = 0.5 * math.max(lowMedian, 1e-9);
  const run = 8;
  final limit = math.max(0, low.length - run + 1);
  for (var i = 0; i < limit; i++) {
    var all = true;
    for (var j = 0; j < run; j++) {
      if (!(low[i + j] > thr)) {
        all = false;
        break;
      }
    }
    if (all) return beatsS[i];
  }
  return 0.0;
}

/// 尾奏起点：平滑后的全频包络低于中位数 0.72 倍的末尾衰减段起点。
double estimateOutroStart(
  Float64List beatsS,
  Float64List full,
  double duration,
  double fullMedian,
) {
  if (beatsS.length < 8) return math.max(0.0, duration * 0.85);
  final smooth = smoothSeries(full, 9);
  final thr = 0.72 * math.max(fullMedian, 1e-9);
  var idx = -1;
  for (var i = smooth.length - 1; i >= 0; i--) {
    if (!(smooth[i] < thr)) {
      idx = i;
      break;
    }
  }
  if (idx < 0) return beatsS[0];
  final start = math.min(beatsS.length - 1, idx + 1);
  return beatsS[start];
}

/// 轻量 Foote 风格分段：从小节级 log-RMS 新颖度峰值检测段落边界。
///
/// 提供小节级频段 / 色度 / 人声特征时，边界新颖度还会考虑和声、低 / 高频段
/// 与前景变化，而不只是响度。返回结构保持 `{time_s, strength}` 供规划器与
/// UI 使用。
List<Map<String, dynamic>> sectionsFromBars(
  List<double> barsS,
  Float64List barFull, {
  Float64List? barLow,
  Float64List? barMid,
  Float64List? barHigh,
  List<List<double>>? barChroma,
  Float64List? barVocal,
}) {
  if (barFull.length < 9) return <Map<String, dynamic>>[];
  final n = barFull.length;
  final x = Float64List(n);
  for (var i = 0; i < n; i++) {
    x[i] = math.log(1.0 + barFull[i]);
  }
  final sm = smoothSeries(x, 3);
  final e = Float64List(n - 1);
  var eMax = 0.0;
  for (var i = 0; i < n - 1; i++) {
    e[i] = (sm[i + 1] - sm[i]).abs();
    if (e[i] > eMax) eMax = e[i];
  }

  final hasExtras =
      barChroma != null &&
          barChroma.length >= n &&
          barChroma.any((r) => r.length == 12 && r.any((v) => v > 1e-9)) ||
      barVocal != null && barVocal.length >= n ||
      barLow != null && barLow.length >= n ||
      barMid != null && barMid.length >= n ||
      barHigh != null && barHigh.length >= n;
  if (eMax <= 1e-9 && !hasExtras) return <Map<String, dynamic>>[];

  final d = Float64List(n - 1);
  if (!hasExtras) {
    for (var i = 0; i < n - 1; i++) {
      d[i] = e[i];
    }
  } else {
    // 把响度变化归一化到 0..1 并混合多个独立证据通道；每个通道按各自的
    // 95% 分位数归一化，安静曲目也能得到可用的乐句边界。
    Float64List? bandJump(Float64List? band) {
      if (band == null || band.length < n) return null;
      final out = Float64List(n - 1);
      for (var i = 0; i < n - 1; i++) {
        out[i] = (math.log(1.0 + band[i + 1]) - math.log(1.0 + band[i])).abs();
      }
      return out;
    }

    final low = bandJump(barLow);
    final mid = bandJump(barMid);
    final high = bandJump(barHigh);
    final chroma = Float64List(n - 1);
    var hasChroma = false;
    if (barChroma != null && barChroma.length >= n) {
      for (var i = 0; i < n - 1; i++) {
        final a = barChroma[i];
        final b = barChroma[i + 1];
        if (a.length != 12 || b.length != 12) continue;
        var dot = 0.0;
        var na = 0.0;
        var nb = 0.0;
        for (var c = 0; c < 12; c++) {
          dot += a[c] * b[c];
          na += a[c] * a[c];
          nb += b[c] * b[c];
        }
        if (na > 1e-12 && nb > 1e-12) {
          final sim = dot / math.sqrt(na * nb);
          chroma[i] = clipNum(1.0 - sim, 0.0, 1.0);
          if (chroma[i] > 1e-6) hasChroma = true;
        }
      }
    }
    final vocal = Float64List(n - 1);
    var hasVocal = false;
    if (barVocal != null && barVocal.length >= n) {
      for (var i = 0; i < n - 1; i++) {
        vocal[i] = (barVocal[i + 1] - barVocal[i]).abs();
        if (vocal[i] > 1e-6) hasVocal = true;
      }
    }
    double norm(double v, double den) =>
        den > 1e-9 ? clipNum(v / den, 0.0, 1.0) : 0.0;
    final eP95 = percentileOf(e, 95.0) + 1e-12;
    final lowP95 = low == null ? 1.0 : percentileOf(low, 95.0) + 1e-12;
    final midP95 = mid == null ? 1.0 : percentileOf(mid, 95.0) + 1e-12;
    final highP95 = high == null ? 1.0 : percentileOf(high, 95.0) + 1e-12;
    final chromaP95 = hasChroma ? percentileOf(chroma, 95.0) + 1e-12 : 1.0;
    final vocalP95 = hasVocal ? percentileOf(vocal, 95.0) + 1e-12 : 1.0;
    for (var i = 0; i < n - 1; i++) {
      var v = 0.50 * norm(e[i], eP95);
      var weight = 0.50;
      if (hasChroma) {
        v += 0.22 * norm(chroma[i], chromaP95);
        weight += 0.22;
      }
      if (hasVocal) {
        v += 0.14 * norm(vocal[i], vocalP95);
        weight += 0.14;
      }
      if (low != null || mid != null || high != null) {
        var bands = 0.0;
        var cnt = 0;
        if (low != null) {
          bands += norm(low[i], lowP95);
          cnt++;
        }
        if (mid != null) {
          bands += norm(mid[i], midP95);
          cnt++;
        }
        if (high != null) {
          bands += norm(high[i], highP95);
          cnt++;
        }
        if (cnt > 0) {
          v += 0.14 * bands / cnt;
          weight += 0.14;
        }
      }
      d[i] = weight > 0 ? v / weight : 0.0;
    }
  }

  var dMax = 0.0;
  for (var i = 0; i < d.length; i++) {
    if (d[i] > dMax) dMax = d[i];
  }
  if (dMax <= 1e-9) return <Map<String, dynamic>>[];
  final thr = percentileOf(d, hasExtras ? 82.0 : 85.0);
  final cuts = <int>[];
  for (var i = 2; i < d.length - 2; i++) {
    if (d[i] >= thr && d[i] >= d[i - 1] && d[i] >= d[i + 1]) {
      if (cuts.isEmpty || (i - cuts.last) >= 4) cuts.add(i);
    }
  }
  final out = <Map<String, dynamic>>[];
  for (final i in cuts) {
    final j = math.min(barsS.length - 1, i + 1);
    out.add({
      'time_s': roundN(barsS[j], 3),
      'strength': roundN(d[i] / (dMax + 1e-12), 3),
    });
  }
  return out;
}
