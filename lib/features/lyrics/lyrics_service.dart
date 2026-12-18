import 'dart:async';
import 'dart:convert';
import 'dart:math' as math;

import 'package:flutter/foundation.dart';
import 'package:flutter_cache_manager/flutter_cache_manager.dart';
import 'package:flutter_lyric/flutter_lyric.dart';

import 'package:lyrics_now/lyrics_now.dart';

import 'package:bilimusic/features/lyrics/lyric_source.dart';
import 'package:bilimusic/domain/music.dart';
import 'package:bilimusic/features/player/logic/player_coordinator.dart';

/// 已解析的歌词载荷 —— 直接喂给 [LyricController.loadDocument]。
class LyricsPayload {
  const LyricsPayload({
    required this.sourceId,
    required this.document,
    this.offsetMs = 0,
    this.songKey = '',
  });

  /// 当前选中的歌词来源 id，与 [LyricSource.id] 对应。
  final String sourceId;

  /// 已转成 flutter_lyric [LyricDocument] 的歌词主体,带 ts / roma 翻译。
  final LyricDocument document;

  /// 歌词偏移,毫秒。
  final int offsetMs;

  /// 所属曲目键（[LyricsService.songKeyOf]）。
  ///
  /// UI 应用载荷前用它校验归属：切歌瞬间 provider 重建期间
  /// `AsyncValue.value` 返回的是上一首的旧载荷，没有这个戳就会串歌。
  /// 旧版本磁盘缓存没有该字段，读取时由服务按读取目标补戳。
  final String songKey;
}

/// 一次完整搜索的结果:候选来源 + 自动挑出的最优载荷。
class LyricsResult {
  const LyricsResult({this.sources = const [], this.autoPayload});

  /// 完整可选源列表,首项恒为 `local`。
  final List<LyricSource> sources;

  /// 自动选择的"最佳"歌词(逐字 > 行级 > null)。
  final LyricsPayload? autoPayload;
}

/// 歌词服务。
///
/// 负责:
/// - 监听 [PlayerCoordinator] 切歌,在后台预热歌词进 [CacheManager] + 内存。
/// - 暴露同步/异步方法给详情页与 UI providers。
/// - 通过 [LyricFinder] 仅发起一次 `fetchLyrics` (旧实现对每条候选都拉一次,平均 5+ 秒)。
/// - 同一首歌曲同一次预热 / 切源请求通过内存去重。
class LyricsService extends ChangeNotifier {
  LyricsService({required this.cache, required this.finder});

  final CacheManager cache;
  final LyricFinder finder;

  // in-flight 任务去重 (避免切歌 / 切源时重复请求)
  final Map<String, Future<LyricsResult?>> _inFlightResult = {};
  final Map<String, Future<LyricsPayload?>> _inFlightSource = {};

  // 搜索失败冷却：同一首歌失败后的静默期。
  // 没有它时 notifyListeners → provider rebuild → prefetch → 再搜索会形成
  // 无限重试风暴（失败不写缓存、in-flight 已被 whenComplete 清除），
  // 每轮都是全量 searchSongs + fetchLyrics，很快耗尽歌词源的限流配额。
  static const Duration _retryCooldown = Duration(minutes: 3);
  final Map<String, DateTime> _failedAt = {};

  // 内存层缓存 (避免每次都读盘)
  final Map<String, LyricsPayload> _payloadMem = {};
  final Map<String, List<LyricSource>> _sourcesMem = {};

  /// 每首曲目的候选表：`songKey → (sourceId → SongInfo)`。
  ///
  /// 必须按曲目分组。sourceId 是「来源 + 该来源里这首歌的 id」（`ne:123456`），
  /// 只在它所属曲目的候选表里有意义；旧实现是一张全局的 `sourceId → SongInfo`，
  /// 把别的曲子的 id 递进来会命中那首曲子的候选，拉回它的歌词再贴上当前曲目的
  /// songKey 返回 —— UI 的 songKey 归属校验也因此失效（表现为切歌后歌词不动）。
  final Map<String, Map<String, SongInfo>> _songBySourceId = {};

  // 监听 coordinator
  PlayerCoordinator? _coordinator;
  String? _prefetchKey;
  VoidCallback? _removeIndexListener;

  /// dispose 后置位。预热 / 切源都是 fire-and-forget,退出应用时可能有任务仍在途:
  /// 它们会在容器释放完成后才跑完,迟到的 [notifyListeners] 不能再发。
  bool _disposed = false;

  // ==================== 绑定 PlayerCoordinator ====================

  void bind(PlayerCoordinator coordinator) {
    if (_coordinator == coordinator) return;
    _unbind();
    _coordinator = coordinator;

    final notifier = coordinator.currentIndexNotifier;
    void onIndexChange() {
      final music = coordinator.currentMusic;
      if (music == null) return;
      _maybePrefetch(music);
    }

    notifier.addListener(onIndexChange);
    _removeIndexListener = () => notifier.removeListener(onIndexChange);

    final initial = coordinator.currentMusic;
    if (initial != null) _maybePrefetch(initial);
  }

  void _unbind() {
    _removeIndexListener?.call();
    _removeIndexListener = null;
    _coordinator = null;
  }

  @override
  void dispose() {
    // 幂等:双 dispose 走到 super.dispose() 会抛
    // "A LyricsService was used after being disposed"。
    if (_disposed) return;
    _disposed = true;
    _unbind();
    super.dispose();
  }

  @override
  void notifyListeners() {
    // 释放后仍可能在途的任务(预热 / 切源)跑完时会迟到地 notify,直接吞掉。
    if (_disposed) return;
    super.notifyListeners();
  }

  void _maybePrefetch(Music music) {
    final key = songKeyOf(music);
    if (key == _prefetchKey) return;
    _prefetchKey = key;
    // fire-and-forget:错误被内部吞掉,不会影响 UI
    unawaited(prefetch(music));
  }

  // ==================== 公开 API ====================

  /// 同步返回当前已知的来源列表 (缓存 miss 时为空)。
  List<LyricSource> sourcesFor(Music music) {
    return _sourcesMem[songKeyOf(music)] ?? const <LyricSource>[];
  }

  /// 异步获取 (或返回缓存) 当前歌曲的主歌词载荷。
  Future<LyricsPayload?> lyricsFor(Music music) async {
    final result = await prefetch(music);
    return result?.autoPayload;
  }

