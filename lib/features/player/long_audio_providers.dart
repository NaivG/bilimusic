import 'dart:async';

import 'package:flutter_riverpod/flutter_riverpod.dart';

import 'package:bilimusic/app/app_providers.dart';
import 'package:bilimusic/domain/long_audio.dart';
import 'package:bilimusic/features/player/logic/long_audio_store.dart';
import 'package:bilimusic/features/player/models/player_state.dart';
import 'package:bilimusic/features/player/playback_providers.dart';
import 'package:bilimusic/features/playlist/playlist_providers.dart'
    show currentMusicProvider;

/// 搭档 [LongAudioTimeline] 的只读状态。
///
/// 只装续听位置、已听区间、标记。
class LongAudioState {
  /// 当前曲目的 `(bvid, cid)`；空串表示还没定位到曲目。
  final String trackKey;

  /// 曲目总时长（播放器报的优先，未取流时用列表里的时长）。
  final Duration duration;

  /// 进入页面时读到的「上次听到」位置；没有记录为 null。
  final Duration? resumeAt;

  /// 已听区间（已合并、已裁到总长内）。
  final List<HeardRange> heard;

  /// 本地标记，按时间升序。
  final List<LongAudioBookmark> bookmarks;

  /// 续听 chip 是否已被用户跳过（播放 / 跳转 / 从头开始之后）。
  final bool resumeDismissed;

  /// 读盘是否已完成；未完成时不显示续听 chip。
  final bool loaded;

  const LongAudioState({
    this.trackKey = '',
    this.duration = Duration.zero,
    this.resumeAt,
    this.heard = const [],
    this.bookmarks = const [],
    this.resumeDismissed = false,
    this.loaded = false,
  });

  /// 已听边界（精调面板里那条竖线）。
  Duration get heardEdge => heardEdgeOf(heard);

  /// 已听占比 0..1。
  double get heardRatio => heardFraction(heard, duration);

  /// 续听建议：位置离开头、离结尾都超过 30 秒，且用户还没跳过。
  ResumeOffer? get resumeOffer {
    if (!loaded || resumeDismissed) return null;
    return resumeOfferFor(resumeAt: resumeAt, duration: duration);
  }

  LongAudioState copyWith({
    String? trackKey,
    Duration? duration,
    Duration? resumeAt,
    bool clearResume = false,
    List<HeardRange>? heard,
    List<LongAudioBookmark>? bookmarks,
    bool? resumeDismissed,
    bool? loaded,
  }) {
    return LongAudioState(
      trackKey: trackKey ?? this.trackKey,
      duration: duration ?? this.duration,
      resumeAt: clearResume ? null : (resumeAt ?? this.resumeAt),
      heard: heard ?? this.heard,
      bookmarks: bookmarks ?? this.bookmarks,
      resumeDismissed: resumeDismissed ?? this.resumeDismissed,
      loaded: loaded ?? this.loaded,
    );
  }
}

/// 长音频位置状态控制器。
///
/// 生命周期跟着「当前曲目」走：切歌时 [build] 重跑，旧曲目的数据先落盘再丢弃。
/// 写入节流见 [kResumeSaveThrottle] / [kHeardSaveThrottle]；暂停与销毁各补一次。
class LongAudioController extends Notifier<LongAudioState> {
  /// 仓库实例，在 [build] 里捕获后一直复用。
  ///
  /// 这里不按长音频分支延后取：短曲目也会被 [addBookmark] 这类入口碰到，
  /// 延后会让它落到未初始化的 `late` 字段上。
  late LongAudioStore _store;

  /// 本实例负责的曲目键；异步任务落盘前先比对，避免写串曲目。
  String _key = '';
  String _bvid = '';
  String _cid = '';

  final Set<int> _pendingBuckets = <int>{};
  DateTime _lastHeardWrite = DateTime.fromMillisecondsSinceEpoch(0);
  DateTime _lastResumeWrite = DateTime.fromMillisecondsSinceEpoch(0);

  /// 最近一次播放位置，销毁前补写续听用。
  Duration _lastPosition = Duration.zero;

  /// 节流用时钟；测试可以覆盖。
  DateTime Function() clock = DateTime.now;

  @override
  LongAudioState build() {
    final music = ref.watch(currentMusicProvider);
    final playerDuration = ref.watch(durationProvider);
    final duration = playerDuration > Duration.zero
        ? playerDuration
        : (music?.duration ?? Duration.zero);

    _bvid = music?.id ?? '';
    _cid = music?.cid ?? '';
    _key = music?.key ?? '';
    _pendingBuckets.clear();
    _lastPosition = Duration.zero;

    // 仓库在这里取一次：onDispose（销毁时补写）与异步续写都不允许再碰 `ref`。
    _store = ref.read(longAudioStoreProvider);

    if (_key.isEmpty || !isLongAudioDuration(duration)) {
      return LongAudioState(trackKey: _key, duration: duration);
    }

    // 播放位置 / 状态变化只做簿记，不直接改 state（见类注释）。
    ref.listen(positionProvider, (_, next) => _onPosition(next, duration));
    ref.listen(playerStateProvider, (prev, next) {
      if (prev is PlayerPlaying && next is! PlayerPlaying) {
        _flushResume(duration);
        _flushHeard();
      }
      if (next is PlayerPlaying && prev is! PlayerPlaying) {
        // 真的播起来了：续听行完成使命。
        if (!state.resumeDismissed && state.resumeAt != null) {
          state = state.copyWith(resumeDismissed: true);
        }
      }
    });

    ref.onDispose(() {
      // 页面关掉时把最后一段也落盘，否则最后 15 秒的已听与位置会丢。
      _flushHeard();
      _flushResume(duration);
    });

    unawaited(_load(duration));
    return LongAudioState(trackKey: _key, duration: duration);
  }

