// 切片解码探针：用 ffmpeg 现场生成「前 6 秒 440 Hz、后 6 秒 880 Hz」的 12 秒
// mp3，走真实的 AutomixDecoder.decodeRange（libmpv `loadfile ... start/end`
// + `ao=pcm` → 48 kHz / 立体声 / float32 WAV），验证：
//   1. 切片时长 / 采样率 / 声道数；
//   2. 起播位置真的落在 start（用零交叉率估计频率：start=7 的窗口必须是
//      880 Hz，而不是文件开头的 440 Hz）；
//   3. 窗口与曲目绝对时间的映射（跨 6 秒边界的窗口，前后频率不同）；
//   4. 越界 / 非法参数返回 null，不抛异常。
//
// 运行（Windows）：
//   flutter test test/automix/decoder_range_probe_test.dart
//
// 依赖外部工具：ffmpeg / ffprobe 与 libmpv 动态库。位置由
// `automix_test_env.dart` 解析（环境变量 BILIMUSIC_FFMPEG / BILIMUSIC_LIBMPV，
// 否则查 PATH 与 `flutter build windows` 的产出目录），缺任何一个时整组 skip
// 并给出原因（不伪造结果）。
// ignore_for_file: avoid_print

import 'dart:io';
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:bilimusic/core/audio/automix/automix_decoder.dart';
import 'package:dart_automix/dart_automix.dart' show kAnalysisSampleRate;
import 'package:flutter_test/flutter_test.dart';
import 'package:mpv_audio_kit/mpv_audio_kit.dart';

import 'automix_test_env.dart';

final String _ffmpeg = automixFfmpeg!;
final String _ffprobe = automixFfprobe!;
final String _libmpv = automixLibmpv!;

/// 素材：前 6 秒 440 Hz、后 6 秒 880 Hz，共 12 秒。
const double _splitSeconds = 6.0;
const double _fixtureSeconds = 12.0;

const double _freqA = 440.0;
const double _freqB = 880.0;

/// 切片窗口的期望采样率（契约默认值）。
const int _rangeSampleRate = 48000;

String _f(double v, [int digits = 3]) => v.toStringAsFixed(digits);

Future<void> _run(String program, List<String> args) async {
  final result = await Process.run(program, args);
  if (result.exitCode != 0) {
    fail(
      '$program 退出码 ${result.exitCode}\n'
      'stdout: ${result.stdout}\nstderr: ${result.stderr}',
    );
  }
}

Future<double> _ffprobeDuration(String path) async {
  final result = await Process.run(_ffprobe, [
    '-v',
    'error',
    '-show_entries',
    'format=duration',
    '-of',
    'default=noprint_wrappers=1:nokey=1',
    path,
  ]);
  if (result.exitCode != 0) {
    fail('ffprobe 失败: ${result.stderr}');
  }
  final value = double.tryParse('${result.stdout}'.trim());
  if (value == null) fail('ffprobe 时长解析失败: ${result.stdout}');
  return value;
}

/// 用零交叉率估计一段纯音的主频：frequency ≈ 交叉次数 / (2 × 时长)。
///
/// 只统计幅值超过 [threshold] 的样本，避免 mp3 尾部噪声在零点附近抖动；
/// 首尾各留 [skipMs] 毫秒，避开 seek / 编码器延迟的过渡区。
double _zcrFrequencyHz(
  Float32List samples,
  int sampleRate, {
  int skipMs = 100,
  double threshold = 1e-3,
}) {
  final skip = (sampleRate * skipMs / 1000).round();
  final begin = math.min(skip, samples.length);
  final end = math.max(begin, samples.length - skip);
  int? sign;
  var crossings = 0;
  var counted = 0;
  for (var i = begin; i < end; i++) {
    final v = samples[i];
    if (v.abs() < threshold) continue;
    counted++;
    final current = v > 0 ? 1 : -1;
    if (sign == null) {
      sign = current;
    } else if (current != sign) {
      crossings++;
      sign = current;
    }
  }
  if (counted < 2) return 0;
  return crossings * sampleRate / (2.0 * counted);
}

double _rms(Float32List samples) {
  if (samples.isEmpty) return 0;
  var sum = 0.0;
  for (final value in samples) {
    sum += value * value;
  }
  return math.sqrt(sum / samples.length);
}

/// 截取 [begin, end) 秒的一段样本（越界自动夹取）。
Float32List _sliceSeconds(
  Float32List samples,
  int sampleRate,
  double begin,
  double end,
) {
  final from = (begin * sampleRate).round().clamp(0, samples.length);
  final to = (end * sampleRate).round().clamp(from, samples.length);
  return Float32List.sublistView(samples, from, to);
}

