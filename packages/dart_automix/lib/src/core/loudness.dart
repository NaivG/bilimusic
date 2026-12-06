import 'dart:math' as math;
import 'dart:typed_data';

import 'biquad.dart';
import 'resample.dart';

// BS.1770-4 K-weighting (48 kHz coefficients, as in engine/metrics.py).
const List<double> _kShelfB = [
  1.53512485958697,
  -2.69169618940638,
  1.19839281085285,
];
const List<double> _kShelfA = [1.0, -1.69065929318241, 0.73248077421585];
const List<double> _kHpB = [1.0, -2.0, 1.0];
const List<double> _kHpA = [1.0, -1.99004745483398, 0.99007225036621];

List<Float64List> _kWeightChannels(List<Float64List> channels, int sr) {
  final out = <Float64List>[];
  for (final ch in channels) {
    var y = lfilter(_kShelfB, _kShelfA, ch);
    y = lfilter(_kHpB, _kHpA, y);
    out.add(y);
  }
  return out;
}

/// BS.1770 integrated loudness in LUFS (pyloudnorm-compatible gating).
double measureLufs(List<Float64List> channels, int sr) {
  if (channels.isEmpty || channels.first.isEmpty) return -70.0;
  final n = channels.first.length;
  final win = (0.4 * sr).round();
  final hop = (0.1 * sr).round();
  if (n < win) {
    // Too short: treat the whole signal as one block.
    return _lufsOfChannels(channels, sr, 0, n);
  }
  final weighted = _kWeightChannels(channels, sr);
  // Block powers p_b = sum_ch mean(y_ch^2) over the 400 ms block.
  final powers = <double>[];
  for (var s = 0; s + win <= n; s += hop) {
    var acc = 0.0;
    for (final ch in weighted) {
      var p = 0.0;
      for (var i = s; i < s + win; i++) {
        p += ch[i] * ch[i];
      }
      acc += p / win;
    }
    powers.add(acc);
  }
  if (powers.isEmpty) return -70.0;
  double toLufs(double p) => -0.691 + 10.0 * math.log(p + 1e-300) / math.ln10;
  // Absolute gate at -70 LUFS on block powers.
  final absPower = powers.where((p) => toLufs(p) > -70.0).toList();
  if (absPower.isEmpty) return -70.0;
  final meanAbs = absPower.reduce((a, b) => a + b) / absPower.length;
  final relGate = toLufs(meanAbs) - 10.0;
  final relPower = absPower.where((p) => toLufs(p) > relGate).toList();
  if (relPower.isEmpty) return toLufs(meanAbs);
  final meanRel = relPower.reduce((a, b) => a + b) / relPower.length;
  return toLufs(meanRel);
}

double _lufsOfChannels(List<Float64List> channels, int sr, int start, int end) {
  final weighted = _kWeightChannels(channels, sr);
  var acc = 0.0;
  final len = end - start;
  for (final ch in weighted) {
    var p = 0.0;
    for (var i = start; i < end; i++) {
      p += ch[i] * ch[i];
    }
    acc += p / len;
  }
  return -0.691 + 10.0 * math.log(acc + 1e-300) / math.ln10;
}

/// 400 ms short-term LUFS, 100 ms hop (no gating). Matches
/// `engine.metrics.short_term_lufs` at 48 kHz.
Float64List shortTermLufs(
  List<Float64List> channels,
  int sr, {
  double winS = 0.4,
  double hopS = 0.1,
}) {
  final n = channels.isEmpty ? 0 : channels.first.length;
  final win = (winS * sr).round();
  final hop = (hopS * sr).round();
  if (n < win) {
    return Float64List.fromList([measureLufs(channels, sr)]);
  }
  final weighted = _kWeightChannels(channels, sr);
  final out = <double>[];
  for (var s = 0; s + win <= n; s += hop) {
    var acc = 0.0;
    for (final ch in weighted) {
      var p = 0.0;
      for (var i = s; i < s + win; i++) {
        p += ch[i] * ch[i];
      }
      acc += p / win;
    }
    out.add(-0.691 + 10.0 * math.log(acc + 1e-12) / math.ln10);
  }
  return Float64List.fromList(out);
}

/// 4x oversampled true peak in dBTP.
double truePeakDb(List<Float64List> channels, int sr, {int oversample = 4}) {
  var peak = 0.0;
  for (final ch in channels) {
    final up = resamplePoly(ch, oversample, 1);
    for (final v in up) {
      final a = v.abs();
      if (a > peak) peak = a;
    }
  }
  return 20.0 * math.log(math.max(peak, 1e-12)) / math.ln10;
}

/// Stereo sample peak in dBFS.
double samplePeakDb(List<Float64List> channels) {
  var peak = 0.0;
  for (final ch in channels) {
    for (final v in ch) {
      final a = v.abs();
      if (a > peak) peak = a;
    }
  }
  return 20.0 * math.log(math.max(peak, 1e-12)) / math.ln10;
}
