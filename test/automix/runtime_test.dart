import 'dart:io';
import 'dart:math' as math;

import 'package:bilimusic/core/audio/automix/automix_decoder.dart';
import 'package:bilimusic/core/audio/automix/automix_service.dart';
import 'package:bilimusic/core/audio/automix/automix_service_impl.dart';
import 'package:bilimusic/core/audio/automix/automix_worker.dart';
import 'package:dart_automix/dart_automix.dart' as automix;
import 'package:flutter/foundation.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mpv_audio_kit/mpv_audio_kit.dart';
import 'package:path/path.dart' as p;

import 'automix_test_env.dart';

/// 运行时验证入口：真的拉起 libmpv 解码 mp3，再走 isolate 分析与规划。
///
/// 跑法：
/// ```text
/// flutter test test/automix/runtime_test.dart
/// ```
/// 依赖外部工具：ffmpeg（现场合成测试音频）与 libmpv 动态库。位置由
/// `automix_test_env.dart` 解析（环境变量 BILIMUSIC_FFMPEG / BILIMUSIC_LIBMPV，
/// 否则查 PATH 与 `flutter build windows` 的产出目录），缺任何一个时整组用例
/// 会 skip 并给出原因。
final String _ffmpegPath = automixFfmpeg!;
final String _libmpvPath = automixLibmpv!;

