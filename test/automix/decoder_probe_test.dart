// 解码器探针：用 ffmpeg 现场生成 30 秒带节奏的 mp3，走真实的
// AutomixDecoder（libmpv + ao=pcm → 22.05 kHz / mono / float32 WAV）
// 解码，再用 AutomixEngine 分析，与 ffmpeg/ffprobe 的参考值对比。
//
// 运行（Windows）：
//   flutter test test/automix/decoder_probe_test.dart
//
// 依赖外部工具：ffmpeg / ffprobe 与 libmpv 动态库。位置由
// `automix_test_env.dart` 解析（环境变量 BILIMUSIC_FFMPEG / BILIMUSIC_LIBMPV，
// 否则查 PATH 与 `flutter build windows` 的产出目录），缺任何一个时整组 skip。
//
// 若解码链路本身出错，这里会失败而不是伪造结果。
// ignore_for_file: avoid_print

import 'dart:io';

import 'package:bilimusic/core/audio/automix/automix_decoder.dart';
import 'package:dart_automix/dart_automix.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mpv_audio_kit/mpv_audio_kit.dart';

import 'automix_test_env.dart';

final String _ffmpeg = automixFfmpeg!;
final String _ffprobe = automixFfprobe!;
final String _libmpv = automixLibmpv!;

/// 30 秒 / 128 BPM：每拍（0.46875 s）一个 80 Hz 衰减冲击 + 220 Hz 铺底。
const String _fixtureExpr =
    "0.05*sin(2*PI*220*t)"
    "+0.6*exp(-mod(t\\,0.46875)*40)*sin(2*PI*80*t)";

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

void main() {
  final skipReason = automixPrerequisitesReason();
  if (skipReason != null) print('[skip] $skipReason');

  late Directory tempDir;
  late String mp3Path;
  late double referenceDuration;

  setUpAll(() async {
    if (skipReason != null) return;
    tempDir = Directory.systemTemp.createTempSync('automix_decoder_probe_');
    mp3Path = '${tempDir.path}${Platform.pathSeparator}fixture_128bpm.mp3';

    await _run(_ffmpeg, [
      '-hide_banner',
      '-loglevel',
      'error',
      '-y',
      '-f',
      'lavfi',
      '-i',
      "aevalsrc='$_fixtureExpr':s=44100:d=30",
      '-ac',
      '1',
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

  test(
    'decoder: mp3 → 22.05 kHz stereo PCM，时长与 BPM 与参考值一致',
    () async {
      final rssBefore = ProcessInfo.currentRss;
      MpvAudioKit.ensureInitialized(libmpv: _libmpv, hotRestartCleanup: false);
      final decoder = AutomixDecoder();
      addTearDown(decoder.dispose);

      final swDecode = Stopwatch()..start();
      final decoded = await decoder.decode(mp3Path);
      swDecode.stop();

      expect(
        decoded,
        isNotNull,
        reason: 'AutomixDecoder.decode 返回 null；看上方 [AutoMix/Decoder] 日志',
      );
      final audio = decoded!;
      print(
        '[decode] ${_f(audio.durationSeconds)}s / '
        '${audio.frames} frames / ${audio.sampleRate} Hz / '
        '${audio.channelCount} ch / ${swDecode.elapsedMilliseconds}ms',
      );

      expect(audio.sampleRate, kAnalysisSampleRate);
      expect(audio.channelCount, 2);

      final durationError = (audio.durationSeconds - referenceDuration).abs();
      print(
        '[duration] decoded=${_f(audio.durationSeconds, 4)}s '
        'reference=${_f(referenceDuration, 4)}s '
        'error=${_f(durationError, 4)}s',
      );
      expect(durationError, lessThan(0.1));

      const engine = AutomixEngine(wantChroma: false);
      final swAnalyze = Stopwatch()..start();
      final analysis = engine.analyze(audio, id: 'fixture-128bpm');
      swAnalyze.stop();
      final rssAfter = ProcessInfo.currentRss;
      print(
        '[analyze] bpm=${_f(analysis.bpm, 2)} '
        'measured=${_f((analysis.raw['bpm_measured'] as num?)?.toDouble() ?? 0, 2)} '
        '(${swAnalyze.elapsedMilliseconds}ms) '
        'lufs=${_f(analysis.lufs, 2)} key="${analysis.key}"',
      );
      print(
        '[mem] rss before=${rssBefore ~/ (1024 * 1024)}MB '
        'after=${rssAfter ~/ (1024 * 1024)}MB',
      );

      // 参考 BPM 就是生成表达式里的 128；检测允许 3% 误差。
      expect(
        analysis.bpm,
        closeTo(128, 128 * 0.03),
        reason: 'BPM 实测 ${analysis.bpm} 偏离 128±3%',
      );
      expect(analysis.durationSeconds, closeTo(referenceDuration, 0.1));
      // LUFS 交叉校验：mpv 的 pcm AO 写 WAVE_FORMAT_EXTENSIBLE + IEEE float，
      // 若 WAV 读取没解析 SubFormat GUID，会把 float32 位模式当 int32 读，
      // 样本变成 ±1 符号波——时长/BPM 仍可能通过，但 LUFS 会异常偏高。
      // 这条合成轨的综合响度应在 -24 dB 左右，留 ±6 dB 余量。
      expect(
        analysis.lufs,
        inInclusiveRange(-30.0, -18.0),
        reason: 'LUFS=${analysis.lufs} 超出预期；检查解码 PCM 是否被误读',
      );
    },
    skip: skipReason,
    timeout: const Timeout(Duration(seconds: 120)),
  );

  test(
    'decoder: 文件不存在时返回 null 而不是抛异常',
    () async {
      MpvAudioKit.ensureInitialized(libmpv: _libmpv, hotRestartCleanup: false);
      final decoder = AutomixDecoder();
      addTearDown(decoder.dispose);

      final missing = '${tempDir.path}${Platform.pathSeparator}nope.mp3';
      final decoded = await decoder.decode(missing);
      print('[missing] decode("$missing") -> $decoded');
      expect(decoded, isNull);
    },
    skip: skipReason,
    timeout: const Timeout(Duration(seconds: 30)),
  );
}
