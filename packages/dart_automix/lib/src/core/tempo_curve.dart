import 'dart:math' as math;

/// 过渡重叠段 A / B 共享的逐拍时间线。
///
/// 两条音轨跟随同一个输出时钟：首拍保持 A 的原生拍周期，末拍到达 B 的
/// 原生拍周期。逐拍灵活性权重决定变速发生在哪里——唱句与共同重音处权重低，
/// 变速更多落在空隙里。
///
/// 曲线在拍边界之间分段线性：共 [beats] 拍、`beats + 1` 个共享输出边界。
/// A 的原生拍网格 `0, aPeriod, 2*aPeriod, ...` 与 B 的
/// `0, bPeriod, 2*bPeriod, ...` 都映射到这些边界上，[boundariesSeconds]
/// 因此成为两条轨道共同的输出时间线。
class TempoCurve {
  /// 过渡共享的拍数。
  final int beats;

  /// A 的有效原生拍周期（秒 / 拍，拉伸前）。
  final double aPeriodSeconds;

  /// B 的原生拍周期（秒 / 拍，拉伸前）。
  final double bPeriodSeconds;

  /// 共享输出拍边界（秒），长度为 `beats + 1`，从 0.0 开始严格递增。
  /// 最后一个值即片段时长。
  final List<double> boundariesSeconds;

  /// 逐拍灵活性权重，取值 `(0, 1]`，长度为 [beats]。越大表示该拍承担
  /// 更多变速；低权重保护唱句 / 重音。
  final List<double> flexibility;

  const TempoCurve({
    required this.beats,
    required this.aPeriodSeconds,
    required this.bPeriodSeconds,
    required this.boundariesSeconds,
    required this.flexibility,
  });

  /// 由两条轨道的原生拍周期构造共享时间线。
  ///
  /// [flexibility] 省略时每拍权重为 1.0（两端原生周期的平滑过渡）；
  /// 传入时每拍一个 `(0, 1]` 权重。`beats >= 2` 时首拍严格等于
  /// [aPeriodSeconds]，末拍严格等于 [bPeriodSeconds]，中间各拍按权重积分
  /// 分配变速量。
  factory TempoCurve.propose({
    required double aPeriodSeconds,
    required double bPeriodSeconds,
    required int beats,
    List<double>? flexibility,
  }) {
    if (!aPeriodSeconds.isFinite || aPeriodSeconds <= 0) {
      throw ArgumentError.value(
        aPeriodSeconds,
        'aPeriodSeconds',
        'must be positive and finite',
      );
    }
    if (!bPeriodSeconds.isFinite || bPeriodSeconds <= 0) {
      throw ArgumentError.value(
        bPeriodSeconds,
        'bPeriodSeconds',
        'must be positive and finite',
      );
    }
    if (beats < 1) {
      throw ArgumentError.value(beats, 'beats', 'must be >= 1');
    }

    List<double> flex;
    if (flexibility == null) {
      flex = List<double>.filled(beats, 1.0, growable: false);
    } else {
      if (flexibility.length != beats) {
        throw ArgumentError(
          'flexibility length ${flexibility.length} != beats $beats',
        );
      }
      flex = List<double>.unmodifiable(
        flexibility.map((v) {
          if (!v.isFinite || v <= 0 || v > 1) {
            throw ArgumentError('flexibility must be in (0, 1], got $v');
          }
          return v.toDouble();
        }),
      );
    }

    final a = aPeriodSeconds;
    final b = bPeriodSeconds;
    final List<double> lengths;
    if (beats == 1) {
      // 单拍无法同时保留两端原生周期，取中点。
      lengths = <double>[0.5 * (a + b)];
    } else {
      // 在相邻拍之间对变速速率积分：首末拍保持原生速度，中间按权重分配。
      final weights = <double>[];
      for (var i = 1; i < beats; i++) {
        final u = i / beats;
        final mobility = 0.5 * (flex[i - 1] + flex[i]);
        weights.add(u * (1.0 - u) * (0.45 + 0.55 * mobility));
      }
      final total = weights.fold<double>(0.0, (sum, w) => sum + w);
      if (total <= 0) {
        // 权重全为 0 时的防御性兜底。
        lengths = <double>[
          for (var i = 0; i < beats; i++) a + (b - a) * i / (beats - 1),
        ];
      } else {
        final values = <double>[a];
        var phase = 0.0;
        for (var i = 0; i < weights.length - 1; i++) {
          phase += weights[i];
          values.add(a + (b - a) * phase / total);
        }
        lengths = <double>[...values, b];
      }
    }
    assert(lengths.length == beats);

    final boundaries = <double>[0.0];
    var acc = 0.0;
    for (final length in lengths) {
      acc += length;
      boundaries.add(acc);
    }
    return TempoCurve(
      beats: beats,
      aPeriodSeconds: a,
      bPeriodSeconds: b,
      boundariesSeconds: List<double>.unmodifiable(boundaries),
      flexibility: flex,
    );
  }