/// 测试曲目时长（秒）。
const int _trackSeconds = 30;

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  final skipReason = _prerequisitesReason();
  late Directory tempDir;
  late String trackA;
  late String trackB;
  var prepared = false;

  setUpAll(() {
    if (skipReason != null) return;
    // 测试里必须显式指定 libmpv 路径；hotRestartCleanup 关闭，避免把
    // 同 pid 下别的 VM 的句柄当孤儿回收。
    MpvAudioKit.ensureInitialized(
      libmpv: _libmpvPath,
      hotRestartCleanup: false,
    );

    tempDir = Directory.systemTemp.createTempSync('automix_runtime_test_');
    final rawA = p.join(tempDir.path, 'track_a_120bpm.wav');
    final rawB = p.join(tempDir.path, 'track_b_124bpm.wav');
    _writeClickWav(
      rawA,
      bpm: 120,
      seconds: _trackSeconds,
      rootHz: 220.0,
      progression: const [0, 3, -2, 5],
    );
    _writeClickWav(
      rawB,
      bpm: 124,
      seconds: _trackSeconds,
      rootHz: 233.08,
      progression: const [3, 0, -4, -2],
    );
    trackA = _encodeMp3(rawA);
    trackB = _encodeMp3(rawB);
    prepared = true;
  });

  tearDownAll(() {
    if (!prepared) return;
    try {
      tempDir.deleteSync(recursive: true);
    } catch (error) {
      debugPrint('[runtime_test] 清理临时目录失败: $error');
    }
  });

  test(
    '解码：mpv ao=pcm → 22050Hz / 单声道，与 ffmpeg 参考时长差 < 0.1s',
    () async {
      final decoder = AutomixDecoder();
      addTearDown(decoder.dispose);

      final watch = Stopwatch()..start();
      final decoded = await decoder.decode(trackA);
      watch.stop();
      expect(decoded, isNotNull, reason: 'mpv ao=pcm 解码失败（见上方日志）');
      final audio = decoded!;

      // ffmpeg 现场解码同一文件作对照：22050 / 单声道。
      final referenceWav = p.join(tempDir.path, 'reference_a.wav');
      final result = Process.runSync(_ffmpegPath, [
        '-hide_banner',
        '-loglevel',
        'error',
        '-i',
        trackA,
        '-ar',
        '22050',
        '-ac',
        '1',
        '-c:a',
        'pcm_s16le',
        '-y',
        referenceWav,
      ]);
      expect(result.exitCode, 0, reason: 'ffmpeg 参考解码失败: ${result.stderr}');
      final reference = automix.readDecodedWav(referenceWav);

      expect(audio.sampleRate, 22050);
      expect(audio.channelCount, 1);
      expect(audio.frames, greaterThan(0));
      expect(
        (audio.durationSeconds - reference.durationSeconds).abs(),
        lessThan(0.1),
        reason: '时长与 ffmpeg 参考差超过 0.1s',
      );
      expect(audio.durationSeconds, closeTo(_trackSeconds.toDouble(), 0.1));

      final rmsDecoded = _rms(audio.mono);
      final rmsReference = _rms(reference.mono);
      debugPrint(
        '[runtime_test] decode 耗时 ${watch.elapsedMilliseconds}ms，'
        '${audio.sampleRate}Hz/${audio.channelCount}ch，'
        '时长 ${audio.durationSeconds.toStringAsFixed(3)}s，'
        '参考 ${reference.durationSeconds.toStringAsFixed(3)}s，'
        'RMS ${rmsDecoded.toStringAsFixed(4)} vs '
        '${rmsReference.toStringAsFixed(4)}，'
        'decoded(${_stats(audio.mono)})，reference(${_stats(reference.mono)})',
      );

      expect(rmsDecoded, greaterThan(0.001), reason: '解码结果是静音');
      // mpv 的立体声→单声道下混是能量守恒（每声道 -3dB，相关立体声会
      // 放大 sqrt(2)），而 ffmpeg `-ac 1` 默认是 0.5/0.5 平均。两者相差
      // 固定的 sqrt(2)≈1.414 是下混约定差异，不是解码错误；这里用区间
      // 卡住数量级，同时 `_stats` 会打印两端 RMS/峰值供人工对照。
      expect(
        rmsDecoded / rmsReference,
        inInclusiveRange(1.25, 1.6),
        reason: '与 ffmpeg 参考的能量差异超出下混约定（可能解错了声道/格式）',
      );
    },
    skip: skipReason,
    timeout: const Timeout(Duration(minutes: 5)),
  );

  test(
    '分析 + 规划：isolate 返回 BPM/时长，engine.plan 可用',
    () async {
      final decoder = AutomixDecoder();
      addTearDown(decoder.dispose);
      final worker = AutomixWorker();
      addTearDown(worker.dispose);

      final audioA = await decoder.decode(trackA);
      final audioB = await decoder.decode(trackB);
      expect(audioA, isNotNull, reason: 'A 解码失败');
      expect(audioB, isNotNull, reason: 'B 解码失败');

      final watchA = Stopwatch()..start();
      final analysisA = await worker.analyze(audioA!, id: trackA);
      watchA.stop();
      final watchB = Stopwatch()..start();
      final analysisB = await worker.analyze(audioB!, id: trackB);
      watchB.stop();

      expect(analysisA, isNotNull, reason: 'A 分析失败');
      expect(analysisB, isNotNull, reason: 'B 分析失败');
      final a = analysisA!;
      final b = analysisB!;

      expect(a.durationSeconds, closeTo(audioA.durationSeconds, 0.5));
      expect(b.durationSeconds, closeTo(audioB.durationSeconds, 0.5));
      // 合成的是 120 / 124 BPM 的 click 轨，容差 5 BPM（约 4%）。
      expect(a.bpm, closeTo(120, 5), reason: 'A 的 BPM 检测偏离 120');
      expect(b.bpm, closeTo(124, 5), reason: 'B 的 BPM 检测偏离 124');
      expect(a.key, isNotEmpty);
      expect(b.key, isNotEmpty);

      const engine = automix.AutomixEngine();
      final plan = engine.plan(
        a,
        b,
        params: automix.AutomixEngine.autoParams(),
      );
      expect(plan.isUsable, isTrue, reason: '规划结果不可用: $plan');
      expect(plan.aExitSeconds, greaterThan(0));
      expect(plan.aExitSeconds, lessThanOrEqualTo(a.durationSeconds));
      expect(plan.bEntrySeconds, greaterThanOrEqualTo(0));
      expect(plan.bEntrySeconds, lessThan(b.durationSeconds));
      expect(plan.playerOverlapSeconds, inInclusiveRange(1.5, 12.0));

      debugPrint(
        '[runtime_test] analyze 耗时 A=${watchA.elapsedMilliseconds}ms '
        'B=${watchB.elapsedMilliseconds}ms；'
        'A ${a.bpm.toStringAsFixed(2)}bpm / ${a.key} / '
        '${a.durationSeconds.toStringAsFixed(2)}s；'
        'B ${b.bpm.toStringAsFixed(2)}bpm / ${b.key} / '
        '${b.durationSeconds.toStringAsFixed(2)}s；'
        'plan=${plan.mode.json} '
        'exit=${plan.aExitSeconds.toStringAsFixed(2)}s '
        'entry=${plan.bEntrySeconds.toStringAsFixed(2)}s '
        'overlap=${plan.overlapSeconds.toStringAsFixed(2)}s '
        '(player ${plan.playerOverlapSeconds.toStringAsFixed(2)}s) '
        'bars=${plan.bars}',
      );
    },
    skip: skipReason,
    timeout: const Timeout(Duration(minutes: 6)),
  );

  test(
    '服务：单飞 + kv/内存缓存 + cueFor + invalidate',
    () async {
      final store = <String, String>{};
      final decoder = _CountingDecoder();
      final worker = _CountingWorker();
      final service = DefaultAutomixService(
        kvGet: (key) async => store[key],
        kvSet: (key, value) async {
          store[key] = value;
        },
        decoder: decoder,
        worker: worker,
      );
      addTearDown(service.dispose);

      // 并发两次：同一路径只应解码 / 分析一次（单飞）。
      final watch = Stopwatch()..start();
      final results = await Future.wait<AutomixCue?>([
        service.prepareTransition(fromPath: trackA, toPath: trackB),
        service.prepareTransition(fromPath: trackA, toPath: trackB),
      ]);
      watch.stop();
      expect(results, everyElement(isNotNull));
      final first = results.first!;
      expect(decoder.calls, 2, reason: 'A/B 应各解码一次，实际 ${decoder.calls}');
      expect(worker.calls, 2, reason: 'A/B 应各分析一次，实际 ${worker.calls}');
      expect(
        store.keys.where(
          (key) => key.startsWith(DefaultAutomixService.cacheKeyPrefix),
        ),
        isNotEmpty,
        reason: '分析结果没有写进 kv 缓存',
      );

      // 第二次：内存命中，不再解码 / 分析。
      final cached = await service.prepareTransition(
        fromPath: trackA,
        toPath: trackB,
      );
      expect(cached, isNotNull);
      expect(decoder.calls, 2);
      expect(worker.calls, 2);
      expect(service.cueFor(trackA, trackB), isNotNull);
      expect(service.cueFor(trackB, trackB), isNull);

      // invalidate 后 cue 立即失效，再次 prepare 会重新分析并产出新 cue。
      service.invalidate(trackA);
      expect(service.cueFor(trackA, trackB), isNull);
      final refreshed = await service.prepareTransition(
        fromPath: trackA,
        toPath: trackB,
      );
      expect(refreshed, isNotNull);
      expect(decoder.calls, 3, reason: 'invalidate 后 A 应重新解码');
      expect(worker.calls, 3, reason: 'invalidate 后 A 应重新分析');

      debugPrint(
        '[runtime_test] service 首轮 ${watch.elapsedMilliseconds}ms，'
        'cue exit=${first.exitSeconds.toStringAsFixed(2)}s '
        'entry=${first.entrySeconds.toStringAsFixed(2)}s '
        'overlap=${first.overlapSeconds.toStringAsFixed(2)}s '
        'mode=${first.mode} '
        '${first.bpmA.toStringAsFixed(1)}→${first.bpmB.toStringAsFixed(1)}bpm，'
        'kv 条目 ${store.length}',
      );
    },
    skip: skipReason,
    timeout: const Timeout(Duration(minutes: 6)),
  );

  test(
    '降级：坏路径 / 空音频一律返回 null，不抛异常',
    () async {
      final decoder = AutomixDecoder();
      addTearDown(decoder.dispose);
      final missing = p.join(tempDir.path, 'not_here.mp3');
      expect(await decoder.decode(missing), isNull);

      final worker = AutomixWorker();
      addTearDown(worker.dispose);
      expect(
        await worker.analyze(automix.DecodedAudio.mono(Float32List(0), 22050)),
        isNull,
      );

      final service = createAutomixService(
        kvGet: (_) async => null,
        kvSet: (_, _) async {},
      );
      addTearDown(service.dispose);
      expect(
        await service.prepareTransition(fromPath: missing, toPath: trackA),
        isNull,
      );
      expect(service.cueFor(missing, trackA), isNull);
      service.warmCurrent(missing); // fire-and-forget，不应抛异常
      await Future<void>.delayed(const Duration(milliseconds: 100));
    },
    skip: skipReason,
    timeout: const Timeout(Duration(minutes: 2)),
  );

  test(
    'worker 超时 / 重启：请求返回 null，下一次请求自动拉起新 isolate',
    () async {
      // 1ms 请求超时必然早于任何一次真实分析完成。
      final worker = AutomixWorker(
        requestTimeout: const Duration(milliseconds: 1),
      );
      addTearDown(worker.dispose);
      final audio = automix.DecodedAudio.mono(Float32List(22050 * 2), 22050);

      final first = await worker.analyze(audio, id: 'timeout-a');
      expect(first, isNull, reason: '超时应降级为 null');
      final firstSpawns = worker.spawnCount;

      final second = await worker.analyze(audio, id: 'timeout-b');
      expect(second, isNull, reason: '重启后仍超时应继续降级为 null');
      expect(
        worker.spawnCount,
        greaterThan(firstSpawns),
        reason: '超时关闭 worker 后，下一次请求应重新拉起 isolate',
      );
      debugPrint(
        '[runtime_test] worker 超时降级正常，spawnCount=$firstSpawns→'
        '${worker.spawnCount}',
      );
    },
    skip: skipReason,
    timeout: const Timeout(Duration(minutes: 2)),
  );
}

