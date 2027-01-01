import 'dart:io';

import 'package:flutter/foundation.dart' show debugPrint;

/// 本地音频缓存 key 的规范化与解析。
///
/// 统一格式：`<bvid>_<cid|nocid>_q<actualQualityId>`。
/// 同时兼容旧格式：`<bvid>_q<quality>`（无 cid）与 `<bvid>_<cid>_q<quality>`。
class LocalMediaKeys {
  const LocalMediaKeys._();

  static const Map<String, int> qualityRank = {
    '30216': 1, // 64K
    '30232': 2, // 132K
    '30280': 3, // 192K
    '30250': 4, // 杜比全景声
    '30251': 5, // Hi-Res 无损
  };

  static String cacheKeyFor(String bvid, String cid, String qualityId) {
    final cidPart = cid.isEmpty ? 'nocid' : cid;
    final raw = '${bvid}_${cidPart}_q$qualityId';
    final safe = raw.replaceAll(RegExp(r'[^A-Za-z0-9._-]'), '_');
    return safe.length <= 120 ? safe : safe.substring(0, 120);
  }

  static ParsedLocalKey? parse(String key) {
    final match = RegExp(r'^([A-Za-z0-9]+)_([A-Za-z0-9]+)_q([A-Za-z0-9]+)$')
        .firstMatch(key);
    if (match != null) {
      final cidPart = match.group(2)!;
      return ParsedLocalKey(
        bvid: match.group(1)!,
        cid: cidPart == 'nocid' ? null : cidPart,
        qualityId: match.group(3)!,
      );
    }
    final legacy = RegExp(r'^([A-Za-z0-9]+)_q([A-Za-z0-9]+)$').firstMatch(key);
    if (legacy != null) {
      return ParsedLocalKey(
        bvid: legacy.group(1)!,
        cid: null,
        qualityId: legacy.group(2)!,
      );
    }
    return null;
  }

  static int rankOf(String? qualityId) => qualityRank[qualityId ?? ''] ?? 0;
}

class ParsedLocalKey {
  const ParsedLocalKey({
    required this.bvid,
    required this.cid,
    required this.qualityId,
  });

  final String bvid;
  final String? cid;
  final String qualityId;
}

class LocalMediaHandle {
  const LocalMediaHandle({
    required this.bvid,
    required this.cid,
    required this.qualityId,
    required this.path,
    required this.bytes,
    required this.updatedAt,
  });

  final String bvid;
  final String? cid;
  final String? qualityId;
  final String path;
  final int bytes;
  final DateTime updatedAt;
}

typedef CacheEntryLister =
    Future<List<({String key, String path, int bytes, DateTime updatedAt})>>
    Function();
typedef StaleKeyRemover = Future<void> Function(String key);

/// 音乐临时缓存中的本地音频查询器。
///
/// 不持久化索引，直接以缓存目录的实际文件为真源；每次查询重新扫描
/// `musicCacheManager`，因此缓存写入、淘汰、清空都不会产生索引漂移。
class LocalMediaIndex {
  LocalMediaIndex({
    required CacheEntryLister listEntries,
    StaleKeyRemover? removeStale,
  }) : _listEntries = listEntries,
       _removeStale = removeStale;

  final CacheEntryLister _listEntries;
  final StaleKeyRemover? _removeStale;

  Future<LocalMediaHandle?> findForPlayback({
    required String bvid,
    String cid = '',
    String? preferredQualityId,
    bool allowLowerQuality = true,
  }) async {
    final List<({String key, String path, int bytes, DateTime updatedAt})>
    files;
    try {
      files = await _listEntries();
    } on Object catch (error) {
      debugPrint('[LocalMediaIndex] 扫描音乐缓存失败: $error');
      return null;
    }

    _ScoredCandidate? best;
    for (final file in files) {
      final parsed = LocalMediaKeys.parse(file.key);
      if (parsed == null || parsed.bvid != bvid) continue;

      final exists = await _isPlayable(file.path, file.bytes);
      if (!exists) {
        await _tryRemoveStale(file.key);
        continue;
      }

      if (!allowLowerQuality &&
          preferredQualityId != null &&
          LocalMediaKeys.rankOf(parsed.qualityId) <
              LocalMediaKeys.rankOf(preferredQualityId)) {
        continue;
      }

      final tier = _matchTier(requestedCid: cid, cachedCid: parsed.cid);
      // 已知目标分P时不允许命中同视频其它分P：否则未缓存的新分P会复用
      // 最早缓存的旧分P音频，表现为整段合集都在重复播放同一P。
      if (tier < 0) continue;
      final candidate = _ScoredCandidate(
        parsed: parsed,
        path: file.path,
        bytes: file.bytes,
        updatedAt: file.updatedAt,
        tier: tier,
        preferredQualityMatch:
            preferredQualityId != null && parsed.qualityId == preferredQualityId
            ? 1
            : 0,
      );
      if (best == null || candidate.isBetterThan(best)) best = candidate;
    }

    if (best == null) return null;
    return LocalMediaHandle(
      bvid: best.parsed.bvid,
      cid: best.parsed.cid,
      qualityId: best.parsed.qualityId,
      path: best.path,
      bytes: best.bytes,
      updatedAt: best.updatedAt,
    );
  }

  Future<bool> _isPlayable(String path, int reportedBytes) async {
    if (path.isEmpty) return false;
    try {
      final file = File(path);
      if (!await file.exists()) return false;
      final length = await file.length();
      return length > 0 && (reportedBytes <= 0 || length > 0);
    } on FileSystemException {
      return false;
    }
  }

  Future<void> _tryRemoveStale(String key) async {
    final remover = _removeStale;
    if (remover == null) return;
    try {
      await remover(key);
    } on Object {
      // 清理失败不影响取下一个候选。
    }
  }

  static const int _tierExactCid = 3;
  static const int _tierNoCid = 2;
  static const int _tierOtherCidWhenRequestedEmpty = 1;
  static const int _tierOtherCidMismatch = -1;

  int _matchTier({required String requestedCid, required String? cachedCid}) {
    final cached = cachedCid ?? '';
    if (requestedCid.isNotEmpty) {
      if (cached == requestedCid) return _tierExactCid;
      if (cached.isEmpty) return _tierNoCid;
      return _tierOtherCidMismatch;
    }
    if (cached.isEmpty) return _tierNoCid;
    return _tierOtherCidWhenRequestedEmpty;
  }
}

class _ScoredCandidate {
  const _ScoredCandidate({
    required this.parsed,
    required this.path,
    required this.bytes,
    required this.updatedAt,
    required this.tier,
    required this.preferredQualityMatch,
  });

  final ParsedLocalKey parsed;
  final String path;
  final int bytes;
  final DateTime updatedAt;
  final int tier;
  final int preferredQualityMatch;

  bool isBetterThan(_ScoredCandidate other) {
    if (tier != other.tier) return tier > other.tier;
    if (preferredQualityMatch != other.preferredQualityMatch) {
      return preferredQualityMatch > other.preferredQualityMatch;
    }
    final quality = LocalMediaKeys.rankOf(parsed.qualityId);
    final otherQuality = LocalMediaKeys.rankOf(other.parsed.qualityId);
    if (quality != otherQuality) return quality > otherQuality;
    return updatedAt.isAfter(other.updatedAt);
  }
}
