import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:dart_automix/dart_automix.dart' as automix;
import 'package:flutter/foundation.dart';
import 'package:path/path.dart' as p;

import 'automix_decoder.dart';
import 'automix_service.dart';
import 'automix_worker.dart';

/// AutoMix 服务默认实现的工厂。
///
/// [kvGet] / [kvSet] 是 App 侧的持久化键值对（`AppDatabase.instance` 的
/// `kvGet` / `kvSet`），用于跨启动缓存分析结果。
AutomixService createAutomixService({
  required Future<String?> Function(String key) kvGet,
  required Future<void> Function(String key, String value) kvSet,
}) {
  return DefaultAutomixService(kvGet: kvGet, kvSet: kvSet);
}

/// AutoMix 的运行时门面：解码 → isolate 分析 → 规划 → [AutomixCue]，
/// 以及「A 尾 + B 头」EQ 过渡片段的渲染与磁盘缓存（[prepareSegment]）。
///
/// 分析缓存分三层：
///   1. 内存 `Map<路径, TrackAnalysis>`：命中直接返回；
///   2. kv（App 的 `AppDatabase`）：键 = `automix.a.<sha1(路径|大小|mtime|引擎版本)>`，
///      文件一变键就变，旧条目自然失效；
///   3. 单飞表：同一路径并发请求只解码 / 分析一次。
///
/// 片段缓存只有一层磁盘（系统临时目录），键 = sha1 指纹，命中直接返回；
/// 同一缓存键的并发请求也走单飞。所有失败路径都返回 null / 不抛异常，
/// 播放器侧照旧走固定 crossfade。
class DefaultAutomixService implements AutomixService {
  DefaultAutomixService({
    required this.kvGet,
    required this.kvSet,
    AutomixDecoder? decoder,
    AutomixWorker? worker,
    this.engine = const automix.AutomixEngine(),
    Directory? segmentDirectory,
  }) : _decoder = decoder ?? AutomixDecoder(),
       _worker = worker ?? AutomixWorker(),
       _segmentDirOverride = segmentDirectory;

  /// 与 `packages/dart_automix/lib/src/analysis/analyze.dart::engineVersion`
  /// 保持一致。引擎升级（分析结果可能变化）时必须同步改这里，缓存键会
  /// 自动变化，旧缓存自然失效。
  static const String engineVersionTag = '2.2.0-dart2';

  /// 分析缓存键前缀。
  static const String cacheKeyPrefix = 'automix.a.';

  /// 片段缓存目录名（系统临时目录下）。
  static const String segmentDirName = 'bilimusic_automix';

  /// 片段缓存子目录名。
  static const String segmentSubdirName = 'segments';

  /// 片段超过这个年龄会在首次 [prepareSegment] 时被清理。
  static const Duration segmentMaxAge = Duration(days: 7);

  /// 片段采样率（48 kHz / 立体声 / float32）。
  static const int segmentSampleRate = 48000;

  /// 片段声道数。
  static const int segmentChannels = 2;

  /// cue 的复合键分隔符：路径里不会出现 NUL。
  static const String _pairSeparator = '\u0000';

  final Future<String?> Function(String key) kvGet;
  final Future<void> Function(String key, String value) kvSet;
  final AutomixDecoder _decoder;
  final AutomixWorker _worker;
  final automix.AutomixEngine engine;

  final Map<String, automix.TrackAnalysis> _memory = {};
  final Map<String, Future<automix.TrackAnalysis?>> _inflight = {};
  final Map<String, String> _cacheKeys = {};
  final Map<String, AutomixCue> _cues = {};

  /// 每个路径的失效世代：`invalidate` 之后，在飞任务回来不能把旧结果写回。
  final Map<String, int> _epochs = {};

  /// 测试注入的片段缓存目录；null 时用
  /// `Directory.systemTemp/bilimusic_automix/segments`。
  final Directory? _segmentDirOverride;

  Directory? _segmentDirCache;

