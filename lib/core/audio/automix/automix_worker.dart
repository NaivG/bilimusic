import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:isolate';

import 'package:dart_automix/dart_automix.dart' as automix;
import 'package:flutter/foundation.dart';

/// AutoMix 的常驻分析 / 渲染 isolate。
///
/// 分析一首 4 分钟歌在桌面要 5–15 秒、移动端更慢；EQ 过渡片段渲染（48 kHz
/// 立体声、最长 12 秒）也要几百毫秒到数秒，都会卡住 UI isolate，所以：
///   * worker **常驻**，一次只接一单（内部 Future 链串行化）；
///   * PCM 用 [TransferableTypedData] 零拷贝交给 isolate：分析回传
///     `TrackAnalysis.toJson()`，渲染只回传元数据 JSON（WAV 由 isolate 直接
///     写盘）；
///   * 分析请求 180 秒超时、渲染请求 120 秒超时；超时视为 isolate 卡死：
///     清掉 worker，本次返回 null，下一次请求重新拉起；
///   * 空闲 [idleTimeout]（默认 120 秒）没有请求就退出，内存随堆回收；
///   * isolate 崩溃（onError / onExit）会让在飞请求失败（调用方拿到 null），
///     下一次请求自动重启。
///
/// 生命周期与 `lib/features/taste/services/taste_worker.dart` 保持一致。
class AutomixWorker {
  AutomixWorker({
    this.idleTimeout = defaultIdleTimeout,
    this.requestTimeout = defaultRequestTimeout,
    this.renderTimeout = defaultRenderTimeout,
    this.wantChroma = true,
  });

  /// 空闲退出时间。
  static const Duration defaultIdleTimeout = Duration(seconds: 120);

  /// 单次分析请求上限（含 isolate 拉起后到返回）。
  static const Duration defaultRequestTimeout = Duration(seconds: 180);

  /// 单次片段渲染请求上限。
  static const Duration defaultRenderTimeout = Duration(seconds: 120);

  /// 渲染器版本号：EQ 渲染实现（DSP / limiter / 参数）一变，PCM 结果就会变，
  /// 此处必须同步 bump，片段缓存键（`rendererVersionTag`）随之失效，旧 WAV
  /// 自然不会再被命中。
  static const String rendererVersionTag = 'eq-segment-1.2.0';

  final Duration idleTimeout;

  final Duration requestTimeout;

  /// 片段渲染超时。
  final Duration renderTimeout;

  /// 是否计算色度（调性）。关掉能把分析时间砍半，但 planner 的调性规则失效；
  /// App 里保持开启。
  final bool wantChroma;

  _AutomixWorkerHandle? _handle;
  Future<_AutomixWorkerHandle>? _starting;
  Timer? _idleTimer;
  int _inFlight = 0;
  int _spawnCount = 0;
  bool _disposed = false;

  /// 请求串行链：worker 一次只处理一单。
  Future<void> _serial = Future<void>.value();

  /// worker 当前是否在线（诊断用）。
  bool get isActive => _handle != null;

  /// 累计拉起次数（测试 / 诊断用）。
  @visibleForTesting
  int get spawnCount => _spawnCount;

  /// 分析一首已解码的音频，返回 null 表示失败 / 超时。
  ///
  /// [audio] 应该是解码器给出的 22.05 kHz PCM；推荐立体声（用于前景/人声
  /// 估计），单声道同样支持，只是没有立体声前景特征。
  Future<automix.TrackAnalysis?> analyze(
    automix.DecodedAudio audio, {
    String id = '',
  }) {
    if (_disposed) return Future<automix.TrackAnalysis?>.value(null);
    final future = _serial.then((_) => _analyzeOnce(audio, id)).catchError((
      Object error,
      StackTrace stack,
    ) {
      debugPrint('[AutoMix/Worker] 分析单意外失败（已降级为 null）: $error');
      return null;
    });
    _serial = future.then<void>((_) {}, onError: (Object _, StackTrace _) {});
    return future;
  }

