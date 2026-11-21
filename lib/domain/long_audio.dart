/// 长音频（播客 / 助眠 / 有声书）专用的位置语义。
library;

/// 长音频判定阈值：15 分钟及以上走长音频版详情页。
const Duration kLongAudioMinDuration = Duration(minutes: 15);

/// 已听区间的累积粒度：30 秒一个桶。
const Duration kHeardBucket = Duration(seconds: 30);

/// 续听 chip 的两端死区：开头 30 秒内、结尾 30 秒内都不给。
const Duration kResumeEdgeGuard = Duration(seconds: 30);

/// 续听位置的落盘节流：播放中最多 5 秒写一次，暂停 / 退出各补一次。
const Duration kResumeSaveThrottle = Duration(seconds: 5);

/// 已听区间的落盘节流：比续听稀，15 秒一次即可（区间本身按 30 秒累积）。
const Duration kHeardSaveThrottle = Duration(seconds: 15);

/// 长按进度条进入精调所需的按住时长。
const Duration kPrecisionHoldDuration = Duration(milliseconds: 400);

/// 竖屏精调窗口跨度（±30 秒）；横屏更宽，用 [kPrecisionSpanLandscape]。
const Duration kPrecisionSpanPortrait = Duration(seconds: 60);
const Duration kPrecisionSpanLandscape = Duration(seconds: 120);

/// 快捷步进（−30 / +30）。
const Duration kLongAudioNudge = Duration(seconds: 30);

/// 该时长是否按长音频适配。
bool isLongAudioDuration(Duration? duration) =>
    duration != null && duration >= kLongAudioMinDuration;

/// 一段「听过」的时间区间，左闭右开，毫秒精度。
class HeardRange {
  const HeardRange(this.startMs, this.endMs);

  final int startMs;
  final int endMs;

  Duration get start => Duration(milliseconds: startMs);
  Duration get end => Duration(milliseconds: endMs);

  int get lengthMs => endMs - startMs;

  /// 覆盖 [atMs] 这个时刻（右端点算「没听过」，这样连续播放不会把
  /// 下一桶提前算进来）。
  bool contains(int atMs) => atMs >= startMs && atMs < endMs;

  /// 与 [other] 相交或首尾相接。
  bool touches(HeardRange other) =>
      other.startMs <= endMs && other.endMs >= startMs;

  HeardRange merge(HeardRange other) => HeardRange(
    startMs < other.startMs ? startMs : other.startMs,
    endMs > other.endMs ? endMs : other.endMs,
  );

  @override
  bool operator ==(Object other) =>
      other is HeardRange && other.startMs == startMs && other.endMs == endMs;

  @override
  int get hashCode => Object.hash(startMs, endMs);

  @override
  String toString() => 'HeardRange($startMs, $endMs)';
}

/// 时间点所在的 30 秒桶。
HeardRange heardBucketOf(Duration position, {Duration bucket = kHeardBucket}) {
  final bucketMs = bucket.inMilliseconds;
  if (bucketMs <= 0) return HeardRange(0, 0);
  final ms = position.inMilliseconds < 0 ? 0 : position.inMilliseconds;
  final index = ms ~/ bucketMs;
  return HeardRange(index * bucketMs, (index + 1) * bucketMs);
}

/// 排序 + 合并相交 / 相邻的区间。
///
/// 入参可能有重叠（精调往回拖、重复累积同一桶），输出保证严格递增且互不相接。
List<HeardRange> mergeHeardRanges(Iterable<HeardRange> ranges) {
  final sorted =
      ranges.where((r) => r.endMs > r.startMs).toList(growable: false)
        ..sort((a, b) => a.startMs.compareTo(b.startMs));
  final merged = <HeardRange>[];
  for (final range in sorted) {
    if (merged.isEmpty) {
      merged.add(range);
      continue;
    }
    final last = merged.last;
    if (last.touches(range)) {
      merged[merged.length - 1] = last.merge(range);
    } else {
      merged.add(range);
    }
  }
  return merged;
}

/// 把区间列表裁到 [0, duration] 内并合并；duration 未知（≤0）时原样合并。
List<HeardRange> clampHeardRanges(
  Iterable<HeardRange> ranges,
  Duration duration,
) {
  final limit = duration.inMilliseconds;
  if (limit <= 0) return mergeHeardRanges(ranges);
  final clamped = ranges
      .map(
        (r) => HeardRange(r.startMs.clamp(0, limit), r.endMs.clamp(0, limit)),
      )
      .where((r) => r.endMs > r.startMs);
  return mergeHeardRanges(clamped);
}

