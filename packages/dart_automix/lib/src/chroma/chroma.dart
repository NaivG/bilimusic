/// 色度与调性分析。
///
/// 公开接口：
///   * [ChromaFeatures]        — 12 x T 色度、帧新颖度、hop
///   * [computeChromaCens]     — CQT → chroma → CENS 管线
///   * [estimateKeyFields]     — Krumhansl-Kessler 调性估计 JSON 字段
///   * [keyProfileOf]、[camelotOf]、[keyName]、[relativeKey]
library;

import 'dart:math' as math;
import 'dart:typed_data';

import '../core/dsp_math.dart';
import 'cqt.dart';

/// CENS 色度与帧级色度新颖度。
class ChromaFeatures {
  /// 12 行 × T 列：`chroma[c][t]` 为第 `t` 帧音级 `c`（0 = C）的 CENS 能量。
  final List<Float64List> chroma;

  /// 长度 T：`1 - cos(chroma[:, t], chroma[:, t-1])`，截断到非负，
  /// `novelty[0] = 0`。
  final Float64List novelty;

  /// 分析 hop 的采样点数（`max(2048, round(0.25 * sr))`）。
  final int hop;

  const ChromaFeatures({
    required this.chroma,
    required this.novelty,
    required this.hop,
  });

  int get frames => chroma.isEmpty ? 0 : chroma[0].length;
}

// --------------------------------------------------------------------------- //
// 调性查表
// --------------------------------------------------------------------------- //
const List<String> pcNames = [
  'C',
  'C#',
  'D',
  'D#',
  'E',
  'F',
  'F#',
  'G',
  'G#',
  'A',
  'A#',
  'B',
];

const List<double> kkMajor = [
  6.35,
  2.23,
  3.48,
  2.33,
  4.38,
  4.09,
  2.52,
  5.19,
  2.39,
  3.66,
  2.29,
  2.88,
];

const List<double> kkMinor = [
  6.33,
  2.68,
  3.52,
  5.38,
  2.60,
  3.53,
  2.54,
  4.75,
  3.98,
  2.69,
  3.34,
  3.17,
];

/// Camelot 轮：音级 → 编号，大调（B 侧）。
const List<int> majorCamelot = [8, 3, 10, 5, 12, 7, 2, 9, 4, 11, 6, 1];

/// Camelot 轮：音级 → 编号，小调（A 侧）。
const List<int> minorCamelot = [5, 12, 7, 2, 9, 4, 11, 6, 1, 8, 3, 10];

/// 返回 `tonicPc` / `mode` 对应的 12 维 Krumhansl-Kessler 模板。
Float64List keyProfileOf(int tonicPc, String mode) {
  final base = mode == 'major' ? kkMajor : kkMinor;
  final pc = ((tonicPc % 12) + 12) % 12;
  final out = Float64List(12);
  for (var i = 0; i < 12; i++) {
    out[i] = base[(((i - pc) % 12) + 12) % 12];
  }
  return out;
}

/// 调性的 Camelot 记法，如 `D major -> "10B"`、`B minor -> "10A"`。
String camelotOf(int tonicPc, String mode) {
  final pc = ((tonicPc % 12) + 12) % 12;
  final n = mode == 'major' ? majorCamelot[pc] : minorCamelot[pc];
  return mode == 'major' ? '${n}B' : '${n}A';
}

/// 可读调性名，如 `"D major"`。
String keyName(int tonicPc, String mode) {
  final pc = ((tonicPc % 12) + 12) % 12;
  return '${pcNames[pc]} $mode';
}

/// 关系大 / 小调（相同 Camelot 编号、另一侧字母）。
Map<String, dynamic> relativeKey(int tonicPc, String mode) {
  final int pc;
  final String m;
  if (mode == 'major') {
    pc = ((tonicPc - 3) % 12 + 12) % 12;
    m = 'minor';
  } else {
    pc = ((tonicPc + 3) % 12 + 12) % 12;
    m = 'major';
  }
  return {
    'key': keyName(pc, m),
    'camelot': camelotOf(pc, m),
    'tonic_pc': pc,
    'mode': m,
  };
}

class _KeyScore {
  final String key;
  final String camelot;
  final double corr;
  final int tonicPc;
  final String mode;
  _KeyScore(this.key, this.camelot, this.corr, this.tonicPc, this.mode);

  Map<String, dynamic> toJson({bool withTonic = false}) {
    final m = <String, dynamic>{
      'key': key,
      'camelot': camelot,
      'corr': corr,
      'mode': mode,
    };
    if (withTonic) m['tonic_pc'] = tonicPc;
    return m;
  }
}

