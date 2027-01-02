import 'dart:async';
import 'dart:io';

import 'package:dart_automix/dart_automix.dart' as automix;
import 'package:flutter/foundation.dart';
import 'package:mpv_audio_kit/mpv_audio_kit.dart' as mpv;
import 'package:path/path.dart' as p;

/// AutoMix 的音频解码器：用独立的 mpv [mpv.Player] + `ao=pcm` 把本地音频
/// 解成 float32 的 WAV，再交给引擎的 `readDecodedWav`。
///
/// 两种用法：
///   * [decode]：整曲 22.05 kHz / 立体声（默认），给分析链路；左右声道
///     用于前景/人声估计，单声道输入可显式传 `channels: 1`；
///   * [decodeRange]：按时间窗切片 48 kHz / 立体声，给 EQ 过渡的
///     「A 尾 + B 头」。
///
/// 设计要点：
///   * **绝不抛异常到播放链路**：任何一步失败都返回 null，原因只进 `debugPrint`。
///   * **每次解码新建 Player，finally 无条件 dispose**。实测 0.4.9 的
///     Player 在 `stop()` 之后 `completed` 事件流 / `state.completed` 不会
///     复位，复用同一实例解码第二首会永远等不到结束信号；而单曲只解码一次，
///     新建 + 销毁的成本（几十 ms）远低于超时代价。
///   * `decode` / `decodeRange` 调用共用一条 Future 链**串行化**：同一时刻
///     只允许一个 libmpv 解码实例，避免多个 pcm AO 同时写盘抢 CPU。
///   * 每次解码用独立的系统临时目录，`finally` 里删干净。
///   * 结束信号双保险：`stream.completed` 事件 + 200ms 轮询
///     `state.completed`，防止个别版本丢事件沿。
///   * `ao=pcm` 没有真实声卡，解码速度远快于实时；仍给 180 秒总超时兜底。
///   * 不订阅 `pcm` / `tap` / `waveform` / `loudness`：这几个是进程级单例，
///     会和正在播放的 A/B 播放器抢状态。
///
/// 调用方必须先完成 `MpvAudioKit.ensureInitialized()`：App 在 `main.dart`
/// 里无条件调用；测试里显式传 `libmpv:` 路径。解码器本身不再重复初始化，
/// 避免把测试注入的显式路径覆盖成平台默认查找。
class AutomixDecoder {
  AutomixDecoder({
    this.decodeTimeout = defaultDecodeTimeout,
    this.aoReadyTimeout = const Duration(seconds: 8),
    this.wavFlushTimeout = const Duration(seconds: 2),
    this.completionPollInterval = const Duration(milliseconds: 200),
  });

  /// 单曲解码总超时。桌面一首 4 分钟歌通常 1–5 秒，移动端也远低于这个值。
  static const Duration defaultDecodeTimeout = Duration(seconds: 180);

  /// [decodeRange] 允许的帧数相对误差：编码器延迟 / 窗口取整都在这个量级内。
  ///
  /// 实测 mp3 在 4.8 万帧的窗口上误差只有几十帧（< 0.1%），5% 是给移动端
  /// 不同 libmpv / 解码器实现的宽松上限；超过就说明切片没生效，宁可返回
  /// null 让调用方回退固定 crossfade。
  static const double rangeFrameTolerance = 0.05;

  final Duration decodeTimeout;

  /// 等 `state.currentAo` 变成 `pcm` 的上限；超过说明 AO 没起来。
  final Duration aoReadyTimeout;

  /// `stop()` 之后等 WAV 头回填、文件长度稳定的上限。
  final Duration wavFlushTimeout;

  /// 轮询 `state.completed` 的间隔（`stream.completed` 丢沿时的兜底）。
  final Duration completionPollInterval;

  /// 串行链：保证同一时刻只有一个解码在跑。
  Future<void> _serial = Future<void>.value();

  /// 当前正在用的解码 Player（只用于 `dispose()` 时尽快释放）。
  mpv.Player? _activePlayer;