  /// 7 天清理每个服务实例只做一次（首次 [prepareSegment]）。
  bool _segmentCleanupDone = false;

  /// 同一缓存键的渲染单飞：并发 [prepareSegment] 只解码 / 渲染一次。
  final Map<String, Future<AutomixSegment?>> _segmentInflight = {};

  bool _disposed = false;

  @override
  void warmCurrent(String path) {
    if (_disposed || path.isEmpty) return;
    final norm = _normalize(path);
    if (norm.isEmpty || _isRemoteSource(norm)) {
      if (norm.isNotEmpty) {
        debugPrint('[AutoMix] 非本地文件源（流任务 loopback / URL），跳过分析');
      }
      return;
    }
    if (_memory.containsKey(norm) || _inflight.containsKey(norm)) return;
    unawaited(
      _ensureAnalysis(norm).catchError((Object error, StackTrace stack) {
        debugPrint('[AutoMix] warmCurrent 分析失败（忽略）: $error');
        return null;
      }),
    );
  }

  @override
  Future<AutomixCue?> prepareTransition({
    required String fromPath,
    required String toPath,
  }) async {
    if (_disposed || fromPath.isEmpty || toPath.isEmpty) return null;
    final from = _normalize(fromPath);
    final to = _normalize(toPath);
    if (_isRemoteSource(from) || _isRemoteSource(to)) {
      debugPrint('[AutoMix] 非本地文件源（流任务 loopback / URL），跳过过渡分析');
      return null;
    }
    try {
      final a = await _ensureAnalysis(from);
      if (a == null) {
        debugPrint('[AutoMix] A 分析失败，回落固定 crossfade: $from');
        return null;
      }
      if (_disposed) return null;
      final b = await _ensureAnalysis(to);
      if (b == null) {
        debugPrint('[AutoMix] B 分析失败，回落固定 crossfade: $to');
        return null;
      }
      if (_disposed) return null;

      final plan = engine.plan(
        a,
        b,
        params: automix.AutomixEngine.autoParams(),
      );
      if (!plan.isUsable) {
        debugPrint(
          '[AutoMix] 规划结果不可用（exit=${plan.aExitSeconds.toStringAsFixed(2)}s, '
          'entry=${plan.bEntrySeconds.toStringAsFixed(2)}s, '
          'overlap=${plan.overlapSeconds.toStringAsFixed(2)}s），'
          '回落固定 crossfade',
        );
        return null;
      }

      final cue = AutomixCue(
        exitSeconds: plan.aExitSeconds,
        entrySeconds: plan.bEntrySeconds,
        overlapSeconds: plan.playerOverlapSeconds,
        mode: plan.mode.json,
        bpmA: a.bpm,
        bpmB: b.bpm,
        stretchRatio: plan.stretchRatio,
        tempoCurve: plan.tempoCurve,
      );
      _cues[_pairKey(from, to)] = cue;
      debugPrint(
        '[AutoMix] 过渡规划完成: $cue '
        '(preset=${plan.preset}, bars=${plan.bars})',
      );
      return cue;
    } catch (error, stack) {
      debugPrint('[AutoMix] prepareTransition 失败（降级为 null）: $error\n$stack');
      return null;
    }
  }

  @override
  AutomixCue? cueFor(String fromPath, String toPath) {
    if (fromPath.isEmpty || toPath.isEmpty) return null;
    return _cues[_pairKey(_normalize(fromPath), _normalize(toPath))];
  }

  // ── 片段渲染 ─────────────────────────────────────────────────────────
  //
  // 流水线：缓存命中 → 返回；否则 decodeRange 取 A 尾 + B 头 → 交给
  // AutomixWorker 在 isolate 里 renderEqTransitionSegment + writeDecodedWav
  // 写 `.part` → 服务层 rename 成 `<sha1>.wav`。任何一步失败都返回 null。