void main() {
  final skipReason = automixPrerequisitesReason();
  if (skipReason != null) print('[skip] $skipReason');

  late Directory tempDir;
  late String mp3Path;
  late double referenceDuration;

  setUpAll(() async {
    if (skipReason != null) return;
    tempDir = Directory.systemTemp.createTempSync('automix_range_probe_');
    mp3Path = '${tempDir.path}${Platform.pathSeparator}split_440_880.mp3';

    // 两段 6 秒纯音 concat；合成后再转成立体声 mp3（B 站音频的常见形态）。
    await _run(_ffmpeg, [
      '-hide_banner',
      '-loglevel',
      'error',
      '-y',
      '-f',
      'lavfi',
      '-i',
      'sine=frequency=$_freqA:sample_rate=44100:duration=$_splitSeconds',
      '-f',
      'lavfi',
      '-i',
      'sine=frequency=$_freqB:sample_rate=44100:duration=$_splitSeconds',
      '-filter_complex',
      '[0:a][1:a]concat=n=2:v=0:a=1[out]',
      '-map',
      '[out]',
      '-ac',
      '2',
      '-c:a',
      'libmp3lame',
      '-b:a',
      '192k',
      mp3Path,
    ]);
    if (!File(mp3Path).existsSync()) {
      fail('ffmpeg 没有产出 $mp3Path');
    }
    referenceDuration = await _ffprobeDuration(mp3Path);
    // 两段 6 秒 concat，参考时长必须≈12 秒；偏差大说明 fixture 生成错了。
    if ((referenceDuration - _fixtureSeconds).abs() > 0.1) {
      fail('fixture 时长异常: ffprobe=$referenceDuration，期望 $_fixtureSeconds');
    }
    print(
      '[fixture] ${File(mp3Path).lengthSync()} bytes, '
      'ffprobe duration=${_f(referenceDuration)}s',
    );
  });

  tearDownAll(() {
    if (skipReason != null) return;
    try {
      tempDir.deleteSync(recursive: true);
    } catch (_) {
      // 临时目录清理失败不影响结论。
    }
  });

  setUp(() {
    if (skipReason != null) return;
    MpvAudioKit.ensureInitialized(libmpv: _libmpv, hotRestartCleanup: false);
  });

  test(
    'decodeRange: 4s 窗口 → 48 kHz / 双声道 / 时长误差与 440 Hz 内容',
    () async {
      final decoder = AutomixDecoder();
      addTearDown(decoder.dispose);

      final watch = Stopwatch()..start();
      // 2–6s：完全落在前 6 秒的 440 Hz 里（4–8s 会跨过 6s 边界）。
      final decoded = await decoder.decodeRange(
        mp3Path,
        startSeconds: 2,
        durationSeconds: 4,
      );
      watch.stop();
      expect(decoded, isNotNull, reason: 'decodeRange 返回 null，见上方解码器日志');
      final audio = decoded!;

      final durationError = (audio.durationSeconds - 4.0).abs();
      final freqLeft = _zcrFrequencyHz(audio.channels[0], audio.sampleRate);
      final freqRight = audio.channelCount > 1
          ? _zcrFrequencyHz(audio.channels[1], audio.sampleRate)
          : 0.0;
      print(
        '[range 2-6s] ${_f(audio.durationSeconds, 4)}s / ${audio.frames} 帧 / '
        '${audio.sampleRate} Hz / ${audio.channelCount} ch / '
        '时长误差 ${_f(durationError * 1000, 1)}ms / '
        'ZCR L=${_f(freqLeft, 1)}Hz R=${_f(freqRight, 1)}Hz / '
        'RMS L=${_f(_rms(audio.channels[0]), 4)} / '
        '${watch.elapsedMilliseconds}ms',
      );

      expect(audio.sampleRate, _rangeSampleRate);
      expect(audio.channelCount, 2);
      expect(durationError, lessThan(0.2), reason: '切片时长误差超过 0.2s');
      // 窗口 2–6s 完全落在前 6 秒的 440 Hz 里。
      expect(freqLeft, closeTo(_freqA, _freqA * 0.03));
      expect(freqRight, closeTo(_freqA, _freqA * 0.03));
      expect(_rms(audio.channels[0]), greaterThan(0.01), reason: '切片是静音');
      expect(_rms(audio.channels[1]), greaterThan(0.01), reason: '右声道是静音');
      // 双声道应当完全相同（单声道素材上混）。
      var maxDiff = 0.0;
      for (var i = 0; i < audio.frames; i++) {
        maxDiff = math.max(
          maxDiff,
          (audio.channels[0][i] - audio.channels[1][i]).abs(),
        );
      }
      expect(maxDiff, lessThan(1e-6), reason: '左右声道不一致');
    },
    skip: skipReason,
    timeout: const Timeout(Duration(seconds: 120)),
  );

  test(
    'decodeRange: 起点落在 7s → 内容必须是 880 Hz（证明 start 生效）',
    () async {
      final decoder = AutomixDecoder();
      addTearDown(decoder.dispose);

      final decoded = await decoder.decodeRange(
        mp3Path,
        startSeconds: 7,
        durationSeconds: 3,
      );
      expect(decoded, isNotNull, reason: 'decodeRange 返回 null，见上方解码器日志');
      final audio = decoded!;

      final freq = _zcrFrequencyHz(audio.channels[0], audio.sampleRate);
      final durationError = (audio.durationSeconds - 3.0).abs();
      print(
        '[range 7s] ${_f(audio.durationSeconds, 4)}s / ${audio.frames} 帧 / '
        '时长误差 ${_f(durationError * 1000, 1)}ms / ZCR=${_f(freq, 1)}Hz',
      );

      expect(durationError, lessThan(0.2));
      // 若 mpv 忽略 start（从文件开头解码），这里会是 440 Hz。
      expect(
        freq,
        closeTo(_freqB, _freqB * 0.03),
        reason: 'start 没生效：7s 窗口的内容不是 880 Hz',
      );
    },
    skip: skipReason,
    timeout: const Timeout(Duration(seconds: 120)),
  );

  test(
    'decodeRange: 跨 6s 边界的 8s 窗口 → 前后频率不同（绝对时间映射）',
    () async {
      final decoder = AutomixDecoder();
      addTearDown(decoder.dispose);

      // 2–10s：前 4 秒 440 Hz、后 4 秒 880 Hz。
      final decoded = await decoder.decodeRange(
        mp3Path,
        startSeconds: 2,
        durationSeconds: 8,
      );
      expect(decoded, isNotNull, reason: 'decodeRange 返回 null，见上方解码器日志');
      final audio = decoded!;
      final samples = audio.channels[0];

      final headFreq = _zcrFrequencyHz(
        _sliceSeconds(samples, audio.sampleRate, 0.2, 1.2),
        audio.sampleRate,
        skipMs: 0,
      );
      final tailFreq = _zcrFrequencyHz(
        _sliceSeconds(samples, audio.sampleRate, 6.0, 7.0),
        audio.sampleRate,
        skipMs: 0,
      );
      final durationError = (audio.durationSeconds - 8.0).abs();
      print(
        '[range 2-10s] ${_f(audio.durationSeconds, 4)}s / ${audio.frames} 帧 / '
        '时长误差 ${_f(durationError * 1000, 1)}ms / '
        'head(0.2-1.2s)=${_f(headFreq, 1)}Hz '
        'tail(6-7s)=${_f(tailFreq, 1)}Hz',
      );

      expect(durationError, lessThan(0.2));
      expect(headFreq, closeTo(_freqA, _freqA * 0.03));
      expect(tailFreq, closeTo(_freqB, _freqB * 0.03));
      // 边界两侧必须能区分开，避免整段被解成同一频率时误判。
      expect(tailFreq / headFreq, greaterThan(1.5));
    },
    skip: skipReason,
    timeout: const Timeout(Duration(seconds: 120)),
  );

  test(
    'decodeRange: 越界 / 非法参数一律返回 null，不抛异常',
    () async {
      final decoder = AutomixDecoder();
      addTearDown(decoder.dispose);

      // 起点超出文件长度：mpv 会立刻 EOF，帧数为 0。
      final beyond = await decoder.decodeRange(
        mp3Path,
        startSeconds: referenceDuration + 30,
        durationSeconds: 4,
      );
      print('[beyond] -> $beyond');
      expect(beyond, isNull);

      // 窗口尾部超出文件：实际帧数远小于期望，应按 ±5% 失败为 null。
      final clippedTail = await decoder.decodeRange(
        mp3Path,
        startSeconds: referenceDuration - 0.5,
        durationSeconds: 4,
      );
      print('[clipped-tail] -> ${clippedTail?.frames} 帧');
      expect(clippedTail, isNull);

      // 参数校验。
      expect(
        await decoder.decodeRange(
          mp3Path,
          startSeconds: 1,
          durationSeconds: 2,
          channels: 3,
        ),
        isNull,
      );
      expect(
        await decoder.decodeRange(
          mp3Path,
          startSeconds: -1,
          durationSeconds: 2,
        ),
        isNull,
      );
      expect(
        await decoder.decodeRange(mp3Path, startSeconds: 1, durationSeconds: 0),
        isNull,
      );
      expect(
        await decoder.decodeRange(
          '${tempDir.path}${Platform.pathSeparator}nope.mp3',
          startSeconds: 1,
          durationSeconds: 2,
        ),
        isNull,
      );
    },
    skip: skipReason,
    timeout: const Timeout(Duration(seconds: 120)),
  );

  test(
    'decodeRange: 与 decode 共用串行链，可交替调用',
    () async {
      final decoder = AutomixDecoder();
      addTearDown(decoder.dispose);

      final analysisAudio = await decoder.decode(mp3Path);
      expect(analysisAudio, isNotNull);
      expect(analysisAudio!.sampleRate, kAnalysisSampleRate);
      expect(analysisAudio.channelCount, 1);

      final slice = await decoder.decodeRange(
        mp3Path,
        startSeconds: 0.5,
        durationSeconds: 1.5,
      );
      expect(slice, isNotNull);
      expect(slice!.sampleRate, _rangeSampleRate);
      expect(slice.channelCount, 2);
      print(
        '[serial] decode=${analysisAudio.durationSeconds.toStringAsFixed(2)}s/'
        '${analysisAudio.sampleRate}Hz/1ch → '
        'decodeRange=${slice.durationSeconds.toStringAsFixed(2)}s/'
        '${slice.sampleRate}Hz/2ch',
      );
    },
    skip: skipReason,
    timeout: const Timeout(Duration(seconds: 180)),
  );
}
