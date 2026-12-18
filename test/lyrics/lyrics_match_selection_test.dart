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
import 'package:bilimusic/features/lyrics/lyrics_service.dart';

/// 候选匹配 / 自动选源 / 取词重试 / 标题兜底 / 候选表缓存的守门测试。
void main() {
  late Directory cacheDir;
  late _FakeCache cache;

  setUp(() async {
    cacheDir = await Directory.systemTemp.createTemp('lyrics_match');
    cache = _FakeCache(cacheDir);
  });

  tearDown(() async {
    if (cacheDir.existsSync()) await cacheDir.delete(recursive: true);
  });

  Music music(String title, String artist, {int? seconds}) => Music(
    id: 'BV$title',
    cid: 'cid-$title',
    title: title,
    artist: domain.Artist(name: artist),
    album: '',
    coverUrl: '',
    duration: seconds == null ? null : Duration(seconds: seconds),
    audioUrl: '',
  );

  test('跳过翻唱 / 同歌手的别的歌 / Live，挑中 QM 的逐字原曲', () async {
    final finder = _Finder()
      ..results = [
        _song(Source.ne, 'cover', '晴天 (原唱 周杰伦)', 'RyaVocal', 270, '晴天'),
        _song(Source.ne, 'wrong', '稻香', '周杰伦', 223, '魔杰座'),
        _song(Source.kg, 'live', '晴天 (Live)', '周杰伦', 299, '演唱会'),
        _song(Source.qm, 'orig', '晴天', '周杰伦', 269, '叶惠美'),
        _song(Source.lrclib, 'lrc', '晴天', '周杰伦', 270, '晴天'),
      ]
      ..lyricsFor = {
        'qm:orig': _verbatim('qm-orig'),
        'kg:live': _line('kg-live'),
        'lrclib:lrc': _line('lrclib-lrc'),
        'ne:cover': _line('ne-cover'),
        'ne:wrong': _line('ne-wrong'),
      };
    final service = LyricsService(cache: cache, finder: finder);

    final result = await service.prefetch(music('晴天', '周杰伦', seconds: 269));

    expect(result?.autoPayload?.sourceId, 'qm:orig');
    expect(
      result!.autoPayload!.document.lines.single.text,
      'qm-orig',
      reason: '逐字原曲应优先于翻唱/其他歌',
    );
    expect(
      finder.fetched.keys,
      isNot(contains('ne:cover')),
      reason: '低分翻唱不应进入取词阶段',
    );
    expect(finder.fetched.keys, isNot(contains('ne:wrong')));
    service.dispose();
  });

  test('最高分候选取词失败时继续尝试同源下一个候选', () async {
    final finder = _Finder()
      ..results = [
        _song(Source.kg, 'bad', '晴天', '周杰伦', 269, '叶惠美'),
        _song(Source.kg, 'good', '晴天', '周杰伦', 269, '叶惠美'),
      ]
      ..lyricsFor = {'kg:good': _line('kg-good')};
    final service = LyricsService(cache: cache, finder: finder);

    final result = await service.prefetch(music('晴天', '周杰伦', seconds: 269));

    expect(finder.fetched.keys.first, 'kg:bad');
    expect(result?.autoPayload?.sourceId, 'kg:good');
    expect(result?.autoPayload?.document.lines.single.text, 'kg-good');
    service.dispose();
  });

  test('搜索先用去噪关键字；打不到结果再退回原题+UP 主', () async {
    final finder = _Finder()
      ..resultsByKeyword = {
        // 清洗后的主关键字只搜到无关结果
        '晴天': [_song(Source.ne, 'junk', '布拉格广场', '蔡依林', 294, '看我72变')],
        // 兜底关键字（带原始噪音标题 + UP 主）才命中
        '【4K修复】晴天 音乐搬运工': [_song(Source.qm, 'ok', '晴天', '周杰伦', 269, '叶惠美')],
      }
      ..lyricsFor = {'qm:ok': _verbatim('fallback-ok')};
    final service = LyricsService(cache: cache, finder: finder);

    final result = await service.prefetch(
      music('【4K修复】晴天', '音乐搬运工', seconds: 269),
    );

    expect(finder.searchedKeywords, ['晴天', '【4K修复】晴天 音乐搬运工']);
    expect(result?.autoPayload?.sourceId, 'qm:ok');
    service.dispose();
  });

  test('缓存恢复后仍可手动切到非自动来源（候选表随 sources 落盘）', () async {
    final firstFinder = _Finder()
      ..results = [
        _song(Source.qm, 'q1', '晴天', '周杰伦', 269, '叶惠美'),
        _song(Source.ne, 'n1', '晴天', '周杰伦', 269, '叶惠美'),
      ]
      ..lyricsFor = {'qm:q1': _verbatim('qm-line'), 'ne:n1': _line('ne-line')};
    final first = LyricsService(cache: cache, finder: firstFinder);
    final firstResult = await first.prefetch(music('晴天', '周杰伦', seconds: 269));
    expect(firstResult?.autoPayload?.sourceId, 'qm:q1');
    first.dispose();

    final secondFinder = _Finder()
      ..lyricsFor = {'ne:n1': _line('ne-line-after-restart')};
    final second = LyricsService(cache: cache, finder: secondFinder);
    final target = music('晴天', '周杰伦', seconds: 269);
    final restored = await second.prefetch(target);
    expect(restored?.autoPayload?.sourceId, 'qm:q1');
    expect(secondFinder.searchedKeywords, isEmpty, reason: '自动载荷命中磁盘缓存');

    final switched = await second.fetchBySourceId('ne:n1', target);
    expect(switched?.sourceId, 'ne:n1');
    expect(switched?.document.lines.single.text, 'ne-line-after-restart');
    expect(secondFinder.searchedKeywords, isEmpty);
    second.dispose();
  });

  test('标题噪音 / UP 主噪音 / 时长偏移仍能命中 NE 候选', () async {
    final finder = _Finder()
      ..resultsByKeyword = {
        '周杰伦 晴天': [_song(Source.ne, 'ne-ok', '晴天', '周杰伦', 269, '叶惠美')],
      }
      ..lyricsFor = {'ne:ne-ok': _verbatim('ne-ok')};
    final service = LyricsService(cache: cache, finder: finder);

    final result = await service.prefetch(
      music('【4K修复】周杰伦《晴天》动态歌词', '音乐搬运工', seconds: 310),
    );

    expect(finder.searchedKeywords, ['周杰伦 晴天']);
    expect(result?.autoPayload?.sourceId, 'ne:ne-ok');
    expect(result?.sources.any((source) => source.id == 'ne:ne-ok'), isTrue);
    service.dispose();
  });

  test('原版优先于 3D环绕版等同歌版本', () async {
    final finder = _Finder()
      ..results = [
        _song(Source.ne, 'fx', '稻香 (3D环绕版)', '周杰伦', 219, ''),
        _song(Source.ne, 'orig', '稻香', '周杰伦', 223, '魔杰座'),
      ]
      ..lyricsFor = {'ne:fx': _line('fx'), 'ne:orig': _line('orig')};
    final service = LyricsService(cache: cache, finder: finder);

    final result = await service.prefetch(music('稻香', '音乐搬运工', seconds: 223));

    expect(result?.autoPayload?.sourceId, 'ne:orig');
    expect(finder.fetched.keys, isNot(contains('ne:fx')));
    service.dispose();
  });

  test('目标标题本身带 (Live) 时优先 Live 版本而不是原版', () async {
    final finder = _Finder()
      ..results = [
        _song(Source.kg, 'studio', '晴天', '周杰伦', 269, '叶惠美'),
        _song(Source.kg, 'live', '晴天 (Live)', '周杰伦', 299, '演唱会'),
      ]
      ..lyricsFor = {'kg:studio': _line('studio'), 'kg:live': _line('live')};
    final service = LyricsService(cache: cache, finder: finder);

    final result = await service.prefetch(
      music('晴天 (Live)', '音乐现场', seconds: 299),
    );

    expect(result?.autoPayload?.sourceId, 'kg:live');
    expect(
      result?.autoPayload?.document.lines.single.text,
      'live',
      reason: '不能把原版歌词贴给 Live 视频',
    );
    service.dispose();
  });

  test('候选标题只命中标题里的艺人名（YOASOBI）时不算同一首', () async {
    final finder = _Finder()
      ..results = [
        _song(Source.kg, 'wrong', 'YOASOBI', '404赫兹', 215, 'YOASOBI'),
        _song(Source.ne, 'idol', 'アイドル', 'YOASOBI', 213, 'アイドル'),
      ]
      ..lyricsFor = {'kg:wrong': _line('wrong'), 'ne:idol': _verbatim('idol')};
    final service = LyricsService(cache: cache, finder: finder);

    final result = await service.prefetch(
      music(
        'YOASOBI「アイドル」Official Music Video',
        'Ayase / YOASOBI',
        seconds: 213,
      ),
    );

    expect(result?.autoPayload?.sourceId, 'ne:idol');
    expect(finder.fetched.keys, isNot(contains('kg:wrong')));
    service.dispose();
  });
}

