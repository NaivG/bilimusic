import 'package:flutter/cupertino.dart' show debugPrint;
import 'package:flutter_cache_manager/flutter_cache_manager.dart';

import 'package:bilimusic/core/media/local_media_index.dart';
import 'package:bilimusic/core/network/bili_client.dart';
import 'package:bilimusic/core/network/bili_exception.dart';
import 'package:bilimusic/core/network/network_config.dart';
import 'package:bilimusic/core/audio/stream/audio_stream_resolution.dart';
import 'package:bilimusic/core/storage/cache_manager.dart';
import 'package:bilimusic/domain/artist.dart';
import 'package:bilimusic/domain/audio_quality.dart';
import 'package:bilimusic/domain/bili_fav_folder.dart';
import 'package:bilimusic/domain/bili_fav_resource.dart';
import 'package:bilimusic/domain/bili_following.dart';
import 'package:bilimusic/domain/bili_item.dart';
import 'package:bilimusic/domain/charge_info.dart';
import 'package:bilimusic/domain/hot_song.dart';
import 'package:bilimusic/domain/music.dart';
import 'package:bilimusic/domain/search_result.dart';
import 'package:bilimusic/domain/search_suggest.dart';
import 'package:bilimusic/core/network/av_bv.dart';

/// 离线查表钩子：命中且音质够用时返回本地文件路径与实际音质，否则 null。
///
/// 用回调而不是直接依赖 `OfflineCacheService`：`lib/core/` 必须保持不依赖
/// feature 层，具体实现由 `app/app_providers.dart` 注入。
typedef OfflineResolver = Future<({String path, String qualityId})?> Function(
  Music music,
  String qualityId,
  bool allowLowerQuality,
);

/// B 站 API 服务。所有 HTTP 请求统一走 [BiliClient]。
class ApiService {
  ApiService({
    BiliClient? client,
    CacheManager? musicCache,
    OfflineResolver? offlineResolver,
    LocalMediaIndex? localMediaIndex,
  }) : _client = client ?? BiliClient(),
       _musicCache = musicCache ?? musicCacheManager,
       _offlineResolver = offlineResolver,
       _localMediaIndex =
           localMediaIndex ??
           ((musicCache ?? musicCacheManager) is SizeBoundedCacheManager
               ? LocalMediaIndex(
                   listEntries:
                       ((musicCache ?? musicCacheManager)
                               as SizeBoundedCacheManager)
                           .listCachedFiles,
                   removeStale: (key) async {
                     try {
                       await (musicCache ?? musicCacheManager).removeFile(key);
                     } on Object {
                       // 失效 key 清理失败不影响播放。
                     }
                   },
                 )
               : null);
  final BiliClient _client;

  /// 音频临时缓存。抽成字段便于测试注入，行为与全局 `musicCacheManager` 一致。
  final CacheManager _musicCache;

  final OfflineResolver? _offlineResolver;
  final LocalMediaIndex? _localMediaIndex;

  // ====================================================================
  //  视频详情
  // ====================================================================

  /// 获取 [BiliItem]（包含分P、UP 主、Stat 等完整信息）。
  Future<BiliItem?> getBiliItemDetails(String bvid) async {
    try {
      final data = await _client.get(
        '/x/web-interface/view',
        query: {'bvid': bvid},
      );
      if (data is Map<String, dynamic>) {
        return BiliItem.fromViewApi(data);
      }
      return null;
    } on BiliException catch (e) {
      debugPrint('[ApiService] getBiliItemDetails($bvid): $e');
      return null;
    }
  }

  /// 若 cid 缺失则拉详情补齐，返回更新后的 [Music]；
  /// 已填 cid 或网络失败则原样返回。
  ///
  /// 用于"按 (bvid, cid) 唯一性检测"前置环节：调用方拿到 music 后先过一遍 ensureCid，
  /// 再交给 PlaylistService 做去重。
  Future<Music> ensureCid(Music music) async {
    if (music.cid.isNotEmpty) return music;
    final item = await getBiliItemDetails(music.id);
    if (item == null || item.pages.isEmpty) return music;
    // BiliItem.pages 里每个元素已是 Music（不是 deprecated 的 Page），
    // 直接取首分 P 作为补齐后的候选。
    return item.pages.first;
  }

  /// 拉详情补齐 [music] 缺失的视频信息：分P cid 与 UP 主资料（mid / 昵称 / 头像）。
  ///
  /// 只补空、不覆盖：列表端点带来的分 P 标题、时长、封面一律保留原样。
  /// 接口返回码不是 200（[getBiliItemDetails] 返回 null）时原样返回，一个字段都不改。
  Future<Music> updateVideoDetails(Music music) async {
    if (music.id.isEmpty) return music;
    final item = await getBiliItemDetails(music.id);
    if (item == null) return music;

    Music? page;
    if (item.pages.isNotEmpty) {
      page = music.cid.isEmpty
          ? item.pages.first
          : item.pages.firstWhere(
              (p) => p.cid == music.cid,
              orElse: () => item.pages.first,
            );
    }
    return music.copyWith(
      cid: music.cid.isNotEmpty ? music.cid : (page?.cid ?? music.cid),
      artist: _mergeArtist(music.artist, item.owner),
      description: music.description.isNotEmpty
          ? music.description
          : (page?.description ?? ''),
    );
  }

  /// 补齐 UP 主 mid：已带 mid 直接返回，否则拉一次详情。
  ///
  /// 调用方不必据此隐藏「查看 UP 主」入口——缺 mid 时点进去现补即可，
  /// 不用像 cid 那样在开库时把整张列表逐条拉一遍。
  Future<Music> ensureMid(Music music) async {
    if (music.artist.hasMid) return music;
    final updated = await updateVideoDetails(music);
    return updated.artist.hasMid ? updated : music;
  }

  /// 兼容旧接口：返回 [Music]。可选 [pageIndex] / [targetCid] 选择分P。
  ///
  /// 失败时返回仅含 bvid 的占位 [Music]，避免上游链路过早崩。
  Future<Music> getVideoDetails(
    String bvid, {
    int? pageIndex,
    String? targetCid,
  }) async {
    final biliItem = await getBiliItemDetails(bvid);
    if (biliItem != null && biliItem.pages.isNotEmpty) {
      if (targetCid != null && targetCid.isNotEmpty) {
        final matched = biliItem.pages.firstWhere(
          (p) => p.cid == targetCid,
          orElse: () => biliItem.pages.first,
        );
        return matched;
      }
      if (pageIndex != null &&
          pageIndex >= 0 &&
          pageIndex < biliItem.pages.length) {
        return biliItem.pages[pageIndex];
      }
      return biliItem.pages.first;
    }
    return Music(
      id: bvid,
      title: '未知标题',
      artist: const Artist(),
      album: '',
      coverUrl: '',
      audioUrl: '',
    );
  }

