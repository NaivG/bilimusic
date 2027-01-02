import 'dart:io';

import 'package:flutter/foundation.dart' show debugPrint;

/// 本地音频缓存 key 的规范化与解析。
///
/// 统一格式：
///   * 默认分 P（无 cid 或 cid == pages[0].cid）：`<bvid>_q<qualityId>_default`
///   * 指定分 P：`<bvid>_<cid>_q<qualityId>`
///
/// 同时兼容旧格式：`<bvid>_q<quality>`（无 cid）、`<bvid>_nocid_q<quality>`
/// 与 `<bvid>_<cid>_q<quality>`。
class LocalMediaKeys {
  const LocalMediaKeys._();

  static const Map<String, int> qualityRank = {
    '30216': 1, // 64K
    '30232': 2, // 132K
    '30280': 3, // 192K
    '30250': 4, // 杜比全景声
    '30251': 5, // Hi-Res 无损
  };

  /// 判断当前请求是否指向视频的默认分 P（第一 P）。
  ///
  /// 无 cid 或分 P 索引为 0 时视为默认分 P；已知完整分 P 列表时还要求
  /// cid 与首页 cid 一致，避免分 P 索引缺失时把其它分 P 误判成默认分 P。
  static bool isDefaultPage({
    required String cid,
    String? defaultCid,
    int currentPageIndex = 0,
  }) {
    if (cid.isEmpty) return true;
    if (currentPageIndex != 0) return false;
    final firstCid = defaultCid ?? '';
    if (firstCid.isEmpty) return true;
    return cid == firstCid;
  }

  static String cacheKeyFor(
    String bvid,
    String cid,
    String qualityId, {
    String? defaultCid,
    bool isDefaultPage = false,
  }) {
    final safeBvid = _sanitize(bvid);
    final safeCid = _sanitize(cid);
    final safeQuality = _sanitize(qualityId);
    final firstCid = _sanitize(defaultCid ?? '');
    final defaultKey =
        isDefaultPage ||
        safeCid.isEmpty ||
        (firstCid.isNotEmpty && safeCid == firstCid);
    if (defaultKey) {
      final suffix = '_q${safeQuality}_default';
      final prefix = _clampPrefix(safeBvid, 120 - suffix.length);
      return '$prefix$suffix';
    }
    final suffix = '_${safeCid}_q$safeQuality';
    final prefix = _clampPrefix(safeBvid, 120 - suffix.length);
    return '$prefix$suffix';
  }

  static String _sanitize(String value) =>
      value.replaceAll(RegExp(r'[^A-Za-z0-9._-]'), '_');

  static String _clampPrefix(String prefix, int maxLength) {
    if (maxLength <= 0) return prefix;
    if (prefix.length <= maxLength) return prefix;
    return prefix.substring(0, maxLength);
  }

  static ParsedLocalKey? parse(String key) {
    final defaultMatch = RegExp(r'^([A-Za-z0-9]+)_q([A-Za-z0-9]+)_default$')
        .firstMatch(key);
    if (defaultMatch != null) {
      return ParsedLocalKey(
        bvid: defaultMatch.group(1)!,
        cid: null,
        qualityId: defaultMatch.group(2)!,
        isDefault: true,
        isLegacy: false,
      );
    }
    final match = RegExp(r'^([A-Za-z0-9]+)_([A-Za-z0-9]+)_q([A-Za-z0-9]+)$')
        .firstMatch(key);
    if (match != null) {
      final cidPart = match.group(2)!;
      return ParsedLocalKey(
        bvid: match.group(1)!,
        cid: cidPart == 'nocid' ? null : cidPart,
        qualityId: match.group(3)!,
        isDefault: cidPart == 'nocid',
        isLegacy: true,
      );
    }
    final legacy = RegExp(r'^([A-Za-z0-9]+)_q([A-Za-z0-9]+)$').firstMatch(key);
    if (legacy != null) {
      return ParsedLocalKey(
        bvid: legacy.group(1)!,
        cid: null,
        qualityId: legacy.group(2)!,
        isDefault: true,
        isLegacy: true,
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
    this.isDefault = false,
    this.isLegacy = false,
  });

  final String bvid;
  final String? cid;
  final String qualityId;
  final bool isDefault;
  final bool isLegacy;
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
    bool allowLowerQuality = false,
    bool isDefaultPage = false,
    String? defaultCid,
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

      final tier = _matchTier(
        requestIsDefault: isDefaultPage || cid.isEmpty,
        requestedCid: cid,
        defaultCid: defaultCid,
        parsed: parsed,
      );
      // 默认分 P 与非默认分 P 严格隔离：否则未缓存的新分 P 会复用旧分 P 音频。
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

  static const int _tierCanonicalDefault = 4;
  static const int _tierLegacyDefault = 3;
  static const int _tierLegacyDefaultCid = 2;
  static const int _tierExactCid = 4;
  static const int _tierMismatch = -1;

  int _matchTier({
    required bool requestIsDefault,
    required String requestedCid,
    required String? defaultCid,
    required ParsedLocalKey parsed,
  }) {
    if (requestIsDefault) {
      if (parsed.isDefault) {
        return parsed.isLegacy ? _tierLegacyDefault : _tierCanonicalDefault;
      }
      // 兼容旧版将默认分 P 以 cid 形式写入的 key。
      final legacyCid = (defaultCid != null && defaultCid.isNotEmpty)
          ? defaultCid
          : requestedCid;
      if (legacyCid.isNotEmpty && parsed.cid == legacyCid) {
        return _tierLegacyDefaultCid;
      }
      return _tierMismatch;
    }
    if (parsed.isDefault) return _tierMismatch;
    if (parsed.cid == requestedCid) return _tierExactCid;
    return _tierMismatch;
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