  /// 渲染一段 EQ 过渡片段。
  ///
  /// [aTail] / [bHead] 必须是同采样率、同声道数（1 / 2）的 PCM（解码器
  /// `decodeRange` 的输出）。PCM 零拷贝进 isolate，[outputPath] 的 WAV 由
  /// isolate 直接写入；这里只拿到元数据（帧数 / 采样率 / 峰值 / limiter）。
  ///
  /// 入参非法、渲染失败、写盘失败、超时……一律返回 null，不抛异常；
  /// 与分析请求共用同一条「一次一单」串行链。
  Future<AutomixRenderMetadata?> renderSegment({
    required automix.DecodedAudio aTail,
    required automix.DecodedAudio bHead,
    required automix.AutomixMode mode,
    required String outputPath,
    double stretchRatio = 1.0,
    automix.TempoCurve? tempoCurve,
  }) {
    if (_disposed) {
      debugPrint('[AutoMix/Worker] 已释放，忽略渲染请求: $outputPath');
      return Future<AutomixRenderMetadata?>.value(null);
    }
    final future = _serial
        .then(
          (_) => _renderOnce(
            aTail,
            bHead,
            mode,
            outputPath,
            stretchRatio,
            tempoCurve,
          ),
        )
        .catchError((Object error, StackTrace stack) {
          debugPrint('[AutoMix/Worker] 渲染单意外失败（已降级为 null）: $error');
          return null;
        });
    _serial = future.then<void>((_) {}, onError: (Object _, StackTrace _) {});
    return future;
  }

  /// 释放 isolate 并取消空闲计时。可以重复调用。
  Future<void> dispose() async {
    if (_disposed) return;
    _disposed = true;
    _idleTimer?.cancel();
    _idleTimer = null;
    final handle = _handle;
    _handle = null;
    handle?.close();
  }

  Future<automix.TrackAnalysis?> _analyzeOnce(
    automix.DecodedAudio audio,
    String id,
  ) async {
    if (_disposed) return null;
    if (audio.frames <= 0 || audio.sampleRate <= 0) {
      debugPrint('[AutoMix/Worker] 空音频，跳过分析: $id');
      return null;
    }

    _idleTimer?.cancel();
    _idleTimer = null;
    _inFlight++;
    try {
      final handle = await _ensureHandle();
      final pcmChannels = <TransferableTypedData>[
        for (final ch in audio.channels) TransferableTypedData.fromList([ch]),
      ];
      final json = await handle.send(
        (jobId) => _AutomixAnalysisJob(
          id: jobId,
          pcmChannels: pcmChannels,
          sampleRate: audio.sampleRate,
          trackId: id,
        ),
        timeout: requestTimeout,
      );
      if (json.isEmpty) {
        debugPrint('[AutoMix/Worker] worker 返回空结果: $id');
        return null;
      }
      final decoded = jsonDecode(json);
      if (decoded is! Map) {
        debugPrint('[AutoMix/Worker] worker 返回了非对象 JSON: $id');
        return null;
      }
      return automix.TrackAnalysis.fromJson(decoded.cast<String, dynamic>());
    } catch (error, stack) {
      debugPrint('[AutoMix/Worker] 分析失败（降级为 null）: $error\n$stack');
      return null;
    } finally {
      _inFlight--;
      _armIdleTimer();
    }
  }