  /// 切换歌词来源 —— 已缓存直接返回;未缓存通过 [LyricFinder.fetchLyrics]
  /// 走单一来源(节省旧实现对全部候选串行重试的开销)。
  ///
  /// in-flight 注册必须先于任何异步 IO（含读盘缓存），否则两个并发调用
  /// 会同时穿过检查、重复发起请求。
  Future<LyricsPayload?> fetchBySourceId(String sourceId, Music music) async {
    if (sourceId == localLyricSourceId) return null;

    final songKey = songKeyOf(music);
    final inflightKey = '$songKey::$sourceId';
    final pending = _inFlightSource[inflightKey];
    if (pending != null) return pending;

    // 命中内存缓存的 payload
    final mem = _payloadMem[inflightKey];
    if (mem != null) return mem;

    return _inFlightSource.putIfAbsent(
      inflightKey,
      () => _fetchSourceTask(sourceId, music, songKey, inflightKey),
    );
  }

  Future<LyricsPayload?> _fetchSourceTask(
    String sourceId,
    Music music,
    String songKey,
    String inflightKey,
  ) async {
    try {
      // 命中磁盘缓存的 payload
      final cached = await _readPayloadCacheFile(music, sourceId);
      if (cached != null) {
        _payloadMem[inflightKey] = cached;
        return cached;
      }

      var song = _candidatesOf(songKey)[sourceId];
      if (song == null) {
        // 本曲目还没预热（或者这个 id 压根不属于本曲目）：先完整预热一次拿候选，
        // 仍然没有就认输 —— 绝不去翻别的曲子的候选。
        await prefetch(music);
        song = _candidatesOf(songKey)[sourceId];
        if (song == null) return null;
      }

      final lyrics = await finder.fetchLyrics(song: song);
      if (lyrics == null) return null;
      final payload = _buildPayload(
        lyrics,
        sourceId: sourceId,
        songKey: songKey,
      );
      _payloadMem[inflightKey] = payload;
      await _writePayloadCacheFile(music, sourceId, payload);
      notifyListeners();
      return payload;
    } catch (e) {
      debugPrint('[LyricsService] fetchBySourceId failed: $e');
      return null;
    } finally {
      _inFlightSource.remove(inflightKey);
    }
  }

  /// 后台预热:搜索 + 单次 `fetchLyrics` + 写缓存。
  ///
  /// in-flight 注册先于任何异步 IO（含读盘缓存）：`currentIndexNotifier` 的
  /// 同步监听与 provider rebuild 几乎同时各调一次本方法，若先 await 再注册，
  /// 两次调用都会穿过检查，同一首歌并发跑两轮全量搜索。
  Future<LyricsResult?> prefetch(Music music) async {
    final songKey = songKeyOf(music);
    final pending = _inFlightResult[songKey];
    if (pending != null) return pending;

    // 内存缓存命中直接返回（旧实现只写不读，导致每次 rebuild 都走读盘）
    final mem = _payloadMem[songKey];
    if (mem != null) {
      return LyricsResult(
        sources:
            _sourcesMem[songKey] ??
            const [LyricSource(id: localLyricSourceId, name: '')],
        autoPayload: mem,
      );
    }

    return _inFlightResult.putIfAbsent(
      songKey,
      () => _prefetchTask(music, songKey),
    );
  }

  Future<LyricsResult?> _prefetchTask(Music music, String songKey) async {
    try {
      // 1) 读 payload + sources 磁盘缓存(双文件)
      final cachedPayload = await _readAutoPayloadCache(music);
      final cachedSources = await _readSourcesCache(music);

      if (cachedPayload != null) {
        _payloadMem[songKey] = cachedPayload;
        if (cachedSources != null) {
          _sourcesMem[songKey] = cachedSources.sources;
          // 候选表随 sources 一起落盘：冷启动后用户手动切源仍能找回
          // SongInfo；否则 fetchBySourceId 找不到候选只能返回 null。
          if (cachedSources.candidates.isNotEmpty) {
            _songBySourceId[songKey] = cachedSources.candidates;
          }
        }
        return LyricsResult(
          sources:
              cachedSources?.sources ??
              const [LyricSource(id: localLyricSourceId, name: '')],
          autoPayload: cachedPayload,
        );
      }

      // 2) 失败冷却期内直接返回已知来源，不重新搜索（防重试风暴）
      final failedAt = _failedAt[songKey];
      if (failedAt != null &&
          DateTime.now().difference(failedAt) < _retryCooldown) {
        return LyricsResult(
          sources:
              _sourcesMem[songKey] ??
              const [LyricSource(id: localLyricSourceId, name: '')],
          autoPayload: null,
        );
      }

      // 3) 全量搜索
      return await _doPrefetch(music, songKey);
    } finally {
      _inFlightResult.remove(songKey);
    }
  }

