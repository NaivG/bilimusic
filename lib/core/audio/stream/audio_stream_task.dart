/// 音频分段缓冲的核心任务。
///
/// 一个 task 对应「一首歌 + 一个音质」的分片目录，维护：
///   * [Coverage]：哪些块已经完整落盘；
///   * `contentPtr`：缓存写入游标（调度提示，不是正确性来源）；
///   * demand：播放器最近正在等的块，优先于空闲补洞；
///   * 在途 HTTP Range 请求：seek 时取消，403 时刷新 URL 后重试。
///
/// task 不解析音频、不碰播放器状态。`LocalAudioServer` 只需要把它当成
/// [AudioStreamSource] 按范围读字节。
library;

// 私有字段无法用 `this._field` 从库外初始化；保留具名参数，抑制这条提示。
// ignore_for_file: prefer_initializing_formals

import 'dart:async';
import 'dart:math';
import 'dart:typed_data';

import 'chunk_store.dart';
import 'coverage.dart';
import 'local_audio_server.dart';
import 'range_fetcher.dart';

/// task 生命周期。
enum AudioStreamTaskState {
  /// 还没 [AudioStreamTask.start]。
  idle,

  /// pump 正在按需拉取 / 补洞。
  running,

  /// 被 [AudioStreamTask.cancel] 主动停下；磁盘上的已完成块保留。
  paused,

  /// 所有块都已完成。
  complete,

  /// 不可恢复地失败；已完成块保留，等待上层回退或下次恢复。
  failed,
}

/// 切歌 / 释放时取消等待方抛出的异常。
final class AudioStreamCancelledException implements Exception {
  const AudioStreamCancelledException();

  @override
  String toString() => 'AudioStreamCancelledException';
}

/// task 进入 [AudioStreamTaskState.failed] 时给调用方的错误。
final class AudioStreamFailedException implements Exception {
  const AudioStreamFailedException(this.message, [this.cause]);

  final String message;
  final Object? cause;

  @override
  String toString() =>
      'AudioStreamFailedException: $message${cause == null ? '' : ' ($cause)'}';
}

/// 给离线下载 / 设置页 / 调试用的只读快照。
final class AudioStreamTaskSnapshot {
  const AudioStreamTaskSnapshot({
    required this.key,
    required this.state,
    required this.totalBytes,
    required this.chunkSize,
    required this.chunkCount,
    required this.cachedChunks,
    required this.cachedBytes,
    required this.contentChunk,
    required this.totalRevision,
    this.lastError,
  });

  final String key;
  final AudioStreamTaskState state;

  /// 总字节数；`0` 表示还不知道。
  final int totalBytes;

  final int chunkSize;
  final int chunkCount;
  final int cachedChunks;
  final int cachedBytes;

  /// 当前缓存写入游标（块编号）。
  final int contentChunk;

  /// 总长度对账次数。> 1 表示服务端给过不同的 total。
  final int totalRevision;

  final Object? lastError;

  bool get totalReady => totalBytes > 0;

  bool get isComplete => state == AudioStreamTaskState.complete;

  /// 进度 0~1；长度未知时为 0。
  double get progress =>
      totalBytes > 0 ? (cachedBytes / totalBytes).clamp(0.0, 1.0) : 0.0;
}

/// 分段拉取一首音频。
final class AudioStreamTask implements AudioStreamSource {
  AudioStreamTask({
    required this.key,
    required ChunkStore store,
    required Future<String> Function() urlProvider,
    Map<String, String> headers = const <String, String>{},
    int? totalBytes,
    this.chunkSize = defaultChunkSize,
    this.maxRunChunks = 16,
    this.maxCacheBytes,
    this.maxRetries = 3,
    this.maxUrlRefreshes = 3,
    this.retryDelay = const Duration(milliseconds: 200),
    this.requestTimeout = const Duration(seconds: 20),
    this.idleTimeout = const Duration(seconds: 20),
    this.readAheadChunks = 16,
    RangeFetcher? fetcher,
    this.log,
  }) : assert(chunkSize > 0),
       assert(maxRunChunks > 0),
       assert(maxCacheBytes == null || maxCacheBytes > 0),
       assert(maxRetries >= 0),
       assert(maxUrlRefreshes >= 0),
       assert(readAheadChunks > 0),
       _store = store,
       _urlProvider = urlProvider,
       _headers = Map<String, String>.unmodifiable(headers),
       _knownTotal = _checkedTotal(totalBytes),
       _fetcher = fetcher ?? HttpRangeFetcher(),
       _ownsFetcher = fetcher == null {
    // totalBytes 的等待方可能已经随连接断开而消失；预先挂一个错误处理器，
    // 避免取消时 completeError 被当成未处理的异步异常。
    unawaited(_totalCompleter.future.catchError((Object _) => -1));
  }

  /// 默认块大小：512 KiB。最后一块按 total 截断。
  static const int defaultChunkSize = 512 * 1024;

  /// 目录名/缓存 key（调用方保证清洗过文件名）。
  final String key;

  final int chunkSize;

  /// 一次连续请求最多覆盖多少块（默认 16 块 = 8 MiB）。
  final int maxRunChunks;

