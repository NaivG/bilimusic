// AutoMix 片段服务测试。
//
// 覆盖：
//   1. 用合成 PCM 直接驱动 worker 的 render 路径（不依赖 ffmpeg / libmpv）：
//      校验时长 / 采样率 / 声道 / 峰值，非法入参返回 null；
//   2. prepareSegment：假解码器合成切片 → worker 真渲染 → WAV 落盘；
//      第二次调用命中磁盘缓存、解码器调用次数不增加；并发调用走单飞；
//   3. releaseSegment：删除片段文件，拒绝缓存目录外的路径；
//   4. 首次 prepareSegment 清理 7 天前的旧片段；
//   5. 解码 / 渲染 / 输入缺失 / cue 非法都返回 null，且不留 `.part` 残文件；
//   6. 12 s 片段渲染耗时（桌面 JIT 参考值）。
//
// 真解码切片（decodeRange）由 test/automix/decoder_range_probe_test.dart
// 覆盖，这里全部用假解码器，所以不需要 ffmpeg / libmpv。
//
// 运行：flutter test test/automix/segment_service_test.dart
// ignore_for_file: avoid_print

import 'dart:io';
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:bilimusic/core/audio/automix/automix_decoder.dart';
import 'package:bilimusic/core/audio/automix/automix_service.dart';
import 'package:bilimusic/core/audio/automix/automix_service_impl.dart';
import 'package:bilimusic/core/audio/automix/automix_worker.dart';
import 'package:dart_automix/dart_automix.dart' as automix;
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;

const int _sampleRate = 48000;

/// 合成一段正弦 PCM（planar Float32，默认双声道）。
automix.DecodedAudio _tone({
  required double seconds,
  required double frequencyHz,
  double amplitude = 0.3,
  int channels = 2,
  int sampleRate = _sampleRate,
}) {
  final frames = (seconds * sampleRate).round();
  final samples = Float32List(frames);
  for (var i = 0; i < frames; i++) {
    samples[i] =
        amplitude * math.sin(2 * math.pi * frequencyHz * i / sampleRate);
  }
  return automix.DecodedAudio(sampleRate, [
    for (var c = 0; c < channels; c++) Float32List.fromList(samples),
  ]);
}

Directory _tempDir(String tag) {
  final dir = Directory.systemTemp.createTempSync('automix_${tag}_');
  addTearDown(() {
    try {
      dir.deleteSync(recursive: true);
    } catch (_) {
      // 临时目录清理失败不影响结论。
    }
  });
  return dir;
}

/// 写一个真实文件充当「曲目」，只用于 prepareSegment 的 stat 缓存键。
String _writeTrackFixture(
  Directory dir,
  String name, {
  double frequencyHz = 440,
  double seconds = 4,
}) {
  final path = p.join(dir.path, name);
  automix.writeDecodedWav(
    path,
    _tone(seconds: seconds, frequencyHz: frequencyHz, sampleRate: 44100),
  );
  return path;
}

double _samplePeak(automix.DecodedAudio audio) {
  var peak = 0.0;
  for (final ch in audio.channels) {
    for (final v in ch) {
      final a = v.abs();
      if (a > peak) peak = a;
    }
  }
  return peak;
}

/// 假解码器：不碰 libmpv，直接按窗口时长合成 48 kHz / 双声道 PCM。
class _FakeRangeDecoder extends AutomixDecoder {
  _FakeRangeDecoder({this.fail = false});

  final bool fail;
  final List<({String path, double startSeconds, double durationSeconds})>
  calls = [];

  @override
  Future<automix.DecodedAudio?> decodeRange(
    String path, {
    required double startSeconds,
    required double durationSeconds,
    int sampleRate = 48000,
    int channels = 2,
  }) async {
    calls.add((
      path: path,
      startSeconds: startSeconds,
      durationSeconds: durationSeconds,
    ));
    if (fail) return null;
    return _tone(
      seconds: durationSeconds,
      frequencyHz: path.contains('from') ? 440 : 880,
      channels: channels,
      sampleRate: sampleRate,
    );
  }
}

