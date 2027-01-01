import 'dart:io';
import 'dart:typed_data';

import 'package:file/file.dart' show File;
import 'package:file/local.dart' show LocalFileSystem;
import 'package:flutter_cache_manager/flutter_cache_manager.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:lyrics_now/lyrics_now.dart';
import 'package:path/path.dart' as p;

import 'package:bilimusic/domain/artist.dart' as domain;
import 'package:bilimusic/domain/music.dart';
import 'package:bilimusic/features/lyrics/lyric_source.dart';
import 'package:bilimusic/features/lyrics/lyrics_service.dart';

void main() {
  late Directory cacheDir;
  late _FakeCache cache;
  late _Finder finder;

  Music sampleMusic() => Music(
    id: 'BV1xx411c7mD',
    cid: '12345',
    title: '晴天',
    artist: const domain.Artist(name: '周杰伦'),
    album: '',
    coverUrl: '',
    audioUrl: '',
    duration: const Duration(seconds: 269),
  );

  setUp(() async {
    cacheDir = await Directory.systemTemp.createTemp('lyrics_custom');
    cache = _FakeCache(cacheDir);
    finder = _Finder()
      ..results = [_song(Source.ne, 'n1', '晴天', '周杰伦', 269)]
      ..lyricsFor = {'ne:n1': _line('ne-line')};
  });

  tearDown(() async {
    if (cacheDir.existsSync()) await cacheDir.delete(recursive: true);
  });

  test('自动搜索预选的缓存歌词标记为 auto，名称固定为「本地缓存」', () async {
    final music = sampleMusic();
    final service = LyricsService(cache: cache, finder: finder);
    addTearDown(service.dispose);

    final result = await service.prefetch(music);
    expect(result?.autoPayload?.kind, LyricKind.auto);
    expect(result?.autoPayload?.name, autoLyricCachedName);
    expect(result?.autoPayload?.isAuto, isTrue);

    final second = LyricsService(cache: cache, finder: finder);
    addTearDown(second.dispose);
    final reloaded = await second.lyricsFor(music);
    expect(reloaded?.kind, LyricKind.auto);
    expect(reloaded?.name, autoLyricCachedName);
    expect(finder.searchedKeywords, ['晴天 周杰伦']);
  });

  test('手选候选保留候选原名且仍属 auto，不变成 custom', () async {
    final music = sampleMusic();
    final service = LyricsService(cache: cache, finder: finder);
    addTearDown(service.dispose);
    await service.prefetch(music);

    final candidate = service
        .sourcesFor(music)
        .firstWhere((source) => source.id == 'ne:n1');
    final payload = await service.fetchBySourceId(candidate.id, music);

    expect(payload?.kind, LyricKind.auto);
    expect(payload?.name, candidate.name);
    expect(payload?.name, contains('网易云音乐'));
    expect(service.hasCustomLyrics(music), isFalse);
  });

  test('auto 歌词调偏移后变为 custom，名称为「自定义 - 原名」，并持久化', () async {
    final music = sampleMusic();
    final service = LyricsService(cache: cache, finder: finder);
    addTearDown(service.dispose);
    final auto = await service.lyricsFor(music);
    expect(auto?.document.offset, Duration.zero);

    final adjusted = await service.adjustOffset(music, 250, payload: auto);
    expect(adjusted?.kind, LyricKind.custom);
    expect(adjusted?.sourceId, customLyricSourceId);
    expect(adjusted?.name, '自定义 - 本地缓存');
    expect(adjusted?.offsetMs, 250);
    expect(adjusted?.document.offset, const Duration(milliseconds: 250));

    final again = await service.adjustOffset(music, -100);
    expect(again?.name, '自定义 - 本地缓存');
    expect(again?.offsetMs, 150);
    expect(again?.document.offset, const Duration(milliseconds: 150));

    final second = LyricsService(cache: cache, finder: finder);
    addTearDown(second.dispose);
    final reloaded = await second.lyricsFor(music);
    expect(reloaded?.kind, LyricKind.custom);
    expect(reloaded?.name, '自定义 - 本地缓存');
    expect(reloaded?.offsetMs, 150);
    expect(reloaded?.document.offset, const Duration(milliseconds: 150));
  });

  test('手选候选调偏移得到「自定义 - <候选名>」', () async {
    final music = sampleMusic();
    final service = LyricsService(cache: cache, finder: finder);
    addTearDown(service.dispose);
    await service.prefetch(music);

    final candidate = service
        .sourcesFor(music)
        .firstWhere((source) => source.id == 'ne:n1');
    final payload = await service.fetchBySourceId(candidate.id, music);
    final adjusted = await service.adjustOffset(music, 100, payload: payload);

    expect(adjusted?.kind, LyricKind.custom);
    expect(adjusted?.name, '自定义 - ${candidate.name}');
    expect(adjusted?.document.offset, const Duration(milliseconds: 100));
  });

  test('上传本地 .lrc 得到 custom 歌词，文件名去掉 .lrc 后缀', () async {
    final music = sampleMusic();
    final service = LyricsService(cache: cache, finder: finder);
    addTearDown(service.dispose);
    final uploaded = await service.importLocalLyrics(
      music,
      lrc: '[00:01.00]第一句\n[00:03.00]第二句\n',
      fileName: '我的晴天.lrc',
    );

    expect(uploaded.kind, LyricKind.custom);
    expect(uploaded.sourceId, customLyricSourceId);
    expect(uploaded.name, '自定义 - 我的晴天');
    expect(uploaded.offsetMs, 0);
    expect(uploaded.document.lines.map((line) => line.text).toList(), [
      '第一句',
      '第二句',
    ]);
    expect(uploaded.document.lines.first.start, const Duration(seconds: 1));

    final adjusted = await service.adjustOffset(music, 300, payload: uploaded);
    expect(adjusted?.kind, LyricKind.custom);
    expect(adjusted?.name, '自定义 - 我的晴天');
    expect(adjusted?.offsetMs, 300);
    expect(adjusted?.document.offset, const Duration(milliseconds: 300));

    final second = LyricsService(cache: cache, finder: finder);
    addTearDown(second.dispose);
    final reloaded = await second.lyricsFor(music);
    expect(reloaded?.name, '自定义 - 我的晴天');
    expect(reloaded?.isCustom, isTrue);
    expect(reloaded?.offsetMs, 300);
    expect(second.hasCustomLyrics(music), isTrue);
    expect(
      second.sourcesFor(music).any((s) => s.id == customLyricSourceId),
      isTrue,
    );
  });

  test('弹层搜索名称是临时词：只影响那次手动搜索，不改变自动搜索关键词', () async {
    final music = sampleMusic();
    final service = LyricsService(cache: cache, finder: finder);
    addTearDown(service.dispose);
    finder.resultsByKeyword = {
      '周杰伦 晴天': [_song(Source.ne, 'ne-ok', '晴天', '周杰伦', 269)],
      '晴天 周杰伦': [_song(Source.qm, 'qm-ok', '晴天', '周杰伦', 269)],
    };
    finder.lyricsFor = {
      'ne:ne-ok': _line('ne-line'),
      'qm:qm-ok': _line('qm-line'),
    };

    final candidates = await service.searchCandidates(music, '周杰伦 晴天');
    expect(finder.searchedKeywords, ['周杰伦 晴天']);
    expect(candidates, hasLength(1));
    expect(candidates.single.kind, LyricKind.auto);
    expect(candidates.single.name, contains('网易云音乐'));

    final auto = await service.prefetch(music);
    expect(finder.searchedKeywords, ['周杰伦 晴天', '晴天 周杰伦']);
    expect(auto?.autoPayload?.sourceId, 'qm:qm-ok');
    expect(auto?.autoPayload?.name, autoLyricCachedName);
  });

  test('已有 custom 时手动搜索的候选不会被 prefetch 用旧缓存覆盖', () async {
    final music = sampleMusic();
    final service = LyricsService(cache: cache, finder: finder);
    addTearDown(service.dispose);
    await service.importLocalLyrics(
      music,
      lrc: '[00:01.00]自定义\n',
      fileName: 'c.lrc',
    );
    finder.resultsByKeyword = {
      '周杰伦 晴天': [_song(Source.ne, 'ne-ok', '晴天', '周杰伦', 269)],
    };
    finder.lyricsFor = {'ne:ne-ok': _line('ne-line')};

    await service.searchCandidates(music, '周杰伦 晴天');
    final result = await service.prefetch(music);

    expect(result?.selectedPayload?.name, '自定义 - c');
    expect(
      service.sourcesFor(music).any((source) => source.id == 'ne:ne-ok'),
      isTrue,
      reason: '弹层手动搜索的候选只在内存中，prefetch 不能把它们冲掉',
    );
  });

  test('清空全部 auto 缓存保留 custom 歌词', () async {
    final music = sampleMusic();
    final service = LyricsService(cache: cache, finder: finder);
    addTearDown(service.dispose);
    await service.prefetch(music);
    await service.importLocalLyrics(
      music,
      lrc: '[00:01.00]自定义一句\n',
      fileName: 'custom.lrc',
    );
    final searchBefore = finder.searchedKeywords.length;

    await service.clearCache();

    expect(service.hasCustomLyrics(music), isTrue);
    expect(service.customPayloadFor(music)?.name, '自定义 - custom');
    final after = await service.lyricsFor(music);
    expect(after?.kind, LyricKind.custom);
    expect(after?.name, '自定义 - custom');
    expect(
      finder.searchedKeywords.length,
      searchBefore,
      reason: '有 custom 时清 auto 后不需要重新联网搜索',
    );

    // 重新创建服务模拟冷启动：custom 仍在磁盘上。
    final restarted = LyricsService(cache: cache, finder: finder);
    addTearDown(restarted.dispose);
    final reloaded = await restarted.lyricsFor(music);
    expect(reloaded?.kind, LyricKind.custom);
    expect(reloaded?.name, '自定义 - custom');
    expect(reloaded?.document.lines.single.text, '自定义一句');
  });

  test('已有 custom 且无 auto 载荷时，重复 prefetch 不应反复 notify（防重建死循环）', () async {
    final music = sampleMusic();
    final service = LyricsService(cache: cache, finder: finder);
    addTearDown(service.dispose);
    await service.importLocalLyrics(
      music,
      lrc: '[00:01.00]自定义\n',
      fileName: 'loop.lrc',
    );

    var notified = 0;
    service.addListener(() => notified++);

    // 第一次兜底会初始化来源表，最多通知一次。
    final first = await service.prefetch(music);
    expect(first?.selectedPayload?.kind, LyricKind.custom);
    final afterFirst = notified;

    for (var i = 0; i < 3; i++) {
      final result = await service.prefetch(music);
      expect(result?.selectedPayload?.kind, LyricKind.custom);
    }
    expect(
      notified,
      afterFirst,
      reason: '状态没变化时不能 notify，否则当前歌词 provider 会无限重建卡死主 isolate',
    );
  });

  test('清当前歌曲 auto 保留 custom；没有 custom 时本次播放不立刻重搜', () async {
    final music = sampleMusic();
    final service = LyricsService(cache: cache, finder: finder);
    addTearDown(service.dispose);
    await service.prefetch(music);
    final custom = await service.importLocalLyrics(
      music,
      lrc: '[00:01.00]保留我\n',
      fileName: 'keep.lrc',
    );
    await service.clearAutoLyrics(music);

    expect(service.hasAutoLyrics(music), isFalse);
    expect(service.hasCustomLyrics(music), isTrue);
    final after = await service.lyricsFor(music);
    expect(after?.kind, LyricKind.custom);
    expect(after?.name, custom.name);
    expect(
      service
          .sourcesFor(music)
          .any(
            (source) =>
                source.id != localLyricSourceId &&
                source.id != customLyricSourceId,
          ),
      isFalse,
    );

    // 另一首没有 custom 的歌：清完后当前播放内不再自动联网重搜。
    final other = Music(
      id: 'BVother',
      cid: '1',
      title: '稻香',
      artist: const domain.Artist(name: '周杰伦'),
      album: '',
      coverUrl: '',
      audioUrl: '',
    );
    await service.prefetch(other);
    final searches = finder.searchedKeywords.length;
    await service.clearAutoLyrics(other);
    final again = await service.lyricsFor(other);
    expect(finder.searchedKeywords.length, searches);
    expect(again, isNull);
  });
}