  /// 重叠段的输出时长（秒）。
  double get durationSeconds => boundariesSeconds.last;

  /// 整段重叠消耗的 A 原生源时长。
  double get aSourceSeconds => beats * aPeriodSeconds;

  /// 整段重叠消耗的 B 原生源时长。
  double get bSourceSeconds => beats * bPeriodSeconds;

  /// 每拍的输出时长，长度为 [beats]。
  List<double> get beatPeriodsSeconds => <double>[
    for (var i = 0; i < beats; i++)
      boundariesSeconds[i + 1] - boundariesSeconds[i],
  ];

  /// 每拍输出时长除以 A 的原生拍时长。
  ///
  /// 值为时间拉伸系数：`> 1` 表示 A 被放慢 / 拉长。
  List<double> get stretchA => <double>[
    for (final d in beatPeriodsSeconds) d / aPeriodSeconds,
  ];

  /// 每拍输出时长除以 B 的原生拍时长。
  List<double> get stretchB => <double>[
    for (final d in beatPeriodsSeconds) d / bPeriodSeconds,
  ];

  /// 曲线是否为恒等映射（完全不伸缩）。
  bool get isIdentity {
    if ((aPeriodSeconds - bPeriodSeconds).abs() > 1e-9) return false;
    for (var i = 0; i < beats; i++) {
      if ((boundariesSeconds[i + 1] - boundariesSeconds[i] - aPeriodSeconds)
              .abs() >
          aPeriodSeconds * 1e-6) {
        return false;
      }
    }
    return true;
  }

  /// [outputSeconds] 所在拍的索引，夹到 `[0, beats-1]`。
  int beatIndexAt(double outputSeconds) {
    if (beats <= 1) return 0;
    if (!outputSeconds.isFinite || outputSeconds <= 0) return 0;
    if (outputSeconds >= durationSeconds) return beats - 1;
    var lo = 0;
    var hi = beats - 1;
    while (lo < hi) {
      final mid = (lo + hi + 1) >> 1;
      if (boundariesSeconds[mid] <= outputSeconds) {
        lo = mid;
      } else {
        hi = mid - 1;
      }
    }
    return lo;
  }

  double _sourceSecondsAt(double outputSeconds, double nativePeriod) {
    final total = durationSeconds;
    if (total <= 0) return 0.0;
    final t = outputSeconds.isNaN
        ? 0.0
        : outputSeconds.clamp(0.0, total).toDouble();
    if (t >= total) return beats * nativePeriod;
    final i = beatIndexAt(t);
    final start = boundariesSeconds[i];
    final end = boundariesSeconds[i + 1];
    final span = end - start;
    final frac = span > 1e-12 ? (t - start) / span : 0.0;
    return (i + frac) * nativePeriod;
  }

  /// 共享输出时间线 [outputSeconds] 处应播放到的 A 源时间
  /// （相对 A 尾解码起点的秒数）。
  double aSourceSecondsAt(double outputSeconds) =>
      _sourceSecondsAt(outputSeconds, aPeriodSeconds);

  /// 共享输出时间线 [outputSeconds] 处应播放到的 B 源时间
  /// （相对 B 头解码起点的秒数）。
  double bSourceSecondsAt(double outputSeconds) =>
      _sourceSecondsAt(outputSeconds, bPeriodSeconds);

  /// A 在 [outputSeconds] 处的瞬时源消耗速率（源秒 / 输出秒）。
  double aSourceRateAt(double outputSeconds) {
    final i = beatIndexAt(outputSeconds);
    final span = boundariesSeconds[i + 1] - boundariesSeconds[i];
    return span > 1e-12 ? aPeriodSeconds / span : 1.0;
  }

  /// B 在 [outputSeconds] 处的瞬时源消耗速率（源秒 / 输出秒）。
  double bSourceRateAt(double outputSeconds) {
    final i = beatIndexAt(outputSeconds);
    final span = boundariesSeconds[i + 1] - boundariesSeconds[i];
    return span > 1e-12 ? bPeriodSeconds / span : 1.0;
  }