  Future<LyricsResult?> _doPrefetch(Music music, String songKey) async {
    final durationMs = music.duration?.inMilliseconds ?? 0;
    final localOption = LyricSource(id: localLyricSourceId, name: music.title);
    final sources = <LyricSource>[localOption];
    final candidates = <String, SongInfo>{};
    _songBySourceId[songKey] = candidates;
    final sourceOrder = <Source>[];
    var seqIndex = 0;

    void registerSongs(Iterable<SongInfo> songs, {bool onlyMatched = false}) {
      for (final song in songs) {
        if (onlyMatched && _scoreCandidate(music, song) < _minMatchScore) {
          continue;
        }
        final key = _sourceKey(song, seqIndex);
        if (candidates.containsKey(key)) continue;
        candidates[key] = song;
        seqIndex++;
        if (!sourceOrder.contains(song.source)) sourceOrder.add(song.source);
        sources.add(
          LyricSource(
            id: key,
            name: '${song.source.label} - ${song.artistTitle()}',
          ),
        );
      }
    }

    LyricsPayload? autoPayload;
    try {
      // 主关键字先剥掉 B 站标题噪音再搜。
      final primaryKeyword = _primarySearchKeyword(music);
      var results = await finder.searchSongs(
        SearchQuery(
          keyword: primaryKeyword,
          searchType: SearchType.song,
          durationMs: durationMs > 0 ? durationMs : null,
        ),
      );
      registerSongs(results.itemsList);

      // 候选打分只把真正像目标曲目的候选拿去取词。清理后的主关键字若
      // 一条都匹配不上再退回「原始标题 + UP 主」兜底重搜一次。
      var ranked = _rankCandidates(music, candidates);
      if (ranked.isEmpty) {
        final fallbackKeyword = _fallbackSearchKeyword(music);
        if (fallbackKeyword.isNotEmpty && fallbackKeyword != primaryKeyword) {
          try {
            results = await finder.searchSongs(
              SearchQuery(
                keyword: fallbackKeyword,
                searchType: SearchType.song,
                durationMs: durationMs > 0 ? durationMs : null,
              ),
            );
            registerSongs(results.itemsList, onlyMatched: true);
            ranked = _rankCandidates(music, candidates);
          } catch (e) {
            debugPrint('[LyricsService] fallback search failed: $e');
          }
        }
      }
      debugPrint(
        '[LyricsService] candidates=${candidates.length} '
        'matched=${ranked.length} keyword="$primaryKeyword" '
        '(${music.title} - ${music.artist.displayName})',
      );

      // 按 source 分组（组内已按匹配分从高到低）。每个源优先取最高分
      // 候选，取词失败时最多再试后面 2 个高分候选（对齐 LDDC 的重试策略）。
      final bySource = <Source, List<_ScoredCandidate>>{};
      for (final scored in ranked) {
        bySource.putIfAbsent(scored.song.source, () => []).add(scored);
      }
      final orderedSources = bySource.keys.toList()
        ..sort((a, b) {
          final cmp = bySource[b]!.first.score.compareTo(
            bySource[a]!.first.score,
          );
          if (cmp != 0) return cmp;
          final priority = _sourcePriority(a).compareTo(_sourcePriority(b));
          return priority != 0
              ? priority
              : sourceOrder.indexOf(a).compareTo(sourceOrder.indexOf(b));
        });

      final successes = <_SuccessPick>[];
      for (final source in orderedSources) {
        final group = bySource[source]!;
        var attempts = 0;
        for (final scored in group) {
          if (attempts >= 3 || scored.score < _minMatchScore) break;
          attempts++;
          Lyrics? lyrics;
          try {
            // 不传 durationMs：候选 SongInfo 自带平台侧时长，用它匹配平台歌词。
            lyrics = await finder.fetchLyrics(song: scored.song);
          } catch (_) {
            lyrics = null;
          }
          if (lyrics == null) continue;
          final orig = lyrics[TrackNames.orig];
          if (orig == null || orig.isEmpty) continue;
          successes.add(
            _SuccessPick(
              sourceId: scored.key,
              song: scored.song,
              lyrics: lyrics,
              score: scored.score,
            ),
          );
          break;
        }
      }

      if (successes.isNotEmpty) {
        final best = _pickBestSuccess(successes);
        autoPayload = _buildPayload(
          best.lyrics,
          sourceId: best.sourceId,
          songKey: songKey,
        );
        // 手动切回这一来源时直接命中内存。
        _payloadMem['$songKey::${best.sourceId}'] = autoPayload;
      }

      _sourcesMem[songKey] = sources;
      if (autoPayload != null) {
        _payloadMem[songKey] = autoPayload;
        _failedAt.remove(songKey);
        // 先落盘再 notify，防止未落盘时触发读缓存。
        await _writeAutoPayloadCache(music, autoPayload);
      }
      await _writeSourcesCache(music, sources, candidates);
    } catch (e) {
      debugPrint('[LyricsService] prefetch failed: $e');
      if (sources.isEmpty) sources.add(localOption);
      _sourcesMem[songKey] = sources;
    }
    if (autoPayload == null) {
      // 没拿到歌词：进入冷却，阻断 notify → rebuild → 再搜索的风暴
      _failedAt[songKey] = DateTime.now();
    }
    debugPrint(
      '[LyricsService] prefetched: ${music.title} - ${music.artist.name}',
    );
    notifyListeners();
    return LyricsResult(sources: sources, autoPayload: autoPayload);
  }

  /// 某首曲目的候选表(可能为空)。
  Map<String, SongInfo> _candidatesOf(String songKey) =>
      _songBySourceId[songKey] ?? const <String, SongInfo>{};

  // ==================== 候选匹配与自动选源 ====================

  /// 低于此分视为「不是同一首」。
  static const double _minMatchScore = 55.0;

  List<_ScoredCandidate> _rankCandidates(
    Music music,
    Map<String, SongInfo> candidates,
  ) {
    final ranked = <_ScoredCandidate>[];
    var order = 0;
    for (final entry in candidates.entries) {
      final score = _scoreCandidate(music, entry.value);
      if (score >= _minMatchScore) {
        ranked.add(
          _ScoredCandidate(
            key: entry.key,
            song: entry.value,
            score: score,
            order: order,
          ),
        );
      }
      order++;
    }
    ranked.sort((a, b) {
      final cmp = b.score.compareTo(a.score);
      return cmp != 0 ? cmp : a.order.compareTo(b.order);
    });
    return ranked;
  }

  _SuccessPick _pickBestSuccess(List<_SuccessPick> successes) {
    var maxScore = successes.first.score;
    for (final item in successes) {
      if (item.score > maxScore) maxScore = item.score;
    }
    // 与 LDDC 一致：只保留最高分 15 分以内的结果再比歌词质量。
    final eligible = successes
        .where((item) => item.score >= maxScore - 15)
        .toList();
    eligible.sort((a, b) {
      final qa = _lyricsQuality(a.lyrics);
      final qb = _lyricsQuality(b.lyrics);
      if (qa.typeRank != qb.typeRank) {
        return qb.typeRank.compareTo(qa.typeRank);
      }
      if (qa.richness != qb.richness) {
        return qb.richness.compareTo(qa.richness);
      }
      final scoreCmp = b.score.compareTo(a.score);
      if (scoreCmp != 0) return scoreCmp;
      return _sourcePriority(a.song.source)
          .compareTo(_sourcePriority(b.song.source));
    });
    return eligible.first;
  }

  // 歌词质量持平时按 LDDC 的源优先级挑选，LRCLIB 放在最后兜底。
  int _sourcePriority(Source source) {
    switch (source) {
      case Source.qm:
        return 0;
      case Source.kg:
        return 1;
      case Source.ne:
        return 2;
      case Source.lrclib:
        return 3;
      default:
        return 4;
    }
  }

  ({int typeRank, int richness}) _lyricsQuality(Lyrics lyrics) {
    final origType = lyrics.types[TrackNames.orig];
    final typeRank = switch (origType) {
      LyricsType.verbatim => 3,
      LyricsType.lineByLine => 2,
      LyricsType.plainText => 1,
      _ => 0,
    };
    var richness = 0;
    final ts = lyrics[TrackNames.ts];
    if (ts != null && ts.isNotEmpty) richness += 2;
    final roma = lyrics[TrackNames.roma];
    if (roma != null && roma.isNotEmpty) richness += 1;
    return (typeRank: typeRank, richness: richness);
  }

  double _scoreCandidate(Music music, SongInfo song) {
    final titleScore = _titleScore(music, song);
    final artistScore = _artistScore(music, song);
    var score = titleScore * 0.8 + artistScore * 0.2;
    if (titleScore < 30) score -= 25;
    score -= _variantPenalty(music.title, song);
    score -= _durationPenalty(music, song);
    return score.clamp(0.0, 100.0).toDouble();
  }

