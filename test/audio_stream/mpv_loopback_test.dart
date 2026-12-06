// 真实 libmpv 通过 loopback HTTP 播放 fake CDN 的字节。
//
// 验证三件事：
//   1. mpv 愿意把 http://127.0.0.1:<port>/audio/<token> 当成普通音频流；
//   2. AudioStreamTask 把 CDN 的 Range 响应落成分片，LocalAudioServer 从
//      分片缓存向 mpv 提供 HEAD / Range；
//   3. seek 后播放继续推进。
//
// 素材由 ffmpeg 现场生成（m4a，moov 默认在文件尾部），依赖位置由
// `test/automix/automix_test_env.dart` 解析；缺 ffmpeg / libmpv 时整组 skip。
//
// 运行：
//   flutter test test/audio_stream/mpv_loopback_test.dart
// ignore_for_file: avoid_print

import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:mpv_audio_kit/mpv_audio_kit.dart' as mpv;

import 'package:bilimusic/core/audio/stream/audio_stream_task.dart';
import 'package:bilimusic/core/audio/stream/chunk_store.dart';
import 'package:bilimusic/core/audio/stream/local_audio_server.dart';

import '../automix/automix_test_env.dart';
import 'support/fake_cdn_server.dart';

Future<bool> _waitFor(
  bool Function() predicate, {
  Duration timeout = const Duration(seconds: 20),
  Duration step = const Duration(milliseconds: 100),
}) async {
  final deadline = DateTime.now().add(timeout);
  while (DateTime.now().isBefore(deadline)) {
    if (predicate()) return true;
    await Future<void>.delayed(step);
  }
  return predicate();
}

/// 列出 m4a 的顶层 atom 及偏移，用来确认 `moov` 在尾部。
List<(String, int)> _topLevelAtoms(Uint8List bytes) {
  final data = ByteData.sublistView(bytes);
  final out = <(String, int)>[];
  var pos = 0;
  while (pos + 8 <= bytes.length) {
    var size = data.getUint32(pos);
    final type = String.fromCharCodes(bytes.sublist(pos + 4, pos + 8));
    if (size == 0) {
      out.add((type, pos));
      break;
    }
    if (size == 1) {
      if (pos + 16 > bytes.length) break;
      size = data.getUint64(pos + 8);
    }
    if (size < 8) break;
    out.add((type, pos));
    pos += size;
  }
  return out;
}

Future<Uint8List> _generateM4a(String ffmpeg, Directory dir) async {
  final path = '${dir.path}${Platform.pathSeparator}fixture.m4a';
  final result = await Process.run(ffmpeg, <String>[
    '-hide_banner',
    '-loglevel',
    'error',
    '-y',
    '-f',
    'lavfi',
    '-i',
    'sine=frequency=440:sample_rate=44100:duration=120',
    '-c:a',
    'aac',
    '-b:a',
    '128k',
    path,
  ]);
  if (result.exitCode != 0) {
    throw StateError('ffmpeg 生成 m4a 失败: ${result.stderr}');
  }
  final file = File(path);
  if (!file.existsSync() || file.lengthSync() < 100 * 1024) {
    throw StateError('ffmpeg 生成的 m4a 过小: ${file.lengthSync()} bytes');
  }
  return file.readAsBytes();
}

void main() {
  final skipReason = automixPrerequisitesReason(needFfmpeg: true);
  if (skipReason != null) {
    test('mpv loopback HTTP 播放（需要 ffmpeg + libmpv）', () {}, skip: skipReason);
    return;
  }

  late Uint8List audio;
  late Directory tempDir;

  setUpAll(() async {
    mpv.MpvAudioKit.ensureInitialized(
      libmpv: automixLibmpv!,
      hotRestartCleanup: false,
    );
    tempDir = await Directory.systemTemp.createTemp('audio_stream_mpv_');
    audio = await _generateM4a(automixFfmpeg!, tempDir);
    final atoms = _topLevelAtoms(audio);
    print(
      'fixture: ${audio.length} bytes, atoms='
      '${atoms.map((a) => '${a.$1}@${a.$2}').join(', ')}',
    );
  });

  tearDownAll(() async {
    try {
      await tempDir.delete(recursive: true);
    } catch (_) {}
  });

  test('mpv 通过 loopback HTTP 播放、Range 可用、seek 继续推进', () async {
    final cdn = FakeCdnServer(
      audio,
      bodyChunkSize: 16 * 1024,
      chunkDelay: const Duration(milliseconds: 2),
    );
    await cdn.start();
    final chunkDir = await Directory.systemTemp.createTemp(
      'audio_stream_mpv_chunks_',
    );
    final task = AudioStreamTask(
      key: 'mpv-loopback',
      store: DirectoryChunkStore(chunkDir),
      urlProvider: () async => cdn.uri.toString(),
      totalBytes: audio.length,
      log: (message) => print(message),
    );
    await task.start();
    final local = LocalAudioServer(log: (message) => print(message));
    await local.start();
    final published = await local.publish(task);
    print('loopback url: ${published.url}');

    final player = mpv.Player();
    try {
      await player.ready;
      await player.setRawProperty('ao', 'null'); // 静音解码，播放时钟照常走
      await player.setRawProperty('vo', 'null');
      await player.setRawProperty('audio-display', 'no');
      await player.setDemuxer(
        const mpv.DemuxerSettings(
          maxBytes: 1024 * 1024,
          maxBackBytes: 256 * 1024,
          readahead: Duration(seconds: 1),
        ),
      );

      await player.open(mpv.Media(published.url));
      await player.play();

      final started = await _waitFor(
        () => player.state.position > const Duration(seconds: 2),
      );
      print(
        'after start: position=${player.state.position} '
        'duration=${player.state.duration} '
        'buffering=${player.state.buffering} '
        'pausedForCache=${player.state.pausedForCache}',
      );
      expect(started, isTrue, reason: 'mpv 未在 20s 内越过 2s：loopback 流没被解码');
      expect(
        player.state.duration.inMilliseconds,
        closeTo(120000, 1000),
        reason: 'mpv 没从 loopback 流读出正确的 120s 时长',
      );

      print('seek -> 90s');
      await player.seek(const Duration(seconds: 90));
      final seeked = await _waitFor(
        () => player.state.position >= const Duration(seconds: 88),
      );
      print(
        'after seek: position=${player.state.position} '
        'duration=${player.state.duration} '
        'buffering=${player.state.buffering} '
        'pausedForCache=${player.state.pausedForCache}',
      );
      expect(seeked, isTrue, reason: 'seek 后位置没有推进：新 Range 没有被正确服务');

      final snapshot = task.snapshot();
      expect(snapshot.state, isNot(AudioStreamTaskState.failed));
      expect(snapshot.totalBytes, audio.length);
      expect(snapshot.cachedBytes, greaterThan(0));
      expect(await chunkDir.list().isEmpty, isFalse, reason: '分片没有落盘');
    } finally {
      await player.dispose();
      await local.close();
      await task.dispose();
      await cdn.close();
      try {
        await chunkDir.delete(recursive: true);
      } on FileSystemException {
        // Windows 上偶发占用；测试收尾不掩盖断言。
      }
    }

    print('CDN requests:');
    for (final request in cdn.requests) {
      print('  $request');
    }

    expect(cdn.requests, isNotEmpty);
    expect(
      cdn.requests.every(
        (request) => request.status == HttpStatus.partialContent,
      ),
      isTrue,
      reason: '分片任务应只向 CDN 发 Range 请求',
    );
  });
}