  bool _disposed = false;

  /// 解码一个本地音频文件。
  ///
  /// [sampleRate] 默认 22050（引擎的分析采样率），[channels] 默认 2
  /// （立体声，供前景/人声估计；单声道输入会自动复制成双声道）。解码出来
  /// 的 WAV 用 [automix.readDecodedWav] 读成 [automix.DecodedAudio]。
  ///
  /// 文件不存在、mpv 属性不可写、AO 未生效、超时、WAV 不可读……一律返回
  /// null，不抛异常。
  Future<automix.DecodedAudio?> decode(
    String path, {
    int sampleRate = 22050,
    int channels = 2,
  }) {
    if (_disposed) {
      debugPrint('[AutoMix/Decoder] 已释放，忽略解码请求: $path');
      return Future<automix.DecodedAudio?>.value(null);
    }
    if (channels != 1 && channels != 2) {
      debugPrint('[AutoMix/Decoder] 声道数只支持 1 / 2，收到 $channels: $path');
      return Future<automix.DecodedAudio?>.value(null);
    }
    final future = _serial
        .then((_) => _decodeOnce(path, sampleRate, channels))
        .catchError((Object error, StackTrace stack) {
          debugPrint('[AutoMix/Decoder] 解码单意外失败（已降级为 null）: $error');
          return null;
        });
    // 无论当前这一单成功失败，下一单都排到它结束之后。
    _serial = future.then<void>((_) {}, onError: (Object _, StackTrace _) {});
    return future;
  }

  /// 按时间窗解码一段音频。
  ///
  /// [startSeconds] / [durationSeconds] 用曲目绝对秒。实现优先用 mpv 的
  /// `loadfile <path> replace -1 "start=<s>,end=<e>"`（[mpv.Player.sendRawCommand]，
  /// 0.4.9 公开 API）：`start` / `end` 是 loadfile 的**文件局部**选项，
  /// libmpv 只会解码并写出这个窗口，不会先整曲解码再裁剪。
  ///
  /// 输出：planar Float32、[sampleRate]（默认 48000）、[channels]（默认 2，
  /// 只支持 1 / 2）。参数非法、文件不存在、AO 未生效、超时、时长偏差超过
  /// [rangeFrameTolerance]（±5%）……一律返回 null，不抛异常。
  ///
  /// 与 [decode] 一样走同一条串行链、每次新建 Player、临时目录隔离。
  Future<automix.DecodedAudio?> decodeRange(
    String path, {
    required double startSeconds,
    required double durationSeconds,
    int sampleRate = 48000,
    int channels = 2,
  }) {
    if (_disposed) {
      debugPrint('[AutoMix/Decoder] 已释放，忽略切片解码请求: $path');
      return Future<automix.DecodedAudio?>.value(null);
    }
    if (channels != 1 && channels != 2) {
      debugPrint('[AutoMix/Decoder] 声道数只支持 1 / 2，收到 $channels: $path');
      return Future<automix.DecodedAudio?>.value(null);
    }
    if (sampleRate <= 0 ||
        !startSeconds.isFinite ||
        startSeconds < 0 ||
        !durationSeconds.isFinite ||
        durationSeconds <= 0) {
      debugPrint(
        '[AutoMix/Decoder] 切片参数非法（start=$startSeconds, '
        'duration=$durationSeconds, sampleRate=$sampleRate）: $path',
      );
      return Future<automix.DecodedAudio?>.value(null);
    }
    final future = _serial
        .then(
          (_) => _decodeRangeOnce(
            path,
            startSeconds: startSeconds,
            durationSeconds: durationSeconds,
            sampleRate: sampleRate,
            channels: channels,
          ),
        )
        .catchError((Object error, StackTrace stack) {
          debugPrint('[AutoMix/Decoder] 切片解码单意外失败（已降级为 null）: $error');
          return null;
        });
    _serial = future.then<void>((_) {}, onError: (Object _, StackTrace _) {});
    return future;
  }