  @override
  Future<AutomixSegment?> prepareSegment({
    required String fromPath,
    required String toPath,
    required AutomixCue cue,
  }) async {
    if (_disposed || fromPath.isEmpty || toPath.isEmpty) return null;
    final from = _normalize(fromPath);
    final to = _normalize(toPath);
    if (_isRemoteSource(from) || _isRemoteSource(to)) {
      debugPrint('[AutoMix] 非本地文件源（流任务 loopback / URL），跳过片段渲染');
      return null;
    }
    try {
      final invalid = _validateCue(cue);
      if (invalid != null) {
        debugPrint('[AutoMix] 片段参数非法（$invalid），跳过渲染: $cue');
        return null;
      }
      final key = await _segmentCacheKey(from, to, cue);
      if (key == null || _disposed) return null;

      final dir = _segmentsDir();
      if (!await _ensureSegmentDir(dir)) return null;
      await _cleanupOldSegmentsOnce(dir);
      if (_disposed) return null;

      final file = File(p.join(dir.path, '$key.wav'));
      final cached = _readSegmentCache(file, key, cue);
      if (cached != null) {
        debugPrint('[AutoMix] 片段缓存命中: ${cached.path}');
        return cached;
      }

      final pending = _segmentInflight[key];
      if (pending != null) return await pending;
      late final Future<AutomixSegment?> future;
      future = _renderSegmentOnce(from, to, cue, key, file).whenComplete(() {
        if (identical(_segmentInflight[key], future)) {
          _segmentInflight.remove(key);
        }
      });
      _segmentInflight[key] = future;
      return await future;
    } catch (error, stack) {
      debugPrint('[AutoMix] prepareSegment 失败（降级为 null）: $error\n$stack');
      return null;
    }
  }

  @override
  void releaseSegment(AutomixSegment segment) {
    if (segment.path.isEmpty) return;
    try {
      final dirPath = p.normalize(p.absolute(_segmentsDir().path));
      final filePath = p.normalize(p.absolute(segment.path));
      // 只删本服务缓存目录内的文件；Windows 路径大小写不敏感，两套比较都做。
      final inside =
          p.isWithin(dirPath, filePath) ||
          p.isWithin(dirPath.toLowerCase(), filePath.toLowerCase());
      if (!inside) {
        debugPrint('[AutoMix] releaseSegment 拒绝删除缓存目录外文件: ${segment.path}');
        return;
      }
      final file = File(filePath);
      if (!file.existsSync()) return;
      file.deleteSync();
      debugPrint('[AutoMix] 已释放片段: $filePath');
    } catch (error) {
      debugPrint('[AutoMix] releaseSegment 失败（忽略）: $error');
    }
  }

  /// 返回片段缓存目录（不做 IO；目录创建在 [prepareSegment] 里）。
  Directory _segmentsDir() {
    final cached = _segmentDirCache;
    if (cached != null) return cached;
    final dir =
        _segmentDirOverride ??
        Directory(
          p.join(Directory.systemTemp.path, segmentDirName, segmentSubdirName),
        );
    _segmentDirCache = dir;
    return dir;
  }

  Future<bool> _ensureSegmentDir(Directory dir) async {
    try {
      if (!await dir.exists()) await dir.create(recursive: true);
      return true;
    } catch (error) {
      debugPrint('[AutoMix] 创建片段缓存目录失败: ${dir.path} $error');
      return false;
    }
  }

  /// 首次调用时 best effort 清理 7 天前的片段。
  Future<void> _cleanupOldSegmentsOnce(Directory dir) async {
    if (_segmentCleanupDone) return;
    _segmentCleanupDone = true;
    final cutoff = DateTime.now().subtract(segmentMaxAge);
    try {
      await for (final entity in dir.list(followLinks: false)) {
        if (entity is! File) continue;
        try {
          final stat = await entity.stat();
          if (stat.modified.isBefore(cutoff)) {
            await entity.delete();
            debugPrint('[AutoMix] 清理过期片段: ${entity.path}');
          }
        } catch (error) {
          debugPrint('[AutoMix] 检查过期片段失败（忽略）: ${entity.path} $error');
        }
      }
    } catch (error) {
      debugPrint('[AutoMix] 清理片段目录失败（忽略）: $error');
    }
  }