/// 已听总时长（区间互不相交，直接求和）。
Duration heardTotal(Iterable<HeardRange> ranges) {
  var ms = 0;
  for (final range in ranges) {
    ms += range.lengthMs;
  }
  return Duration(milliseconds: ms);
}

/// 已听占比 0..1；总时长未知时返回 0。
double heardFraction(Iterable<HeardRange> ranges, Duration duration) {
  final total = duration.inMilliseconds;
  if (total <= 0) return 0;
  final heard = heardTotal(ranges).inMilliseconds;
  return (heard / total).clamp(0.0, 1.0);
}

/// 已听到哪儿：所有已听区间的最右端。精调面板里那条「边界」用它。
Duration heardEdgeOf(Iterable<HeardRange> ranges) {
  var ms = 0;
  for (final range in ranges) {
    if (range.endMs > ms) ms = range.endMs;
  }
  return Duration(milliseconds: ms);
}

/// 续听 chip 的展示条件与位置。
class ResumeOffer {
  const ResumeOffer(this.position);

  final Duration position;
}

ResumeOffer? resumeOfferFor({
  required Duration? resumeAt,
  required Duration duration,
}) {
  if (resumeAt == null || duration <= Duration.zero) return null;
  if (resumeAt <= kResumeEdgeGuard) return null;
  if (resumeAt >= duration - kResumeEdgeGuard) return null;
  return ResumeOffer(resumeAt);
}

/// 时间轴刻度档位（秒）：1 分 / 2 分 / 5 分 / 10 分 / 15 分 / 30 分 / 1 小时。
const List<int> _tickStepsSeconds = [60, 120, 300, 600, 900, 1800, 3600];

/// 时间轴主刻度间隔：取「满格数不超过 [maxTicks]」里最小的那一档。
Duration timelineTickStep(Duration total, {int maxTicks = 4}) {
  final seconds = total.inSeconds;
  if (seconds <= 0) return const Duration(minutes: 5);
  for (final step in _tickStepsSeconds) {
    if (seconds ~/ step <= maxTicks) return Duration(seconds: step);
  }
  return const Duration(hours: 1);
}

/// 时间轴刻度时刻：从 0 开始按 [step] 递增，**严格小于总时长**。
///
/// 总时长不是刻度的整数倍时，最后一格会落在结尾之前，这样标签不会被右端截断。
List<Duration> timelineTicks(Duration total, {int maxTicks = 4}) {
  if (total <= Duration.zero) return const [Duration.zero];
  final step = timelineTickStep(total, maxTicks: maxTicks);
  final ticks = <Duration>[Duration.zero];
  for (var at = step; at < total; at += step) {
    ticks.add(at);
  }
  return ticks;
}

/// 刻度标签。
///
/// 不足一小时用 `MM:SS`（`10:00`），一小时以上用 `H:MM`（`0:30` / `2:00`）。
String formatTimelineLabel(Duration at, Duration total) {
  String two(int n) => n.toString().padLeft(2, '0');
  if (total.inHours < 1) {
    return '${two(at.inMinutes)}:${two(at.inSeconds.remainder(60))}';
  }
  return '${at.inHours}:${two(at.inMinutes.remainder(60))}';
}

/// 带符号的增量：`+0:08` / `-0:05`（精调面板的 delta 胶囊）。
String formatSignedDelta(Duration delta) {
  final negative = delta.isNegative;
  final abs = negative ? -delta : delta;
  final minutes = abs.inMinutes;
  final seconds = abs.inSeconds.remainder(60).toString().padLeft(2, '0');
  return '${negative ? '-' : '+'}$minutes:$seconds';
}

/// 剩余时长文案：`剩余 59:01`。
String formatRemainingLabel(Duration remaining) {
  final clamped = remaining.isNegative ? Duration.zero : remaining;
  final hours = clamped.inHours;
  String two(int n) => n.toString().padLeft(2, '0');
  if (hours > 0) {
    return '剩余 $hours:${two(clamped.inMinutes % 60)}:${two(clamped.inSeconds % 60)}';
  }
  return '剩余 ${two(clamped.inMinutes)}:${two(clamped.inSeconds % 60)}';
}

/// 精调窗口：以 [center] 为中心、总跨度 [span] 的时间窗口。
///
/// 窗口会被夹在 [0, duration] 内，因此靠近两端时指针不再居中。
/// `span` 铺满整条轨，轨道内容跟手时每一像素对应的秒数约为
///  `span / 轨道宽`（竖屏 ±30 秒约 0.17 秒/像素）。
class PrecisionSeekWindow {
  const PrecisionSeekWindow({
    required this.center,
    required this.span,
    required this.duration,
    required this.heardEdge,
  }) : assert(span > Duration.zero);