  double _titleScore(Music music, SongInfo song) {
    final target = _TargetTitle.parse(music.title, music.artist.displayName);
    if (target.full.isEmpty) return 0;
    final rawCandidate = (song.title != null && song.title!.trim().isNotEmpty)
        ? song.title!
        : song.fullTitle;
    if (rawCandidate.trim().isEmpty) return 0;
    final base = _baseTitle(rawCandidate);
    if (base.isEmpty) return 0;
    if (base == target.full ||
        base == target.cleanFull ||
        base == target.core) {
      return 100;
    }
    // 候选整串（含副标题）与目标完全一致时也算精确命中。
    final candidateFull = _normalizeCompact(song.fullTitle);
    final candidateCleanFull = _normalizeCompact(
      _stripTitleNoise(song.fullTitle),
    );
    if (candidateFull.isNotEmpty &&
        (candidateFull == target.full || candidateFull == target.core)) {
      return 100;
    }
    if (candidateCleanFull.isNotEmpty &&
        (candidateCleanFull == target.cleanFull ||
            candidateCleanFull == target.core)) {
      return 100;
    }
    // 候选主标题命中目标切出来的某个词（`歌手《歌名》`/`歌名 - 歌手`）。
    if (target.tokens.contains(base)) return 94;
    if (base.length >= 2 && target.core.contains(base)) return 94;
    if (target.core.length >= 2 && base.contains(target.core)) return 90;

    // 多词歌名顺序不同（`Yellow - Coldplay` vs `Coldplay - Yellow`）时
    // 词集合覆盖率比整串 bigram 更稳。
    var tokenCoverage = 0.0;
    if (target.tokens.isNotEmpty) {
      final candidateTokens = _titleTokens(_stripTitleNoise(rawCandidate));
      if (candidateTokens.isNotEmpty) {
        var matched = 0;
        for (final token in target.tokens) {
          if (candidateTokens.contains(token)) matched++;
        }
        tokenCoverage = matched / target.tokens.length;
      }
    }
    var bigram = _bigramSimilarity(base, target.core);
    if (target.cleanFull.isNotEmpty && target.cleanFull != target.core) {
      bigram = math.max(bigram, _bigramSimilarity(base, target.cleanFull));
    }
    if (target.full != target.cleanFull) {
      bigram = math.max(bigram, _bigramSimilarity(base, target.full));
    }
    final similarity = math.max(bigram, tokenCoverage * 0.92);
    return (similarity * 100).clamp(0.0, 100.0).toDouble();
  }

  double _artistScore(Music music, SongInfo song) {
    final names = song.artist?.names ?? const <String>[];
    if (names.isEmpty) return 50;
    final haystack = _normalizeCompact(
      '${music.artist.displayName} ${music.title}',
    );
    final uploader = _normalizeCompact(music.artist.displayName);
    for (final name in names) {
      final normalized = _normalizeCompact(name);
      if (normalized.isEmpty) continue;
      if (haystack.contains(normalized)) return 100;
      if (uploader.length >= 2 && normalized.contains(uploader)) return 100;
    }
    return 20;
  }

  /// 版本差异惩罚：原版或明确版本（比如live版）对版本不匹配搜索结果惩罚。
  double _variantPenalty(String targetTitle, SongInfo song) {
    final target = targetTitle.toLowerCase();
    final candidate = song.fullTitle.toLowerCase();
    var penalty = 0.0;
    var matchedSpecific = false;

    void apply(RegExp pattern, double weight) {
      final inCandidate = pattern.hasMatch(candidate);
      final inTarget = pattern.hasMatch(target);
      if (inCandidate && !inTarget) {
        penalty += weight;
      } else if (inTarget && !inCandidate) {
        penalty += 16;
      } else if (inTarget && inCandidate) {
        matchedSpecific = true;
      }
    }

    apply(_variantLive, 30);
    apply(_variantRemix, 26);
    apply(_variantCover, 35);
    apply(_variantInstrumental, 35);
    apply(_variantVocal, 28);
    apply(_variantFx, 22);
    apply(_variantShort, 22);

    // 语种版本逐词比对。
    for (final language in _languageVariants) {
      final inCandidate = candidate.contains(language);
      final inTarget = target.contains(language);
      if (inCandidate && !inTarget) {
        penalty += 22;
        break;
      }
      if (!inCandidate && inTarget) {
        final hasOtherLanguage = _languageVariants.any(
          (other) => other != language && candidate.contains(other),
        );
        if (!hasOtherLanguage) penalty += 16;
        break;
      }
    }

    // 女声/男声/童声/清唱这类同属 vocal 大类但互相不能顶替的标签。
    for (final vocal in _vocalVariants) {
      if (candidate.contains(vocal) && !target.contains(vocal)) {
        penalty += 22;
        break;
      }
    }

    // 通用「xxx版 / ver.」兜底。
    if (_genericVersion.hasMatch(candidate) &&
        !_genericVersion.hasMatch(target) &&
        !matchedSpecific) {
      penalty += 20;
    }
    return math.min(penalty, 42);
  }

  double _durationPenalty(Music music, SongInfo song) {
    final a = music.duration?.inMilliseconds;
    final b = song.duration;
    if (a == null || b == null || a <= 0 || b <= 0) return 0;
    final diff = (a - b).abs();
    if (diff <= 8000) return 0;
    // 只当排序信号：B 站视频常带片头片尾/剪辑，过重的时长惩罚会把
    // 冷门歌仅有的候选直接压到阈值以下。
    return (((diff - 8000) / 1000) * 0.4).clamp(0.0, 12.0).toDouble();
  }

  /// 搜索用主关键字：剥掉 B 站标题里的清晰度/修复/字幕/歌词等噪音并
  /// 拆掉装饰括号；UP 主只在像正常艺人名、且没在标题里重复出现时才拼上。
  String _primarySearchKeyword(Music music) {
    final cleaned = _cleanQueryTitle(music.title);
    final base = cleaned.isEmpty ? music.title.trim() : cleaned;
    if (base.isEmpty) return music.artist.displayName.trim();
    final uploader = _uploaderQueryTerm(music.artist.displayName, base);
    return uploader.isEmpty ? base : '$base $uploader';
  }

  String _uploaderQueryTerm(String uploader, String baseTitle) {
    final trimmed = uploader.trim();
    if (trimmed.isEmpty || trimmed == '未知艺术家') return '';
    if (_noisyUploader.hasMatch(trimmed)) return '';
    final baseCompact = _normalizeCompact(baseTitle);
    final chunks = _uploaderChunks(trimmed);
    if (chunks.isEmpty) return '';
    // 标题里已经出现艺人名时再拼一遍只会给搜索加噪音。
    if (chunks.any((chunk) => baseCompact.contains(chunk))) return '';
    return trimmed;
  }

  String _fallbackSearchKeyword(Music music) {
    final title = music.title.trim();
    final artist = music.artist.displayName.trim();
    if (title.isEmpty) return artist;
    if (artist.isEmpty) return title;
    return '$title $artist';
  }
  // ==================== 缓存清理 ====================