  /// 空闲 fill 最多缓存多少字节；`null` 表示不限。
  ///
  /// 只限制 fill scan，不限制播放器 demand：单曲超过预算时，seek 到更远的
  /// 位置仍然会立刻拉当前窗口，只是空闲时不再继续往后补。
  final int? maxCacheBytes;

  /// 单个 run 连续无进展的重试上限。
  final int maxRetries;

  /// 单个 run 最多刷新多少次 URL（403/410）。
  final int maxUrlRefreshes;

  /// 重试退避基数；测试可传 [Duration.zero]。
  final Duration retryDelay;

  /// 等响应头/URL 的上限。
  final Duration requestTimeout;

  /// body 两次数据之间的空闲上限；超时按网络错误重试。
  final Duration? idleTimeout;

  /// [readRange] 每次注册的预读窗口（块）。
  final int readAheadChunks;

  /// 诊断日志；不会打印 URL 中的签名参数。
  final void Function(String message)? log;

  final ChunkStore _store;
  final Future<String> Function() _urlProvider;
  final Map<String, String> _headers;
  final RangeFetcher _fetcher;
  final bool _ownsFetcher;

  final Completer<int> _totalCompleter = Completer<int>();
  final Completer<void> _completion = Completer<void>();

  AudioStreamTaskState _state = AudioStreamTaskState.idle;
  int? _knownTotal;
  Coverage? _coverage;
  int _totalRevision = 0;
  int _contentPtr = 0;
  Object? _lastError;

  Future<void>? _started;
  Future<void>? _cancelFuture;
  bool _cancelled = false;
  bool _disposed = false;

  /// 离线下载 / 转正要求整首完成：临时解除单曲 fill 预算。
  bool _fullDownload = false;

  /// 当前打开着的 `readRange` 数量。转正 / 删除分片前要等它们退出。
  int _activeReaders = 0;
  Completer<void>? _readersDrained;

  final StreamController<AudioStreamTaskSnapshot> _snapshotController =
      StreamController<AudioStreamTaskSnapshot>.broadcast();

  List<StoredChunk> _stored = const <StoredChunk>[];

  /// 还不知道 total 时已经提交的块：index -> 实际长度。
  final Map<int, int> _preTotalChunks = <int, int>{};

  _Demand? _demand;
  _ActiveFetch? _active;
  final Map<int, Set<Completer<void>>> _waiters = <int, Set<Completer<void>>>{};

  bool _pumpRunning = false;
  bool _pumpAgain = false;
  Completer<void>? _pumpDone;

  String? _url;

  /// 总长度就绪时完成；从未就绪就失败/取消时以错误完成。
  @override
  Future<int> get totalBytes {
    final known = _knownTotal;
    if (known != null) return Future<int>.value(known);
    return _totalCompleter.future;
  }

  /// 进入终态（complete / failed / paused）时完成；错误只通过 [snapshot] /
  /// 失败异常暴露，取消不会让这个 Future 带错误。
  Future<void> get completion => _completion.future;

  AudioStreamTaskState get state => _state;

  bool get isTotalKnown => _knownTotal != null;

  /// 当前打开着的 [readRange] 数量（LocalAudioServer 每个响应算一个）。
  int get activeReaders => _activeReaders;

  /// 进度快照流。收到事件时字段已更新，供离线下载等观察方使用。
  Stream<AudioStreamTaskSnapshot> get snapshots => _snapshotController.stream;

  /// 打开磁盘目录、恢复已完成块并启动 pump。幂等。
  Future<void> start() {
    if (_disposed) {
      return Future<void>.error(StateError('AudioStreamTask 已 dispose'));
    }
    if (_cancelled) {
      return Future<void>.error(StateError('AudioStreamTask 已 cancel'));
    }
    return _started ??= _startImpl();
  }

  Future<void> _startImpl() async {
    try {
      final stored = await _store.init();
      _stored = stored;
      if (_state == AudioStreamTaskState.idle) {
        _state = AudioStreamTaskState.running;
      }
      final known = _knownTotal;
      if (known != null) {
        _installTotal(known);
      }
      if (_coverage?.isComplete ?? false) {
        _markComplete();
        return;
      }
      _kickPump();
    } on Object catch (error, stack) {
      if (!_cancelled) {
        _fail(AudioStreamFailedException('打开分片目录失败: $error', error), stack);
      }
      rethrow;
    }
  }

  /// 注册「需要 [start]..[end] 这段字节」并等待对应块完成。
  ///
  /// 缺块会变成 demand，pump 优先拉取；已完成则立即返回。
  Future<void> ensureCovered(int start, int end) async {
    _validateRange(start, end);
    await this.start();
    _throwIfTerminal();
    final total = await _awaitTotal();
    if (start >= total) {
      throw RangeError.range(start, 0, total - 1, 'start');
    }
    final cappedEnd = min(end, total - 1);
    final first = start ~/ chunkSize;
    final last = cappedEnd ~/ chunkSize;

    _registerDemand(first, last);
    final pending = <Future<void>>[];
    final coverage = _coverage!;
    for (var index = first; index <= last; index++) {
      if (!coverage.isCovered(index)) pending.add(_waitForChunk(index));
    }
    if (pending.isNotEmpty) {
      await Future.wait(pending);
    }
    _throwIfTerminal();
  }