  final Duration center;
  final Duration span;
  final Duration duration;
  final Duration heardEdge;

  /// 窗口左端（贴住 0 后不再往左）。
  Duration get start {
    final half = span ~/ 2;
    final raw = center - half;
    final maxStart = duration - span;
    if (maxStart <= Duration.zero) return Duration.zero;
    if (raw <= Duration.zero) return Duration.zero;
    if (raw >= maxStart) return maxStart;
    return raw;
  }

  Duration get end {
    final raw = start + span;
    return raw > duration ? duration : raw;
  }

  /// [at] 在窗口里的横向比例 0..1（超出窗口时被夹住）。
  double fractionOf(Duration at) {
    final total = span.inMilliseconds;
    if (total <= 0) return 0;
    final offset = (at - start).inMilliseconds;
    return (offset / total).clamp(0.0, 1.0);
  }

  /// 指针位置的比例。
  double get needleFraction => fractionOf(center);

  /// 「已听到哪儿」的比例；不在窗口内返回 null（不画那条边界线）。
  double? get heardEdgeFraction {
    if (heardEdge <= start || heardEdge >= end) return null;
    return fractionOf(heardEdge);
  }

  /// 相邻标签的间隔：窗口跨度的四分之一（±30 秒 → 15 秒，±120 秒 → 30 秒）。
  Duration get labelInterval => span ~/ 4;

  /// 窗口内的对齐标签时刻（按 [labelInterval] 网格对齐）。
  List<Duration> get labels {
    final interval = labelInterval.inMilliseconds;
    if (interval <= 0) return const [];
    final endMs = end.inMilliseconds;
    final startMs = start.inMilliseconds;
    var at = ((startMs + interval - 1) ~/ interval) * interval;
    final result = <Duration>[];
    while (at <= endMs) {
      result.add(Duration(milliseconds: at));
      at += interval;
    }
    return result;
  }

  /// 窗口内的秒刻度数（每秒一格）。
  int get minorTickCount => (end - start).inSeconds;

  /// 相对 [base]（按下长按那一刻的位置）的增量。
  Duration deltaFrom(Duration base) => center - base;

  /// 以 [offset] 平移窗口（拖动时用），结果仍夹在 `[0, duration]`。
  PrecisionSeekWindow shifted(Duration offset) {
    final next = center + offset;
    final maxCenter = duration - span ~/ 2;
    final minCenter = span ~/ 2;
    Duration clamped;
    if (maxCenter <= minCenter) {
      clamped = center;
    } else if (next < minCenter) {
      clamped = minCenter;
    } else if (next > maxCenter) {
      clamped = maxCenter;
    } else {
      clamped = next;
    }
    return PrecisionSeekWindow(
      center: clamped,
      span: span,
      duration: duration,
      heardEdge: heardEdge,
    );
  }

  /// 精调轨道横向拖动 [dxPixels] 后的窗口：轨道内容跟手。
  ///
  /// 像一卷磁带从固定指针下滑过 —— 手指右移（[dxPixels] 为正值）时刻度
  /// 跟着右移，指针下的时刻反而往回调。轨道宽无效时原样返回。
  PrecisionSeekWindow draggedByPixels(double dxPixels, double railWidth) {
    if (railWidth <= 0) return this;
    final perPixelMs = span.inMilliseconds / railWidth;
    return shifted(Duration(milliseconds: (-dxPixels * perPixelMs).round()));
  }
}

/// 一条本地标记：时间点 + 一行字。
class LongAudioBookmark {
  const LongAudioBookmark({
    required this.id,
    required this.at,
    required this.note,
    required this.createdAt,
  });

  final int id;
  final Duration at;
  final String note;
  final DateTime createdAt;

  LongAudioBookmark copyWith({int? id, Duration? at, String? note}) {
    return LongAudioBookmark(
      id: id ?? this.id,
      at: at ?? this.at,
      note: note ?? this.note,
      createdAt: createdAt,
    );
  }

  @override
  bool operator ==(Object other) =>
      other is LongAudioBookmark &&
      other.id == id &&
      other.at == at &&
      other.note == note;

  @override
  int get hashCode => Object.hash(id, at, note);
}

/// 标记备注的快捷词。
const List<String> kBookmarkQuickNotes = ['这段好听', '重点', '回头再听'];