  /// 释放解码器。可以重复调用。
  ///
  /// 同步方法（[AutomixService.dispose] 的接口约定）；残留的解码 Player
  /// 异步释放，失败只记日志。
  void dispose() {
    if (_disposed) return;
    _disposed = true;
    final player = _activePlayer;
    _activePlayer = null;
    if (player != null) unawaited(_disposePlayer(player));
  }

  Future<automix.DecodedAudio?> _decodeOnce(
    String path,
    int sampleRate,
    int channels,
  ) {
    // 整曲 22.05 kHz / 立体声（分析链路）：保留左右声道供前景/人声估计。
    return _captureToWav(
      path: path,
      sampleRate: sampleRate,
      channels: channels,
      description: path,
      startPlayback: (player) async {
        await player.open(mpv.Media(path));
        await player.play();
      },
    );
  }

  Future<automix.DecodedAudio?> _decodeRangeOnce(
    String path, {
    required double startSeconds,
    required double durationSeconds,
    required int sampleRate,
    required int channels,
  }) {
    // mpv 的时间参数用定点小数，避免 1e-4 之类的科学计数法。
    final start = startSeconds.toStringAsFixed(3);
    final end = (startSeconds + durationSeconds).toStringAsFixed(3);
    return _captureToWav(
      path: path,
      sampleRate: sampleRate,
      channels: channels,
      description: '$path（窗口 $start–$end s）',
      expectedDurationSeconds: durationSeconds,
      startPlayback: (player) async {
        // 先 pause 再 loadfile：和 `open(autoPlay: false)` 的顺序一致，
        // 保证监听器装好前不会先出音；`start` / `end` 是 loadfile 的
        // 文件局部选项（第 4 个参数），只作用于这一次装载。
        await player.pause();
        await player.sendRawCommand(<String>[
          'loadfile',
          path,
          'replace',
          '-1',
          'start=$start,end=$end',
        ]);
        await player.play();
      },
    );
  }