  /// `AudioStreamSource` 的按范围读取：遇到洞就等，绝不跳过字节。
  @override
  Stream<List<int>> readRange(int start, int end) async* {
    _beginRead();
    try {
      _validateRange(start, end);
      await this.start();
      _throwIfTerminal();
      final total = await _awaitTotal();
      if (start >= total) {
        throw RangeError.range(start, 0, total - 1, 'start');
      }
      final cappedEnd = min(end, total - 1);
      final lastChunk = cappedEnd ~/ chunkSize;
      var pos = start;

      while (pos <= cappedEnd) {
        _throwIfTerminal();
        final index = pos ~/ chunkSize;
        final chunkStart = index * chunkSize;
        final chunkEnd = min(chunkStart + chunkSize, total) - 1;

        // 只把 reader 当前位置前后的一小段变成 demand；mpv 可能一口气请求
        // `0-`，不能让它把整首音频都当成紧急需求。
        final windowLast = min(index + readAheadChunks - 1, lastChunk);
        _registerDemand(index, windowLast, replace: true);

        await _waitForChunk(index);
        _throwIfTerminal();

        final length = min(cappedEnd, chunkEnd) - pos + 1;
        yield await _store.read(index, pos - chunkStart, length);
        pos += length;
      }
    } finally {
      _endRead();
    }
  }

  void _beginRead() {
    _activeReaders++;
  }

  void _endRead() {
    if (_activeReaders > 0) _activeReaders--;
    if (_activeReaders != 0) return;
    final drained = _readersDrained;
    _readersDrained = null;
    if (drained != null && !drained.isCompleted) drained.complete();
  }

  /// 切歌：取消在途请求、停止 pump、清掉 `.part`，但保留所有已完成块。
  Future<void> cancel() => _cancelFuture ??= _cancelImpl();

  Future<void> _cancelImpl() async {
    if (_state == AudioStreamTaskState.complete) return;

    _cancelled = true;
    if (_state != AudioStreamTaskState.failed) {
      _state = AudioStreamTaskState.paused;
    }
    _demand = null;
    await _abortActive();
    await _waitPumpStop();

    try {
      await _store.removePartials();
    } on Object catch (error) {
      _log('清理 .part 失败: $error');
    }

    _wakeWaiters();
    if (!_totalCompleter.isCompleted) {
      _totalCompleter.completeError(const AudioStreamCancelledException());
    }
    if (!_completion.isCompleted) _completion.complete();
    _emitSnapshot();
    _log('cancelled');
  }

  /// 释放 task。不会删除磁盘上的分片。
  ///
  /// 完整任务会补写完成标记，供下次启动转正；预算与过期清理由
  /// `AudioStreamManager` 和 `AudioStreamCache` 负责。
  Future<void> dispose() async {
    if (_disposed) return;
    _disposed = true;
    await cancel();
    if (_state == AudioStreamTaskState.complete) {
      await _persistCompleteMarker();
    }
    if (_ownsFetcher) {
      await _fetcher.close();
    }
    if (!_snapshotController.isClosed) {
      await _snapshotController.close();
    }
  }

  /// 当前快照；UI / 离线下载只看这里，不看 `File.length()`。
  AudioStreamTaskSnapshot snapshot() {
    final coverage = _coverage;
    return AudioStreamTaskSnapshot(
      key: key,
      state: _state,
      totalBytes: _knownTotal ?? 0,
      chunkSize: chunkSize,
      chunkCount: coverage?.chunkCount ?? 0,
      cachedChunks: coverage?.coveredCount ?? 0,
      cachedBytes: coverage?.coveredBytes ?? 0,
      contentChunk: _contentPtr,
      totalRevision: _totalRevision,
      lastError: _lastError,
    );
  }

  /// 不管单曲预算，把整首拉到完成（离线下载 / 转正用）。
  ///
  /// 失败时抛 [AudioStreamFailedException]，被切歌 / 取消时抛
  /// [AudioStreamCancelledException]。已完成的任务直接返回。
  Future<void> ensureComplete() async {
    await start();
    _throwIfTerminal();
    if (_state == AudioStreamTaskState.complete) return;

    _fullDownload = true;
    _kickPump();
    await _completion.future;

    if (_state == AudioStreamTaskState.complete) return;
    if (_state == AudioStreamTaskState.failed) {
      throw _lastError ?? const AudioStreamFailedException('音频流已失败');
    }
    throw const AudioStreamCancelledException();
  }

  /// 顺序读出整首音频；只有所有块都完成时才可用。
  Stream<List<int>> readAllBytes() async* {
    final total = _knownTotal;
    final coverage = _coverage;
    if (total == null ||
        coverage == null ||
        !coverage.isComplete ||
        _state != AudioStreamTaskState.complete) {
      throw StateError('音频流尚未完整下载，不能导出');
    }
    yield* _store.readAll(total, chunkSize);
  }

  /// 等待 [readRange] 的读取方全部退出，最多等 [timeout]。
  ///
  /// 删除 / 转正分片前调用；超时返回而不是抛异常，调用方保留目录即可。
  Future<void> waitForReaders({
    Duration timeout = const Duration(seconds: 10),
  }) async {
    if (_activeReaders == 0) return;
    final drained = _readersDrained ??= Completer<void>();
    try {
      await drained.future.timeout(timeout);
    } on TimeoutException {
      // 还有连接没断：保留分片，下次启动再处理。
    }
  }