  /// 片段缓存键，返回 sha1 十六进制；输入文件不可用时 null。
  Future<String?> _segmentCacheKey(
    String from,
    String to,
    AutomixCue cue,
  ) async {
    try {
      final a = await File(from).stat();
      final b = await File(to).stat();
      if (a.type == FileSystemEntityType.notFound ||
          a.size <= 0 ||
          b.type == FileSystemEntityType.notFound ||
          b.size <= 0) {
        debugPrint('[AutoMix] 片段输入文件不可用（不存在 / 为空）: $from / $to');
        return null;
      }
      final fingerprint = [
        from,
        '${a.size}',
        '${a.modified.millisecondsSinceEpoch}',
        to,
        '${b.size}',
        '${b.modified.millisecondsSinceEpoch}',
        cue.exitSeconds.toStringAsFixed(6),
        cue.entrySeconds.toStringAsFixed(6),
        cue.overlapSeconds.toStringAsFixed(6),
        cue.mode,
        cue.stretchRatio.toStringAsFixed(6),
        cue.tempoCurve?.cacheTag ?? '',
        '$segmentSampleRate',
        engineVersionTag,
        AutomixWorker.rendererVersionTag,
      ].join('|');
      return sha1.convert(utf8.encode(fingerprint)).toString();
    } catch (error) {
      debugPrint('[AutoMix] 计算片段缓存键失败: $error');
      return null;
    }
  }

  /// 读缓存：文件存在且长度自洽（44 字节头 + float32 × 2 声道）才算命中。
  ///
  /// 命中时不需要重读 PCM：`writeDecodedWav` 的布局固定为 44 字节 RIFF 头 +
  /// 交织 float32，帧数 = (文件长度 - 44) / 8。
  AutomixSegment? _readSegmentCache(File file, String key, AutomixCue cue) {
    try {
      if (!file.existsSync()) return null;
      final size = file.lengthSync();
      if (size <= 44) {
        file.deleteSync();
        return null;
      }
      final bytesPerFrame = 4 * segmentChannels;
      final frames = (size - 44) ~/ bytesPerFrame;
      final expected = cue.overlapMs * segmentSampleRate ~/ 1000;
      if (frames <= 0 ||
          expected <= 0 ||
          (frames - expected).abs() >
              expected * AutomixDecoder.rangeFrameTolerance) {
        debugPrint('[AutoMix] 片段缓存文件无效，删除后重渲染: ${file.path}');
        file.deleteSync();
        return null;
      }
      return AutomixSegment(
        path: file.path,
        overlapMs: cue.overlapMs,
        entryMs: cue.entryMs,
        continueMs: cue.entryMs + (cue.bContinueSeconds * 1000).round(),
        mode: cue.mode,
        frames: frames,
        sampleRate: segmentSampleRate,
        key: key,
      );
    } catch (error) {
      debugPrint('[AutoMix] 读取片段缓存失败（当作未命中）: $error');
      return null;
    }
  }