SongInfo _song(
  Source source,
  String id,
  String title,
  String artist,
  int seconds,
  String album,
) => SongInfo(
  source: source,
  id: id,
  title: title,
  artist: Artist(artist),
  album: album,
  duration: seconds * 1000,
);

Lyrics _line(String text) => _buildLyrics(text, verbatim: false);

Lyrics _verbatim(String text) => _buildLyrics(text, verbatim: true);

Lyrics _buildLyrics(String text, {required bool verbatim}) {
  final lyrics = Lyrics.fromSong(
    const SongInfo(source: Source.kg, title: 'placeholder'),
  );
  lyrics[TrackNames.orig] = LyricsData([
    LyricsLine(
      start: 0,
      end: 3000,
      words: [LyricsWord(start: 0, end: 3000, text: text)],
    ),
  ]);
  lyrics.types[TrackNames.orig] = verbatim
      ? LyricsType.verbatim
      : LyricsType.lineByLine;
  return lyrics;
}

class _Finder implements LyricFinder {
  List<SongInfo> results = const [];
  Map<String, List<SongInfo>> resultsByKeyword = const {};
  Map<String, Lyrics> lyricsFor = const {};
  final List<String> searchedKeywords = [];
  final Map<String, Lyrics?> fetched = {};

  @override
  Future<APIResultList<SongInfo>> searchSongs(SearchQuery query) async {
    searchedKeywords.add(query.keyword);
    final items = resultsByKeyword[query.keyword] ?? results;
    return APIResultList<SongInfo>(
      items: items,
      sourceRanges: {
        for (final source in items.map((s) => s.source).toSet())
          source: (
            start: 0,
            end: items.where((s) => s.source == source).length - 1,
            total: items.where((s) => s.source == source).length,
          ),
      },
    );
  }

  @override
  Future<Lyrics?> fetchLyrics({
    required SongInfo song,
    int durationMs = 0,
  }) async {
    final key = '${song.source.name}:${song.id}';
    final lyrics = lyricsFor[key];
    fetched[key] = lyrics;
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
  Future<void> emptyCache() async {
    for (final file in _entries.values) {
      if (await file.exists()) await file.delete();
    }
    _entries.clear();
  }

  @override
  dynamic noSuchMethod(Invocation invocation) =>
      throw UnimplementedError('${invocation.memberName}');
}