  /// 获取视频全部分P（延迟加载场景，如搜索结果的分P徽标与系列拆分）。
  ///
  /// 失败或无分P时返回空列表。
  Future<List<Page>> getVideoPages(String bvid) async {
    if (bvid.isEmpty) return const [];
    final item = await getBiliItemDetails(bvid);
    return item?.pages
            .map(
              (p) => Page(
                cid: p.cid,
                duration: '${p.duration?.inSeconds ?? 0}',
                part: p.title,
                pageIndex: p.currentPageIndex,
              ),
            )
            .toList() ??
        const [];
  }

  // ====================================================================
  //  音频 URL
  // ====================================================================

  /// 查询视频的充电专属状态（`/x/player/v2`）。
  ///
  /// 未解锁的充电视频，`playurl` 不会返回 `dash`，只给一段试看 MP4；这里
  /// 用来区分「确实是充电专属」与「其它没有 DASH 的异常响应」。失败返回
  /// null，调用方按非充电视频处理，不影响普通播放。
  Future<ChargeInfo?> getChargeInfo(String bvid, String cid) async {
    if (bvid.isEmpty || cid.isEmpty) return null;
    try {
      final data = await _client.get(
        '/x/player/v2',
        query: {'bvid': bvid, 'cid': cid},
      );
      if (data is Map<String, dynamic>) {
        return ChargeInfo.fromPlayerV2(data);
      }
      if (data is Map) {
        return ChargeInfo.fromPlayerV2(Map<String, dynamic>.from(data));
      }
      return null;
    } on BiliException catch (e) {
      debugPrint('[ApiService] getChargeInfo($bvid): $e');
      return null;
    }
  }

  /// 解析播放源：离线缓存 → 临时缓存 → 在线 DASH 流（**不下载**）。
  ///
  /// 1. 离线缓存（`downloads` 表 + 磁盘文件）：命中且音质够用就直接返回本地路径，
  ///    断网也能播；文件被外部删掉时由 `OfflineResolver` 顺手清掉记录并回退下一步；
  /// 2. 临时缓存（flutter_cache_manager，滚动回收）：命中即返回；
  /// 3. `/x/player/playurl` 拿 DASH 流，只返回 `baseUrl` 与 `size`。
  ///
  /// 在线音频由 `PlayerCoordinator` 统一交给 `AudioStreamManager` 分段缓冲；
  /// 只有管理器不可用（编译开关关闭）或显式离线下载时才走
  /// [getAudioUrl] 整份下载。充电专属未解锁时没有 DASH，只返回一段试看
  /// MP4，本地下载后按 `qualityId == kPreviewQualityId` 返回。
  ///
  /// [qualityId] 为 B 站音质代码：30216=64K / 30232=132K / 30280=192K /
  /// 30250=杜比全景声 / 30251=Hi-Res 无损（后两者需大会员账号）。
  /// 请求的音质在当前视频不可用时，回退到标准音质中最高的一档。
  ///
  /// 失败返回 [AudioStreamResolution.empty]；该方法保持「尽力而为」语义，
  /// 不抛异常，避免破坏播放链路的回退逻辑。
  Future<AudioStreamResolution> resolveStream(
    Music music, {
    String qualityId = '30280',
  }) async {
    try {
      final cid = _initialCid(music);

      // ① 音质足够的离线缓存优先：命中就完全不碰网络。
      final offline = await _offlineResolver?.call(music, qualityId, false);
      if (offline != null && offline.path.isNotEmpty) {
        debugPrint(
          '[ApiService] resolveStream(${music.id}): 离线命中 ${offline.path} '
          '(${offline.qualityId})',
        );
        return AudioStreamResolution.local(
          path: offline.path,
          qualityId: offline.qualityId,
          cid: cid,
        );
      }

      // ② 音质足够的临时缓存：命中即返回，不请求 playurl。
      final cached = await _findCachedLocal(
        music,
        qualityId,
        allowLowerQuality: false,
      );
      if (cached != null && cached.path.isNotEmpty) {
        debugPrint(
          '[ApiService] resolveStream(${music.id}): 本地缓存命中 '
          '${cached.path} (${cached.qualityId ?? qualityId})',
        );
        return AudioStreamResolution.local(
          path: cached.path,
          qualityId: cached.qualityId ?? qualityId,
          cid: cached.cid ?? cid,
        );
      }

      // ③ 在线解析请求音质；音质优先，不用低音质本地缓存静默替代。
      final remote = await resolveRemoteStream(
        music,
        qualityId: qualityId,
        cid: cid,
      );
      if (remote.isLocal) return remote;
      if (remote.isRemote) {
        // 服务端实际只给较低档位（如 132K）时，若该档位已经缓存在本地，
        // 直接复用本地文件，避免每次播放都重新下载。
        final sameQuality = await _findCachedLocal(
          music,
          remote.qualityId,
          allowLowerQuality: false,
        );
        if (sameQuality != null && sameQuality.path.isNotEmpty) {
          debugPrint(
            '[ApiService] resolveStream(${music.id}): 实际音质 '
            '${remote.qualityId} 已缓存 ${sameQuality.path}',
          );
          return AudioStreamResolution.local(
            path: sameQuality.path,
            qualityId: sameQuality.qualityId ?? remote.qualityId,
            cid: sameQuality.cid ?? cid,
          );
        }
        return remote;
      }

      // ④ 离线或远端解析失败：降级使用本地较低音质缓存，避免断网无法播放。
      final fallbackOffline = await _offlineResolver?.call(
        music,
        qualityId,
        true,
      );
      if (fallbackOffline != null && fallbackOffline.path.isNotEmpty) {
        debugPrint(
          '[ApiService] resolveStream(${music.id}): 离线降级命中 '
          '${fallbackOffline.path} (${fallbackOffline.qualityId})',
        );
        return AudioStreamResolution.local(
          path: fallbackOffline.path,
          qualityId: fallbackOffline.qualityId,
          cid: cid,
        );
      }
      final fallbackCached = await _findCachedLocal(
        music,
        qualityId,
        allowLowerQuality: true,
      );
      if (fallbackCached != null && fallbackCached.path.isNotEmpty) {
        debugPrint(
          '[ApiService] resolveStream(${music.id}): 缓存降级命中 '
          '${fallbackCached.path} (${fallbackCached.qualityId ?? qualityId})',
        );
        return AudioStreamResolution.local(
          path: fallbackCached.path,
          qualityId: fallbackCached.qualityId ?? qualityId,
          cid: fallbackCached.cid ?? cid,
        );
      }
      return const AudioStreamResolution.empty();
    } on BiliException catch (e) {
      debugPrint('[ApiService] resolveStream(${music.id}): $e');
      return const AudioStreamResolution.empty();
    } catch (e, st) {
      debugPrint('[ApiService] resolveStream(${music.id}) crash: $e');
      debugPrint('Stack trace: $st');
      return const AudioStreamResolution.empty();
    }
  }