  Future<AutomixRenderMetadata?> _renderOnce(
    automix.DecodedAudio aTail,
    automix.DecodedAudio bHead,
    automix.AutomixMode mode,
    String outputPath,
    double stretchRatio,
    automix.TempoCurve? tempoCurve,
  ) async {
    if (_disposed) return null;
    final invalid = _validateRenderInputs(aTail, bHead, outputPath);
    if (invalid != null) {
      debugPrint('[AutoMix/Worker] 渲染入参非法（$invalid），跳过: $outputPath');
      return null;
    }

    _idleTimer?.cancel();
    _idleTimer = null;
    _inFlight++;
    final startedAt = DateTime.now();
    try {
      final handle = await _ensureHandle();
      final aTailPcm = <TransferableTypedData>[
        for (final ch in aTail.channels) TransferableTypedData.fromList([ch]),
      ];
      final bHeadPcm = <TransferableTypedData>[
        for (final ch in bHead.channels) TransferableTypedData.fromList([ch]),
      ];
      final json = await handle.send(
        (jobId) => _AutomixRenderJob(
          id: jobId,
          aTailPcm: aTailPcm,
          bHeadPcm: bHeadPcm,
          sampleRate: aTail.sampleRate,
          channels: aTail.channelCount,
          modeJson: mode.json,
          outputPath: outputPath,
          stretchRatio: stretchRatio,
          tempoCurve: tempoCurve?.toJson(),
        ),
        timeout: renderTimeout,
      );
      final decoded = jsonDecode(json);
      if (decoded is! Map) {
        debugPrint('[AutoMix/Worker] 渲染返回了非对象 JSON: $outputPath');
        return null;
      }
      final report = decoded.cast<String, dynamic>();
      final metadata = AutomixRenderMetadata(
        outputPath: outputPath,
        report: report,
        elapsedMs: DateTime.now().difference(startedAt).inMilliseconds,
      );
      if (metadata.frames <= 0) {
        debugPrint('[AutoMix/Worker] 渲染结果为 0 帧: $outputPath');
        return null;
      }
      debugPrint(
        '[AutoMix/Worker] 片段渲染完成 ${metadata.durationSeconds.toStringAsFixed(2)}s / '
        '${metadata.frames} 帧 / 峰值 ${metadata.peakDbfs.toStringAsFixed(2)}dBFS / '
        '${metadata.elapsedMs}ms: $outputPath',
      );
      return metadata;
    } catch (error, stack) {
      debugPrint('[AutoMix/Worker] 渲染失败（降级为 null）: $error\n$stack');
      return null;
    } finally {
      _inFlight--;
      _armIdleTimer();
    }
  }

  /// 渲染入参的快速校验；返回 null 表示合法。
  ///
  /// 这里先拦一轮，避免把必然抛 `ArgumentError` 的输入送进 isolate；
  /// 真正的结构校验仍在 `renderEqTransitionSegment` 内部。
  String? _validateRenderInputs(
    automix.DecodedAudio aTail,
    automix.DecodedAudio bHead,
    String outputPath,
  ) {
    if (outputPath.trim().isEmpty) return '输出路径为空';
    if (aTail.frames <= 0 || bHead.frames <= 0) {
      return '输入为空（frames=${aTail.frames}/${bHead.frames}）';
    }
    if (aTail.sampleRate != bHead.sampleRate) {
      return '采样率不一致（${aTail.sampleRate} vs ${bHead.sampleRate}）';
    }
    if (aTail.sampleRate <= 0) return '采样率非法（${aTail.sampleRate}）';
    if (aTail.channelCount != bHead.channelCount) {
      return '声道数不一致（${aTail.channelCount} vs ${bHead.channelCount}）';
    }
    if (aTail.channelCount != 1 && aTail.channelCount != 2) {
      return '声道数只能是 1 / 2（实际 ${aTail.channelCount}）';
    }
    for (final audio in [aTail, bHead]) {
      for (final ch in audio.channels) {
        if (ch.length != audio.frames) return '同一片段的各声道长度不一致';
      }
    }
    return null;
  }

  Future<_AutomixWorkerHandle> _ensureHandle() {
    final handle = _handle;
    if (handle != null) return Future.value(handle);
    return _starting ??= _start();
  }

  Future<_AutomixWorkerHandle> _start() async {
    try {
      final handle = _AutomixWorkerHandle(
        _onHandleClosed,
        requestTimeout: requestTimeout,
      );
      try {
        await handle.start(wantChroma: wantChroma);
      } catch (_) {
        handle.close();
        rethrow;
      }
      if (_disposed) {
        // 拉起期间被释放：不能把 worker 留在后台。
        handle.close();
        throw StateError('AutomixWorker 已释放');
      }
      _handle = handle;
      _spawnCount++;
      return handle;
    } finally {
      _starting = null;
    }
  }