SongInfo _song(
  Source source,
  String id,
  String title,
  String artist,
  int seconds,
) => SongInfo(
  source: source,
  id: id,
  title: title,
  artist: Artist([artist]),
  duration: seconds * 1000,
);

Lyrics _line(String text) {
  final lyrics = Lyrics.fromSong(
    const SongInfo(source: Source.ne, title: 'placeholder'),
  );
  lyrics[TrackNames.orig] = LyricsData([
    LyricsLine(
      start: 0,
      end: 3000,
      words: [LyricsWord(start: 0, end: 3000, text: text)],
    ),
  ]);
  lyrics.types[TrackNames.orig] = LyricsType.lineByLine;
  return lyrics;
}

class _Finder implements LyricFinder {
  List<SongInfo> results = const [];
  Map<String, List<SongInfo>> resultsByKeyword = const {};
  Map<String, Lyrics> lyricsFor = const {};
  final List<String> searchedKeywords = [];

  @override
  Future<APIResultList<SongInfo>> searchSongs(SearchQuery query) async {
    searchedKeywords.add(query.keyword);
    final items = resultsByKeyword[query.keyword] ?? results;
    return APIResultList<SongInfo>(items: items);
  }

  @override
  Future<Lyrics?> fetchLyrics({
    required SongInfo song,
    int durationMs = 0,
  }) async {
    final key = '${song.source.name}:${song.id}';
    final lyrics = lyricsFor[key];
    if (lyrics == null) return null;
    final copy = Lyrics(LyricInfo(source: song.source, songInfo: song));
    copy[TrackNames.orig] = lyrics[TrackNames.orig]!;
    copy.types[TrackNames.orig] = lyrics.types[TrackNames.orig]!;
    return copy;
  }