  /// 清空歌词缓存（磁盘 + 内存），供设置页「数据管理」的入口调用。
  ///
  /// 两层都要清：磁盘层决定下次冷启动是否重新联网搜索，内存层
  /// ([_payloadMem] / [_sourcesMem] / [_songBySourceId]) 决定本次会话是否
  /// 重新搜索。失败冷却 ([_failedAt]) 一并清掉，让清完能立刻重试。
  ///
  /// 清完 [notifyListeners]：`lyricsRevisionProvider` 重建 → 当前曲目重新走
  /// 一遍 `lyricsFor` → 缓存已空则重新搜索。因此不拦截仍在途的任务：它们返回
  /// 的是清空之后才拿到的新数据，允许重新写回缓存（否则同一首歌要白搜两轮）。
  Future<void> clearCache() async {
    _payloadMem.clear();
    _sourcesMem.clear();
    _songBySourceId.clear();
    _failedAt.clear();
    // 置空后同一首歌的下一次切歌事件会重新预热
    _prefetchKey = null;
    await cache.emptyCache();
    notifyListeners();
  }

  // ==================== key 与缓存文件 ====================

  /// 曲目唯一键：(bvid, cid)。id 缺失时退化为标题指纹。
  ///
  /// 既是缓存 / in-flight 的 key，也随 [LyricsPayload.songKey] 交给 UI 做
  /// 载荷归属校验；detail_page 等消费方直接调用本静态方法保证一致。
  static String songKeyOf(Music m) {
    if (m.id.isNotEmpty) return '${m.id}:${m.cid}';
    return musicIdentityOf(m);
  }

  /// 与分P无关的曲目身份：bvid；id 缺失时退化为标题指纹。
  ///
  /// 给「手动歌词来源」的作用域判定用（`LyricSelection`）：曲中 `ensureCid`
  /// 回填 cid 会让 [songKeyOf] 变（`BV1xx:` → `BV1xx:12345`），但曲目身份
  /// 不该跟着变，否则用户刚选的来源会在回填那一刻失效。
  static String musicIdentityOf(Music m) {
    if (m.id.isNotEmpty) return m.id;
    return 't:${m.title}|${m.artist.displayName}|${m.duration?.inSeconds ?? 0}';
  }

  String _sourceKey(SongInfo song, int index) {
    final id = song.id ?? song.mid ?? song.hash;
    if (id != null) return '${song.source.name}:$id';
    return '${song.source.name}:$index';
  }

  String _payloadCacheKey(Music m) => 'lyrics:payload:${songKeyOf(m)}';
  String _sourcesCacheKey(Music m) => 'lyrics:sources:${songKeyOf(m)}';

  /// 手动选源的载荷缓存 key。
  String _sourceCacheKey(Music m, String sourceId) =>
      'lyrics:src2:${songKeyOf(m)}:$sourceId';

  Future<LyricsPayload?> _readAutoPayloadCache(Music music) async {
    try {
      final info = await cache.getFileFromCache(_payloadCacheKey(music));
      if (info == null) return null;
      final file = info.file;
      if (!await file.exists()) return null;
      final raw = await file.readAsString();
      final payload = _decodePayload(raw);
      // 旧版本缓存没有 songKey 字段，按读取目标补戳
      if (payload != null && payload.songKey.isEmpty) {
        return LyricsPayload(
          sourceId: payload.sourceId,
          document: payload.document,
          offsetMs: payload.offsetMs,
          songKey: songKeyOf(music),
        );
      }
      return payload;
    } catch (_) {
      return null;
    }
  }

  Future<void> _writeAutoPayloadCache(
    Music music,
    LyricsPayload payload,
  ) async {
    try {
      final raw = jsonEncode(_encodePayload(payload));
      final bytes = Uint8List.fromList(utf8.encode(raw));
      await cache.putFile(
        _payloadCacheKey(music),
        bytes,
        fileExtension: 'json',
      );
    } catch (e) {
      debugPrint('[LyricsService] write payload cache failed: $e');
    }
  }

  Future<LyricsPayload?> _readPayloadCacheFile(
    Music music,
    String sourceId,
  ) async {
    try {
      final info = await cache.getFileFromCache(
        _sourceCacheKey(music, sourceId),
      );
      if (info == null) return null;
      final file = info.file;
      if (!await file.exists()) return null;
      final raw = await file.readAsString();
      final payload = _decodePayload(raw);
      // 旧版本缓存没有 songKey 字段，按读取目标补戳
      if (payload != null && payload.songKey.isEmpty) {
        return LyricsPayload(
          sourceId: payload.sourceId,
          document: payload.document,
          offsetMs: payload.offsetMs,
          songKey: songKeyOf(music),
        );
      }
      return payload;
    } catch (_) {
      return null;
    }
  }

  Future<void> _writePayloadCacheFile(
    Music music,
    String sourceId,
    LyricsPayload payload,
  ) async {
    try {
      final raw = jsonEncode(_encodePayload(payload));
      final bytes = Uint8List.fromList(utf8.encode(raw));
      await cache.putFile(
        _sourceCacheKey(music, sourceId),
        bytes,
        fileExtension: 'json',
      );
    } catch (e) {
      debugPrint('[LyricsService] write per-source cache failed: $e');
    }
  }

  Future<({List<LyricSource> sources, Map<String, SongInfo> candidates})?>
  _readSourcesCache(Music music) async {
    try {
      final info = await cache.getFileFromCache(_sourcesCacheKey(music));
      if (info == null) return null;
      final file = info.file;
      if (!await file.exists()) return null;
      final raw = await file.readAsString();
      final list = (jsonDecode(raw) as List).cast<Object?>();
      final sources = <LyricSource>[];
      final candidates = <String, SongInfo>{};
      for (final entry in list.whereType<Map>()) {
        final id = entry['id']?.toString() ?? '';
        final name = entry['name']?.toString() ?? '';
        sources.add(LyricSource(id: id, name: name));
        final songJson = entry['song'];
        if (songJson is Map) {
          try {
            candidates[id] = SongInfo.fromJson(
              songJson.cast<String, Object?>(),
            );
          } catch (_) {
            // 旧缓存 / 字段损坏的候选跳过，不影响来源列表本身。
          }
        }
      }
      return (sources: sources, candidates: candidates);
    } catch (_) {
      return null;
    }
  }

  Future<void> _writeSourcesCache(
    Music music,
    List<LyricSource> sources,
    Map<String, SongInfo> candidates,
  ) async {
    try {
      final raw = jsonEncode([
        for (final s in sources)
          {
            'id': s.id,
            'name': s.name,
            if (candidates[s.id] != null) 'song': candidates[s.id]!.toJson(),
          },
      ]);
      final bytes = Uint8List.fromList(utf8.encode(raw));
      await cache.putFile(
        _sourcesCacheKey(music),
        bytes,
        fileExtension: 'json',
      );
    } catch (e) {
      debugPrint('[LyricsService] write sources cache failed: $e');
    }
  }