  void _onHandleClosed(_AutomixWorkerHandle handle) {
    if (identical(_handle, handle)) _handle = null;
  }

  void _armIdleTimer() {
    _idleTimer?.cancel();
    _idleTimer = null;
    if (_disposed || _inFlight > 0 || _handle == null) return;
    _idleTimer = Timer(idleTimeout, _retireIdleWorker);
  }

  void _retireIdleWorker() {
    _idleTimer = null;
    if (_inFlight > 0) return;
    final handle = _handle;
    _handle = null;
    debugPrint('[AutoMix/Worker] 空闲 ${idleTimeout.inSeconds}s，退出分析 isolate');
    handle?.close();
  }
}

/// 一次片段渲染的返回元数据。
///
/// PCM 已经由 worker isolate 用 `writeDecodedWav` 直接写进 [outputPath]，
/// 主 isolate 只拿到 [report]（`renderEqTransitionSegment` 的 report）与耗时。
class AutomixRenderMetadata {
  const AutomixRenderMetadata({
    required this.outputPath,
    required this.report,
    this.elapsedMs = 0,
  });

  /// worker 写出的 WAV 路径（服务层传进来的 `.part` 临时路径）。
  final String outputPath;

  /// 渲染器 report（mode / sample_rate / channels / frames / peak / limiter…）。
  final Map<String, dynamic> report;

  /// worker 内从开始渲染到写盘完成的耗时。
  final int elapsedMs;

  /// 片段帧数（每声道）。
  int get frames => _int(report['frames']);

  /// 采样率。
  int get sampleRate => _int(report['sample_rate']);

  /// 声道数。
  int get channelCount => _int(report['channels']);

  /// 时长（秒）。
  double get durationSeconds => _double(report['duration_s']);

  /// 样本峰（dBFS，未限幅前）。
  double get peakDbfs => _double(report['peak_dbfs']);

  /// limiter 输出真峰（dBTP）；fast path 也有值。
  double get truePeakDbtp => _double(report['true_peak_dbtp']);

  /// 实际写盘字节数（worker 回传，用于校验落盘完整性）。
  int get writtenBytes => _int(report['written_bytes']);

  static int _int(Object? value) {
    if (value is num) return value.toInt();
    return int.tryParse('${value ?? ''}') ?? 0;
  }

  static double _double(Object? value) {
    if (value is num) return value.toDouble();
    return double.tryParse('${value ?? ''}') ?? 0;
  }
}

/// 主 isolate 侧的 worker 句柄：握手、请求编号分发、错误/退出兜底。
class _AutomixWorkerHandle {
  _AutomixWorkerHandle(this._onClosed, {required this.requestTimeout}) {
    _ready.listen(_handleMessage);
    _errors.listen(_handleError);
    _exits.listen(_handleExit);
  }

  final void Function(_AutomixWorkerHandle) _onClosed;
  final Duration requestTimeout;

  /// 拉起 isolate + 等握手完成的兜底时间。
  static const Duration _handshakeTimeout = Duration(seconds: 30);

  final ReceivePort _ready = ReceivePort();
  final ReceivePort _errors = ReceivePort();
  final ReceivePort _exits = ReceivePort();
  final Completer<SendPort> _handshake = Completer<SendPort>();
  final Map<int, Completer<String>> _pending = {};

  Isolate? _isolate;
  SendPort? _sendPort;
  int _nextId = 1;
  bool _closed = false;

  Future<void> start({required bool wantChroma}) async {
    try {
      _isolate = await Isolate.spawn(
        _automixWorkerMain,
        _AutomixWorkerBootstrap(
          parent: _ready.sendPort,
          wantChroma: wantChroma,
        ),
        debugName: 'automix-analysis-worker',
        onError: _errors.sendPort,
        onExit: _exits.sendPort,
        errorsAreFatal: true,
      );
    } catch (_) {
      _shutdown();
      rethrow;
    }

    try {
      _sendPort = await _handshake.future.timeout(_handshakeTimeout);
    } catch (_) {
      _shutdown();
      rethrow;
    }
  }