  /// 标记分片已经被外部消费（离线目录已经拿到完整文件）。
  Future<void> markExported() async {
    try {
      await _store.markExported();
    } on Object catch (error) {
      _log('写外部消费标记失败: $error');
    }
  }

  /// 是否有外部消费标记。
  Future<bool> isExported() async {
    try {
      return await _store.isExported();
    } on Object {
      return false;
    }
  }

  // ── 总长度 / 覆盖位图 ────────────────────────────────────────────────────

  static int? _checkedTotal(int? value) {
    if (value == null) return null;
    if (value <= 0) throw ArgumentError.value(value, 'totalBytes');
    return value;
  }

  void _installTotal(int total) {
    if (total <= 0) {
      throw const _FatalFetchException('非法总长度');
    }
    final existing = _coverage;
    if (existing != null) {
      if (total != _knownTotal) _reconcileTotal(total);
      return;
    }

    final coverage = Coverage(totalBytes: total, chunkSize: chunkSize);
    for (final chunk in _stored) {
      if (chunk.index >= coverage.chunkCount) continue;
      if (chunk.length == coverage.chunkLength(chunk.index)) {
        coverage.mark(chunk.index);
      }
    }
    for (final entry in _preTotalChunks.entries) {
      if (entry.key >= coverage.chunkCount) continue;
      if (entry.value == coverage.chunkLength(entry.key)) {
        coverage.mark(entry.key);
      }
    }

    _stored = const <StoredChunk>[];
    _preTotalChunks.clear();
    _coverage = coverage;
    _knownTotal = total;
    _totalRevision++;
    if (!_totalCompleter.isCompleted) _totalCompleter.complete(total);
    _log(
      'total=$total chunks=${coverage.chunkCount} '
      '恢复 ${coverage.coveredCount} 块',
    );
    _refreshContentPtr();
    _emitSnapshot();
    if (coverage.isComplete) _markComplete();
  }

  void _reconcileTotal(int total) {
    final coverage = _coverage;
    if (coverage == null) {
      _installTotal(total);
      return;
    }
    if (total == _knownTotal) return;
    final old = _knownTotal;
    coverage.reconcileTotal(total);
    _knownTotal = total;
    _totalRevision++;
    _log('total 对账: $old -> $total');
    _failOutOfRangeWaiters();
    _refreshContentPtr();
    _emitSnapshot();
    if (coverage.isComplete) _markComplete();
  }

  void _applyTotal(int total) {
    if (total <= 0) {
      throw const _FatalFetchException('非法总长度');
    }
    if (_coverage == null) {
      _installTotal(total);
    } else if (total != _knownTotal) {
      _reconcileTotal(total);
    }
  }

  void _refreshContentPtr() {
    final coverage = _coverage;
    if (coverage == null || coverage.chunkCount == 0) {
      _contentPtr = 0;
      return;
    }
    var pointer = _contentPtr % coverage.chunkCount;
    if (pointer < 0) pointer += coverage.chunkCount;
    _contentPtr = coverage.firstGap(pointer) ?? pointer;
  }

  void _failOutOfRangeWaiters() {
    final count = _coverage?.chunkCount ?? 0;
    final stale = _waiters.keys.where((index) => index >= count).toList();
    for (final index in stale) {
      final waiters = _waiters.remove(index);
      if (waiters == null) continue;
      for (final waiter in waiters) {
        if (!waiter.isCompleted) {
          waiter.completeError(
            AudioStreamFailedException('总长度变小，块 $index 已越界'),
          );
        }
      }
    }
  }

  // ── 等待方 ──────────────────────────────────────────────────────────────

  Future<void> _waitForChunk(int index) {
    final coverage = _coverage;
    if (coverage == null) {
      // 调用方都应该先等 total；走到这里说明契约被破坏，直接报错而不是
      // 挂一个永远不会被唤醒的 waiter。
      return Future<void>.error(
        const AudioStreamFailedException('总长度未知时不能等待块'),
      );
    }
    if (index < 0 || index >= coverage.chunkCount) {
      return Future<void>.error(
        AudioStreamFailedException('块 $index 越界（共 ${coverage.chunkCount} 块）'),
      );
    }
    if (coverage.isCovered(index)) {
      return Future<void>.value();
    }
    final completer = Completer<void>();
    _waiters.putIfAbsent(index, () => <Completer<void>>{}).add(completer);
    return completer.future;
  }

  void _notifyChunk(int index) {
    final waiters = _waiters.remove(index);
    if (waiters != null) {
      for (final waiter in waiters) {
        if (!waiter.isCompleted) waiter.complete();
      }
    }
    _maybeClearDemand();
    if (_coverage?.isComplete ?? false) _markComplete();
  }