  /// 写入计划 `stretch.curve` 字段的 JSON 表示。
  Map<String, dynamic> toJson() => <String, dynamic>{
    'model': 'shared_beat_ramp',
    'beats': beats,
    'a_period_s': _round(aPeriodSeconds, 9),
    'b_period_s': _round(bPeriodSeconds, 9),
    'duration_s': _round(durationSeconds, 6),
    'a_source_s': _round(aSourceSeconds, 6),
    'b_source_s': _round(bSourceSeconds, 6),
    'boundaries_s': <double>[for (final v in boundariesSeconds) _round(v, 9)],
    'beat_periods_s': <double>[
      for (final v in beatPeriodsSeconds) _round(v, 9),
    ],
    'stretch_a': <double>[for (final v in stretchA) _round(v, 6)],
    'stretch_b': <double>[for (final v in stretchB) _round(v, 6)],
    'flexibility': <double>[for (final v in flexibility) _round(v, 4)],
  };

  /// 解析 [toJson] 生成的曲线数据。
  factory TempoCurve.fromJson(Map<String, dynamic> json) {
    final beats = _asInt(json['beats']);
    final aPeriod = _asDouble(json['a_period_s']);
    final bPeriod = _asDouble(json['b_period_s']);
    final rawBoundaries = json['boundaries_s'];
    if (beats < 1) {
      throw ArgumentError('tempo curve beats must be >= 1 (got $beats)');
    }
    if (!aPeriod.isFinite || aPeriod <= 0) {
      throw ArgumentError('tempo curve a_period_s invalid: $aPeriod');
    }
    if (!bPeriod.isFinite || bPeriod <= 0) {
      throw ArgumentError('tempo curve b_period_s invalid: $bPeriod');
    }
    if (rawBoundaries is! List || rawBoundaries.length != beats + 1) {
      throw ArgumentError(
        'tempo curve boundaries_s must have beats + 1 entries',
      );
    }
    final boundaries = <double>[];
    for (final v in rawBoundaries) {
      if (v is! num || !v.toDouble().isFinite) {
        throw ArgumentError('tempo curve boundary is not finite: $v');
      }
      boundaries.add(v.toDouble());
    }
    if (boundaries.first.abs() > 1e-6) {
      throw ArgumentError('tempo curve must start at 0 s');
    }
    for (var i = 0; i < beats; i++) {
      if (boundaries[i + 1] <= boundaries[i]) {
        throw ArgumentError(
          'tempo curve boundaries must be strictly increasing',
        );
      }
    }
    List<double> flex;
    final rawFlex = json['flexibility'];
    if (rawFlex is List && rawFlex.length == beats) {
      flex = <double>[
        for (final v in rawFlex)
          if (v is num && v.toDouble().isFinite && v > 0 && v <= 1)
            v.toDouble()
          else
            1.0,
      ];
    } else {
      flex = List<double>.filled(beats, 1.0);
    }
    return TempoCurve(
      beats: beats,
      aPeriodSeconds: aPeriod,
      bPeriodSeconds: bPeriod,
      boundariesSeconds: List<double>.unmodifiable(boundaries),
      flexibility: List<double>.unmodifiable(flex),
    );
  }

  /// 用于缓存键的紧凑确定性指纹。
  String get cacheTag {
    final b = StringBuffer()
      ..write(beats)
      ..write('|')
      ..write(_round(aPeriodSeconds, 6))
      ..write('|')
      ..write(_round(bPeriodSeconds, 6));
    for (final v in boundariesSeconds) {
      b
        ..write('|')
        ..write(_round(v, 5));
    }
    return b.toString();
  }

  @override
  String toString() =>
      'TempoCurve($beats beats, ${_round(aPeriodSeconds, 4)}s → '
      '${_round(bPeriodSeconds, 4)}s, duration='
      '${durationSeconds.toStringAsFixed(3)}s)';

  static int _asInt(Object? v) {
    if (v is int) return v;
    if (v is num) return v.toInt();
    if (v is String) return int.tryParse(v) ?? 0;
    return 0;
  }

  static double _asDouble(Object? v) {
    if (v is num) return v.toDouble();
    if (v is String) return double.tryParse(v) ?? double.nan;
    return double.nan;
  }

  static double _round(double v, int digits) {
    if (!v.isFinite) return v;
    final scale = math.pow(10.0, digits);
    return (v * scale).roundToDouble() / scale;
  }
}