  /// 读盘。总时长由 [build] 传入。
  Future<void> _load(Duration duration) async {
    final key = _key;
    final store = _store;
    final results = await Future.wait<Object?>([
      store.loadResume(bvid: _bvid, cid: _cid),
      store.loadHeard(bvid: _bvid, cid: _cid, duration: duration),
      store.loadBookmarks(bvid: _bvid, cid: _cid),
    ]);
    // 已切曲目或页面已销毁，结果作废。
    if (!ref.mounted || !_stillCurrent(key)) return;

    final resumeAt = results[0] as Duration?;
    final heard = results[1] as List<HeardRange>;
    final bookmarks = results[2] as List<LongAudioBookmark>;
    state = state.copyWith(
      resumeAt: resumeAt,
      heard: clampHeardRanges(heard, duration),
      bookmarks: bookmarks,
      loaded: true,
    );
  }

  /// 播放位置变化：累积 30 秒桶、节流写续听与已听。
  void _onPosition(Duration position, Duration duration) {
    _lastPosition = position;
    if (_key.isEmpty || duration <= Duration.zero) return;

    final bucket = heardBucketOf(position);
    if (bucket.startMs >= duration.inMilliseconds) return;
    final bucketEnd = bucket.endMs > duration.inMilliseconds
        ? duration.inMilliseconds
        : bucket.endMs;
    final normalized = HeardRange(bucket.startMs, bucketEnd);

    final alreadyHeard = state.heard.any(
      (r) => r.startMs <= normalized.startMs && r.endMs >= normalized.endMs,
    );
    if (!alreadyHeard) {
      final merged = mergeHeardRanges([...state.heard, normalized]);
      _pendingBuckets.add(normalized.startMs);
      final next = state.copyWith(heard: merged);
      state = next;
      _maybeFlushHeard();
    }

    _maybeFlushResume(duration);
  }

  void _maybeFlushHeard() {
    if (_pendingBuckets.isEmpty) return;
    final now = clock();
    if (now.difference(_lastHeardWrite) < kHeardSaveThrottle) return;
    _flushHeard();
  }

  void _flushHeard() {
    if (_pendingBuckets.isEmpty) return;
    final buckets = _pendingBuckets
        .map((start) => HeardRange(start, start + kHeardBucket.inMilliseconds))
        .toList(growable: false);
    _pendingBuckets.clear();
    _lastHeardWrite = clock();
    final bvid = _bvid;
    final cid = _cid;
    unawaited(_store.saveHeardBuckets(bvid: bvid, cid: cid, buckets: buckets));
  }

  void _maybeFlushResume(Duration duration) {
    final now = clock();
    if (now.difference(_lastResumeWrite) < kResumeSaveThrottle) return;
    _flushResume(duration);
  }

  void _flushResume(Duration duration) {
    if (_key.isEmpty || duration <= Duration.zero) return;
    final position = _lastPosition;
    if (position <= Duration.zero) return;
    _lastResumeWrite = clock();
    final bvid = _bvid;
    final cid = _cid;
    unawaited(
      _store.saveResume(
        bvid: bvid,
        cid: cid,
        position: position,
        duration: duration,
      ),
    );
  }

  /// 在当前时间落一个标记，返回落点。
  Future<LongAudioBookmark?> addBookmark(
    Duration at, {
    String note = '',
  }) async {
    if (_key.isEmpty) return null;
    final clamped = state.duration > Duration.zero && at > state.duration
        ? state.duration
        : (at.isNegative ? Duration.zero : at);
    final bookmark = await _store.addBookmark(
      bvid: _bvid,
      cid: _cid,
      at: clamped,
      note: note,
    );
    if (!_stillCurrent(_key)) return bookmark;
    final next = [...state.bookmarks, bookmark]
      ..sort((a, b) => a.at.compareTo(b.at));
    state = state.copyWith(bookmarks: next, resumeDismissed: true);
    return bookmark;
  }

  Future<void> deleteBookmark(int id) async {
    if (_key.isEmpty) return;
    final key = _key;
    await _store.deleteBookmark(id);
    if (!_stillCurrent(key)) return;
    state = state.copyWith(
      bookmarks: state.bookmarks
          .where((b) => b.id != id)
          .toList(growable: false),
    );
  }

  /// 「从头开始」：清掉续听位置与已听区间，让位置感重新开始。
  Future<void> restartFromBeginning() async {
    if (_key.isEmpty) return;
    final key = _key;
    final bvid = _bvid;
    final cid = _cid;
    _pendingBuckets.clear();
    state = state.copyWith(
      clearResume: true,
      heard: const [],
      resumeDismissed: true,
    );
    await _store.clearResume(bvid: bvid, cid: cid);
    await _store.clearHeard(bvid: bvid, cid: cid);
    if (!_stillCurrent(key)) return;
  }

  /// 用户开始播放 / 跳过续听：隐藏续听行。
  void dismissResumeOffer() {
    if (state.resumeDismissed || state.resumeAt == null) return;
    state = state.copyWith(resumeDismissed: true);
  }

  bool _stillCurrent(String key) => key.isNotEmpty && key == _key;
}

/// 长音频位置状态。曲目由 [currentMusicProvider] 决定，切歌即重建。
final longAudioProvider = NotifierProvider<LongAudioController, LongAudioState>(
  LongAudioController.new,
);