  void _wakeWaiters() {
    // 这里用正常完成而不是 completeError：HTTP 客户端断开时，readRange
    // 的 async* 生成器可能已经被取消，错误的 waiter 会变成无人处理的
    // 异步异常。等待方醒来后会通过 _throwIfTerminal 拿到取消/失败原因。
    final waiters = _waiters.values.expand((set) => set).toList();
    _waiters.clear();
    for (final waiter in waiters) {
      if (!waiter.isCompleted) waiter.complete();
    }
  }

  Future<int> _awaitTotal() async {
    final known = _knownTotal;
    if (known != null) return known;
    _kickPump();
    return _totalCompleter.future;
  }

  void _throwIfTerminal() {
    if (_cancelled || _state == AudioStreamTaskState.paused) {
      throw const AudioStreamCancelledException();
    }
    if (_state == AudioStreamTaskState.failed) {
      throw _lastError ?? const AudioStreamFailedException('音频流已失败');
    }
  }

  void _validateRange(int start, int end) {
    if (start < 0) {
      throw RangeError.value(start, 'start', '起点不能为负');
    }
    if (end < start) {
      throw RangeError('结束位置 $end 小于起点 $start');
    }
  }

  // ── 调度 ────────────────────────────────────────────────────────────────

  void _registerDemand(int first, int last, {bool replace = false}) {
    if (first < 0 || last < first) return;
    final coverage = _coverage;
    var end = last;
    if (coverage != null) {
      if (coverage.chunkCount == 0 || first >= coverage.chunkCount) return;
      if (end >= coverage.chunkCount) end = coverage.chunkCount - 1;
    }

    final current = _demand;
    if (replace || current == null || !current.touches(first, end)) {
      _demand = _Demand(first, end);
    } else {
      _demand = _Demand(min(current.first, first), max(current.last, end));
    }

    final active = _active;
    final demand = _demand;
    if (active != null &&
        demand != null &&
        !active.run.touches(demand.first, demand.last)) {
      // 新 seek 落在当前 run 之外：立刻掐掉旧请求，别继续占带宽。
      unawaited(_abortActive());
    }
    _kickPump();
  }

  void _maybeClearDemand() {
    final demand = _demand;
    final coverage = _coverage;
    if (demand == null || coverage == null) return;
    if (_firstGapWithin(coverage, demand.first, demand.last) == null) {
      _demand = null;
    }
  }

  int? _firstGapWithin(Coverage coverage, int first, int last) {
    if (coverage.chunkCount == 0) return null;
    final end = min(last, coverage.chunkCount - 1);
    for (var index = first; index <= end; index++) {
      if (!coverage.isCovered(index)) return index;
    }
    return null;
  }

  _ChunkRun _uncoveredRun(Coverage coverage, int first, int limit) {
    final lastPossible = min(limit, coverage.chunkCount - 1);
    var last = first;
    while (last < lastPossible &&
        last - first + 1 < maxRunChunks &&
        !coverage.isCovered(last + 1)) {
      last++;
    }
    return _ChunkRun(first, last);
  }

  _ChunkRun? _chooseRun() {
    if (_cancelled ||
        _state == AudioStreamTaskState.complete ||
        _state == AudioStreamTaskState.failed) {
      return null;
    }
    final coverage = _coverage;
    if (coverage == null) {
      // total 未知：先问一次 0 附近，首个 206 会带回总长度。
      return _ChunkRun(0, maxRunChunks - 1);
    }
    if (coverage.isComplete) {
      _markComplete();
      return null;
    }

    final demand = _demand;
    if (demand != null) {
      final gap = _firstGapWithin(coverage, demand.first, demand.last);
      if (gap == null) {
        _demand = null;
      } else {
        return _uncoveredRun(coverage, gap, demand.last);
      }
    }

    // 单曲预算只限制空闲 fill；播放器 demand 已经在上面优先返回。
    if (_fillBudgetReached(coverage)) return null;

    final gap = coverage.firstGap(_contentPtr);
    if (gap == null) return null;
    return _uncoveredRun(coverage, gap, coverage.chunkCount - 1);
  }

  bool _fillBudgetReached(Coverage coverage) {
    if (_fullDownload) return false;
    final limit = maxCacheBytes;
    if (limit == null || limit <= 0) return false;
    return coverage.coveredBytes >= limit;
  }

  void _kickPump() {
    if (_cancelled || _disposed) return;
    if (_state == AudioStreamTaskState.complete ||
        _state == AudioStreamTaskState.failed) {
      return;
    }
    if (_pumpRunning) {
      _pumpAgain = true;
      return;
    }

    _pumpRunning = true;
    _pumpAgain = false;
    final done = Completer<void>();
    _pumpDone = done;

    unawaited(() async {
      try {
        while (!_cancelled && !_disposed) {
          if (_state == AudioStreamTaskState.complete ||
              _state == AudioStreamTaskState.failed) {
            break;
          }
          _pumpAgain = false;
          final run = _chooseRun();
          if (run == null) {
            if (_pumpAgain) continue;
            break;
          }
          await _fetchRun(run);
        }
      } on Object catch (error, stack) {
        _fail(error, stack);
      } finally {
        _pumpRunning = false;
        _pumpAgain = false;
        if (identical(_pumpDone, done)) _pumpDone = null;
        done.complete();
        // demand 可能在「决定退出」和「清掉 running 标志」之间到达。
        if (_hasPendingWork && !_cancelled && !_disposed) {
          _kickPump();
        }
      }
    }());
  }