  /// 解码到临时 WAV 的公共骨架：建 Player → 设输出格式 → `ao=pcm` →
  /// [startPlayback] → 等 AO / 等结束 → 停播刷盘 → 读回并校验。
  ///
  /// [expectedDurationSeconds] 非 null 时校验帧数（±5%），用于切片解码。
  Future<automix.DecodedAudio?> _captureToWav({
    required String path,
    required int sampleRate,
    required int channels,
    required String description,
    required Future<void> Function(mpv.Player player) startPlayback,
    double? expectedDurationSeconds,
  }) async {
    if (_disposed) return null;
    final input = File(path);
    if (!input.existsSync()) {
      debugPrint('[AutoMix/Decoder] 输入文件不存在，跳过解码: $path');
      return null;
    }

    final startedAt = DateTime.now();
    Directory? tempDir;
    StreamSubscription<bool>? completedSub;
    StreamSubscription<mpv.MpvPlayerError>? errorSub;
    StreamSubscription<mpv.MpvFileEndedEvent>? endFileSub;
    mpv.Player? player;

    try {
      tempDir = Directory.systemTemp.createTempSync('automix_decode_');
      final wavFile = File(p.join(tempDir.path, 'decoded.wav'));

      // 每次解码一个全新 Player：0.4.9 的 completed / AO 状态在 stop() 后
      // 不可靠，复用会卡在第二次的结束等待上（见类注释）。
      player = mpv.Player(
        configuration: const mpv.PlayerConfiguration(
          resumePlayback: false,
          autoPlay: false,
        ),
      );
      _activePlayer = player;

      // 目标格式：采样率 / 声道 / float32（交织）。
      //
      // libmpv 的 pcm AO 写的是 WAVE_FORMAT_EXTENSIBLE + IEEE float GUID；
      // dart_automix 的 readWav 已支持解析该 GUID，所以这里直接用 mpv 的
      // 原生输出格式，避免一次整型量化。
      await player.setAudioSampleRate(sampleRate);
      await player.setAudioChannels(
        channels == 2 ? mpv.Channels.stereo : mpv.Channels.mono,
      );
      await player.setAudioFormat(mpv.Format.float32);

      try {
        // `ao-pcm-file` 必须在切换 `ao` 之前写：pcm AO 只在 init 时读取
        // 这些子选项，晚写会写到别的输出文件或者完全不生效。
        await player.setRawProperty('ao-pcm-file', wavFile.path);
        await player.setRawProperty('ao-pcm-waveheader', 'yes');
      } on mpv.MpvException catch (error) {
        // 属性被 mpv 拒绝（版本差异 / 编译裁剪）：记原文，降级为 null。
        debugPrint('[AutoMix/Decoder] ao-pcm 属性不可写，放弃解码: $error');
        return null;
      }
      await player.setAudioDriver('pcm');

      // 结束信号：completed=true 是正常 EOF，error/endFile 是失败。
      final finished = Completer<String?>();
      completedSub = player.stream.completed.listen((done) {
        if (done && !finished.isCompleted) finished.complete(null);
      });
      errorSub = player.stream.error.listen((error) {
        if (!finished.isCompleted) {
          finished.complete('mpv 错误: ${error.message}');
        }
      });
      endFileSub = player.stream.endFile.listen((event) {
        if (event.error != 0 && !finished.isCompleted) {
          finished.complete(
            'end-file 错误: code=${event.error} reason=${event.reason}',
          );
        }
      });

      await startPlayback(player);

      // 坑 1：PlayerConfiguration 带 `audio-fallback-to-null=yes`，pcm AO
      // 打不开时会静默退到 null AO，播放照常“完成”但 WAV 是空的。
      final ao = await _waitForAo(player);
      if (ao != 'pcm') {
        debugPrint(
          '[AutoMix/Decoder] ao 驱动未生效（currentAo="$ao"，期望 "pcm"），'
          '放弃解码: $description',
        );
        return null;
      }

      final remaining = decodeTimeout - DateTime.now().difference(startedAt);
      if (remaining <= Duration.zero) {
        debugPrint(
          '[AutoMix/Decoder] 解码超时（${decodeTimeout.inSeconds}s）: $description',
        );
        return null;
      }
      final deadline = DateTime.now().add(remaining);
      // 兜底：个别版本 stop 后的 completed 事件沿不可靠；state 轮询
      // 和事件流任一触发都算结束。
      unawaited(_pollCompletionState(player, finished, deadline));
      final failure = await finished.future.timeout(
        remaining,
        onTimeout: () => '解码超时（${decodeTimeout.inSeconds}s）',
      );
      if (failure != null) {
        debugPrint('[AutoMix/Decoder] $failure: $description');
        return null;
      }

      // 读之前再确认一次 AO 没被回落/反初始化。读取本身在 stop() 之后做，
      // 因为 WAV 头要等 AO uninit 才回填 data 长度。
      final aoAtEof = player.state.currentAo;
      if (aoAtEof != 'pcm') {
        debugPrint(
          '[AutoMix/Decoder] 播放结束时 currentAo="$aoAtEof"（期望 "pcm"），'
          '放弃解码: $description',
        );
        return null;
      }

      await player.stop();
      final flushed = await _waitForWavFlushed(wavFile);
      if (!flushed) {
        debugPrint('[AutoMix/Decoder] WAV 未写出有效数据: ${wavFile.path}');
        return null;
      }

      final decoded = automix.readDecodedWav(wavFile.path);
      if (decoded.sampleRate != sampleRate) {
        debugPrint(
          '[AutoMix/Decoder] 采样率不符：期望 $sampleRate，实际 '
          '${decoded.sampleRate}，放弃: $description',
        );
        return null;
      }
      if (decoded.channelCount != channels) {
        debugPrint(
          '[AutoMix/Decoder] 声道数不符：期望 $channels，实际 '
          '${decoded.channelCount}，放弃: $description',
        );
        return null;
      }
      if (decoded.frames <= 0 || decoded.durationSeconds <= 0) {
        debugPrint('[AutoMix/Decoder] 解码结果为空: $description');
        return null;
      }
      final expected = expectedDurationSeconds;
      if (expected != null) {
        final expectedFrames = expected * sampleRate;
        final frameError = (decoded.frames - expectedFrames).abs();
        if (frameError > expectedFrames * rangeFrameTolerance) {
          debugPrint(
            '[AutoMix/Decoder] 切片帧数不符：期望 ${expectedFrames.round()}'
            '（±${(rangeFrameTolerance * 100).round()}%），实际 '
            '${decoded.frames}，偏差 ${frameError.round()}，放弃: $description',
          );
          return null;
        }
      }

      debugPrint(
        '[AutoMix/Decoder] 解码完成 ${decoded.durationSeconds.toStringAsFixed(2)}s / '
        '${decoded.frames} 帧，耗时 '
        '${DateTime.now().difference(startedAt).inMilliseconds}ms: $description',
      );
      return decoded;
    } catch (error, stack) {
      debugPrint('[AutoMix/Decoder] 解码失败（降级为 null）: $error\n$stack');
      return null;
    } finally {
      await completedSub?.cancel();
      await errorSub?.cancel();
      await endFileSub?.cancel();
      // 每次解码都销毁 Player：无法保证 stop() 之后能安全复用。
      await _disposePlayer(player);
      try {
        tempDir?.deleteSync(recursive: true);
      } catch (error) {
        debugPrint('[AutoMix/Decoder] 删除临时目录失败: $error');
      }
    }
  }