/// 测试计数器：验证服务层的单飞 / 缓存命中。
class _CountingDecoder extends AutomixDecoder {
  int calls = 0;

  @override
  Future<automix.DecodedAudio?> decode(String path, {int sampleRate = 22050}) {
    calls++;
    return super.decode(path, sampleRate: sampleRate);
  }
}

class _CountingWorker extends AutomixWorker {
  int calls = 0;

  @override
  Future<automix.TrackAnalysis?> analyze(
    automix.DecodedAudio audio, {
    String id = '',
  }) {
    calls++;
    return super.analyze(audio, id: id);
  }
}

String? _prerequisitesReason() => automixPrerequisitesReason();

/// 现场合成一段 120/124 BPM 的 click 轨 + 简单和弦垫音，写成 16-bit WAV。
void _writeClickWav(
  String path, {
  required double bpm,
  required int seconds,
  required double rootHz,
  required List<int> progression,
}) {
  const sampleRate = 44100;
  const channels = 2;
  final frames = seconds * sampleRate;
  const bytesPerSample = 2;
  final dataLen = frames * channels * bytesPerSample;
  final bytes = ByteData(44 + dataLen);

  void tag(int offset, String text) {
    for (var i = 0; i < text.length; i++) {
      bytes.setUint8(offset + i, text.codeUnitAt(i));
    }
  }

  tag(0, 'RIFF');
  bytes.setUint32(4, 36 + dataLen, Endian.little);
  tag(8, 'WAVE');
  tag(12, 'fmt ');
  bytes.setUint32(16, 16, Endian.little);
  bytes.setUint16(20, 1, Endian.little); // PCM
  bytes.setUint16(22, channels, Endian.little);
  bytes.setUint32(24, sampleRate, Endian.little);
  bytes.setUint32(28, sampleRate * channels * bytesPerSample, Endian.little);
  bytes.setUint16(32, channels * bytesPerSample, Endian.little);
  bytes.setUint16(34, 16, Endian.little);
  tag(36, 'data');
  bytes.setUint32(40, dataLen, Endian.little);

  final beatPeriod = 60.0 / bpm;
  final fadeFrames = sampleRate ~/ 50; // 20ms 首尾淡入淡出
  for (var i = 0; i < frames; i++) {
    final t = i / sampleRate;
    final beatIndex = (t / beatPeriod).floor();
    final beatPhase = t - beatIndex * beatPeriod;

    var v = 0.0;
    if (beatPhase < 0.015) {
      final accent = beatIndex % 4 == 0 ? 1.0 : 0.55;
      v +=
          0.55 *
          accent *
          (1.0 - beatPhase / 0.015) *
          math.sin(2 * math.pi * 1500 * t);
    }
    final bar = (beatIndex ~/ 4) % progression.length;
    final chordRoot =
        rootHz * math.pow(2.0, progression[bar] / 12.0).toDouble();
    v += 0.10 * math.sin(2 * math.pi * chordRoot * t);
    v += 0.05 * math.sin(2 * math.pi * chordRoot * 1.5 * t);
    v += 0.03 * math.sin(2 * math.pi * chordRoot * 2.0 * t);

    final fade = math.min(
      1.0,
      math.min(i / fadeFrames, (frames - i) / fadeFrames),
    );
    final sample = (v * 0.8 * fade).clamp(-1.0, 1.0);
    final pcm = (sample * 32767.0).round();
    for (var c = 0; c < channels; c++) {
      bytes.setInt16(
        44 + (i * channels + c) * bytesPerSample,
        pcm,
        Endian.little,
      );
    }
  }
  File(path).writeAsBytesSync(bytes.buffer.asUint8List());
}