/// 对平均 CENS 轮廓做 Krumhansl-Kessler 模板相关，返回调性估计 JSON 字段。
Map<String, dynamic> estimateKeyFields(ChromaFeatures f) {
  final n = f.chroma.length;
  final t = f.frames;
  final prof = Float64List(12);
  if (n > 0 && t > 0) {
    for (var c = 0; c < 12; c++) {
      final row = f.chroma[c];
      var s = 0.0;
      for (var i = 0; i < t; i++) {
        s += row[i];
      }
      prof[c] = s / t;
    }
  }
  var mean = 0.0;
  for (final v in prof) {
    mean += v;
  }
  mean /= 12.0;
  var norm = 0.0;
  for (var i = 0; i < 12; i++) {
    prof[i] -= mean;
    norm += prof[i] * prof[i];
  }
  norm = math.sqrt(norm) + 1e-12;

  final scored = <_KeyScore>[];
  for (var pc = 0; pc < 12; pc++) {
    for (final mode in const ['major', 'minor']) {
      final tmpl = keyProfileOf(pc, mode);
      var tm = 0.0;
      for (final v in tmpl) {
        tm += v;
      }
      tm /= 12.0;
      var dot = 0.0;
      var tn = 0.0;
      for (var i = 0; i < 12; i++) {
        final v = tmpl[i] - tm;
        dot += prof[i] * v;
        tn += v * v;
      }
      final corr = dot / (norm * (math.sqrt(tn) + 1e-12));
      scored.add(
        _KeyScore(
          keyName(pc, mode),
          camelotOf(pc, mode),
          roundN(corr, 4),
          pc,
          mode,
        ),
      );
    }
  }
  // 稳定降序排序（同分保持原 pc-major/minor 顺序）。
  final idx = List<int>.generate(scored.length, (i) => i);
  idx.sort((a, b) {
    final d = scored[b].corr.compareTo(scored[a].corr);
    return d != 0 ? d : a.compareTo(b);
  });
  final best = scored[idx[0]];
  final second = scored[idx[1]];
  final rel = relativeKey(best.tonicPc, best.mode);

  List<String>? relPair;
  final dt = (best.tonicPc - second.tonicPc).abs();
  if ((dt == 3 || dt == 9) && best.mode != second.mode) {
    relPair = [best.key, second.key];
  }

  return {
    'key': best.key,
    'camelot': best.camelot,
    'key_corr': best.corr,
    'key_tonic_pc': best.tonicPc,
    'key_mode': best.mode,
    'key_top2': [best.toJson(), second.toJson()],
    'key_relative': rel,
    'key_relative_pair_top2': relPair,
  };
}

// --------------------------------------------------------------------------- //
// CENS pipeline
// --------------------------------------------------------------------------- //
const List<double> censQuantSteps = [0.4, 0.2, 0.1, 0.05];
const double censQuantWeight = 0.25;
const int censWinLenSmooth = 41;

/// CENS：L1 归一化 → 量化 → 时间平滑 → L2 归一化。
List<Float64List> censFromChroma(List<Float64List> chroma) {
  final n = chroma.length;
  if (n == 0) return const [];
  final t = chroma[0].length;
  // 1. 按列做 L1 归一化。
  final l1 = List<Float64List>.generate(n, (_) => Float64List(t));
  for (var i = 0; i < t; i++) {
    var s = 0.0;
    for (var c = 0; c < n; c++) {
      s += chroma[c][i];
    }
    if (s <= 0.0) continue;
    for (var c = 0; c < n; c++) {
      l1[c][i] = chroma[c][i] / s;
    }
  }
  // 2. 幅值量化（严格大于阈值则加 0.25）。
  final quant = List<Float64List>.generate(n, (_) => Float64List(t));
  for (var c = 0; c < n; c++) {
    final src = l1[c];
    final dst = quant[c];
    for (var i = 0; i < t; i++) {
      final v = src[i];
      var q = 0.0;
      for (final step in censQuantSteps) {
        if (v > step) q += censQuantWeight;
      }
      dst[i] = q;
    }
  }
  // 3. 时间平滑：对称 Hann(win_len+2) 归一化卷积，边界外补零、核居中。
  final win = hannSymmetric(censWinLenSmooth + 2);
  var wsum = 0.0;
  for (final v in win) {
    wsum += v;
  }
  final half = win.length ~/ 2;
  final smoothed = List<Float64List>.generate(n, (_) => Float64List(t));
  for (var c = 0; c < n; c++) {
    final src = quant[c];
    final dst = smoothed[c];
    for (var i = 0; i < t; i++) {
      var acc = 0.0;
      for (var j = 0; j < win.length; j++) {
        final idx = i + j - half;
        if (idx < 0 || idx >= t) continue;
        acc += src[idx] * win[j];
      }
      dst[i] = acc / wsum;
    }
  }
  // 4. 按列做 L2 归一化。
  final out = List<Float64List>.generate(n, (_) => Float64List(t));
  for (var i = 0; i < t; i++) {
    var s = 0.0;
    for (var c = 0; c < n; c++) {
      s += smoothed[c][i] * smoothed[c][i];
    }
    s = math.sqrt(s);
    if (s <= 0.0) continue;
    for (var c = 0; c < n; c++) {
      out[c][i] = smoothed[c][i] / s;
    }
  }
  return out;
}