  /// 真正的一条片段生产：解码切片 → worker 渲染 → rename 落盘。
  ///
  /// 渲染先写到 `<sha1>.wav.part`，成功后 rename，避免半截 WAV 被下次当成
  /// 缓存命中；失败时 `.part` 在 finally 里删掉。
  Future<AutomixSegment?> _renderSegmentOnce(
    String from,
    String to,
    AutomixCue cue,
    String key,
    File file,
  ) async {
    final watch = Stopwatch()..start();
    // `.part` 带 pid：同机两个 App 实例渲染同一键时各自写自己的临时文件，
    // 不会互相覆盖到半截；rename 仍是同目录原子替换。
    final part = File('${file.path}.$pid.part');
    try {
      final overlap = cue.overlapSeconds;
      final stretchRatio =
          cue.mode == 'beatmatch_blend' &&
              cue.stretchRatio.isFinite &&
              cue.stretchRatio > 0
          ? cue.stretchRatio
          : 1.0;
      final tempoCurve = cue.usesTempoCurve ? cue.tempoCurve : null;
      // 共享 tempo curve：A/B 分别解码各自原生覆盖时长（a_source_s /
      // b_source_s），渲染器按逐拍时间映射把两者拉到同一条 output 时间线。
      // 无 curve 时：A 按匀速 stretchRatio 多解码，B 原速解码。
      final aDecodeSeconds =
          tempoCurve?.aSourceSeconds ?? overlap * stretchRatio;
      final bDecodeSeconds = tempoCurve?.bSourceSeconds ?? overlap;
      final aTail = await _decoder.decodeRange(
        from,
        startSeconds: cue.exitSeconds,
        durationSeconds: aDecodeSeconds,
        sampleRate: segmentSampleRate,
        channels: segmentChannels,
      );
      if (aTail == null) {
        debugPrint('[AutoMix] A 尾切片解码失败，回落固定 crossfade: $from');
        return null;
      }
      if (_disposed) return null;

      final bHead = await _decoder.decodeRange(
        to,
        startSeconds: cue.entrySeconds,
        durationSeconds: bDecodeSeconds,
        sampleRate: segmentSampleRate,
        channels: segmentChannels,
      );
      if (bHead == null) {
        debugPrint('[AutoMix] B 头切片解码失败，回落固定 crossfade: $to');
        return null;
      }
      if (_disposed) return null;

      final metadata = await _worker.renderSegment(
        aTail: aTail,
        bHead: bHead,
        mode: automix.AutomixMode.parse(cue.mode),
        outputPath: part.path,
        stretchRatio: stretchRatio,
        tempoCurve: tempoCurve,
      );
      if (metadata == null) {
        debugPrint('[AutoMix] 片段渲染失败，回落固定 crossfade: $from → $to');
        return null;
      }
      if (_disposed) return null;

      final expectedFrames = cue.overlapMs * segmentSampleRate ~/ 1000;
      if (metadata.frames <= 0 ||
          metadata.sampleRate != segmentSampleRate ||
          metadata.channelCount != segmentChannels ||
          expectedFrames <= 0 ||
          (metadata.frames - expectedFrames).abs() >
              expectedFrames * AutomixDecoder.rangeFrameTolerance) {
        debugPrint(
          '[AutoMix] 片段渲染结果不自洽（frames=${metadata.frames} / '
          '${metadata.sampleRate}Hz / ${metadata.channelCount}ch，'
          '期望 $expectedFrames 帧），回落固定 crossfade',
        );
        return null;
      }
      if (!part.existsSync() || part.lengthSync() <= 44) {
        debugPrint('[AutoMix] 片段 WAV 未写出有效数据: ${part.path}');
        return null;
      }

      // 同目录 rename 是原子替换；Windows 上目标已存在时先删。
      try {
        if (file.existsSync()) file.deleteSync();
        await part.rename(file.path);
      } catch (error) {
        debugPrint('[AutoMix] 片段落盘失败: $error');
        return null;
      }

      final segment = AutomixSegment(
        path: file.path,
        overlapMs: cue.overlapMs,
        entryMs: cue.entryMs,
        continueMs: cue.entryMs + (cue.bContinueSeconds * 1000).round(),
        mode: cue.mode,
        frames: metadata.frames,
        sampleRate: metadata.sampleRate,
        key: key,
      );
      debugPrint(
        '[AutoMix] 片段渲染完成 ${segment.overlapMs}ms / ${segment.frames} 帧 / '
        '${watch.elapsedMilliseconds}ms（worker ${metadata.elapsedMs}ms，'
        '峰值 ${metadata.peakDbfs.toStringAsFixed(2)}dBFS，mode=${segment.mode}）: '
        '${segment.path}',
      );
      return segment;
    } catch (error, stack) {
      debugPrint('[AutoMix] 片段渲染流水线失败（降级为 null）: $error\n$stack');
      return null;
    } finally {
      try {
        if (part.existsSync()) part.deleteSync();
      } catch (error) {
        debugPrint('[AutoMix] 删除片段临时文件失败: $error');
      }
    }
  }