String _encodeMp3(String wavPath) {
  final mp3Path = '${wavPath.substring(0, wavPath.length - 4)}.mp3';
  final result = Process.runSync(_ffmpegPath, [
    '-hide_banner',
    '-loglevel',
    'error',
    '-i',
    wavPath,
    '-ar',
    '44100',
    '-ac',
    '2',
    '-c:a',
    'libmp3lame',
    '-b:a',
    '192k',
    '-y',
    mp3Path,
  ]);
  if (result.exitCode != 0) {
    throw StateError('ffmpeg 生成 mp3 失败: ${result.stderr}');
  }
  return mp3Path;
}

double _rms(Float32List samples) {
  if (samples.isEmpty) return 0;
  var sum = 0.0;
  for (final value in samples) {
    sum += value * value;
  }
  return math.sqrt(sum / samples.length);
}

String _stats(Float32List samples) {
  if (samples.isEmpty) return 'empty';
  var sum = 0.0;
  var peak = 0.0;
  var over1 = 0;
  var nan = 0;
  for (final value in samples) {
    if (value.isNaN) {
      nan++;
      continue;
    }
    final abs = value.abs();
    if (abs > peak) peak = abs;
    if (abs > 1.0) over1++;
    sum += value * value;
  }
  final rms = math.sqrt(sum / samples.length);
  final first = [
    for (var i = 0; i < 5 && i < samples.length; i++)
      samples[i].toStringAsFixed(4),
  ].join(', ');
  return 'rms=${rms.toStringAsFixed(4)} peak=${peak.toStringAsFixed(4)} '
      'over1=$over1 nan=$nan first=[$first]';
}
