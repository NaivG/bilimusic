import 'package:flutter/services.dart';
import 'package:flutter_cache_manager/flutter_cache_manager.dart';
import 'package:flutter_lyric/flutter_lyric.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_riverpod/legacy.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:lyrics_now/lyrics_now.dart';

import 'package:bilimusic/app/app_providers.dart';
import 'package:bilimusic/domain/artist.dart' as domain;
import 'package:bilimusic/domain/music.dart';
import 'package:bilimusic/features/lyrics/lyrics_providers.dart';
import 'package:bilimusic/features/lyrics/lyrics_service.dart';
import 'package:bilimusic/features/lyrics/services/super_lyric_service.dart';
import 'package:bilimusic/features/playlist/playlist_providers.dart';

/// SuperLyric 发布时机：必须等系统媒体会话切到当前曲目，切歌 / 停止时正确清除。
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  const channel = MethodChannel(SuperLyricService.channelName);
  final calls = <MethodCall>[];

  setUp(() {
    calls.clear();
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(channel, (call) async {
          calls.add(call);
          return null;
        });
  });

  tearDown(() {
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(channel, null);
  });

  test('媒体会话切到当前曲目后才发布，切歌在会话切换前保留旧歌词', () async {
    final service = _StubLyricsService();
    service.payloads[LyricsService.songKeyOf(_musicA)] = _payload(
      _musicA,
      'A-line',
    );
    service.payloads[LyricsService.songKeyOf(_musicB)] = _payload(
      _musicB,
      'B-line',
    );

    final container = ProviderContainer(
      overrides: [
        currentMusicProvider.overrideWith((ref) => ref.watch(_queueProvider)),
        lyricsServiceProvider.overrideWith((ref) => service),
        superLyricServiceProvider.overrideWithValue(SuperLyricService()),
      ],
    );
    addTearDown(() {
      container.dispose();
      service.dispose();
    });

    container.listen(superLyricSyncProvider, (_, _) {}, fireImmediately: true);
    final notifications = container.read(notificationServiceProvider);

    container.read(_queueProvider.notifier).state = _musicA;
    await _settle();
    expect(calls, isEmpty, reason: '还没有媒体会话，不应发布');

    notifications.updateMediaInfo(_musicA);
    await _settle();
    expect(calls.map((call) => call.method), ['publish']);
    expect(_documentOf(calls.single)['id'], LyricsService.songKeyOf(_musicA));
    expect(_documentOf(calls.single)['title'], '甲曲');

    // 队列切到 B，但系统媒体会话还停在 A（模拟 crossfade / 元数据尚未上报）。
    container.read(_queueProvider.notifier).state = _musicB;
    await _settle();
    expect(calls, hasLength(1), reason: '元数据没切之前不能抢跑发布 B 或清掉 A');

    notifications.updateMediaInfo(_musicB);
    await _settle();
    expect(calls.map((call) => call.method), ['publish', 'publish']);
    expect(_documentOf(calls.last)['id'], LyricsService.songKeyOf(_musicB));
    expect(_documentOf(calls.last)['title'], '乙曲');
  });

  test('歌词缺失时清除旧歌词，歌词到达后再发布', () async {
    final service = _StubLyricsService();
    service.payloads[LyricsService.songKeyOf(_musicA)] = _payload(
      _musicA,
      'A-line',
    );

    final container = ProviderContainer(
      overrides: [
        currentMusicProvider.overrideWith((ref) => ref.watch(_queueProvider)),
        lyricsServiceProvider.overrideWith((ref) => service),
        superLyricServiceProvider.overrideWithValue(SuperLyricService()),
      ],
    );
    addTearDown(() {
      container.dispose();
      service.dispose();
    });

    container.listen(superLyricSyncProvider, (_, _) {}, fireImmediately: true);
    final notifications = container.read(notificationServiceProvider);

    container.read(_queueProvider.notifier).state = _musicA;
    await _settle();
    notifications.updateMediaInfo(_musicA);
    await _settle();
    expect(calls.map((call) => call.method), ['publish']);

    // 切到还没有歌词的 B：先清掉 A 的歌词，不能让旧歌词挂在 B 上。
    final marker = calls.length;
    container.read(_queueProvider.notifier).state = _musicB;
    await _settle();
    notifications.updateMediaInfo(_musicB);
    await _settle();
    expect(calls.skip(marker).map((call) => call.method), ['clear']);

    // B 的歌词随后到达：重新发布，且重复通知不会重复发送。
    service.payloads[LyricsService.songKeyOf(_musicB)] = _payload(
      _musicB,
      'B-line',
    );
    service.refresh();
    await _settle();
    final afterLyrics = calls.length;
    expect(calls.skip(marker).map((call) => call.method), ['clear', 'publish']);
    expect(_documentOf(calls.last)['id'], LyricsService.songKeyOf(_musicB));

    service.refresh();
    await _settle();
    expect(calls, hasLength(afterLyrics), reason: '同一份文档不应重复发布');

    // 停止播放：媒体会话清空，必须清除已发布歌词，且只清一次。
    notifications.stop();
    await _settle();
    expect(calls.last.method, 'clear');
    final afterStop = calls.length;
    notifications.stop();
    await _settle();
    expect(calls, hasLength(afterStop));
  });
}

Future<void> _settle() async {
  for (var i = 0; i < 6; i++) {
    await Future<void>.delayed(Duration.zero);
  }
}

Map<Object?, Object?> _documentOf(MethodCall call) =>
    call.arguments as Map<Object?, Object?>;

final _queueProvider = StateProvider<Music?>((ref) => null);

final _musicA = Music(
  id: 'BV1aa',
  cid: 'cid-a',
  title: '甲曲',
  artist: const domain.Artist(name: '甲歌手'),
  album: '甲专辑',
  coverUrl: '',
  audioUrl: '',
  duration: const Duration(seconds: 200),
);

final _musicB = Music(
  id: 'BV1bb',
  cid: 'cid-b',
  title: '乙曲',
  artist: const domain.Artist(name: '乙歌手'),
  album: '乙专辑',
  coverUrl: '',
  audioUrl: '',
  duration: const Duration(seconds: 180),
);

LyricsPayload _payload(Music music, String text) => LyricsPayload(
  sourceId: 'test:${music.id}',
  songKey: LyricsService.songKeyOf(music),
  document: LyricDocument(
    lines: [
      LyricLine(
        start: Duration.zero,
        end: const Duration(seconds: 3),
        text: text,
      ),
    ],
  ),
);

/// 只覆盖 [LyricsService.lyricsFor]，避免测试走真实的缓存 / 搜索链路。
class _StubLyricsService extends LyricsService {
  _StubLyricsService() : super(cache: _UnusedCache(), finder: _UnusedFinder());

  final Map<String, LyricsPayload> payloads = {};

  void refresh() => notifyListeners();

  @override
  Future<LyricsPayload?> lyricsFor(Music music) async =>
      payloads[LyricsService.songKeyOf(music)];
}

class _UnusedCache implements CacheManager {
  @override
  dynamic noSuchMethod(Invocation invocation) =>
      throw UnimplementedError('测试不应访问歌词缓存：${invocation.memberName}');
}

class _UnusedFinder implements LyricFinder {
  @override
  dynamic noSuchMethod(Invocation invocation) =>
      throw UnimplementedError('测试不应发起歌词搜索：${invocation.memberName}');
}