  /// cue 的基本校验；返回 null 表示可用。
  String? _validateCue(AutomixCue cue) {
    if (!cue.exitSeconds.isFinite || cue.exitSeconds < 0) {
      return 'exitSeconds=${cue.exitSeconds}';
    }
    if (!cue.entrySeconds.isFinite || cue.entrySeconds < 0) {
      return 'entrySeconds=${cue.entrySeconds}';
    }
    if (!cue.overlapSeconds.isFinite || cue.overlapSeconds <= 0) {
      return 'overlapSeconds=${cue.overlapSeconds}';
    }
    // 片段的可用区间是 1.5–12 s；给 12 s 留一点浮点余量。
    if (cue.overlapSeconds > 12.0001) {
      return 'overlapSeconds=${cue.overlapSeconds} 超出 12s 上限';
    }
    if (cue.mode.isEmpty) return 'mode 为空';
    return null;
  }

  @override
  void invalidate(String path) {
    if (path.isEmpty) return;
    final norm = _normalize(path);
    _epochs[norm] = (_epochs[norm] ?? 0) + 1;
    _memory.remove(norm);
    _inflight.remove(norm);
    // 记下最后用过的缓存键，尽量把 kv 里的旧条目也置空。没有这个键
    // （比如文件从未分析成功）就只清内存。
    final cacheKey = _cacheKeys.remove(norm);
    if (cacheKey != null) {
      unawaited(_bestEffortKvSet(cacheKey, ''));
    }
    _cues.removeWhere((key, _) {
      final parts = key.split(_pairSeparator);
      return parts.length == 2 && (parts[0] == norm || parts[1] == norm);
    });
  }

  @override
  Future<void> dispose() async {
    if (_disposed) return;
    _disposed = true;
    _memory.clear();
    _inflight.clear();
    _cacheKeys.clear();
    _cues.clear();
    _segmentInflight.clear();
    _decoder.dispose();
    await _worker.dispose();
  }

  /// 确保一条路径的分析结果可用：内存 → kv → 解码 → isolate 分析。
  ///
  /// 同一路径并发调用共享同一个 Future（单飞），不会重复解码 / 分析。
  Future<automix.TrackAnalysis?> _ensureAnalysis(String norm) {
    if (_disposed || norm.isEmpty || _isRemoteSource(norm)) {
      return Future<automix.TrackAnalysis?>.value(null);
    }
    final cached = _memory[norm];
    if (cached != null) return Future.value(cached);
    final pending = _inflight[norm];
    if (pending != null) return pending;

    final epoch = _epochs[norm] ?? 0;
    late final Future<automix.TrackAnalysis?> future;
    future = _analyzeAndCache(norm, epoch).whenComplete(() {
      if (identical(_inflight[norm], future)) _inflight.remove(norm);
    });
    _inflight[norm] = future;
    return future;
  }