  // ==================== Payload 序列化 ====================

  /// 载荷缓存版本。
  ///
  /// 2 = lyrics_now 0.3.1 起不再给普通 LRC 伪造行结束时间。
  /// 旧版普通 LRC 缓存直接 free 了。
  /// 3 = 歌词匹配/搜索策略重做（标题去噪 + 版本惩罚 + NE 取词修复），
  /// 之前的行级自动选源结果可能贴了版本不对的歌，按旧格式丢弃重搜；
  /// 带逐字时间的载荷仍兼容。
  static const int payloadCacheVersion = 3;

  Map<String, Object?> _encodePayload(LyricsPayload payload) {
    return {
      'v': payloadCacheVersion,
      'sourceId': payload.sourceId,
      'offsetMs': payload.offsetMs,
      'songKey': payload.songKey,
      // 键名沿用旧缓存里的 'model'，避免升级后整库歌词缓存失效。
      'model': _encodeDocument(payload.document),
    };
  }

  LyricsPayload? _decodePayload(String raw) {
    try {
      final map = jsonDecode(raw) as Map<String, Object?>;
      final documentJson = map['model'];
      if (documentJson is! Map) return null;
      final document = _decodeDocument(documentJson.cast<String, Object?>());
      // 没有版本号的是 v1 缓存。
      final version = (map['v'] as num?)?.toInt() ?? 1;
      if (version < payloadCacheVersion && _lacksWordTimings(document)) {
        return null;
      }
      return LyricsPayload(
        sourceId: map['sourceId']?.toString() ?? '',
        offsetMs: (map['offsetMs'] as num?)?.toInt() ?? 0,
        songKey: map['songKey']?.toString() ?? '',
        document: document,
      );
    } catch (_) {
      return null;
    }
  }

  /// 整篇没有任何逐字时间，即普通 LRC 转出来的文档。
  static bool _lacksWordTimings(LyricDocument document) =>
      document.lines.every((line) => line.words == null || line.words!.isEmpty);

  Map<String, Object?> _encodeDocument(LyricDocument document) {
    return {
      'tags': document.tags,
      'offset': document.offset.inMilliseconds,
      'lines': [for (final l in document.lines) _encodeLine(l)],
    };
  }

  LyricDocument _decodeDocument(Map<String, Object?> json) {
    final tags = (json['tags'] as Map?)?.cast<String, String>() ?? const {};
    final rawLines = (json['lines'] as List?) ?? const [];
    final lines = <LyricLine>[
      for (final l in rawLines.whereType<Map>())
        _decodeLine(l.cast<String, Object?>()),
    ];
    return LyricDocument(
      tags: Map<String, String>.from(tags),
      // 旧缓存没有 offset 字段：传 null 让文档按 tags['offset'] 解析，
      // 与新抓取的歌词保持一致（显式传 0 会把标签偏移吃掉）。
      offset: json['offset'] == null
          ? null
          : Duration(milliseconds: (json['offset'] as num).toInt()),
      lines: lines,
    );
  }

  Map<String, Object?> _encodeLine(LyricLine line) {
    return {
      'start': line.start.inMilliseconds,
      if (line.end != null) 'end': line.end!.inMilliseconds,
      'text': line.text,
      'words': [
        for (final w in line.words ?? const <LyricWord>[]) _encodeWord(w),
      ],
      if (line.translation != null) 'translation': line.translation,
    };
  }

  LyricLine _decodeLine(Map<String, Object?> json) {
    return LyricLine(
      start: Duration(milliseconds: (json['start'] as num?)?.toInt() ?? 0),
      end: (json['end'] as num?) == null
          ? null
          : Duration(milliseconds: (json['end'] as num).toInt()),
      text: json['text']?.toString() ?? '',
      words: [
        for (final w in ((json['words'] as List?) ?? const []).whereType<Map>())
          _decodeWord(w.cast<String, Object?>()),
      ],
      translation: json['translation'] as String?,
    );
  }

  Map<String, Object?> _encodeWord(LyricWord word) {
    return {
      'start': word.start.inMilliseconds,
      if (word.end != null) 'end': word.end!.inMilliseconds,
      'text': word.text,
    };
  }

  LyricWord _decodeWord(Map<String, Object?> json) {
    return LyricWord(
      text: json['text']?.toString() ?? '',
      start: Duration(milliseconds: (json['start'] as num?)?.toInt() ?? 0),
      end: (json['end'] as num?) == null
          ? null
          : Duration(milliseconds: (json['end'] as num).toInt()),
    );
  }

  // ==================== LyricDocument 构造 ====================

  /// 普通 LRC 的行结束时间上限。
  ///
  /// 普通 LRC 只有行起点，没有真实行时长。lyrics_now 会把「结束时间未知」的
  /// 行截到这个上限，剩下的空白才留得下器乐间奏。这里取上游默认的 8 秒。
  static const int _maxLineDurationMs = 8000;

  LyricsPayload _buildPayload(
    Lyrics lyrics, {
    required String sourceId,
    required String songKey,
  }) {
    // `toFullTimestamp` 会把每轨的 types 改写成 verbatim，所以必须在转换前取。
    final keepsWordTiming =
        lyrics.types[TrackNames.orig] == LyricsType.verbatim;
    final shifted = lyrics.addOffset(0);
    final fs = shifted.toFullTimestamp(
      durationMs: lyrics.inferredDuration,
      maxLineDurationMs: _maxLineDurationMs,
    );
    final document = _toLyricDocument(fs, keepsWordTiming: keepsWordTiming);
    return LyricsPayload(
      sourceId: sourceId,
      document: document,
      songKey: songKey,
    );
  }

  /// 转成 `flutter_lyric` 的文档。
  ///
  /// [keepsWordTiming] 为 false 时丢掉 `words`：普通 LRC 在 lyrics_now 里每行
  /// 只有一个「覆盖整行」的合成 word，带上去 4.x 就不会再按字素簇切分，
  /// 逐字上弹会退化成整行一起弹。只有 verbatim（QRC/KRC/YRC、增强 LRC）
  /// 的真逐字时间才值得保留。
  LyricDocument _toLyricDocument(
    FSLyrics lyrics, {
    required bool keepsWordTiming,
  }) {
    final orig = lyrics[TrackNames.orig];
    final ts = lyrics[TrackNames.ts];
    if (orig == null) return LyricDocument(lines: const []);

    final lines = <LyricLine>[];
    for (var i = 0; i < orig.length; i++) {
      final ol = orig[i];
      final tl = (ts != null && i < ts.length) ? ts[i] : null;
      final words = keepsWordTiming
          ? ol.words
                .map(
                  (w) => LyricWord(
                    text: w.text,
                    start: w.startDuration,
                    end: w.endDuration,
                  ),
                )
                .toList(growable: false)
          : null;
      lines.add(
        LyricLine(
          start: ol.startDuration,
          end: ol.endDuration,
          text: ol.text,
          words: words,
          translation: (tl != null && tl.text.isNotEmpty) ? tl.text : null,
        ),
      );
    }

    return LyricDocument(
      tags: Map<String, String>.from(lyrics.tags),
      lines: lines,
    );
  }
}