  /// 只向 `playurl` 要在线流，不查离线 / 临时缓存。
  ///
  /// URL 带 deadline，长音频播到一半可能 403/410；`AudioStreamTask` 在过期时
  /// 用这个方法重新取流。`cid` 为空时会先补详情。
  Future<AudioStreamResolution> resolveRemoteStream(
    Music music, {
    String qualityId = '30280',
    String? cid,
  }) async {
    try {
      var effectiveCid = cid ?? _initialCid(music);
      if (effectiveCid.isEmpty) {
        final biliItem = await getBiliItemDetails(music.id);
        if (biliItem != null && biliItem.pages.isNotEmpty) {
          effectiveCid = biliItem.pages.first.cid;
        }
      }
      if (effectiveCid.isEmpty) {
        debugPrint('[ApiService] resolveRemoteStream(${music.id}): no cid');
        return const AudioStreamResolution.empty();
      }

      // fnval=4048 一次性返回全部 DASH 流（含 Hi-Res/杜比位，无大会员时字段为空）。
      final data = await _client.get(
        '/x/player/playurl',
        query: {'bvid': music.id, 'cid': effectiveCid, 'fnval': '4048'},
      );

      final dash = (data as Map<String, dynamic>?)?['dash'];
      if (dash is! Map) {
        // 未解锁的充电专属视频不会返回 dash，只有一段试看 MP4（durl）。
        final preview = await _resolveChargePreview(data, music, effectiveCid);
        if (preview != null) {
          return AudioStreamResolution.local(
            path: preview.path,
            qualityId: preview.qualityId,
            cid: effectiveCid,
          );
        }
        debugPrint(
          '[ApiService] resolveRemoteStream(${music.id}): no dash audio',
        );
        return const AudioStreamResolution.empty();
      }
      // 标准三档在 dash.audio；Hi-Res 单流在 dash.flac、杜比在 dash.dolby
      // （内层字段名历史上有 dash / audio 两种，都兼容）。
      final flac = dash['flac'];
      final dolby = dash['dolby'];
      final candidates = [
        ..._streamList(dash['audio']),
        ..._streamList(flac is Map ? (flac['dash'] ?? flac['audio']) : null),
        ..._streamList(dolby is Map ? (dolby['audio'] ?? dolby['dash']) : null),
      ];

      final picked = _pickAudioStream(candidates, qualityId);
      final audioUrl = picked == null ? '' : _baseUrlOf(picked);
      if (audioUrl.isEmpty) {
        debugPrint(
          '[ApiService] resolveRemoteStream(${music.id}): no usable audio',
        );
        return const AudioStreamResolution.empty();
      }
      // picked 命中流的 id 即实际音质代码（可能是回退档位）。
      final actualQualityId = picked!['id']?.toString() ?? qualityId;
      return AudioStreamResolution.remote(
        url: audioUrl,
        qualityId: actualQualityId,
        cid: effectiveCid,
        size: _sizeOf(picked),
      );
    } on BiliException catch (e) {
      debugPrint('[ApiService] resolveRemoteStream(${music.id}): $e');
      return const AudioStreamResolution.empty();
    } catch (e, st) {
      debugPrint('[ApiService] resolveRemoteStream(${music.id}) crash: $e');
      debugPrint('Stack trace: $st');
      return const AudioStreamResolution.empty();
    }
  }

  /// 获取可播放的本地音频路径，按「离线缓存 → 临时缓存 → 联网取流下载」顺序解析。
  ///
  /// 本方法**只借用临时缓存，不写永久离线目录**：落进离线目录是"用户显式下载"的
  /// 语义，由下载入口（`OfflineTracksNotifier.download`）自己 `persistFromFile` 完成。
  /// 否则每播一首都会永久占用户一块盘，离线缓存目录就变成了第二个播放缓存目录。
  ///
  /// 返回 `(path, qualityId)`：qualityId 为实际命中的流音质代码——
  /// 在线挑选时是回退后真正命中的那一档，缓存命中时即请求音质（缓存 key 按请求音质区分），
  /// 离线命中时是**落盘时的实际音质**，失败时为空串。
  ///
  /// 失败返回 `path: ''`。在线播放不再走这里，而是由 [resolveStream] +
  /// `AudioStreamManager` 边下边播；这里保留给管理器不可用时的兜底、
  /// 离线下载和充电试看。
  Future<({String path, String qualityId})> getAudioUrl(
    Music music, {
    String qualityId = '30280',
  }) async {
    final resolved = await resolveStream(music, qualityId: qualityId);
    if (resolved.path.isNotEmpty) {
      return (path: resolved.path, qualityId: resolved.qualityId);
    }
    if (resolved.url.isEmpty) {
      return (path: '', qualityId: '');
    }

    try {
      // 写入 key 使用实际命中的音质（可能已从请求档位回退），并统一默认
      // 分 P 的规范 key，避免与 resolveStream 的本地检索错配。
      final keyContext = _keyContext(
        music,
        cidOverride: resolved.cid.isNotEmpty
            ? resolved.cid
            : _initialCid(music),
      );
      final cacheKey = LocalMediaKeys.cacheKeyFor(
        music.id,
        keyContext.cid,
        resolved.qualityId,
        defaultCid: keyContext.defaultCid,
        isDefaultPage: keyContext.isDefaultPage,
      );
      final file = await _musicCache.downloadFile(
        resolved.url,
        key: cacheKey,
        // 音频 CDN 正常无认证，但未命中回源时会检查 Cookie；统一带全量。
        authHeaders: NetworkConfig.mediaHeaders(Uri.parse(resolved.url)),
      );
      return (path: file.file.path, qualityId: resolved.qualityId);
    } on BiliException catch (e) {
      debugPrint('[ApiService] getAudioUrl(${music.id}): $e');
      return (path: '', qualityId: '');
    } catch (e, st) {
      debugPrint('[ApiService] getAudioUrl(${music.id}) crash: $e');
      debugPrint('Stack trace: $st');
      return (path: '', qualityId: '');
    }
  }