  Future<automix.TrackAnalysis?> _analyzeAndCache(
    String norm,
    int epoch,
  ) async {
    try {
      final cacheKey = await _cacheKeyFor(norm);
      if (cacheKey == null) {
        debugPrint('[AutoMix] 文件不可用（不存在 / 为空），跳过分析: $norm');
        return null;
      }
      _cacheKeys[norm] = cacheKey;

      final cached = await _readCached(cacheKey);
      if (cached != null) {
        if (!_isCurrent(norm, epoch)) return null;
        _memory[norm] = cached;
        debugPrint('[AutoMix] 分析缓存命中: $norm');
        return cached;
      }
      if (!_isCurrent(norm, epoch) || _disposed) return null;

      final decoded = await _decoder.decode(norm);
      if (decoded == null) {
        debugPrint('[AutoMix] 解码失败（降级为 null）: $norm');
        return null;
      }
      if (!_isCurrent(norm, epoch) || _disposed) return null;

      final analysis = await _worker.analyze(decoded, id: norm);
      if (analysis == null) {
        debugPrint('[AutoMix] 分析失败（降级为 null）: $norm');
        return null;
      }
      if (!_isCurrent(norm, epoch) || _disposed) return null;

      _memory[norm] = analysis;
      await _bestEffortKvSet(cacheKey, jsonEncode(analysis.toJson()));
      debugPrint(
        '[AutoMix] 分析完成: ${analysis.durationSeconds.toStringAsFixed(1)}s, '
        '${analysis.bpm.toStringAsFixed(1)}bpm, '
        '${analysis.key.isEmpty ? '未知调性' : analysis.key}',
      );
      return analysis;
    } catch (error, stack) {
      debugPrint('[AutoMix] 分析流水线失败（降级为 null）: $error\n$stack');
      return null;
    }
  }

  /// 缓存键：路径 + 文件大小 + 修改时间 + 引擎版本。
  ///
  /// 文件内容一变（大小或 mtime 变化），键就变，旧缓存不会再被命中。
  Future<String?> _cacheKeyFor(String norm) async {
    try {
      final stat = await File(norm).stat();
      if (stat.type == FileSystemEntityType.notFound || stat.size <= 0) {
        return null;
      }
      final fingerprint =
          '$norm|${stat.size}|${stat.modified.millisecondsSinceEpoch}|'
          '$engineVersionTag';
      final digest = sha1.convert(utf8.encode(fingerprint));
      return '$cacheKeyPrefix$digest';
    } catch (error) {
      debugPrint('[AutoMix] 读取文件 stat 失败: $error');
      return null;
    }
  }

  Future<automix.TrackAnalysis?> _readCached(String cacheKey) async {
    try {
      final text = await kvGet(cacheKey);
      if (text == null || text.isEmpty) return null;
      final decoded = jsonDecode(text);
      if (decoded is! Map) return null;
      final analysis = automix.TrackAnalysis.fromJson(
        decoded.cast<String, dynamic>(),
      );
      final tag = analysis.engineVersionTag;
      if (tag.isNotEmpty && tag != engineVersionTag) {
        debugPrint('[AutoMix] 缓存引擎版本不符（$tag != $engineVersionTag），忽略');
        return null;
      }
      return analysis;
    } catch (error) {
      debugPrint('[AutoMix] 读取分析缓存失败（当作未命中）: $error');
      return null;
    }
  }

  Future<void> _bestEffortKvSet(String key, String value) async {
    try {
      await kvSet(key, value);
    } catch (error) {
      debugPrint('[AutoMix] 写分析缓存失败（忽略）: $error');
    }
  }

  bool _isCurrent(String norm, int epoch) =>
      !_disposed && (_epochs[norm] ?? 0) == epoch;

  /// 是否为流任务 / 网络地址而不是本地文件路径。
  ///
  /// AutoMix 的分析 / 片段渲染按本地文件 stat 与生命周期工作，不能把这类地址当文件处理。
  static bool _isRemoteSource(String path) => path.contains('://');

  /// 统一路径形态：绝对路径 + 规范化分隔符，保证 warmCurrent 与
  /// prepareTransition 用同一把键。`content://` 之类非文件路径原样保留。
  String _normalize(String path) {
    final trimmed = path.trim();
    if (trimmed.isEmpty) return trimmed;
    if (trimmed.contains('://')) return trimmed;
    try {
      return p.normalize(p.absolute(trimmed));
    } catch (_) {
      return trimmed;
    }
  }

  String _pairKey(String from, String to) => '$from$_pairSeparator$to';
}