// ==================== 标题归一化 / 噪音清理 ====================

class _TargetTitle {
  const _TargetTitle({
    required this.full,
    required this.cleanFull,
    required this.core,
    required this.tokens,
  });

  factory _TargetTitle.parse(String title, String uploader) {
    final full = _normalizeCompact(title);
    final noNoise = _stripTitleNoise(title);
    final cleanFull = _normalizeCompact(noNoise);
    final withoutUploader = _removeUploader(noNoise, uploader);
    final coreRaw = withoutUploader.trim().isEmpty ? noNoise : withoutUploader;
    var core = _normalizeCompact(coreRaw);
    if (core.isEmpty) core = cleanFull.isEmpty ? full : cleanFull;
    var tokens = _titleTokens(coreRaw);
    if (tokens.isEmpty && cleanFull.isNotEmpty) {
      tokens = _titleTokens(noNoise);
    }
    return _TargetTitle(
      full: full,
      cleanFull: cleanFull.isEmpty ? full : cleanFull,
      core: core,
      tokens: tokens,
    );
  }

  /// 原始标题的紧凑归一化串。
  final String full;

  /// 去掉噪音装饰后的紧凑串（保留版本标注，如 Live/钢琴）。
  final String cleanFull;

  /// 再去掉 UP 主名字后的核心串，用于包含/相似度判断。
  final String core;

  /// 目标标题切出的词，用于 `歌手《歌名》` / `歌名 - 歌手` 的命中。
  final List<String> tokens;
}

const List<String> _languageVariants = <String>[
  '粤语',
  '国语',
  '英文',
  '英语',
  '日语',
  '日文',
  '韩语',
  '韩文',
  '中文',
];

const List<String> _vocalVariants = <String>[
  '女声',
  '女版',
  '男声',
  '男版',
  '童声',
  '清唱',
];

final RegExp _variantLive = RegExp(
  r'(?<![a-z0-9])(?:live|first\s*take)(?![a-z0-9])|现场|演唱会|演唱會|巡演',
  caseSensitive: false,
);

final RegExp _variantRemix = RegExp(
  r'(?<![a-z0-9])(?:dj|remix|remixed|bootleg|mashup|medley|mix|remake|edit)(?![a-z0-9])'
  r'|串烧|组曲|电音|舞曲|慢摇|重制|重生版',
  caseSensitive: false,
);

final RegExp _variantCover = RegExp(
  r'(?<![a-z0-9])cover(?![a-z0-9])|翻唱|翻自|原唱|翻奏|改编',
  caseSensitive: false,
);

final RegExp _variantInstrumental = RegExp(
  r'(?<![a-z0-9])(?:inst|instrumental|off\s*vocal|offvocal|karaoke|acoustic|piano|guitar|violin|music\s*box|lullaby)(?![a-z0-9])'
  r'|钢琴|小提琴|吉他|演奏|伴奏|纯音乐|消音|不插电|八音盒|助眠|催眠|治愈|轻音乐',
  caseSensitive: false,
);

final RegExp _variantVocal = RegExp(
  r'女声|女版|男声|男版|童声|清唱|(?<![a-z0-9])a\s*capp?ella(?![a-z0-9])',
  caseSensitive: false,
);

final RegExp _variantFx = RegExp(
  r'3d|8d|环绕|沉浸|(?<![a-z0-9])(?:slowed|reverb|sped\s*up|nightcore|reworked)(?![a-z0-9])',
  caseSensitive: false,
);

final RegExp _variantShort = RegExp(
  r'试听|片段|短版|(?<![a-z0-9])(?:short\s*ver|tv\s*size|tv\s*ver|cut|demo)(?![a-z0-9])',
  caseSensitive: false,
);

final RegExp _genericVersion = RegExp(
  r'版|(?<![a-z0-9])(?:ver\.?|version)(?![a-z0-9])',
  caseSensitive: false,
);

const Set<String> _uploaderStopTokens = <String>{
  'music',
  'official',
  'channel',
  'mv',
  'pv',
  'video',
  'bilibili',
  '音乐',
  '音乐站',
  '音乐馆',
  '搬运',
  '搬运工',
  '官方',
  '频道',
  '视频',
  '歌单',
  '电台',
  '收藏',
  '字幕',
  '字幕组',
  '中字',
};

final RegExp _noisyUploader = RegExp(
  r'搬运|转载|收藏|歌单|电台|字幕|剪辑|混剪|视频|频道|音乐|官方|'
  r'(?<![a-z])(?:live|mv|pv|official|channel|music)(?![a-z])',
  caseSensitive: false,
);

final RegExp _uploaderChunk = RegExp(
  r'[a-z0-9]+|[\u3040-\u30ff\u3400-\u9fff\uac00-\ud7af]+',
);

List<String> _uploaderChunks(String uploader) {
  final out = <String>[];
  for (final match in _uploaderChunk.allMatches(uploader.toLowerCase())) {
    final chunk = _normalizeCompact(match.group(0)!);
    if (chunk.length < 2) continue;
    if (_uploaderStopTokens.contains(chunk)) continue;
    if (!out.contains(chunk)) out.add(chunk);
  }
  return out;
}

String _removeUploader(String title, String uploader) {
  var working = title;
  for (final chunk in _uploaderChunks(uploader)) {
    final isAscii = RegExp(r'^[a-z0-9]+$').hasMatch(chunk);
    final pattern = isAscii
        ? RegExp(
            '(?<![a-z0-9])${RegExp.escape(chunk)}(?![a-z0-9])',
            caseSensitive: false,
          )
        : RegExp(RegExp.escape(chunk), caseSensitive: false);
    working = working.replaceAll(pattern, ' ');
  }
  return working;
}

// 括号内命中这些词说明整块都是视频装饰信息，不是歌名/版本标注。
const String _noiseContentSource =
    r'4k|8k|1080|2160|720|60fps|fps|hdr|hi[-\s]?res|hires|flac|修复|高清|超清|无损|高音质|画质|'
    r'动态歌词|歌词|字幕|中字|中译|中日|中英|双语|搬运|转载|收藏|完整版|纯享|蓝光|官方|'
    r'bilibili|official|music\s*video|video|mv|pv|lyrics?';