  bool get _hasPendingWork {
    if (_state == AudioStreamTaskState.complete ||
        _state == AudioStreamTaskState.failed) {
      return false;
    }
    final coverage = _coverage;
    if (coverage == null) return _knownTotal == null;
    if (_demand != null) return true;
    if (_fillBudgetReached(coverage)) return false;
    return coverage.firstGap(_contentPtr) != null;
  }

  Future<void> _waitPumpStop() async {
    final done = _pumpDone;
    if (done != null) await done.future;
  }

  Future<void> _abortActive() async {
    final active = _active;
    _active = null;
    if (active == null) return;
    active.cancelled = true;
    final response = active.response;
    if (response != null) await response.abort();
  }

  // ── 单次 run ────────────────────────────────────────────────────────────

  Future<void> _fetchRun(_ChunkRun run) async {
    final active = _ActiveFetch(run);
    _active = active;
    _contentPtr = run.first;
    var attemptsWithoutProgress = 0;
    var urlRefreshes = 0;

    try {
      while (!_cancelled &&
          !_disposed &&
          _state != AudioStreamTaskState.failed &&
          identical(_active, active)) {
        final coverage = _coverage;
        if (coverage != null && coverage.isComplete) {
          _markComplete();
          return;
        }

        final int? gap = coverage == null
            ? run.first
            : _firstGapWithin(coverage, run.first, run.last);
        if (gap == null || gap > run.last) return;

        try {
          final result = await _fetchOnce(active, gap, run.last);
          if (result.cancelled || active.cancelled || _cancelled) return;
          if (result.done) return;
          if (result.progressed) {
            attemptsWithoutProgress = 0;
          } else {
            attemptsWithoutProgress++;
            if (attemptsWithoutProgress > maxRetries) {
              _fail(
                AudioStreamFailedException(
                  '连续 $attemptsWithoutProgress 次拉取没有进展',
                ),
              );
              return;
            }
            await _backoff(attemptsWithoutProgress);
          }
        } on _UrlExpiredException catch (error) {
          if (active.cancelled || _cancelled) return;
          urlRefreshes++;
          if (urlRefreshes > maxUrlRefreshes) {
            _fail(
              AudioStreamFailedException(
                'URL 连续过期（HTTP ${error.statusCode}）',
                error,
              ),
            );
            return;
          }
          _url = null;
          _log('URL 过期（HTTP ${error.statusCode}），刷新后从同一位置重试');
        } on _FatalFetchException catch (error, stack) {
          if (active.cancelled || _cancelled) return;
          _fail(AudioStreamFailedException(error.message), stack);
          return;
        } on Object catch (error, stack) {
          if (active.cancelled || _cancelled) return;
          attemptsWithoutProgress++;
          if (attemptsWithoutProgress > maxRetries) {
            _fail(AudioStreamFailedException('拉取音频失败: $error', error), stack);
            return;
          }
          await _backoff(attemptsWithoutProgress);
        }
      }
    } finally {
      if (identical(_active, active)) _active = null;
    }
  }

  Future<_AttemptResult> _fetchOnce(
    _ActiveFetch active,
    int startChunk,
    int endChunk,
  ) async {
    final coverage = _coverage;
    final startByte = startChunk * chunkSize;
    if (coverage != null && startByte >= coverage.totalBytes) {
      return const _AttemptResult(done: true);
    }

    final endByte = coverage != null
        ? min((endChunk + 1) * chunkSize, coverage.totalBytes) - 1
        : (endChunk + 1) * chunkSize - 1;

    final uri = await _resolveUri();
    final response = await _fetcher
        .fetch(uri, start: startByte, end: endByte, headers: _headers)
        .timeout(requestTimeout);

    if (active.cancelled || _cancelled) {
      await response.abort();
      return const _AttemptResult(cancelled: true);
    }
    active.response = response;

    try {
      final status = response.statusCode;
      if (status == 206) {
        final rangeStart = response.rangeStart;
        if (rangeStart == null) {
          throw const _RetryableFetchException('206 缺少 Content-Range');
        }
        if (rangeStart != startByte) {
          throw _RetryableFetchException(
            'Content-Range 起点 $rangeStart != $startByte',
          );
        }
        if (response.rangeEnd != null && response.rangeEnd! < rangeStart) {
          throw const _RetryableFetchException('Content-Range 终点小于起点');
        }

        final total = response.totalBytes;
        if (total != null) {
          if (response.rangeEnd != null && response.rangeEnd! >= total) {
            throw const _RetryableFetchException('Content-Range 终点越过 total');
          }
          _applyTotal(total);
        }
        if (_state == AudioStreamTaskState.complete) {
          await response.abort();
          return const _AttemptResult(done: true, progressed: true);
        }

        final consumed = await _consume(active, response, startByte);
        final currentCoverage = _coverage;
        final progressed = consumed.committed > 0;

        if (currentCoverage?.isComplete ?? false) {
          await response.abort();
          return const _AttemptResult(done: true, progressed: true);
        }
        // 正常结束和短包都由 pump 下一轮重新看覆盖位图找缺口；progressed
        // 只决定这次算不算「有进展的重试」。
        return _AttemptResult(progressed: progressed);
      }

      if (status == 200) {
        // 服务器忽略了 Range。只有在从 0 开始、且还没有任何已完成块时
        // 才能把它当整份文件顺序消费；否则无法续传，交给上层回退。
        if (startByte != 0 || (coverage?.coveredCount ?? 0) > 0) {
          await _drain(response);
          throw const _FatalFetchException('CDN 忽略 Range，无法从中间续传');
        }
        final total =
            response.totalBytes ??
            (response.contentLength > 0 ? response.contentLength : null);
        if (total != null) _applyTotal(total);
        if (_state == AudioStreamTaskState.complete) {
          await response.abort();
          return const _AttemptResult(done: true, progressed: true);
        }

        final consumed = await _consume(
          active,
          response,
          0,
          inferTotalOnEof: true,
        );
        final currentCoverage = _coverage;
        if (currentCoverage?.isComplete ?? false) {
          await response.abort();
          return const _AttemptResult(done: true, progressed: true);
        }
        final endedAtTotal =
            currentCoverage != null &&
            consumed.received >= currentCoverage.totalBytes;
        return _AttemptResult(
          progressed: consumed.committed > 0 || endedAtTotal,
        );
      }

      if (status == 401 || status == 403 || status == 410) {
        await _drain(response);
        throw _UrlExpiredException(status);
      }

      if (status == 416) {
        await _drain(response);
        final total = response.totalBytes;
        if (total != null) _applyTotal(total);
        final currentCoverage = _coverage;
        if (currentCoverage?.isComplete ?? false) {
          return const _AttemptResult(done: true);
        }
        // 416 说明请求起点越过了服务端的总长。对账后下一轮会从新的
        // chunkCount 内重新找缺口；这一轮不算进展。
        return const _AttemptResult();
      }

      await _drain(response);
      throw _RetryableFetchException('HTTP $status');
    } finally {
      if (identical(active.response, response)) {
        active.response = null;
      }
    }
  }