  /// 曲目最初可用于缓存 key 的 cid（列表项可能还没有回填详情）。
  String _initialCid(Music music) {
    if (music.cid.isNotEmpty) return music.cid;
    if (music.pages.isNotEmpty) return music.pages[0].cid;
    return '';
  }

  Future<LocalMediaHandle?> _findCachedLocal(
    Music music,
    String qualityId, {
    bool allowLowerQuality = false,
  }) async {
    final keyContext = _keyContext(music);
    final index = _localMediaIndex;
    if (index != null) {
      final hit = await index.findForPlayback(
        bvid: music.id,
        cid: keyContext.cid,
        preferredQualityId: qualityId,
        allowLowerQuality: allowLowerQuality,
        isDefaultPage: keyContext.isDefaultPage,
        defaultCid: keyContext.defaultCid,
      );
      if (hit != null) return hit;
      return null;
    }

    // 自定义 CacheManager（测试替身）没有扫描接口：按已知组合探测，
    // 再交给同一套匹配逻辑选择。
    final entries =
        <({String key, String path, int bytes, DateTime updatedAt})>[];
    final cids = <String>{
      if (keyContext.cid.isNotEmpty) keyContext.cid,
      for (final page in music.pages)
        if (page.cid.isNotEmpty) page.cid,
      '',
    };
    final qualities = <String>{qualityId, ...LocalMediaKeys.qualityRank.keys};
    for (final candidateCid in cids) {
      for (final quality in qualities) {
        final keys = <String>{
          LocalMediaKeys.cacheKeyFor(music.id, '', quality),
          if (candidateCid.isNotEmpty)
            LocalMediaKeys.cacheKeyFor(
              music.id,
              candidateCid,
              quality,
              defaultCid: keyContext.defaultCid,
            ),
          if (candidateCid.isNotEmpty) '${music.id}_${candidateCid}_q$quality',
          '${music.id}_nocid_q$quality',
          '${music.id}_q$quality',
        };
        for (final key in keys) {
          final cached = await _musicCache.getFileFromCache(key);
          if (cached == null) continue;
          entries.add((
            key: key,
            path: cached.file.path,
            bytes: 0,
            updatedAt: DateTime.fromMillisecondsSinceEpoch(0),
          ));
        }
      }
    }
    if (entries.isEmpty) return null;
    final probeIndex = LocalMediaIndex(listEntries: () async => entries);
    return probeIndex.findForPlayback(
      bvid: music.id,
      cid: keyContext.cid,
      preferredQualityId: qualityId,
      allowLowerQuality: allowLowerQuality,
      isDefaultPage: keyContext.isDefaultPage,
      defaultCid: keyContext.defaultCid,
    );
  }

  ({String cid, String? defaultCid, bool isDefaultPage}) _keyContext(
    Music music, {
    String? cidOverride,
  }) {
    final defaultCid =
        music.pages.isNotEmpty && music.pages.first.cid.isNotEmpty
        ? music.pages.first.cid
        : null;
    final cid = cidOverride ?? _initialCid(music);
    return (
      cid: cid,
      defaultCid: defaultCid,
      isDefaultPage: LocalMediaKeys.isDefaultPage(
        cid: cid,
        defaultCid: defaultCid,
        currentPageIndex: music.currentPageIndex,
      ),
    );
  }

  /// `dash.audio[].size` 是该流的总字节数；缺失或非法时按未知处理。
  int _sizeOf(Map<String, dynamic> stream) {
    final raw = stream['size'];
    if (raw is int) return raw > 0 ? raw : 0;
    final parsed = int.tryParse(raw?.toString() ?? '');
    return parsed != null && parsed > 0 ? parsed : 0;
  }

  /// 充电专属视频的试看回退。
  ///
  /// 未解锁账号请求 `playurl` 会得到 `code=0` 但没有 `dash`，只有单段
  /// `durl`（MP4，带 AAC 音轨，B 站限制为前 10 分钟）。这里先确认
  /// `player/v2` 判断确实是「充电专属且未解锁」，避免把其它 MP4-only 的
  /// 异常响应当成试看流；试看文件单独用 `_preview` 缓存 key，不占用
  /// 请求音质的 key。
  ///
  /// 返回 null 表示不是可播放的充电试看流，由调用方按无流处理。
  Future<({String path, String qualityId})?> _resolveChargePreview(
    Map<String, dynamic>? data,
    Music music,
    String cid,
  ) async {
    final audioUrl = _singleDurlUrl(data?['durl']);
    if (audioUrl.isEmpty) return null;

    final charge = await getChargeInfo(music.id, cid);
    if (charge == null || !charge.isLocked) {
      debugPrint('[ApiService] getAudioUrl(${music.id}): durl 不是未解锁的充电试看流，忽略');
      return null;
    }

    final previewKey = '${music.id}_${cid}_preview';
    final cached = await _musicCache.getFileFromCache(previewKey);
    if (cached != null) {
      return (path: cached.file.path, qualityId: kPreviewQualityId);
    }

    final file = await _musicCache.downloadFile(
      audioUrl,
      key: previewKey,
      authHeaders: NetworkConfig.mediaHeaders(Uri.parse(audioUrl)),
    );
    debugPrint('[ApiService] getAudioUrl(${music.id}): 充电专属，播放试看片段');
    return (path: file.file.path, qualityId: kPreviewQualityId);
  }

  /// 单段 `durl` 的播放地址；多段（老视频/长视频）不做拼接，返回空串。
  String _singleDurlUrl(dynamic raw) {
    if (raw is! List || raw.length != 1) return '';
    final first = raw.first;
    if (first is! Map) return '';
    return first['url']?.toString() ?? '';
  }

  /// 把 DASH 流字段统一成 String-key 的 map 列表（兼容单对象与数组两种形态）。
  List<Map<String, dynamic>> _streamList(dynamic raw) {
    if (raw is Map) return [_stringKeys(raw)];
    if (raw is List) {
      return raw.whereType<Map>().map(_stringKeys).toList();
    }
    return const [];
  }