/// 逐帧色度新颖度：`1 - cosine(chroma[:, t], chroma[:, t-1])`，截断到非负，
/// 首帧为 0。
Float64List chromaNovelty(List<Float64List> chroma) {
  final n = chroma.length;
  if (n == 0) return Float64List(0);
  final t = chroma[0].length;
  final out = Float64List(t);
  for (var i = 1; i < t; i++) {
    var num = 0.0;
    var nc = 0.0;
    var np = 0.0;
    for (var c = 0; c < n; c++) {
      final a = chroma[c][i];
      final b = chroma[c][i - 1];
      num += a * b;
      nc += a * a;
      np += b * b;
    }
    final den = math.sqrt(nc) * math.sqrt(np) + 1e-12;
    final v = 1.0 - num / den;
    out[i] = v > 0.0 ? v : 0.0;
  }
  return out;
}

/// 色度分析的 hop：`max(HOP * 4, round(0.25 * sr))`（采用 half-to-even 舍入，
/// 22.05 kHz 下为 5512 而非 5513；奇数 hop 会关闭 CQT 的八度降采样）。
int chromaHopFor(int sr) {
  final x = 0.25 * sr;
  final f = x.floor();
  final frac = x - f;
  int r;
  if (frac < 0.5) {
    r = f;
  } else if (frac > 0.5) {
    r = f + 1;
  } else {
    r = f.isEven ? f : f + 1; // half-to-even (banker's rounding)
  }
  return math.max(2048, r);
}

/// 计算 `y` 的 CENS 色度（12 x T）。
///
/// 默认参数：自动 tuning、C1、每八度 36 个 bin、7 个八度、
/// `win_len_smooth=41`、Hann 平滑窗。
ChromaFeatures computeChromaCens(
  Float64List y,
  int sr, {
  required int hop,
  double? tuning,
  double? fmin,
  void Function(String)? trace,
}) {
  final cqt = cqtMagnitude(
    y,
    sr,
    hop: hop,
    tuning: tuning,
    fmin: fmin,
    trace: trace,
  );
  final chroma = chromaCqtFromMagnitude(cqt.magnitude);
  final cens = censFromChroma(chroma);
  return ChromaFeatures(chroma: cens, novelty: chromaNovelty(cens), hop: hop);
}

/// CQT bin → 色度索引映射。变换矩阵每个 CQT bin 只有一个非零项，因此等价于
/// 这份逐 bin 索引表（映射不到时返回 `-1`）。
List<int> cqToChromaMap(
  int nInput, {
  int binsPerOctave = 36,
  int nChroma = 12,
  double fmin = c1Hz,
}) {
  final nMerge = binsPerOctave ~/ nChroma;
  final shift = nMerge ~/ 2;
  // 起始音级的 MIDI 偏移（mod 12 后取整）
  final midi0 = (69.0 + 12.0 * math.log(fmin / 440.0) / math.ln2) % 12.0;
  final roll = midi0.round();
  final map = List<int>.filled(nInput, -1);
  for (var b = 0; b < nInput; b++) {
    final j = (b % binsPerOctave + shift) % binsPerOctave;
    map[b] = (j ~/ nMerge + roll) % nChroma;
  }
  return map;
}

/// CQT 色度（CENS 之前）：把落入各音级的 |CQT| 幅值求和。
List<Float64List> chromaCqtFromMagnitude(
  List<Float64List> magnitude, {
  int binsPerOctave = 36,
  int nChroma = 12,
  double fmin = c1Hz,
}) {
  final nBins = magnitude.length;
  final frames = nBins == 0 ? 0 : magnitude[0].length;
  final chroma = List<Float64List>.generate(
    nChroma,
    (_) => Float64List(frames),
  );
  if (nBins == 0) return chroma;
  final map = cqToChromaMap(
    nBins,
    binsPerOctave: binsPerOctave,
    nChroma: nChroma,
    fmin: fmin,
  );
  for (var b = 0; b < nBins; b++) {
    final c = map[b];
    if (c < 0) continue;
    final src = magnitude[b];
    final dst = chroma[c];
    for (var t = 0; t < frames; t++) {
      dst[t] += src[t];
    }
  }
  return chroma;
}