/// 记录整曲 / 切片解码调用次数；用于验证非本地源在解码前就被拦下。
class _CountingAllDecoder extends AutomixDecoder {
  int decodeCalls = 0;
  int rangeCalls = 0;

  @override
  Future<automix.DecodedAudio?> decode(
    String path, {
    int sampleRate = 22050,
    int channels = 2,
  }) async {
    decodeCalls++;
    return null;
  }

  @override
  Future<automix.DecodedAudio?> decodeRange(
    String path, {
    required double startSeconds,
    required double durationSeconds,
    int sampleRate = 48000,
    int channels = 2,
  }) async {
    rangeCalls++;
    return null;
  }
}

/// 假 worker：渲染永远失败，用于验证 service 的降级路径。
class _FailingRenderWorker extends AutomixWorker {
  int renderCalls = 0;

  @override
  Future<AutomixRenderMetadata?> renderSegment({
    required automix.DecodedAudio aTail,
    required automix.DecodedAudio bHead,
    required automix.AutomixMode mode,
    required String outputPath,
    double stretchRatio = 1.0,
    automix.TempoCurve? tempoCurve,
  }) async {
    renderCalls++;
    return null;
  }
}

void main() {
  test('worker render：合成 PCM → WAV，帧数 / 采样率 / 声道 / 峰值正确', () async {
    final tempDir = _tempDir('worker');
    final worker = AutomixWorker();
    addTearDown(worker.dispose);

    final aTail = _tone(seconds: 2, frequencyHz: 440, amplitude: 0.3);
    final bHead = _tone(seconds: 2, frequencyHz: 880, amplitude: 0.2);
    final output = p.join(tempDir.path, 'filter_swap.wav');

    final watch = Stopwatch()..start();
    final metadata = await worker.renderSegment(
      aTail: aTail,
      bHead: bHead,
      mode: automix.AutomixMode.filterSwap,
      outputPath: output,
    );
    watch.stop();
    expect(
      metadata,
      isNotNull,
      reason: 'worker render 返回 null，见 [AutoMix/Worker] 日志',
    );
    expect(metadata!.frames, 2 * _sampleRate);
    expect(metadata.sampleRate, _sampleRate);
    expect(metadata.channelCount, 2);
    expect(metadata.durationSeconds, closeTo(2.0, 0.001));
    expect(metadata.writtenBytes, greaterThan(44));

    final wav = automix.readDecodedWav(output);
    expect(wav.sampleRate, _sampleRate);
    expect(wav.channelCount, 2);
    expect(wav.frames, 2 * _sampleRate);
    final peak = _samplePeak(wav);
    final peakDbfs = 20 * math.log(peak) / math.ln10;
    expect(peak, greaterThan(0.01), reason: '渲染结果是静音');
    // limiter ceiling 是 -1 dBTP；样本峰不应超过它（+0.1 dB 余量）。
    expect(peakDbfs, lessThanOrEqualTo(-1.0 + 0.1));
    print(
      '[worker] 2s filter_swap：${wav.frames} 帧 / ${wav.sampleRate}Hz / '
      '${wav.channelCount}ch / 峰值 ${peakDbfs.toStringAsFixed(2)}dBFS / '
      '${watch.elapsedMilliseconds}ms（worker ${metadata.elapsedMs}ms）',
    );

    // 渲染之后分析链路仍然可用：同一 isolate、同一串行链。
    final analysis = await worker.analyze(
      _tone(seconds: 3, frequencyHz: 440, channels: 1),
      id: 'after-render',
    );
    expect(analysis, isNotNull, reason: '渲染后分析请求失败');
    expect(worker.spawnCount, 1, reason: '渲染与分析应复用同一个 isolate');
  }, timeout: const Timeout(Duration(minutes: 2)));

  test('worker render：非法入参返回 null，不抛异常也不写文件', () async {
    final tempDir = _tempDir('worker_bad');
    final worker = AutomixWorker();
    addTearDown(worker.dispose);

    final ok = _tone(seconds: 1, frequencyHz: 440);
    final output = p.join(tempDir.path, 'never.wav');

    // 空输入。
    final empty = automix.DecodedAudio(_sampleRate, [
      Float32List(0),
      Float32List(0),
    ]);
    expect(
      await worker.renderSegment(
        aTail: empty,
        bHead: ok,
        mode: automix.AutomixMode.crossfade,
        outputPath: output,
      ),
      isNull,
    );
    // 采样率不一致。
    expect(
      await worker.renderSegment(
        aTail: ok,
        bHead: _tone(seconds: 1, frequencyHz: 880, sampleRate: 44100),
        mode: automix.AutomixMode.crossfade,
        outputPath: output,
      ),
      isNull,
    );
    // 声道数不一致。
    expect(
      await worker.renderSegment(
        aTail: ok,
        bHead: _tone(seconds: 1, frequencyHz: 880, channels: 1),
        mode: automix.AutomixMode.crossfade,
        outputPath: output,
      ),
      isNull,
    );
    // 输出路径为空。
    expect(
      await worker.renderSegment(
        aTail: ok,
        bHead: ok,
        mode: automix.AutomixMode.crossfade,
        outputPath: '',
      ),
      isNull,
    );
    expect(File(output).existsSync(), isFalse);
  }, timeout: const Timeout(Duration(minutes: 1)));

  test('prepareSegment：首次渲染落盘，第二次命中缓存且不再解码', () async {
    final tempDir = _tempDir('cache');
    final from = _writeTrackFixture(tempDir, 'from_track.wav');
    final to = _writeTrackFixture(tempDir, 'to_track.wav', frequencyHz: 660);
    final segmentDir = Directory(p.join(tempDir.path, 'segments'));

    final decoder = _FakeRangeDecoder();
    final worker = AutomixWorker();
    final service = DefaultAutomixService(
      kvGet: (_) async => null,
      kvSet: (_, _) async {},
      decoder: decoder,
      worker: worker,
      segmentDirectory: segmentDir,
    );
    addTearDown(service.dispose);

    const cue = AutomixCue(
      exitSeconds: 20,
      entrySeconds: 10,
      overlapSeconds: 1.5,
      mode: 'filter_swap',
    );

    final first = await service.prepareSegment(
      fromPath: from,
      toPath: to,
      cue: cue,
    );
    expect(first, isNotNull, reason: 'prepareSegment 返回 null，见上方 [AutoMix] 日志');
    final segment = first!;
    print(
      '[service] 首次渲染 ${segment.overlapMs}ms / ${segment.frames} 帧 / '
      'key=${segment.key} / ${segment.path}',
    );

    expect(decoder.calls.length, 2, reason: 'A 尾 + B 头各解码一次');
    expect(decoder.calls[0].path, p.normalize(p.absolute(from)));
    expect(decoder.calls[0].startSeconds, 20);
    expect(decoder.calls[0].durationSeconds, 1.5);
    expect(decoder.calls[1].startSeconds, 10);
    expect(segment.overlapMs, 1500);
    expect(segment.entryMs, 10000);
    expect(segment.continueMs, 11500);
    expect(segment.mode, 'filter_swap');
    expect(segment.sampleRate, 48000);
    expect(segment.frames, closeTo(1500 * 48000 ~/ 1000, 1));
    expect(segment.key.length, 40, reason: '缓存键应是 sha1 十六进制');
    expect(p.isWithin(segmentDir.path, segment.path), isTrue);
    expect(File(segment.path).existsSync(), isTrue);
    expect(File(segment.path).lengthSync(), greaterThan(44));
    // 不应留下 .part 临时文件。
    final leftovers = segmentDir
        .listSync()
        .where((e) => e.path.endsWith('.part'))
        .toList();
    expect(leftovers, isEmpty);

    // 第二次：磁盘缓存命中，解码器调用次数不变。
    final second = await service.prepareSegment(
      fromPath: from,
      toPath: to,
      cue: cue,
    );
    expect(second, isNotNull);
    expect(second!.path, segment.path);
    expect(second.key, segment.key);
    expect(second.frames, segment.frames);
    expect(decoder.calls.length, 2, reason: '缓存命中不应重新解码');
  }, timeout: const Timeout(Duration(minutes: 2)));

  test('prepareSegment：beatmatch 变速比例驱动 A 解码时长与片段长度', () async {
    final tempDir = _tempDir('stretch');
    final from = _writeTrackFixture(tempDir, 'from_track.wav');
    final to = _writeTrackFixture(tempDir, 'to_track.wav', frequencyHz: 660);
    final segmentDir = Directory(p.join(tempDir.path, 'segments'));

    final decoder = _FakeRangeDecoder();
    final worker = AutomixWorker();
    final service = DefaultAutomixService(
      kvGet: (_) async => null,
      kvSet: (_, _) async {},
      decoder: decoder,
      worker: worker,
      segmentDirectory: segmentDir,
    );
    addTearDown(service.dispose);

    const cue = AutomixCue(
      exitSeconds: 20,
      entrySeconds: 10,
      overlapSeconds: 2,
      mode: 'beatmatch_blend',
      stretchRatio: 1.05,
    );
    final segment = await service.prepareSegment(
      fromPath: from,
      toPath: to,
      cue: cue,
    );
    expect(segment, isNotNull, reason: '变速片段渲染失败，见日志');
    expect(decoder.calls.length, 2);
    // A 按 ratio 多解码 5% 的源时长，B 仍按 overlap 解码。
    expect(decoder.calls[0].durationSeconds, closeTo(2.1, 1e-9));
    expect(decoder.calls[1].durationSeconds, closeTo(2.0, 1e-9));
    expect(segment!.overlapMs, 2000);
    expect(segment.frames, 2 * _sampleRate);
    final wav = automix.readDecodedWav(segment.path);
    expect(wav.frames, 2 * _sampleRate);
    expect(wav.channelCount, 2);
  }, timeout: const Timeout(Duration(minutes: 2)));

  test('prepareSegment：共享 tempo curve 驱动两侧解码时长、片段长度与 B 接续点', () async {
    final tempDir = _tempDir('curve');
    final from = _writeTrackFixture(tempDir, 'from_track.wav');
    final to = _writeTrackFixture(tempDir, 'to_track.wav', frequencyHz: 660);
    final segmentDir = Directory(p.join(tempDir.path, 'segments'));

    final decoder = _FakeRangeDecoder();
    final worker = AutomixWorker();
    final service = DefaultAutomixService(
      kvGet: (_) async => null,
      kvSet: (_, _) async {},
      decoder: decoder,
      worker: worker,
      segmentDirectory: segmentDir,
    );
    addTearDown(service.dispose);

    final curve = automix.TempoCurve.propose(
      aPeriodSeconds: 0.5,
      bPeriodSeconds: 0.6,
      beats: 8,
    );
    final cue = AutomixCue(
      exitSeconds: 20,
      entrySeconds: 10,
      overlapSeconds: curve.durationSeconds,
      mode: 'beatmatch_blend',
      stretchRatio: curve.aPeriodSeconds / curve.bPeriodSeconds,
      tempoCurve: curve,
    );
    final segment = await service.prepareSegment(
      fromPath: from,
      toPath: to,
      cue: cue,
    );
    expect(segment, isNotNull, reason: 'tempo curve 片段渲染失败，见日志');
    expect(decoder.calls.length, 2);
    expect(
      decoder.calls[0].durationSeconds,
      closeTo(curve.aSourceSeconds, 1e-9),
    );
    expect(
      decoder.calls[1].durationSeconds,
      closeTo(curve.bSourceSeconds, 1e-9),
    );
    expect(segment!.overlapMs, (curve.durationSeconds * 1000).round());
    expect(
      segment.continueMs,
      cue.entryMs + (curve.bSourceSeconds * 1000).round(),
    );
    final expectedFrames = (curve.durationSeconds * _sampleRate).round();
    expect(segment.frames, closeTo(expectedFrames, 48));
    final wav = automix.readDecodedWav(segment.path);
    expect(wav.frames, segment.frames);
    expect(wav.channelCount, 2);
  }, timeout: const Timeout(Duration(minutes: 2)));

  test('prepareSegment：并发调用同一片段只解码 / 渲染一次（单飞）', () async {
    final tempDir = _tempDir('inflight');
    final from = _writeTrackFixture(tempDir, 'from_track.wav');
    final to = _writeTrackFixture(tempDir, 'to_track.wav', frequencyHz: 660);
    final segmentDir = Directory(p.join(tempDir.path, 'segments'));

    final decoder = _FakeRangeDecoder();
    final service = DefaultAutomixService(
      kvGet: (_) async => null,
      kvSet: (_, _) async {},
      decoder: decoder,
      segmentDirectory: segmentDir,
    );
    addTearDown(service.dispose);

    const cue = AutomixCue(
      exitSeconds: 30,
      entrySeconds: 5,
      overlapSeconds: 3,
      mode: 'beatmatch_blend',
    );

    final results = await Future.wait<AutomixSegment?>([
      service.prepareSegment(fromPath: from, toPath: to, cue: cue),
      service.prepareSegment(fromPath: from, toPath: to, cue: cue),
    ]);
    expect(results, everyElement(isNotNull));
    expect(results[0]!.path, results[1]!.path);
    expect(decoder.calls.length, 2, reason: '并发请求应共享同一次生产');
    expect(results[0]!.mode, 'beatmatch_blend');
  }, timeout: const Timeout(Duration(minutes: 2)));

  test('releaseSegment：删除缓存内文件，拒绝缓存目录外路径', () async {
    final tempDir = _tempDir('release');
    final from = _writeTrackFixture(tempDir, 'from_track.wav');
    final to = _writeTrackFixture(tempDir, 'to_track.wav', frequencyHz: 660);
    final segmentDir = Directory(p.join(tempDir.path, 'segments'));

    final service = DefaultAutomixService(
      kvGet: (_) async => null,
      kvSet: (_, _) async {},
      decoder: _FakeRangeDecoder(),
      segmentDirectory: segmentDir,
    );
    addTearDown(service.dispose);

    final segment = await service.prepareSegment(
      fromPath: from,
      toPath: to,
      cue: const AutomixCue(
        exitSeconds: 8,
        entrySeconds: 4,
        overlapSeconds: 2,
        mode: 'crossfade',
      ),
    );
    expect(segment, isNotNull);
    final path = segment!.path;
    expect(File(path).existsSync(), isTrue);

    service.releaseSegment(segment);
    expect(File(path).existsSync(), isFalse);
    // 重复 release 不抛异常。
    service.releaseSegment(segment);

    // 缓存目录外的文件必须拒绝删除。
    final outside = File(p.join(tempDir.path, 'outside.wav'))
      ..writeAsBytesSync(List<int>.filled(128, 0));
    service.releaseSegment(
      AutomixSegment(
        path: outside.path,
        overlapMs: 1500,
        entryMs: 0,
        continueMs: 1500,
        mode: 'crossfade',
      ),
    );
    expect(outside.existsSync(), isTrue, reason: '缓存目录外的文件被误删');

    // 目录本身也不能被当成片段删除。
    service.releaseSegment(
      AutomixSegment(
        path: segmentDir.path,
        overlapMs: 1500,
        entryMs: 0,
        continueMs: 1500,
        mode: 'crossfade',
      ),
    );
    expect(segmentDir.existsSync(), isTrue);
  }, timeout: const Timeout(Duration(minutes: 2)));

  test('prepareSegment：首次调用清理 7 天前的旧片段', () async {
    final tempDir = _tempDir('cleanup');
    final from = _writeTrackFixture(tempDir, 'from_track.wav');
    final to = _writeTrackFixture(tempDir, 'to_track.wav', frequencyHz: 660);
    final segmentDir = Directory(p.join(tempDir.path, 'segments'))
      ..createSync(recursive: true);

    final stale = File(p.join(segmentDir.path, 'stale.wav'))
      ..writeAsBytesSync(List<int>.filled(1000, 0));
    stale.setLastModifiedSync(DateTime.now().subtract(const Duration(days: 8)));
    final fresh = File(p.join(segmentDir.path, 'fresh.wav'))
      ..writeAsBytesSync(List<int>.filled(1000, 0));

    final service = DefaultAutomixService(
      kvGet: (_) async => null,
      kvSet: (_, _) async {},
      decoder: _FakeRangeDecoder(),
      segmentDirectory: segmentDir,
    );
    addTearDown(service.dispose);

    final segment = await service.prepareSegment(
      fromPath: from,
      toPath: to,
      cue: const AutomixCue(
        exitSeconds: 6,
        entrySeconds: 2,
        overlapSeconds: 1.5,
        mode: 'filter_swap',
      ),
    );
    expect(segment, isNotNull);
    expect(stale.existsSync(), isFalse, reason: '7 天前的片段没有被清理');
    expect(fresh.existsSync(), isTrue, reason: '未过期的文件被误删');
  }, timeout: const Timeout(Duration(minutes: 2)));

  test('prepareSegment：解码失败 / 渲染失败 / 输入缺失 / cue 非法都返回 null', () async {
    final tempDir = _tempDir('fail');
    final from = _writeTrackFixture(tempDir, 'from_track.wav');
    final to = _writeTrackFixture(tempDir, 'to_track.wav', frequencyHz: 660);
    final segmentDir = Directory(p.join(tempDir.path, 'segments'));
    const cue = AutomixCue(
      exitSeconds: 5,
      entrySeconds: 2,
      overlapSeconds: 2,
      mode: 'filter_swap',
    );

    // 1) 解码失败。
    final decoderFailService = DefaultAutomixService(
      kvGet: (_) async => null,
      kvSet: (_, _) async {},
      decoder: _FakeRangeDecoder(fail: true),
      segmentDirectory: segmentDir,
    );
    addTearDown(decoderFailService.dispose);
    expect(
      await decoderFailService.prepareSegment(
        fromPath: from,
        toPath: to,
        cue: cue,
      ),
      isNull,
    );

    // 2) 渲染失败（worker 返回 null）。
    final failingWorker = _FailingRenderWorker();
    final renderFailService = DefaultAutomixService(
      kvGet: (_) async => null,
      kvSet: (_, _) async {},
      decoder: _FakeRangeDecoder(),
      worker: failingWorker,
      segmentDirectory: segmentDir,
    );
    addTearDown(renderFailService.dispose);
    expect(
      await renderFailService.prepareSegment(
        fromPath: from,
        toPath: to,
        cue: cue,
      ),
      isNull,
    );
    expect(failingWorker.renderCalls, 1);

    // 3) 输入文件不存在。
    final normalService = DefaultAutomixService(
      kvGet: (_) async => null,
      kvSet: (_, _) async {},
      decoder: _FakeRangeDecoder(),
      segmentDirectory: segmentDir,
    );
    addTearDown(normalService.dispose);
    expect(
      await normalService.prepareSegment(
        fromPath: p.join(tempDir.path, 'missing.wav'),
        toPath: to,
        cue: cue,
      ),
      isNull,
    );

    // 4) cue 非法（overlap=0）：必须在解码前被拦下。
    final countingDecoder = _FakeRangeDecoder();
    final invalidCueService = DefaultAutomixService(
      kvGet: (_) async => null,
      kvSet: (_, _) async {},
      decoder: countingDecoder,
      segmentDirectory: segmentDir,
    );
    addTearDown(invalidCueService.dispose);
    expect(
      await invalidCueService.prepareSegment(
        fromPath: from,
        toPath: to,
        cue: const AutomixCue(
          exitSeconds: 5,
          entrySeconds: 2,
          overlapSeconds: 0,
          mode: 'filter_swap',
        ),
      ),
      isNull,
    );
    expect(countingDecoder.calls, isEmpty, reason: 'cue 非法时不应解码');

    // 失败路径不应留下任何 .wav / .part。
    if (segmentDir.existsSync()) {
      final leftovers = segmentDir
          .listSync()
          .whereType<File>()
          .map((f) => f.path)
          .toList();
      expect(leftovers, isEmpty, reason: '失败路径留下了残文件: $leftovers');
    }
  }, timeout: const Timeout(Duration(minutes: 2)));

  test('边下边播的 loopback 源不进入 AutoMix（不 stat / 不解码 / 不渲染）', () async {
    const loopback =
        'http://127.0.0.1:56409/audio/3fba2452d240203d24e3f8f7c297821d';
    final tempDir = _tempDir('loopback');
    final local = _writeTrackFixture(tempDir, 'local.wav');
    final segmentDir = Directory(p.join(tempDir.path, 'segments'));
    final decoder = _CountingAllDecoder();
    final service = DefaultAutomixService(
      kvGet: (_) async => null,
      kvSet: (_, _) async {},
      decoder: decoder,
      segmentDirectory: segmentDir,
    );
    addTearDown(service.dispose);

    expect(
      await service.prepareTransition(fromPath: loopback, toPath: local),
      isNull,
    );
    expect(
      await service.prepareTransition(fromPath: local, toPath: loopback),
      isNull,
    );
    expect(service.cueFor(loopback, local), isNull);

    service.warmCurrent(loopback);
    await Future<void>.delayed(const Duration(milliseconds: 10));

    expect(
      await service.prepareSegment(
        fromPath: loopback,
        toPath: local,
        cue: const AutomixCue(
          exitSeconds: 5,
          entrySeconds: 2,
          overlapSeconds: 2,
          mode: 'filter_swap',
        ),
      ),
      isNull,
    );
    expect(decoder.decodeCalls, 0, reason: 'loopback 源不应触发整曲解码');
    expect(decoder.rangeCalls, 0, reason: 'loopback 源不应触发切片解码');
    expect(segmentDir.existsSync(), isFalse, reason: '跳过的请求不应创建片段缓存目录');
  }, timeout: const Timeout(Duration(minutes: 1)));

  test('worker render：12 s 片段耗时（桌面 JIT 性能参考）', () async {
    final tempDir = _tempDir('bench');
    final worker = AutomixWorker();
    addTearDown(worker.dispose);

    final aTail = _tone(seconds: 12, frequencyHz: 220, amplitude: 0.25);
    final bHead = _tone(seconds: 12, frequencyHz: 330, amplitude: 0.25);
    final output = p.join(tempDir.path, 'render_12s.wav');

    final watch = Stopwatch()..start();
    final metadata = await worker.renderSegment(
      aTail: aTail,
      bHead: bHead,
      mode: automix.AutomixMode.beatmatchBlend,
      outputPath: output,
    );
    watch.stop();
    expect(metadata, isNotNull, reason: '12s 渲染返回 null');
    expect(metadata!.frames, 12 * 48000);
    final peakDbfs =
        20 * math.log(_samplePeak(automix.readDecodedWav(output))) / math.ln10;
    print(
      '[bench] 12s beatmatch_blend 渲染：总耗时 ${watch.elapsedMilliseconds}ms'
      '（worker ${metadata.elapsedMs}ms），峰值 ${peakDbfs.toStringAsFixed(2)}dBFS，'
      '文件 ${File(output).lengthSync()} 字节',
    );
    // 宽松上限：只防性能回归。
    expect(watch.elapsedMilliseconds, lessThan(30000));
  }, timeout: const Timeout(Duration(minutes: 2)));
}
