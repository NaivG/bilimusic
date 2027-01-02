import 'dart:math' as math;
import 'dart:typed_data';

/// 四舍六入五成双（half to even）取整。
int rintHalfEven(double v) {
  final f = v.floorToDouble();
  final diff = v - f;
  if (diff < 0.5) return f.toInt();
  if (diff > 0.5) return f.toInt() + 1;
  final fi = f.toInt();
  return fi.isEven ? fi : fi + 1;
}

/// 样本标准差（ddof=1）。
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

/// 总体标准差（ddof=0）。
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

/// 对整数索引选择 `[start, start+step, ...]` 求均值。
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