  /// 发一条请求并等 JSON 结果；[build] 负责用分配到的 id 组装消息。
  Future<String> send(
    Object Function(int jobId) build, {
    required Duration timeout,
  }) {
    final sendPort = _sendPort;
    if (sendPort == null || _closed) {
      return Future<String>.error(StateError('automix worker 未就绪'));
    }
    final id = _nextId++;
    final completer = Completer<String>();
    _pending[id] = completer;
    sendPort.send(build(id));
    // worker 若在退出事件送达前死掉，SendPort 会静默丢消息；没有超时
    // 调用方会永远等在 future 上。
    return completer.future.timeout(
      timeout,
      onTimeout: () {
        _pending.remove(id);
        final error = TimeoutException('automix worker 请求超时', timeout);
        _failPending(error);
        _shutdown();
        throw error;
      },
    );
  }

  void close() {
    if (_closed) return;
    _failPending(StateError('automix worker 已关闭'));
    _shutdown();
  }

  void _handleMessage(Object? message) {
    if (message is SendPort) {
      if (!_handshake.isCompleted) _handshake.complete(message);
      return;
    }
    if (message is! _AutomixWorkerResponse) return;
    final completer = _pending.remove(message.id);
    if (completer == null || completer.isCompleted) return;
    if (message.error != null) {
      completer.completeError(
        StateError('automix worker: ${message.error}'),
        StackTrace.fromString(message.stack ?? ''),
      );
    } else if (message.json != null) {
      completer.complete(message.json!);
    } else {
      completer.completeError(StateError('automix worker 返回空结果'));
    }
  }

  void _handleError(Object? message) {
    final detail = message is List && message.isNotEmpty
        ? message.first
        : message;
    final error = StateError('automix worker 崩溃: $detail');
    if (!_handshake.isCompleted) _handshake.completeError(error);
    _failPending(error);
    _shutdown();
  }

  void _handleExit(Object? _) {
    final error = StateError('automix worker 已退出');
    if (!_handshake.isCompleted) _handshake.completeError(error);
    _failPending(error);
    _shutdown();
  }

  void _shutdown() {
    if (_closed) return;
    _closed = true;
    _isolate?.kill(priority: Isolate.immediate);
    _closePorts();
    _onClosed(this);
  }

  void _failPending(Object error) {
    if (_pending.isEmpty) return;
    final pending = _pending.values.toList(growable: false);
    _pending.clear();
    for (final completer in pending) {
      if (!completer.isCompleted) completer.completeError(error);
    }
  }

  void _closePorts() {
    _ready.close();
    _errors.close();
    _exits.close();
  }
}

/// worker isolate 入口；只通过端口收发消息，不接触 UI / 平台通道。
void _automixWorkerMain(_AutomixWorkerBootstrap bootstrap) {
  final port = ReceivePort();
  bootstrap.parent.send(port.sendPort);

  final engine = automix.AutomixEngine(wantChroma: bootstrap.wantChroma);
  port.listen((message) {
    if (message is _AutomixAnalysisJob) {
      _handleAnalysisJob(bootstrap, engine, message);
    } else if (message is _AutomixRenderJob) {
      _handleRenderJob(bootstrap, message);
    }
  });
}

void _handleAnalysisJob(
  _AutomixWorkerBootstrap bootstrap,
  automix.AutomixEngine engine,
  _AutomixAnalysisJob job,
) {
  try {
    // TransferableTypedData 只能在接收端 materialize 一次。
    final channels = <Float32List>[
      for (final item in job.pcmChannels) item.materialize().asFloat32List(),
    ];
    final audio = automix.DecodedAudio(job.sampleRate, channels);
    final analysis = engine.analyze(audio, id: job.trackId);
    bootstrap.parent.send(
      _AutomixWorkerResponse(id: job.id, json: jsonEncode(analysis.toJson())),
    );
  } catch (error, stack) {
    bootstrap.parent.send(
      _AutomixWorkerResponse(id: job.id, error: '$error', stack: '$stack'),
    );
  }
}