  /// 轮询 `state.completed`，作为事件流丢沿的兜底。
  Future<void> _pollCompletionState(
    mpv.Player player,
    Completer<String?> finished,
    DateTime deadline,
  ) async {
    while (!finished.isCompleted && DateTime.now().isBefore(deadline)) {
      if (player.state.completed && !finished.isCompleted) {
        finished.complete(null);
        return;
      }
      await Future<void>.delayed(completionPollInterval);
    }
  }

  /// 轮询 `state.currentAo` 直到它变成 `pcm` 或超时；返回最后观察到的值。
  ///
  /// `state` 的更新走 mpv 属性观察，比 `play()` 返回晚一拍，所以要轮询。
  Future<String> _waitForAo(mpv.Player player) async {
    final deadline = DateTime.now().add(aoReadyTimeout);
    var last = '';
    while (DateTime.now().isBefore(deadline)) {
      last = player.state.currentAo;
      if (last == 'pcm') return last;
      // 已经落到别的真实 AO（不是空 = 还没初始化）就没必要再等。
      if (last.isNotEmpty) return last;
      await Future<void>.delayed(const Duration(milliseconds: 50));
    }
    return last;
  }

  /// 等 WAV 文件长度连续两次采样不变（且大于 44 字节头）。
  ///
  /// `completed` 之后 AO 还可能在写最后一块；`stop()` 之后 header 回填也有
  /// 延迟，直接读会读到 `data` 长度为 0 的残缺文件。
  Future<bool> _waitForWavFlushed(File file) async {
    final deadline = DateTime.now().add(wavFlushTimeout);
    var lastLength = -1;
    var stableCount = 0;
    while (DateTime.now().isBefore(deadline)) {
      final length = file.existsSync() ? file.lengthSync() : 0;
      if (length > 44 && length == lastLength) {
        stableCount++;
        if (stableCount >= 2) return true;
      } else {
        stableCount = 0;
      }
      lastLength = length;
      await Future<void>.delayed(const Duration(milliseconds: 50));
    }
    return lastLength > 44;
  }

  Future<void> _disposePlayer(mpv.Player? player) async {
    if (player == null) return;
    if (identical(_activePlayer, player)) _activePlayer = null;
    try {
      await player.dispose();
    } catch (error) {
      debugPrint('[AutoMix/Decoder] 释放解码 Player 失败: $error');
    }
  }
}
