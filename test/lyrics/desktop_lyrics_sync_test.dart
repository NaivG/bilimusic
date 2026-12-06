import 'package:desktop_lyrics/desktop_lyrics.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter_cache_manager/flutter_cache_manager.dart';
import 'package:flutter_lyric/flutter_lyric.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_riverpod/legacy.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:lyrics_now/lyrics_now.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:bilimusic/app/app_providers.dart';
import 'package:bilimusic/domain/artist.dart' as domain;
import 'package:bilimusic/domain/music.dart';
import 'package:bilimusic/features/lyrics/lyric_progress_source.dart';
import 'package:bilimusic/features/lyrics/lyrics_providers.dart';
import 'package:bilimusic/features/lyrics/lyrics_service.dart';
import 'package:bilimusic/features/player/models/player_state.dart';
import 'package:bilimusic/features/playlist/playlist_providers.dart';
import 'package:bilimusic/features/settings/settings_manager.dart';

/// 桌面歌词切歌契约：旧句子必须先清掉，重建时不能顺手 hide。
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  const channel = MethodChannel('desktop_lyrics');
  final calls = <MethodCall>[];

  setUp(() {
    calls.clear();
    SharedPreferences.setMockInitialValues({});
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

  test('切歌先清空旧歌词，且重建不会 hide 掉重新启用的窗口', () async {
    final settings = SettingsManager();
    await settings.init();

    final controller = DesktopLyrics(channel: channel);
    await controller.apply(
      controller.state.copyWith(
        interaction: controller.state.interaction.copyWith(enabled: true),
      ),
    );

    final position = ValueNotifier<Duration>(Duration.zero);
    final playerState = ValueNotifier<PlayerState>(const PlayerPaused());
    final progress = PlayerLyricProgressSource(
      positionTicks: position,
      playerState: playerState,
      readPosition: () => position.value,
    );

    final service = _StubLyricsService();
    service.payloads[LyricsService.songKeyOf(_musicA)] = _payload(
      _musicA,
      'A-line',
      start: Duration.zero,
    );
    // B 的第一句在 5 秒后：切歌瞬间 resolver 返回 null，只剩清空帧可看。
    service.payloads[LyricsService.songKeyOf(_musicB)] = _payload(
      _musicB,
      'B-line',
      start: const Duration(seconds: 5),
    );

    final container = ProviderContainer(
      overrides: [
        settingsManagerProvider.overrideWith((ref) => settings),
        desktopLyricsControllerProvider.overrideWith((ref) => controller),
        lyricProgressSourceProvider.overrideWith((ref) => progress),
        currentMusicProvider.overrideWith((ref) => ref.watch(_queueProvider)),
        lyricsServiceProvider.overrideWith((ref) => service),
      ],
    );
    addTearDown(() {
      container.dispose();
      progress.dispose();
      controller.dispose();
      service.dispose();
      position.dispose();
      playerState.dispose();
    });

    // 桌面歌词开关是运行期内存状态，默认关闭；测试里先打开。
    container.read(desktopLyricsEnabledProvider.notifier).toggle();

    container.listen(
      desktopLyricsSyncProvider,
      (_, _) {},
      fireImmediately: true,
    );

    container.read(_queueProvider.notifier).state = _musicA;
    await Future<void>.delayed(const Duration(milliseconds: 150));

    final framesBeforeSwitch = _frames(calls);
    expect(
      framesBeforeSwitch.any((args) => args['currentLine'] == 'A-line'),
      isTrue,
      reason: '切歌前应先正常显示当前歌词',
    );

    final switchMarker = calls.length;
    container.read(_queueProvider.notifier).state = _musicB;
    await Future<void>.delayed(const Duration(milliseconds: 150));

    final configCalls = calls
        .where((call) => call.method == 'updateConfig')
        .map((call) => call.arguments as Map<Object?, Object?>)
        .toList();
    expect(
      configCalls.every((args) => args['enabled'] == true),
      isTrue,
      reason: '切歌重建不该发出禁用配置，否则会把刚重新启用的窗口一直藏在后面',
    );

    final framesAfterSwitch = _frames(calls.skip(switchMarker));
    expect(
      framesAfterSwitch.any((args) => args['currentLine'] == ''),
      isTrue,
      reason: '切歌时必须先发一帧空白，清掉上一首的句子',
    );
    expect(
      framesAfterSwitch.last['currentLine'],
      '',
      reason: 'B 还在前奏时屏幕上应保持空白，不能留着 A 的歌词',
    );
  });
}

List<Map<Object?, Object?>> _frames(Iterable<MethodCall> calls) => calls
    .where((call) => call.method == 'updateLyricFrame')
    .map((call) => call.arguments as Map<Object?, Object?>)
    .toList();

final _queueProvider = StateProvider<Music?>((ref) => null);

final _musicA = Music(
  id: 'BV1aa',
  cid: 'cid-a',
  title: '甲曲',
  artist: const domain.Artist(name: '甲歌手'),
  album: '',
  coverUrl: '',
  audioUrl: '',
);

final _musicB = Music(
  id: 'BV1bb',
  cid: 'cid-b',
  title: '乙曲',
  artist: const domain.Artist(name: '乙歌手'),
  album: '',
  coverUrl: '',
  audioUrl: '',
);

LyricsPayload _payload(Music music, String text, {required Duration start}) =>
    LyricsPayload(
      sourceId: 'test:${music.id}',
      songKey: LyricsService.songKeyOf(music),
      document: LyricDocument(
        lines: [
          LyricLine(
            start: start,
            end: start + const Duration(seconds: 3),
            text: text,
          ),
        ],
      ),
    );

/// 只覆盖 [LyricsService.lyricsFor]，避免测试走真实的缓存 / 搜索链路。
class _StubLyricsService extends LyricsService {
  _StubLyricsService() : super(cache: _UnusedCache(), finder: _UnusedFinder());

  final Map<String, LyricsPayload> payloads = {};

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