  String _baseUrlOf(Map<String, dynamic> stream) =>
      stream['baseUrl']?.toString() ?? stream['base_url']?.toString() ?? '';

  /// 从候选流里挑流：先精确匹配 [qualityId]，匹配不到回退标准音质最高档
  /// （30280 > 30232 > 30216；杜比/Hi-Res 仅在明确请求且可用时使用）。
  /// 注：dash.audio 的数组顺序不保证，不能按下标取。
  Map<String, dynamic>? _pickAudioStream(
    List<Map<String, dynamic>> candidates,
    String qualityId,
  ) {
    for (final quality in [qualityId, '30280', '30232', '30216']) {
      for (final c in candidates) {
        if (c['id']?.toString() == quality && _baseUrlOf(c).isNotEmpty) {
          return c;
        }
      }
    }
    return null;
  }

  // ====================================================================
  //  搜索
  // ====================================================================

  /// 关键词 / BV / AV 入口。统一返回 [SearchResponse]。
  Future<SearchResponse> search(String query, {SearchResultType? type}) async {
    final trimmed = query.trim();
    if (trimmed.isEmpty) {
      return SearchResponse.empty(query);
    }

    if (trimmed.startsWith('BV1')) {
      return _searchByBvid(trimmed);
    }

    if (trimmed.toUpperCase().startsWith('AV')) {
      final digits = trimmed.substring(2).replaceAll(RegExp(r'[^0-9]'), '');
      if (digits.isEmpty) {
        return SearchResponse.empty(query);
      }
      final aid = int.tryParse(digits);
      if (aid == null) {
        return SearchResponse.empty(query);
      }
      return _searchByBvid(av2bv(aid));
    }

    return _searchByKeyword(trimmed, type: type);
  }

  Future<SearchResponse> _searchByBvid(String bvid) async {
    final biliItem = await getBiliItemDetails(bvid);
    if (biliItem == null) {
      return SearchResponse.empty(bvid);
    }
    final cover = biliItem.pic;
    final result = SearchResult(
      id: bvid,
      title: biliItem.title,
      subtitle: biliItem.owner.displayName,
      coverUrl: cover,
      type: SearchResultType.video,
      artist: biliItem.owner,
    );
    return SearchResponse(
      keyword: bvid,
      results: [result],
      hasMore: false,
      page: 1,
      totalResults: 1,
    );
  }

  Future<SearchResponse> _searchByKeyword(
    String query, {
    SearchResultType? type,
  }) async {
    try {
      final data = await _client.get(
        '/x/web-interface/search/all/v2',
        query: {'keyword': query},
      );
      return _parseSearchResults(
        data is Map<String, dynamic> ? data : const {},
        query,
      );
    } on BiliApiException catch (e) {
      if (e.code == -101) {
        debugPrint('[ApiService] search($query): not logged in');
      } else {
        debugPrint('[ApiService] search($query): $e');
      }
      return SearchResponse(
        keyword: query,
        results: const [],
        hasMore: false,
        page: 0,
        totalResults: 0,
      );
    } on BiliNetworkException catch (e) {
      debugPrint('[ApiService] search($query): network $e');
      return SearchResponse.empty(query);
    }
  }

  /// 搜索联想词。
  ///
  /// 联想接口挂在 `s.search.bilibili.com` 上，响应是 `{code, result}`、没有
  /// 通用的 `data` 字段，因此用 [BiliClient.getJson] 读完整响应体。
  Future<List<SearchSuggest>> fetchSearchSuggest(String term) async {
    final trimmed = term.trim();
    if (trimmed.isEmpty) return const [];

    try {
      final json = await _client.getJson(
        '/main/suggest',
        query: {'term': trimmed, 'main_ver': 'v1', 'highlight': ''},
        baseUrl: NetworkConfig.searchSuggestBase,
        retry: false,
      );
      return SearchSuggest.listFromResponse(json);
    } on BiliException catch (e) {
      debugPrint('[ApiService] fetchSearchSuggest($trimmed): $e');
      return const [];
    }
  }

  SearchResponse _parseSearchResults(Map<String, dynamic> data, String query) {
    final results = data['result'] is List ? data['result'] as List : const [];
    final List<SearchResult> all = [];
    var total = 0;

    for (final result in results) {
      if (result is! Map) continue;
      final resultType = result['result_type']?.toString();
      final items = result['data'] is List ? result['data'] as List : const [];
      final mapped = _mapResultType(resultType);
      if (mapped == null) continue;
      for (final item in items) {
        if (item is Map) {
          all.add(SearchResult.fromJson(_stringKeys(item), mapped));
        }
      }
      total += items.length;
    }

    final page = data['page'] is int ? data['page'] as int : 1;
    final numPages = data['numPages'] is int ? data['numPages'] as int : 1;

    return SearchResponse(
      keyword: query,
      results: all,
      hasMore: page < numPages,
      page: page,
      totalResults: total,
    );
  }

  SearchResultType? _mapResultType(String? raw) {
    switch (raw) {
      case 'video':
        return SearchResultType.video;
      case 'album':
        return SearchResultType.album;
      // 搜索聚合接口里没有 `author` / `upuser` 这两个 result_type，
      // 用户（含 UP 主）统一叫 `bili_user`；后两者仅作兼容。
      case 'author':
      case 'bili_user':
      case 'upuser':
        return SearchResultType.author;
      case 'media_bangumi':
        return SearchResultType.bangumi;
      case 'topic':
        return SearchResultType.topic;
    }
    return null;
  }

  Map<String, dynamic> _stringKeys(Map<dynamic, dynamic> source) {
    return source.map((k, v) => MapEntry(k.toString(), v));
  }

  /// 详情里的 UP 主只用来补空缺：本地已有的昵称 / 头像不回退，mid 缺失才认详情那份。
  Artist _mergeArtist(Artist current, Artist fetched) {
    if (current.hasMid || fetched.mid <= 0) return current;
    return Artist(
      mid: fetched.mid,
      name: current.name.trim().isEmpty ? fetched.name : current.name,
      face: current.face.isEmpty ? fetched.face : current.face,
    );
  }

  // ====================================================================
  //  收藏夹 / 歌单
  // ====================================================================

