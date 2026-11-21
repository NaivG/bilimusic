import 'package:flutter_test/flutter_test.dart';

import 'package:bilimusic/domain/long_audio.dart';

/// 长音频位置语义的纯逻辑契约：
/// - 15 分钟判定阈值；
/// - 30 秒桶 → 区间合并 / 裁剪 / 已听占比；
/// - 续听 chip 的两端死区；
/// - 时间轴刻度档位与「最后一格在结尾之前」；
/// - 精调窗口的夹边、标签网格、已听边界比例。
void main() {
  group('长音频判定', () {
    test('15 分钟及以上走长音频，以下走普通歌曲', () {
      expect(
        isLongAudioDuration(const Duration(minutes: 14, seconds: 59)),
        isFalse,
      );
      expect(isLongAudioDuration(const Duration(minutes: 15)), isTrue);
      expect(isLongAudioDuration(const Duration(hours: 2)), isTrue);
    });

    test('时长未知不走长音频', () {
      expect(isLongAudioDuration(null), isFalse);
      expect(isLongAudioDuration(Duration.zero), isFalse);
    });
  });

  group('已听区间', () {
    test('30 秒桶向下取整，右端不含', () {
      final bucket = heardBucketOf(const Duration(minutes: 1, seconds: 5));
      expect(bucket.startMs, 60000);
      expect(bucket.endMs, 90000);
      expect(bucket.contains(60000), isTrue);
      expect(bucket.contains(89999), isTrue);
      expect(bucket.contains(90000), isFalse);
    });

    test('负位置按 0 处理', () {
      final bucket = heardBucketOf(const Duration(seconds: -5));
      expect(bucket.startMs, 0);
    });

    test('相邻桶合并成一段，中间留缝则分开', () {
      final merged = mergeHeardRanges(const [
        HeardRange(0, 30000),
        HeardRange(60000, 90000),
        HeardRange(30000, 60000),
      ]);
      expect(merged, [const HeardRange(0, 90000)]);
    });

    test('重叠区间并成一段，乱序输入也收敛', () {
      final merged = mergeHeardRanges(const [
        HeardRange(50000, 90000),
        HeardRange(0, 60000),
      ]);
      expect(merged, [const HeardRange(0, 90000)]);
    });

    test('空区间被丢弃，全部为空返回空表', () {
      expect(mergeHeardRanges(const [HeardRange(5000, 5000)]), isEmpty);
      expect(mergeHeardRanges(const []), isEmpty);
    });

    test('裁剪到总时长内，超出部分截掉', () {
      final clamped = clampHeardRanges(const [
        HeardRange(0, 40000),
        HeardRange(70000, 130000),
      ], const Duration(minutes: 2));
      expect(clamped, [
        const HeardRange(0, 40000),
        const HeardRange(70000, 120000),
      ]);
    });

    test('总时长未知（≤0）时只合并不裁剪', () {
      final clamped = clampHeardRanges(const [
        HeardRange(0, 40000),
      ], Duration.zero);
      expect(clamped, [const HeardRange(0, 40000)]);
    });

    test('已听总时长与占比', () {
      const ranges = [HeardRange(0, 60000), HeardRange(120000, 180000)];
      expect(heardTotal(ranges), const Duration(minutes: 2));
      expect(heardFraction(ranges, const Duration(minutes: 4)), 0.5);
      expect(heardFraction(ranges, Duration.zero), 0);
    });

    test('占比夹在 0..1（区间比总时长还长时不溢出）', () {
      const ranges = [HeardRange(0, 600000)];
      expect(heardFraction(ranges, const Duration(minutes: 1)), 1.0);
    });

    test('已听边界取最右端', () {
      const ranges = [HeardRange(0, 60000), HeardRange(120000, 180000)];
      expect(heardEdgeOf(ranges), const Duration(minutes: 3));
      expect(heardEdgeOf(const []), Duration.zero);
    });
  });

  group('续听 chip', () {
    const total = Duration(hours: 2);

    test('中间位置给建议', () {
      final offer = resumeOfferFor(
        resumeAt: const Duration(minutes: 30),
        duration: total,
      );
      expect(offer?.position, const Duration(minutes: 30));
    });

    test('开头 30 秒内不给', () {
      expect(
        resumeOfferFor(resumeAt: const Duration(seconds: 30), duration: total),
        isNull,
      );
      expect(
        resumeOfferFor(resumeAt: const Duration(seconds: 31), duration: total),
        isNotNull,
      );
    });

    test('离结尾 30 秒内不给', () {
      expect(
        resumeOfferFor(
          resumeAt: total - const Duration(seconds: 30),
          duration: total,
        ),
        isNull,
      );
      expect(
        resumeOfferFor(
          resumeAt: total - const Duration(seconds: 31),
          duration: total,
        ),
        isNotNull,
      );
    });

    test('没有记录或总时长未知都不给', () {
      expect(resumeOfferFor(resumeAt: null, duration: total), isNull);
      expect(
        resumeOfferFor(
          resumeAt: const Duration(minutes: 5),
          duration: Duration.zero,
        ),
        isNull,
      );
    });
  });

  group('时间轴刻度', () {
    test('按总时长挑档位：两小时 30 分钟一格、半小时 10 分钟一格', () {
      expect(
        timelineTickStep(const Duration(hours: 2, minutes: 4)),
        const Duration(minutes: 30),
      );
      expect(
        timelineTickStep(const Duration(minutes: 31)),
        const Duration(minutes: 10),
      );
      expect(
        timelineTickStep(const Duration(minutes: 4)),
        const Duration(minutes: 1),
      );
    });

    test('总时长未知退回 5 分钟', () {
      expect(timelineTickStep(Duration.zero), const Duration(minutes: 5));
    });

    test('刻度从 0 开始、严格小于总时长（最后一格不被右端裁掉）', () {
      final ticks = timelineTicks(
        const Duration(hours: 2, minutes: 4, seconds: 13),
      );
      expect(ticks, const [
        Duration.zero,
        Duration(minutes: 30),
        Duration(minutes: 60),
        Duration(minutes: 90),
        Duration(minutes: 120),
      ]);
      expect(
        ticks.last,
        lessThan(const Duration(hours: 2, minutes: 4, seconds: 13)),
      );
    });

    test('总时长为 0 只给起点', () {
      expect(timelineTicks(Duration.zero), const [Duration.zero]);
    });

    test('标签：不足一小时带秒，超过一小时只到分钟', () {
      expect(
        formatTimelineLabel(
          const Duration(minutes: 10),
          const Duration(minutes: 31),
        ),
        '10:00',
      );
      expect(
        formatTimelineLabel(
          const Duration(minutes: 30),
          const Duration(hours: 2),
        ),
        '0:30',
      );
      expect(
        formatTimelineLabel(const Duration(hours: 2), const Duration(hours: 2)),
        '2:00',
      );
    });
  });

  group('读数格式', () {
    test('带符号增量', () {
      expect(formatSignedDelta(const Duration(seconds: 8)), '+0:08');
      expect(formatSignedDelta(const Duration(seconds: -5)), '-0:05');
      expect(formatSignedDelta(Duration.zero), '+0:00');
    });

    test('剩余时长：不足一小时 MM:SS，超过一小时 H:MM:SS', () {
      expect(
        formatRemainingLabel(const Duration(minutes: 59, seconds: 1)),
        '剩余 59:01',
      );
      expect(
        formatRemainingLabel(const Duration(hours: 1, minutes: 2, seconds: 3)),
        '剩余 1:02:03',
      );
      expect(formatRemainingLabel(const Duration(seconds: -5)), '剩余 00:00');
    });
  });

  group('精调窗口', () {
    const total = Duration(hours: 2);

    PrecisionSeekWindow window(Duration center, {Duration? heardEdge}) =>
        PrecisionSeekWindow(
          center: center,
          span: kPrecisionSpanPortrait,
          duration: total,
          heardEdge: heardEdge ?? const Duration(hours: 1),
        );

    test('中间位置居中，指针在 50%', () {
      final w = window(const Duration(hours: 1));
      expect(w.start, const Duration(minutes: 59, seconds: 30));
      expect(w.end, const Duration(hours: 1, minutes: 0, seconds: 30));
      expect(w.needleFraction, closeTo(0.5, 1e-9));
    });

    test('贴近开头时窗口贴住 0，指针偏左', () {
      final w = window(const Duration(seconds: 10));
      expect(w.start, Duration.zero);
      expect(w.needleFraction, closeTo(10 / 60, 1e-6));
    });

    test('贴近结尾时窗口贴住总长，指针偏右', () {
      final w = window(total - const Duration(seconds: 10));
      expect(w.end, total);
      expect(w.needleFraction, closeTo(50 / 60, 1e-6));
    });

    test('每 15 秒一个对齐标签', () {
      final w = window(const Duration(hours: 1));
      expect(w.labelInterval, const Duration(seconds: 15));
      expect(w.labels.first, const Duration(minutes: 59, seconds: 30));
      expect(w.labels.last, const Duration(hours: 1, seconds: 30));
    });

    test('秒刻度数等于窗口跨度（每秒一格）', () {
      expect(window(const Duration(hours: 1)).minorTickCount, 60);
    });

    test('已听边界在窗口内给比例，窗口外给 null', () {
      final inside = window(
        const Duration(hours: 1),
        heardEdge: const Duration(hours: 1),
      );
      expect(inside.heardEdgeFraction, closeTo(0.5, 1e-9));

      final outside = window(
        const Duration(hours: 1),
        heardEdge: Duration.zero,
      );
      expect(outside.heardEdgeFraction, isNull);
    });

    test('shifted 夹在两端，不会把窗口拖出轨道', () {
      final w = window(const Duration(hours: 1));
      expect(w.shifted(const Duration(hours: -5)).start, Duration.zero);
      expect(w.shifted(const Duration(hours: 5)).end, total);
    });

    test('拖动轨道时内容跟手：向右拖，选中时刻往回调', () {
      final w = window(const Duration(hours: 1));
      // 60 秒跨度铺在 300 像素上：每像素 0.2 秒。
      final right = w.draggedByPixels(30, 300);
      expect(
        right.center,
        const Duration(hours: 1) - const Duration(seconds: 6),
      );

      final left = w.draggedByPixels(-30, 300);
      expect(
        left.center,
        const Duration(hours: 1) + const Duration(seconds: 6),
      );
    });

    test('拖动换算仍夹在两端，轨道宽为 0 时不动', () {
      final w = window(const Duration(hours: 1));
      expect(w.draggedByPixels(1e6, 300).start, Duration.zero);
      expect(w.draggedByPixels(-1e6, 300).end, total);
      expect(w.draggedByPixels(30, 0).center, w.center);
    });

    test('deltaFrom 给出相对按下那一刻的增量', () {
      final w = window(const Duration(hours: 1, seconds: 8));
      expect(w.deltaFrom(const Duration(hours: 1)), const Duration(seconds: 8));
    });

    test('曲目短于跨度时窗口落在总长内，不出现负起点', () {
      final w = PrecisionSeekWindow(
        center: const Duration(seconds: 30),
        span: kPrecisionSpanPortrait,
        duration: const Duration(seconds: 40),
        heardEdge: const Duration(seconds: 20),
      );
      expect(w.start, Duration.zero);
      expect(w.end, const Duration(seconds: 40));
      expect(w.needleFraction, closeTo(0.5, 1e-9));
    });

    test('窗口按跨度贴住结尾时不越过总长', () {
      final w = PrecisionSeekWindow(
        center: const Duration(minutes: 20),
        span: kPrecisionSpanPortrait,
        duration: const Duration(minutes: 20),
        heardEdge: const Duration(minutes: 10),
      );
      expect(w.start, const Duration(minutes: 19));
      expect(w.end, const Duration(minutes: 20));
    });
  });
}