  Future<void> _drain(RangeResponse response) async {
    try {
      await response.body.drain<void>().timeout(idleTimeout ?? requestTimeout);
    } on Object {
      // 已经拿到状态码；body 能不能读完不影响对账。
    } finally {
      await response.abort();
    }
  }

  Future<Uri> _resolveUri() async {
    final cached = _url;
    if (cached != null) {
      final uri = Uri.tryParse(cached);
      if (uri == null) {
        throw const _FatalFetchException('urlProvider 返回了非法 URL');
      }
      return uri;
    }

    final provided = await _urlProvider().timeout(requestTimeout);
    final uri = Uri.tryParse(provided);
    if (uri == null || !uri.hasScheme || uri.host.isEmpty) {
      throw const _FatalFetchException('urlProvider 返回了非法 URL');
    }
    _url = provided;
    return uri;
  }

  // ── 消费 body / 落盘 ────────────────────────────────────────────────────

  Future<_ConsumeResult> _consume(
    _ActiveFetch active,
    RangeResponse response,
    int startByte, {
    bool inferTotalOnEof = false,
  }) async {
    final builder = BytesBuilder(copy: true);
    var absolute = startByte;
    var received = 0;
    var committed = 0;

    Stream<List<int>> body = response.body;
    final timeout = idleTimeout;
    if (timeout != null) body = body.timeout(timeout);

    await for (final block in body) {
      if (active.cancelled || _cancelled) throw const _AbortedException();
      var pos = 0;

      while (pos < block.length) {
        final coverage = _coverage;
        if (coverage != null && absolute >= coverage.totalBytes) {
          pos = block.length;
          break;
        }

        final index = absolute ~/ chunkSize;
        final offset = absolute % chunkSize;
        final expected = coverage?.chunkLength(index) ?? chunkSize;

        // total 未知时可能重放过已经落盘的块（首个 206 才知道总长），
        // 直接丢弃这些字节，不重复写盘。
        final alreadyWritten = coverage != null
            ? coverage.isCovered(index)
            : _preTotalChunks.containsKey(index);
        if (alreadyWritten) {
          final skip = min(expected - offset, block.length - pos);
          pos += skip;
          absolute += skip;
          received += skip;
          builder.clear();
          continue;
        }

        final take = min(expected - offset, block.length - pos);
        builder.add(block.sublist(pos, pos + take));
        pos += take;
        absolute += take;
        received += take;

        if (offset + take == expected) {
          final bytes = builder.takeBytes();
          await _commitChunk(index, bytes);
          committed++;
          if (_coverage?.isComplete ?? false) {
            return _ConsumeResult(committed: committed, received: received);
          }
        }
      }
    }

    if (_coverage == null) {
      // 206 没有带 total 时不能把「连接提前结束」当成文件结束，否则会把
      // 短包误判成完整的 EOF。只有 200（服务器表示这是整份资源）才允许
      // 用实际到达的字节数推断总长度。
      if (!inferTotalOnEof) {
        throw const _RetryableFetchException('响应缺少总长度');
      }
      // 整个 200 响应都没带总长度：用实际到达的字节数推断。最后的半块
      // 正好是尾块，提交后建立覆盖位图。
      final total = absolute;
      if (total <= 0) {
        throw const _FatalFetchException('响应为空，无法推断总长度');
      }
      final partial = builder.takeBytes();
      _applyTotal(total);
      if (partial.isNotEmpty) {
        final index = (absolute - partial.length) ~/ chunkSize;
        await _commitChunk(index, partial);
        committed++;
      }
    } else if (builder.isNotEmpty) {
      // 短包 / 连接提前结束：半块不落盘，下一轮从该块起点重拉。
      builder.clear();
    }

    return _ConsumeResult(committed: committed, received: received);
  }