  /// 获取指定用户创建的所有收藏夹。
  Future<List<BiliFavFolder>> fetchUserCreatedFolders(int upMid) async {
    try {
      final data = await _client.get(
        '/x/v3/fav/folder/created/list-all',
        query: {'up_mid': '$upMid'},
      );
      final list = (data as Map<String, dynamic>?)?['list'];
      if (list is List) {
        return list
            .whereType<Map>()
            .map((e) => BiliFavFolder.fromCreatedList(_stringKeys(e)))
            .toList();
      }
      return const [];
    } on BiliApiException catch (e) {
      if (e.code == -101) {
        debugPrint('[FavAPI] 未登录，无法获取收藏夹');
      } else {
        debugPrint('[FavAPI] fetchUserCreatedFolders: $e');
      }
      return const [];
    } on BiliNetworkException catch (e) {
      debugPrint('[FavAPI] fetchUserCreatedFolders network: $e');
      return const [];
    }
  }

  /// 获取指定用户收藏的收藏夹与追的合集（自动翻页）。
  ///
  /// `platform=web` 时返回的列表同时包含普通收藏夹（`type=11`）和视频合集
  /// （`type=21`），合集需要走 [fetchSeasonResources] 获取内容。
  Future<List<BiliFavFolder>> fetchCollectedFolders(
    int upMid, {
    int pageSize = 20,
  }) async {
    const maxPages = 50;
    final all = <BiliFavFolder>[];
    var page = 1;

    while (page <= maxPages) {
      try {
        final data = await _client.get(
          '/x/v3/fav/folder/collected/list',
          query: {
            'up_mid': '$upMid',
            'ps': '$pageSize',
            'pn': '$page',
            'platform': 'web',
          },
        );
        final map = data is Map<String, dynamic> ? data : const {};
        final list = map['list'];
        if (list is! List) break;

        final items = list
            .whereType<Map>()
            .map((e) => BiliFavFolder.fromCollectedList(_stringKeys(e)))
            .toList();
        all.addAll(items);

        final count = map['count'] is int ? map['count'] as int : 0;
        final reachedEnd = count > 0
            ? all.length >= count
            : items.length < pageSize;
        if (items.isEmpty || reachedEnd) break;
        page++;
      } on BiliException catch (e) {
        debugPrint('[FavAPI] fetchCollectedFolders: $e');
        break;
      }
    }
    return all;
  }

  /// 获取「追的合集」（视频合集 / UGC 合集）的内容列表（分页）。
  ///
  /// 合集在 `collected/list` 里的 `id` 是 season_id，与收藏夹 media_id
  /// 并不是同一套编号。
  Future<FavResourcePage> fetchSeasonResources(
    int seasonId, {
    required int mid,
    int page = 1,
    int pageSize = 20,
  }) {
    return _fetchSeasonResources(
      seasonId,
      mid: mid,
      page: page,
      pageSize: pageSize,
      throwOnError: false,
    );
  }

  /// 严格版合集分页接口：任何网络/业务/解析错误都抛出，不会伪装成空页。
  Future<FavResourcePage> fetchSeasonResourcesStrict(
    int seasonId, {
    required int mid,
    int page = 1,
    int pageSize = 20,
  }) {
    return _fetchSeasonResources(
      seasonId,
      mid: mid,
      page: page,
      pageSize: pageSize,
      throwOnError: true,
    );
  }

  Future<FavResourcePage> _fetchSeasonResources(
    int seasonId, {
    required int mid,
    required int page,
    required int pageSize,
    required bool throwOnError,
  }) async {
    try {
      final raw = await _client.getJson(
        '/x/polymer/web-space/seasons_archives_list',
        query: {
          'mid': '$mid',
          'season_id': '$seasonId',
          'page_num': '$page',
          'page_size': '$pageSize',
        },
      );
      final data = raw['data'];
      if (data is! Map) {
        if (throwOnError) {
          throw const BiliParseException('合集视频列表响应缺少 data');
        }
        return FavResourcePage.empty();
      }
      final meta = data['meta'] is Map ? data['meta'] as Map : const {};
      final pageInfo = data['page'] is Map ? data['page'] as Map : const {};
      final archives = data['archives'] is List
          ? data['archives'] as List
          : const [];

      final total = meta['total'] is int
          ? meta['total'] as int
          : (pageInfo['total'] is int ? pageInfo['total'] as int : 0);
      final pageNum = pageInfo['page_num'] is int
          ? pageInfo['page_num'] as int
          : page;
      final resolvedPageSize = pageInfo['page_size'] is int
          ? pageInfo['page_size'] as int
          : pageSize;
      final resolvedMid = meta['mid'] is int ? meta['mid'] as int : mid;
      final resources = archives
          .whereType<Map>()
          .map(
            (e) => FavResource.fromSeasonArchive(
              _stringKeys(e),
              upperMid: resolvedMid,
            ),
          )
          .toList();
      final hasMore = total > 0
          ? pageNum * resolvedPageSize < total
          : archives.length >= resolvedPageSize;

      return FavResourcePage(
        resources: resources,
        hasMore: hasMore,
        title: meta['name']?.toString() ?? meta['title']?.toString() ?? '',
        cover: meta['cover']?.toString() ?? '',
        mediaCount: total,
      );
    } on BiliException catch (e) {
      debugPrint('[FavAPI] fetchSeasonResources: $e');
      if (throwOnError) rethrow;
      return FavResourcePage.empty();
    }
  }

  /// 解析 b23.tv 等短链到真实 B 站地址，复用 [BiliClient] 的请求头与 Cookie。
  Future<String> resolveShortLink(String url) => _client.resolveRedirect(url);

  /// 获取收藏夹资源列表（分页）。
  Future<FavResourcePage> fetchFolderResources(
    int mediaId, {
    int page = 1,
    int pageSize = 20,
  }) {
    return _fetchFolderResources(
      mediaId,
      page: page,
      pageSize: pageSize,
      throwOnError: false,
    );
  }

  /// 严格版收藏夹分页接口：中途出错抛异常，避免把半截结果当成完整列表。
  ///
  /// 全量链接导入 / 保存前预检使用；原收藏夹同步保持宽松行为不受影响。
  Future<FavResourcePage> fetchFolderResourcesStrict(
    int mediaId, {
    int page = 1,
    int pageSize = 20,
  }) {
    return _fetchFolderResources(
      mediaId,
      page: page,
      pageSize: pageSize,
      throwOnError: true,
    );
  }