final RegExp _noiseContent = RegExp(_noiseContentSource, caseSensitive: false);

final List<RegExp> _noiseBracketPatterns = <RegExp>[
  RegExp(r'【([^【】]*)】'),
  RegExp(r'\[([^\[\]]*)\]'),
  RegExp(r'［([^［］]*)］'),
  RegExp(r'\{([^{}]*)\}'),
  RegExp(r'〈([^〈〉]*)〉'),
  RegExp(r'<([^<>]*)>'),
  RegExp(r'（([^（）]*)）'),
  RegExp(r'\(([^()]*)\)'),
];

final RegExp _globalNoise = RegExp(
  r'4k修复|8k修复|画质修复|高清修复|超清修复|动态歌词|歌词版|中文字幕|中英字幕|中日字幕|双语字幕|完整版|高清版|超清版|纯享版|'
  r'官方\s*(?:mv|pv|视频)|官方版|'
  r'(?<![a-z0-9])(?:4k|8k|1080p|2160p|720p|60fps|hdr|hi[-\s]?res|hires|flac|official(?:\s+music)?\s+video|music\s+video|mv|pv|lyrics?)(?![a-z0-9])',
  caseSensitive: false,
);

final RegExp _spaceRun = RegExp(r'\s+');
final RegExp _queryBrackets = RegExp(r'[【】\[\]［］（）()《》〈〉「」『』{}<>]');
final RegExp _edgeSeparators = RegExp(
  r'^[\s\-–—|｜/·・,，、:：]+|[\s\-–—|｜/·・,，、:：]+$',
);

/// 剥掉视频标题里的清晰度/字幕/歌词/官方MV 等装饰，保留《歌名》与
/// 括号里的版本标注；用于搜索关键字与目标标题的核心比较。
String _stripTitleNoise(String title) {
  var working = title.trim();
  for (var pass = 0; pass < 3; pass++) {
    var changed = false;
    for (final pattern in _noiseBracketPatterns) {
      working = working.replaceAllMapped(pattern, (match) {
        final content = match.group(1) ?? '';
        if (_noiseContent.hasMatch(content)) {
          changed = true;
          return ' ';
        }
        return match.group(0)!;
      });
    }
    if (!changed) break;
  }
  working = working.replaceAll(_globalNoise, ' ');
  return working.replaceAll(_spaceRun, ' ').trim();
}

String _cleanQueryTitle(String title) {
  var cleaned = _stripTitleNoise(title);
  cleaned = cleaned.replaceAll(_queryBrackets, ' ');
  cleaned = cleaned.replaceAll(_spaceRun, ' ').trim();
  cleaned = cleaned.replaceAll(_edgeSeparators, '').trim();
  return cleaned;
}

final List<RegExp> _titleBrackets = <RegExp>[
  RegExp(r'《([^《》]*)》'),
  RegExp(r'「([^「」]*)」'),
  RegExp(r'『([^『』]*)』'),
];

final RegExp _tokenSeparator = RegExp(
  r'[\s\-–—_/\\|｜·・,，、;；:：()（）\[\]【】{}《》〈〉「」『』<>]+',
);

List<String> _titleTokens(String raw) {
  var cleaned = _stripTitleNoise(raw);
  for (final pattern in _titleBrackets) {
    cleaned = cleaned.replaceAllMapped(
      pattern,
      (match) => ' ${match.group(1) ?? ''} ',
    );
  }
  final tokens = <String>[];
  for (final part in cleaned.split(_tokenSeparator)) {
    final normalized = _normalizeCompact(part);
    if (normalized.isNotEmpty) tokens.add(normalized);
  }
  return tokens.toSet().toList(growable: false);
}

final RegExp _stripMetaBrackets = RegExp(
  r'\([^)]*\)|（[^）]*）|\[[^\]]*\]|［[^］]*］|【[^】]*】|\{[^}]*\}|<[^>]*>|〈[^〉]*〉',
);

final RegExp _titleSuffix = RegExp(
  r'\s*[-–—]\s*(?:from\b|live\b|remix\b|remake\b|ver\.?\b|version\b|tv\b|inst\b|instrumental\b|off\s*vocal\b).*$',
  caseSensitive: false,
);

String _baseTitle(String raw) {
  var working = raw.trim();
  for (var i = 0; i < 3; i++) {
    final next = working.replaceAll(_stripMetaBrackets, ' ');
    if (next == working) break;
    working = next;
  }
  working = working.replaceAll(_titleSuffix, '');
  working = _stripTitleNoise(working);
  final normalized = _normalizeCompact(working);
  return normalized.isEmpty ? _normalizeCompact(raw) : normalized;
}

String _normalizeCompact(String input) {
  final buffer = StringBuffer();
  for (final rune in input.runes) {
    var c = rune;
    if (c == 0x3000) {
      c = 0x20;
    } else if (c >= 0xFF01 && c <= 0xFF5E) {
      c -= 0xFEE0;
    }
    if (c >= 0x41 && c <= 0x5A) c += 0x20;
    final keep =
        (c >= 0x30 && c <= 0x39) ||
        (c >= 0x61 && c <= 0x7A) ||
        (c >= 0x00C0 && c <= 0x024F) ||
        (c >= 0x0370 && c <= 0x052F) ||
        (c >= 0x3040 && c <= 0x30FF) ||
        (c >= 0x3400 && c <= 0x9FFF) ||
        (c >= 0xAC00 && c <= 0xD7AF) ||
        (c >= 0xF900 && c <= 0xFAFF);
    if (keep) buffer.writeCharCode(c);
  }
  return buffer.toString();
}

double _bigramSimilarity(String a, String b) {
  if (a == b) return 1;
  if (a.isEmpty || b.isEmpty) return 0;
  final bigrams = <String>{};
  for (var i = 0; i < a.length - 1; i++) {
    bigrams.add(a.substring(i, i + 2));
  }
  if (bigrams.isEmpty) return 0;
  var overlap = 0;
  for (var i = 0; i < b.length - 1; i++) {
    if (bigrams.remove(b.substring(i, i + 2))) overlap++;
  }
  return 2.0 *
      overlap /
      (a.length + b.length - 2) *
      (math.min(a.length, b.length) / math.max(a.length, b.length));
}

class _ScoredCandidate {
  const _ScoredCandidate({
    required this.key,
    required this.song,
    required this.score,
    required this.order,
  });

  final String key;
  final SongInfo song;
  final double score;
  final int order;
}

class _SuccessPick {
  const _SuccessPick({
    required this.sourceId,
    required this.song,
    required this.lyrics,
    required this.score,
  });

  final String sourceId;
  final SongInfo song;
  final Lyrics lyrics;
  final double score;
}