  Future<void> _commitChunk(int index, Uint8List bytes) async {
    if (_cancelled || _disposed) throw const _AbortedException();

    final coverage = _coverage;
    if (coverage != null) {
      if (index < 0 || index >= coverage.chunkCount) return;
      if (coverage.isCovered(index)) return;
      final expected = coverage.chunkLength(index);
      if (bytes.length != expected) {
        throw _RetryableFetchException(
          '块 $index 长度 ${bytes.length} != $expected',
        );
      }
    }

    await _store.put(index, bytes);

    if (_coverage == null) {
      _preTotalChunks[index] = bytes.length;
      return;
    }

    // 落盘期间可能刚被 cancel：块本身是完整的，保留并标上，等待方
    // 由 cancel 统一收尾。
    if (_coverage!.mark(index)) {
      _contentPtr = index + 1;
      _notifyChunk(index);
      _emitSnapshot();
    }
  }

  Future<void> _backoff(int attempt) async {
    if (retryDelay <= Duration.zero) return;
    final shift = attempt - 1 < 3 ? attempt - 1 : 3;
    await Future<void>.delayed(retryDelay * (1 << shift));
  }

  // ── 状态收尾 ────────────────────────────────────────────────────────────

  void _markComplete() {
    if (_state == AudioStreamTaskState.complete) return;
    _state = AudioStreamTaskState.complete;
    _demand = null;
    for (final entry in _waiters.entries.toList()) {
      if (_coverage?.isCovered(entry.key) ?? false) {
        _waiters.remove(entry.key);
        for (final waiter in entry.value) {
          if (!waiter.isCompleted) waiter.complete();
        }
      }
    }
    if (!_completion.isCompleted) _completion.complete();
    unawaited(_persistCompleteMarker());
    _emitSnapshot();
    _log(
      'complete ${_coverage?.coveredBytes ?? 0}/'
      '${_coverage?.totalBytes ?? 0}B',
    );
  }

  void _fail(Object error, [StackTrace? stack]) {
    if (_state == AudioStreamTaskState.complete ||
        _state == AudioStreamTaskState.failed) {
      return;
    }
    _state = AudioStreamTaskState.failed;
    _lastError = error;
    _demand = null;
    unawaited(_abortActive());
    _wakeWaiters();
    if (!_totalCompleter.isCompleted) {
      _totalCompleter.completeError(error, stack);
    }
    if (!_completion.isCompleted) _completion.complete();
    _emitSnapshot();
    _log('failed: $error');
  }

  Future<void> _persistCompleteMarker() async {
    final total = _knownTotal;
    if (total == null || total <= 0) return;
    try {
      await _store.markComplete(total);
    } on Object catch (error) {
      // 标记只影响下次启动能否直接转正，不影响播放。
      _log('写完成标记失败: $error');
    }
  }

  void _emitSnapshot() {
    if (_snapshotController.isClosed) return;
    _snapshotController.add(snapshot());
  }

  void _log(String message) => log?.call('[AudioStreamTask $key] $message');
}

// ── 内部数据结构 ────────────────────────────────────────────────────────────

final class _ChunkRun {
  const _ChunkRun(this.first, this.last);

  final int first;
  final int last;

  bool touches(int otherFirst, int otherLast) =>
      otherFirst <= last + 1 && first <= otherLast + 1;

  @override
  String toString() => 'chunks $first-$last';
}

final class _Demand {
  const _Demand(this.first, this.last);

  final int first;
  final int last;

  bool touches(int otherFirst, int otherLast) =>
      otherFirst <= last + 1 && first <= otherLast + 1;
}

final class _ActiveFetch {
  _ActiveFetch(this.run);

  final _ChunkRun run;
  bool cancelled = false;
  RangeResponse? response;
}

final class _AttemptResult {
  const _AttemptResult({
    this.done = false,
    this.progressed = false,
    this.cancelled = false,
  });

  final bool done;
  final bool progressed;
  final bool cancelled;
}

final class _ConsumeResult {
  const _ConsumeResult({required this.committed, required this.received});

  final int committed;
  final int received;
}

final class _UrlExpiredException implements Exception {
  const _UrlExpiredException(this.statusCode);

  final int statusCode;

  @override
  String toString() => 'URL 过期（HTTP $statusCode）';
}

final class _RetryableFetchException implements Exception {
  const _RetryableFetchException(this.message);

  final String message;

  @override
  String toString() => 'RetryableFetchException: $message';
}

final class _FatalFetchException implements Exception {
  const _FatalFetchException(this.message);

  final String message;

  @override
  String toString() => 'FatalFetchException: $message';
}

final class _AbortedException implements Exception {
  const _AbortedException();
}