  Future<FavResourcePage> _fetchFolderResources(
    int mediaId, {
    required int page,
    required int pageSize,
    required bool throwOnError,
  }) async {
    try {
      final raw = await _client.getJson(
        '/x/v3/fav/resource/list',
        query: {
          'media_id': '$mediaId',
          'platform': 'web',
          'pn': '$page',
          'ps': '$pageSize',
        },
      );
      final data = raw['data'];
      if (data is! Map) {
        if (throwOnError) {
          throw const BiliParseException('收藏夹列表响应缺少 data');
        }
        return FavResourcePage.empty();
      }
      final info = (data['info'] is Map) ? data['info'] as Map : const {};
      final medias = (data['medias'] is List)
          ? data['medias'] as List
          : const [];
      final hasMore = data['has_more'] == true;
      final resources = medias
          .whereType<Map>()
          .map((e) => FavResource.fromJson(_stringKeys(e)))
          .toList();

      return FavResourcePage(
        resources: resources,
        hasMore: hasMore,
        title: info['title']?.toString() ?? '',
        cover: info['cover']?.toString() ?? '',
        mediaCount: info['media_count'] is int ? info['media_count'] as int : 0,
      );
    } on BiliException catch (e) {
      debugPrint('[FavAPI] fetchFolderResources: $e');
      if (throwOnError) rethrow;
      return FavResourcePage.empty();
    }
  }

  /// 获取视频列表 / UGC 合集资源（游标分页，严格抛错）。
  ///
  /// B 站移动端 `/playlist/pl...` 页面走此接口：首次不传 [oid]/[otype]，
  /// 之后以每页最后一条资源的 `id` / `type` 作为下一页游标。
  Future<FavResourcePage> fetchMedialistResourcesStrict(
    int bizId, {
    int type = 3,
    int pageSize = 20,
    int? oid,
    int? otype,
  }) async {
    try {
      final raw = await _client.getJson(
        '/x/v2/medialist/resource/list',
        query: {
          'type': '$type',
          'biz_id': '$bizId',
          'ps': '$pageSize',
          'desc': 'true',
          'with_current': 'false',
          if (oid != null) 'oid': '$oid',
          if (otype != null) 'otype': '$otype',
        },
      );
      final data = raw['data'];
      if (data is! Map) {
        throw const BiliParseException('视频列表响应缺少 data');
      }
      final mediaList = data['media_list'];
      if (mediaList is! List) {
        throw const BiliParseException('视频列表响应缺少 media_list');
      }
      final totalRaw = data['total_count'];
      final total = totalRaw is int
          ? totalRaw
          : int.tryParse(totalRaw?.toString() ?? '') ?? 0;
      final resources = mediaList
          .whereType<Map>()
          .map((e) => FavResource.fromJson(_stringKeys(e)))
          .toList();
      return FavResourcePage(
        resources: resources,
        hasMore: data['has_more'] == true,
        title: data['title']?.toString() ?? '',
        cover: data['cover']?.toString() ?? '',
        mediaCount: total,
      );
    } on BiliException catch (e) {
      debugPrint('[FavAPI] fetchMedialistResources: $e');
      rethrow;
    }
  }

  /// 批量获取指定资源详情。
  Future<List<FavResource>> batchFetchResourceDetails(
    List<FavResourceRef> resources,
  ) async {
    if (resources.isEmpty) return const [];
    try {
      final resourceStr = resources.map((r) => '${r.id}:${r.type}').join(',');
      final data = await _client.get(
        '/x/v3/fav/resource/infos',
        query: {'resources': resourceStr, 'platform': 'web'},
      );
      if (data is List) {
        return data
            .whereType<Map>()
            .map((e) => FavResource.fromJson(_stringKeys(e)))
            .toList();
      }
      return const [];
    } on BiliException catch (e) {
      debugPrint('[FavAPI] batchFetchResourceDetails: $e');
      return const [];
    }
  }

  // ====================================================================
  //  关注 / UP 主投稿
  // ====================================================================

  /// 查询某个用户的关注列表（分页）。
  ///
  /// 只对**自己**的列表完整：查询他人时接口最多给前 100 个，翻过第 100 条后
  /// 返回 `code: 0` + 空列表。
  /// [byAttention] 为 true 时按最常访问排序（`order_type=attention`），
  /// 只对自己有效。
  Future<({List<BiliFollowing> items, int total})> fetchFollowings(
    int vmid, {
    int page = 1,
    int pageSize = 50,
    bool byAttention = false,
  }) async {
    try {
      final data = await _client.get(
        '/x/relation/followings',
        query: {
          'vmid': '$vmid',
          'pn': '$page',
          'ps': '$pageSize',
          if (byAttention) 'order_type': 'attention',
        },
      );
      final map = data is Map<String, dynamic> ? data : const {};
      final list = map['list'];
      final items = list is List
          ? list
                .whereType<Map>()
                .map((e) => BiliFollowing.fromJson(_stringKeys(e)))
                .toList()
          : <BiliFollowing>[];
      // 缺 total 时留 0
      final total = map['total'] is int ? map['total'] as int : 0;
      return (items: items, total: total);
    } on BiliApiException catch (e) {
      if (e.isNotLogin) {
        debugPrint('[FollowingAPI] 未登录，无法获取关注列表');
      } else {
        debugPrint('[FollowingAPI] fetchFollowings($vmid): $e');
      }
      return (items: const <BiliFollowing>[], total: 0);
    } on BiliException catch (e) {
      debugPrint('[FollowingAPI] fetchFollowings($vmid): $e');
      return (items: const <BiliFollowing>[], total: 0);
    }
  }

  /// 查询 UP 主投稿明细（分页，需 WBI 签名）。
  ///
  /// [album] 会写进每条 [Music.album]（列表副标题的第二段），由调用方传来源名。
  Future<({List<Music> songs, int total})> fetchUserSpaceVideos(
    int mid, {
    int page = 1,
    int pageSize = 30,
    String album = '',
  }) async {
    try {
      final data = await _client.get(
        '/x/space/wbi/arc/search',
        query: {
          'mid': '$mid',
          'order': 'pubdate',
          'pn': '$page',
          'ps': '$pageSize',
          'tid': '0',
          'platform': 'web',
        },
        signed: true,
      );
      final map = data is Map<String, dynamic> ? data : const {};
      final list = map['list'];
      final vlist = list is Map ? list['vlist'] : null;
      final songs = vlist is List
          ? vlist
                .whereType<Map>()
                .map(
                  (e) => Music.fromSpaceArcJson(_stringKeys(e), album: album),
                )
                .where((m) => m.id.isNotEmpty)
                .toList()
          : <Music>[];
      // 缺 count 时留 0
      final pageInfo = map['page'];
      final total = pageInfo is Map && pageInfo['count'] is int
          ? pageInfo['count'] as int
          : 0;
      return (songs: songs, total: total);
    } on BiliException catch (e) {
      debugPrint('[FollowingAPI] fetchUserSpaceVideos($mid): $e');
      return (songs: const <Music>[], total: 0);
    }
  }

