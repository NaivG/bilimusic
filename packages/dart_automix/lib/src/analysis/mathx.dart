import 'dart:math' as math;
import 'dart:typed_data';

/// numpy `np.rint` (round half to even).
int rintHalfEven(double v) {
  final f = v.floorToDouble();
  final diff = v - f;
  if (diff < 0.5) return f.toInt();
  if (diff > 0.5) return f.toInt() + 1;
  final fi = f.toInt();
  return fi.isEven ? fi : fi + 1;
}

/// Sample standard deviation (ddof=1), matching `np.std(x, ddof=1)`.
double stdDdof1(Float64List x) {
  final n = x.length;
  if (n < 2) return 0.0;
  var mean = 0.0;
  for (final v in x) {
    mean += v;
  }
  mean /= n;
  var acc = 0.0;
  for (final v in x) {
    final d = v - mean;
    acc += d * d;
  }
  return math.sqrt(acc / (n - 1));
}

/// Population standard deviation (ddof=0), matching `np.std(x)`.
double stdDdof0(Float64List x) {
  final n = x.length;
  if (n == 0) return 0.0;
  var mean = 0.0;
  for (final v in x) {
    mean += v;
  }
  mean /= n;
  var acc = 0.0;
  for (final v in x) {
    final d = v - mean;
    acc += d * d;
  }
  return math.sqrt(acc / n);
}

/// `np.mean` over an integer index selection `[start, start+step, ...]`.
double meanStride(Float64List x, int start, int step) {
  if (start >= x.length) return 0.0;
  var sum = 0.0;
  var cnt = 0;
  for (var i = start; i < x.length; i += step) {
    sum += x[i];
    cnt++;
  }
  return cnt == 0 ? 0.0 : sum / cnt;
}
