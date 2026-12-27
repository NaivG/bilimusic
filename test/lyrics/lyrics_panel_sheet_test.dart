import 'dart:io';
import 'dart:typed_data';

import 'package:file/file.dart' show File;
import 'package:file/local.dart' show LocalFileSystem;
import 'package:flutter/material.dart';
import 'package:flutter_cache_manager/flutter_cache_manager.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:lyrics_now/lyrics_now.dart';
import 'package:path/path.dart' as p;

import 'package:bilimusic/app/app_providers.dart';
import 'package:bilimusic/domain/artist.dart' as domain;
import 'package:bilimusic/domain/music.dart';
import 'package:bilimusic/features/lyrics/lyrics_service.dart';
import 'package:bilimusic/features/lyrics/widgets/lyrics_panel_sheet.dart';
import 'package:bilimusic/features/playlist/playlist_providers.dart';

void main() {
  testWidgets('歌词浮层包含搜索名称、预选歌词、上传、偏移和清除，并能调整偏移', (tester) async {
    tester.view.physicalSize = const Size(393, 852);
    tester.view.devicePixelRatio = 1;
    addTearDown(() {
      tester.view.resetPhysicalSize();
      tester.view.resetDevicePixelRatio();
    });
    final cacheDir = Directory.systemTemp.createTempSync('lyrics_sheet');
    addTearDown(() {
      if (cacheDir.existsSync()) cacheDir.deleteSync(recursive: true);
    });
    final service = LyricsService(
      cache: _FakeCache(cacheDir),
      finder: _Finder(),
    );
    addTearDown(service.dispose);
    final music = Music(
      id: 'BVsheet',
      cid: '1',
      title: '晴天',
      artist: const domain.Artist(name: '周杰伦'),
      album: '',
      coverUrl: '',
      audioUrl: '',
      duration: const Duration(seconds: 269),
    );

    await tester.runAsync(() async {
      await service.prefetch(music);
    });

    await tester.pumpWidget(
      ProviderScope(
        overrides: [
          currentMusicProvider.overrideWith((ref) => music),
          lyricsServiceProvider.overrideWith((ref) => service),
        ],
        child: MaterialApp(
          home: Scaffold(
            body: Builder(
              builder: (context) => Center(
                child: ElevatedButton(
                  onPressed: () => showLyricsPanelSheet(context),
                  child: const Text('open'),
                ),
              ),
            ),
          ),
        ),
      ),
    );
    await tester.pump();
    await tester.tap(find.text('open'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 800));

    expect(find.text('搜索名称'), findsOneWidget);
    expect(find.text('预选歌词'), findsOneWidget);
    expect(find.text('上传本地歌词 (.lrc)'), findsOneWidget);
    expect(find.text('偏移调整'), findsOneWidget);
    expect(find.text('清除自动歌词'), findsOneWidget);
    expect(find.text('本地缓存'), findsWidgets);
    expect(find.text('auto'), findsWidgets);

    await tester.tap(find.text('+100'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));
    await tester.runAsync(() => Future<void>.delayed(Duration.zero));
    await tester.pump();

    expect(find.text('自定义 - 本地缓存'), findsWidgets);
    expect(find.text('+100 ms'), findsOneWidget);
    expect(find.text('custom'), findsWidgets);
  });
}

class _Finder implements LyricFinder {
  @override
  Future<APIResultList<SongInfo>> searchSongs(SearchQuery query) async {
    return APIResultList<SongInfo>(
      items: [
        SongInfo(
          source: Source.ne,
          id: 'ne-1',
          title: '晴天',
          artist: Artist(['周杰伦']),
          duration: 269000,
        ),
      ],
    );
  }

  @override
  Future<Lyrics?> fetchLyrics({
    required SongInfo song,
    int durationMs = 0,
  }) async {
    final lyrics = Lyrics.fromSong(song);
    lyrics[TrackNames.orig] = LyricsData([
      LyricsLine(
        start: 0,
        end: 3000,
        words: [LyricsWord(start: 0, end: 3000, text: '晴天一句')],
      ),
    ]);
    lyrics.types[TrackNames.orig] = LyricsType.lineByLine;
    return lyrics;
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
    if (old != null && old.existsSync()) old.deleteSync();
    final file = _fs.file(p.join(cacheDir.path, '${_seq++}.$fileExtension'));
    file.writeAsBytesSync(fileBytes);
    _entries[key ?? url] = file;
    return file;
  }

  @override
  Future<FileInfo?> getFileFromCache(
    String key, {
    bool ignoreMemCache = false,
  }) async {
    final file = _entries[key];
    if (file == null || !file.existsSync()) return null;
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
    if (file != null && file.existsSync()) file.deleteSync();
  }

  @override
  Future<void> emptyCache() async {
    for (final file in _entries.values) {
      if (file.existsSync()) file.deleteSync();
    }
    _entries.clear();
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => throw UnimplementedError(
    '测试未实现的 CacheManager 成员：${invocation.memberName}',
  );
}