  @override
  dynamic noSuchMethod(Invocation invocation) =>
      throw UnimplementedError('${invocation.memberName}');
}

class _FakeCache implements CacheManager {
  _FakeCache(this.cacheDir);

  static const LocalFileSystem _fs = LocalFileSystem();
  final Directory cacheDir;
  final Map<String, File> _entries = {};
  int _seq = 0;

  @override
  Future<File> putFile(
    String url,
    Uint8List fileBytes, {
    String? key,
    String? eTag,
    Duration maxAge = const Duration(days: 30),
    String fileExtension = 'file',
  }) async {
    final old = _entries[key ?? url];
    if (old != null && await old.exists()) await old.delete();
    final file = _fs.file(p.join(cacheDir.path, '${_seq++}.$fileExtension'));
    await file.writeAsBytes(fileBytes);
    _entries[key ?? url] = file;
    return file;
  }

  @override
  Future<FileInfo?> getFileFromCache(
    String key, {
    bool ignoreMemCache = false,
  }) async {
    final file = _entries[key];
    if (file == null || !await file.exists()) return null;
    return FileInfo(
      file,
      FileSource.Cache,
      DateTime.now().add(const Duration(days: 30)),
      key,
    );
  }

  @override
  Future<void> removeFile(String key) async {
    final file = _entries.remove(key);
    if (file != null && await file.exists()) await file.delete();
  }

  @override
  Future<void> emptyCache() async {
    for (final file in _entries.values) {
      if (await file.exists()) await file.delete();
    }
    _entries.clear();
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => throw UnimplementedError(
    '测试未实现的 CacheManager 成员：${invocation.memberName}',
  );
}
