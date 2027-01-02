import 'package:bilimusic/domain/music.dart';

/// 本地音频缓存 key 的规范化与旧格式兼容。
///
/// 规范格式：
///   * 默认分 P：`<bvid>_<cid>_q<qualityId>_default`
///   * 指定分 P：`<bvid>_<cid>_q<qualityId>`
///
/// `<bvid>_<cid>_q<quality>`、`<bvid>_nocid_q<quality>`、
/// `<bvid>_q<quality>` 与 `<bvid>_q<quality>_default` 作为候选 key 兼容读取。
class LocalMediaKeys {
  const LocalMediaKeys._();

  static const String _noCid = 'nocid';

  /// 生成规范 key。默认分 P 带 `_default`，其它分 P 必须带 cid 隔离。
  static String cacheKeyFor(
    String bvid,
    String cid,
    String qualityId, {
    String? defaultCid,
    int currentPageIndex = 0,
  }) {
    final safeBvid = _sanitize(bvid);
    final safeCid = cid.isEmpty ? _noCid : _sanitize(cid);
    final safeQuality = _sanitize(qualityId);
    final firstCid = _sanitize(defaultCid ?? '');
    final isDefault =
        cid.isEmpty ||
        isDefaultPage(
          cid: cid,
          defaultCid: defaultCid,
          currentPageIndex: currentPageIndex,
        ) ||
        (firstCid.isNotEmpty && safeCid == firstCid);
    if (isDefault) {
      final suffix = '_${safeCid}_q${safeQuality}_default';
      final prefix = _clamp(safeBvid, 120 - suffix.length);
      return '$prefix$suffix';
    }
    final suffix = '_${safeCid}_q$safeQuality';
    final prefix = _clamp(safeBvid, 120 - suffix.length);
    return '$prefix$suffix';
  }

  /// 从 [Music] 与音质代码生成规范 key。
  ///
  /// [cid] 可传本次解析得到的真实 cid；缺省时退回曲目自身 cid / 首分 P cid。
  static String keyForMusic(Music music, String qualityId, {String? cid}) {
    final resolvedCid = cid != null && cid.isNotEmpty
        ? cid
        : initialCidOf(music);
    final defaultCid = music.pages.isNotEmpty ? music.pages.first.cid : null;
    return cacheKeyFor(
      music.id,
      resolvedCid,
      qualityId,
      defaultCid: defaultCid,
      currentPageIndex: music.currentPageIndex,
    );
  }

  /// 精确查询用的候选 key，规范 key 在前，兼容旧 key 在后。
  ///
  /// 非默认分 P 只查自己的 cid。
  static List<String> candidateKeysFor(Music music, String qualityId) {
    final cid = initialCidOf(music);
    final defaultCid = music.pages.isNotEmpty ? music.pages.first.cid : null;
    final isDefault = isDefaultPage(
      cid: cid,
      defaultCid: defaultCid,
      currentPageIndex: music.currentPageIndex,
    );
    final keys = <String>{keyForMusic(music, qualityId)};
    if (!isDefault) return keys.toList(growable: false);

    final safeBvid = _sanitize(music.id);
    final safeQuality = _sanitize(qualityId);
    final safeCid = cid.isEmpty ? _noCid : _sanitize(cid);
    if (cid.isNotEmpty) {
      // 旧版本默认分 P 的 key（没有 _default 标记）。
      keys.add('${safeBvid}_${safeCid}_q$safeQuality');
    } else {
      // 旧版本无 cid / nocid 写法；新写法应统一带真实 cid。
      keys.add('${safeBvid}_${_noCid}_q${safeQuality}_default');
      keys.add('${safeBvid}_${_noCid}_q$safeQuality');
    }
    keys.add('${safeBvid}_q${safeQuality}_default');
    keys.add('${safeBvid}_q$safeQuality');
    return keys.toList(growable: false);
  }

  /// 无 cid 时从缓存已有 key 中筛出该 bvid 默认分 P 的规范 key。
  ///
  /// 只认带 `_default` 标记且带真实 cid 的 key。
  static List<String> defaultKeysIn(
    Iterable<String> keys, {
    required String bvid,
    required String qualityId,
  }) {
    final prefix = '${_sanitize(bvid)}_';
    final suffix = '_q${_sanitize(qualityId)}_default';
    final result = <String>[];
    for (final key in keys) {
      if (!key.startsWith(prefix) || !key.endsWith(suffix)) continue;
      if (key.length <= prefix.length + suffix.length) continue;
      final cid = key.substring(prefix.length, key.length - suffix.length);
      if (cid.isEmpty || cid == _noCid) continue;
      result.add(key);
    }
    return result;
  }

  /// 列表项未补详情时 cid 先退回首分 P。
  static String initialCidOf(Music music) {
    if (music.cid.isNotEmpty) return music.cid;
    if (music.pages.isNotEmpty) return music.pages.first.cid;
    return '';
  }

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

  static String _sanitize(String value) =>
      value.replaceAll(RegExp(r'[^A-Za-z0-9._-]'), '_');

  static String _clamp(String prefix, int maxLength) {
    if (maxLength <= 0 || prefix.length <= maxLength) return prefix;
    return prefix.substring(0, maxLength);
  }
}