void _handleRenderJob(
  _AutomixWorkerBootstrap bootstrap,
  _AutomixRenderJob job,
) {
  try {
    final aTail = _materializePlanar(
      job.aTailPcm,
      job.sampleRate,
      job.channels,
    );
    final bHead = _materializePlanar(
      job.bHeadPcm,
      job.sampleRate,
      job.channels,
    );
    final result = automix.renderEqTransitionSegment(
      aTail: aTail,
      bHead: bHead,
      mode: automix.AutomixMode.parse(job.modeJson),
      aStretchRatio: job.stretchRatio,
      tempoCurve: job.tempoCurve == null
          ? null
          : automix.TempoCurve.fromJson(job.tempoCurve!),
    );
    // WAV 由 isolate 直接写盘，主 isolate 只收元数据。
    automix.writeDecodedWav(job.outputPath, result.audio);
    final output = File(job.outputPath);
    final length = output.existsSync() ? output.lengthSync() : 0;
    if (length <= 44) {
      throw StateError('渲染输出 WAV 无效（$length 字节）: ${job.outputPath}');
    }
    bootstrap.parent.send(
      _AutomixWorkerResponse(
        id: job.id,
        json: jsonEncode(<String, dynamic>{
          ...result.report,
          'output_path': job.outputPath,
          'written_bytes': length,
        }),
      ),
    );
  } catch (error, stack) {
    // 失败时清掉可能写了一半的 WAV，避免服务层把残文件当缓存命中。
    try {
      final output = File(job.outputPath);
      if (output.existsSync()) output.deleteSync();
    } catch (_) {
      // 清理是 best effort。
    }
    bootstrap.parent.send(
      _AutomixWorkerResponse(id: job.id, error: '$error', stack: '$stack'),
    );
  }
}

/// 把每声道一个 TransferableTypedData 还原成 planar PCM。
automix.DecodedAudio _materializePlanar(
  List<TransferableTypedData> pcm,
  int sampleRate,
  int expectedChannels,
) {
  if (pcm.length != expectedChannels) {
    throw StateError('携带 ${pcm.length} 个声道，声明 $expectedChannels 个');
  }
  final channels = <Float32List>[
    for (final item in pcm) item.materialize().asFloat32List(),
  ];
  return automix.DecodedAudio(sampleRate, channels);
}

/// 一次分析请求：只放可跨 isolate 传递的值。
class _AutomixAnalysisJob {
  const _AutomixAnalysisJob({
    required this.id,
    required this.pcmChannels,
    required this.sampleRate,
    required this.trackId,
  });

  final int id;
  final List<TransferableTypedData> pcmChannels;
  final int sampleRate;
  final String trackId;
}

/// 一次片段渲染请求：每声道一个 TransferableTypedData + 输出路径。
class _AutomixRenderJob {
  const _AutomixRenderJob({
    required this.id,
    required this.aTailPcm,
    required this.bHeadPcm,
    required this.sampleRate,
    required this.channels,
    required this.modeJson,
    required this.outputPath,
    required this.stretchRatio,
    this.tempoCurve,
  });

  final int id;
  final List<TransferableTypedData> aTailPcm;
  final List<TransferableTypedData> bHeadPcm;
  final int sampleRate;
  final int channels;
  final String modeJson;
  final String outputPath;
  final double stretchRatio;
  final Map<String, dynamic>? tempoCurve;
}

class _AutomixWorkerResponse {
  const _AutomixWorkerResponse({
    required this.id,
    this.json,
    this.error,
    this.stack,
  });

  final int id;
  final String? json;
  final String? error;
  final String? stack;
}

class _AutomixWorkerBootstrap {
  const _AutomixWorkerBootstrap({
    required this.parent,
    required this.wantChroma,
  });

  final SendPort parent;
  final bool wantChroma;
}