  // ====================================================================
  //  发现（平台数据态）
  // ====================================================================

  /// 音乐主分区的 v1 `tid`，排行榜 `rid` 用它。
  static const int musicRankingRid = 1003;

  /// `region/feed/rcmd` 的 `from_region`：**v2 主分区号**，音乐 = 1003。
  ///
  /// 不是 v1 的 `tid=3`——传 3 会被接口以 -400 拒绝。
  static const int musicRegionFeedId = 1003;

  /// 音乐区排行榜（`/x/web-interface/ranking/v2`）。
  ///
  /// 一次返回整榜（约 97 条、原始响应约 150 KB）且**没有分页参数**，
  /// 所以这里按 [limit] 截断后再交出去；调用方必须落缓存，别在页面里反复拉。
  /// 条目自带 `cid`，点击即可直接取流。
  Future<({String note, List<Music> items})> fetchMusicRanking({
    int limit = 30,
  }) async {
    try {
      final data = await _client.get(
        '/x/web-interface/ranking/v2',
        query: {'rid': '$musicRankingRid', 'type': 'all'},
      );
      final map = data is Map<String, dynamic> ? data : const {};
      final list = map['list'] is List ? map['list'] as List : const [];
      final items = <Music>[];
      for (final raw in list) {
        if (raw is! Map) continue;
        final music = _musicFromCard(_stringKeys(raw));
        if (music.id.isEmpty) continue;
        items.add(music);
        if (items.length >= limit) break;
      }
      return (note: map['note']?.toString() ?? '', items: items);
    } on BiliException catch (e) {
      debugPrint('[DiscoverAPI] fetchMusicRanking: $e');
      return (note: '', items: const <Music>[]);
    }
  }

  /// 版权音乐「热歌榜」当期（`music.bilibili.com/pc/rank`）。
  ///
  /// 两步：`all_period` 找最新一期的 id（按 `publish_time` 取最大，
  /// 不依赖年份分组的顺序），再 `music_list` 取该期 20 首歌。
  /// 每首歌都带创作稿件 bvid/cid，可直接播。
  Future<({int listId, int period, DateTime? publishedAt, List<HotSong> songs})>
  fetchHotSongs({int listType = 1}) async {
    const empty = (listId: 0, period: 0, publishedAt: null, songs: <HotSong>[]);
    try {
      final periods = await _client.get(
        '/x/copyright-music-publicity/toplist/all_period',
        query: {'list_type': '$listType'},
      );
      final list = periods is Map ? periods['list'] : null;
      if (list is! Map) return empty;

      Map? latest;
      for (final perYear in list.values) {
        if (perYear is! List) continue;
        for (final raw in perYear) {
          if (raw is! Map) continue;
          final ts = raw['publish_time'];
          if (ts is! num) continue;
          final latestTs = latest?['publish_time'];
          if (latest == null ||
              (latestTs is num && ts.toInt() > latestTs.toInt())) {
            latest = raw;
          }
        }
      }
      if (latest == null) return empty;

      final listId = (latest['ID'] as num?)?.toInt() ?? 0;
      if (listId <= 0) return empty;
      final period = (latest['priod'] as num?)?.toInt() ?? 0;
      final publishedAt = (latest['publish_time'] as num?)?.toInt();

      final detail = await _client.get(
        '/x/copyright-music-publicity/toplist/music_list',
        query: {'list_id': '$listId'},
      );
      final songs = detail is Map && detail['list'] is List
          ? (detail['list'] as List)
                .whereType<Map>()
                .map((e) => HotSong.fromToplistJson(_stringKeys(e)))
                .where((s) => s.rank > 0)
                .toList()
          : <HotSong>[];
      songs.sort((a, b) => a.rank.compareTo(b.rank));
      return (
        listId: listId,
        period: period,
        publishedAt: publishedAt == null
            ? null
            : DateTime.fromMillisecondsSinceEpoch(publishedAt * 1000),
        songs: songs,
      );
    } on BiliException catch (e) {
      debugPrint('[DiscoverAPI] fetchHotSongs: $e');
      return empty;
    }
  }

  /// 音乐区推荐流（`region/feed/rcmd`）。
  ///
  /// [page] 就是 `display_id`，从 1 开始；`request_cnt` 上限 20。
  /// 接口用 `62013` 表示该页没有内容，这里当"没有更多"返回空列表。
  Future<List<Music>> fetchMusicRegionFeed({
    int page = 1,
    int count = 20,
  }) async {
    try {
      final data = await _client.get(
        '/x/web-interface/region/feed/rcmd',
        query: {
          'display_id': '$page',
          'request_cnt': '${count.clamp(1, 20)}',
          'from_region': '$musicRegionFeedId',
          'device': 'web',
          'plat': '30',
        },
      );
      final map = data is Map<String, dynamic> ? data : const {};
      final archives = map['archives'] is List
          ? map['archives'] as List
          : const [];
      final items = <Music>[];
      for (final raw in archives) {
        if (raw is! Map) continue;
        final music = _musicFromCard(_stringKeys(raw));
        if (music.id.isEmpty) continue;
        items.add(music);
      }
      return items;
    } on BiliApiException catch (e) {
      // 62013 = 该页暂无内容
      if (e.code != 62013) {
        debugPrint('[DiscoverAPI] fetchMusicRegionFeed($page): $e');
      }
      return const <Music>[];
    } on BiliException catch (e) {
      debugPrint('[DiscoverAPI] fetchMusicRegionFeed($page): $e');
      return const <Music>[];
    }
  }

  /// 稿件卡片 → [Music]：补上列表端点给的 `cid`（`fromArchiveJson` 不读它）。
  Music _musicFromCard(Map<String, dynamic> json) {
    final music = Music.fromArchiveJson(json);
    final cid = json['cid']?.toString() ?? '';
    // cid=0 表示接口没给合法分P，留空让播放链路自己补
    if (cid.isEmpty || cid == '0') return music;
    return music.copyWith(cid: cid);
  }
}
