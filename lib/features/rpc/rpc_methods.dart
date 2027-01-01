import 'dart:io' show Platform;

import 'package:bilimusic/core/network/api_service.dart';
import 'package:bilimusic/core/network/bili_exception.dart';
import 'package:bilimusic/core/rpc/json_rpc.dart';
import 'package:bilimusic/core/rpc/rpc_method_registry.dart';
import 'package:bilimusic/domain/music.dart';
import 'package:bilimusic/domain/play_mode.dart';
import 'package:bilimusic/domain/search_result.dart';
import 'package:bilimusic/features/player/logic/dual_audio_service.dart';
import 'package:bilimusic/features/player/logic/player_coordinator.dart';
import 'package:bilimusic/features/playlist/playlist_service.dart';
import 'package:bilimusic/features/roam/models/roam_style.dart';
import 'package:bilimusic/features/settings/settings_manager.dart';

/// 把应用服务注册成 JSON-RPC 方法。
///
/// 方法名采用 `域.动作` 的稳定命名（`player.*` / `queue.*` / `playlist.*` /
/// `search.*` / `roam.*` / `settings.*` / `system.*`），只做参数校验与模型
/// 转换，动作委托到各 provider 处理。
void registerRpcMethods(
  RpcMethodRegistry registry, {
  required PlayerCoordinator coordinator,
  required DualAudioService audio,
  required PlaylistService playlists,
  required ApiService api,
  required SettingsManager settings,
}) {
  Map<String, Object?> playerState() => _playerSnapshot(coordinator, audio);

  Map<String, Object?> queueState() {
    final songs = playlists.currentPlaylist.value;
    return <String, Object?>{
      'currentIndex': coordinator.currentIndex,
      'songs': [for (final music in songs) music.toJson()],
    };
  }

  Music musicFromCall(RpcCall call, {String key = 'music'}) {
    final params = call.namedParams();
    if (params.containsKey(key)) {
      return _parseMusic(call.requireMap(key), key);
    }
    final bvid = call.optionalString('bvid');
    if (bvid != null && bvid.trim().isNotEmpty) {
      final id = bvid.trim();
      final cid = call.optionalString('cid')?.trim() ?? '';
      return Music.fromJson(<String, dynamic>{
        'id': id,
        'cid': cid,
        if (id.isNotEmpty) 'title': id,
      });
    }
    throw JsonRpcException.invalidParams('Either "$key" or "bvid" is required');
  }

  void requireIndexInQueue(int index) {
    final length = playlists.currentPlaylist.value.length;
    if (length == 0) {
      throw JsonRpcException.invalidParams('Queue is empty');
    }
    if (index < 0 || index >= length) {
      throw JsonRpcException.invalidParams(
        'Parameter "index" out of range (0..${length - 1})',
      );
    }
  }

  // ==================== system ====================

  registry.register(
    'system.ping',
    (call) => <String, Object?>{
      'pong': true,
      'timeMs': DateTime.now().millisecondsSinceEpoch,
    },
    description: '连通性检查',
  );

  registry.register(
    'system.info',
    (call) => <String, Object?>{
      'name': 'bilimusic',
      'platform': Platform.operatingSystem,
      'protocol': 'json-rpc-2.0',
      'transport': 'websocket',
      'methodCount': registry.methodNames.length,
    },
    description: '服务端基本信息',
  );

  registry.register(
    'system.methods',
    (call) => <String, Object?>{'methods': registry.describe()},
    description: '列出已注册的 JSON-RPC 方法',
  );

  // ==================== player ====================

  registry.register(
    'player.state',
    (call) => playerState(),
    description: '当前播放状态快照',
  );

  registry.register('player.play', (call) async {
    final music = musicFromCall(call);
    await _withBiliErrors(() => coordinator.playMusic(music));
    return playerState();
  }, description: '播放一首曲目（传 music 对象或 bvid/cid）');

  registry.register('player.playCurrent', (call) async {
    await _withBiliErrors(coordinator.playCurrentTrack);
    return playerState();
  }, description: '播放当前队列选中的曲目');

  registry.register('player.pause', (call) async {
    await coordinator.pause();
    return playerState();
  }, description: '暂停播放');

  registry.register('player.resume', (call) async {
    await coordinator.resume();
    return playerState();
  }, description: '恢复播放');

  registry.register('player.stop', (call) async {
    await coordinator.stop();
    return playerState();
  }, description: '停止播放');

  registry.register('player.next', (call) async {
    await coordinator.playNext();
    return playerState();
  }, description: '下一首');

  registry.register('player.previous', (call) async {
    await coordinator.playPrevious();
    return playerState();
  }, description: '上一首');

  registry.register('player.seek', (call) async {
    final positionMs = call.requireInt('positionMs');
    if (positionMs < 0) {
      throw JsonRpcException.invalidParams(
        'Parameter "positionMs" must be >= 0',
      );
    }
    await coordinator.seek(Duration(milliseconds: positionMs));
    return playerState();
  }, description: '跳转到指定播放位置（positionMs）');

  registry.register('player.setVolume', (call) async {
    final volume = call.requireDouble('volume');
    if (volume < 0 || volume > 1) {
      throw JsonRpcException.invalidParams(
        'Parameter "volume" must be between 0 and 1',
      );
    }
    await audio.setVolume(volume);
    return playerState();
  }, description: '设置音量（volume: 0..1）');

  registry.register('player.toggleMute', (call) async {
    await audio.toggleMute();
    return playerState();
  }, description: '切换静音');

  registry.register('player.setPlayMode', (call) async {
    final mode = _enumByName(
      PlayMode.values,
      call.requireString('mode'),
      'mode',
    );
    coordinator.setPlayMode(mode);
    return playerState();
  }, description: '设置播放模式（sequential / loop / shuffle）');

  registry.register('player.togglePlayMode', (call) async {
    coordinator.togglePlayMode();
    return playerState();
  }, description: '切换播放模式');

  // ==================== queue ====================

  registry.register(
    'queue.list',
    (call) => queueState(),
    description: '当前播放队列',
  );

  registry.register('queue.add', (call) async {
    final music = musicFromCall(call);
    await playlists.addToPlaylist(music);
    return queueState();
  }, description: '把曲目加入队列末尾（不开始播放）');

  registry.register('queue.removeIndex', (call) async {
    final index = call.requireInt('index');
    requireIndexInQueue(index);
    final music = playlists.currentPlaylist.value[index];
    await coordinator.removeFromPlaylist(music);
    return queueState();
  }, description: '按队列下标移除曲目');

  registry.register('queue.clear', (call) async {
    await coordinator.clearPlaylist();
    return queueState();
  }, description: '清空播放队列');

  registry.register('queue.playIndex', (call) async {
    final index = call.requireInt('index');
    requireIndexInQueue(index);
    await coordinator.playAtIndex(index);
    return playerState();
  }, description: '播放队列中指定下标的曲目');

  // ==================== playlist / favorites ====================

  registry.register('playlist.list', (call) {
    final items = <Map<String, Object?>>[];
    for (final playlist in playlists.systemPlaylists) {
      final count = switch (playlist.id) {
        'favorites' => playlists.favoritesCount,
        'history' => playlists.historyCount,
        _ => playlist.songCount,
      };
      items.add(<String, Object?>{
        ...playlist.toJson(),
        'songCount': count,
        'isSystem': true,
      });
    }
    for (final playlist in playlists.userPlaylistsSnapshot) {
      items.add(<String, Object?>{...playlist.toJson(), 'isSystem': false});
    }
    return <String, Object?>{'playlists': items};
  }, description: '系统歌单与用户歌单列表');

  registry.register(
    'playlist.get',
    (call) async {
      final id = call.requireString('id');
      final detail = await playlists.getPlaylistDetail(id);
      if (detail == null) {
        throw JsonRpcException.notFound('Playlist not found: $id');
      }
      return <String, Object?>{
        'playlist': <String, Object?>{
          ...detail.toJson(),
          'songs': [for (final music in detail.songs) music.toJson()],
        },
      };
    },
    description: '读取歌单详情与曲目（id 可为 favorites / history / recommended 或用户歌单 id）',
  );

  registry.register('playlist.create', (call) async {
    final name = call.requireString('name').trim();
    if (name.isEmpty) {
      throw JsonRpcException.invalidParams(
        'Parameter "name" must not be empty',
      );
    }
    final description = call.optionalString('description');
    final created = await _withBiliErrors(
      () => playlists.createPlaylist(name: name, description: description),
    );
    return <String, Object?>{'playlist': created.toJson()};
  }, description: '创建用户歌单（name，可选 description）');

  registry.register('playlist.rename', (call) async {
    final id = call.requireString('id');
    final name = call.requireString('name').trim();
    if (name.isEmpty) {
      throw JsonRpcException.invalidParams(
        'Parameter "name" must not be empty',
      );
    }
    _requireUserPlaylist(playlists, id);
    await playlists.renamePlaylist(id, name);
    final info = playlists.getPlaylistInfo(id);
    if (info == null) {
      throw JsonRpcException.notFound('Playlist not found: $id');
    }
    return <String, Object?>{'playlist': info.toJson()};
  }, description: '重命名用户歌单（id, name）');

  registry.register('playlist.delete', (call) async {
    final id = call.requireString('id');
    _requireUserPlaylist(playlists, id);
    await playlists.deletePlaylist(id);
    return <String, Object?>{'deleted': id};
  }, description: '删除用户歌单（id）');

  registry.register('playlist.addSongs', (call) async {
    final id = call.requireString('id');
    final songs = _parseMusicList(call, 'songs');
    _requirePlaylistWritable(playlists, id);
    final changed = await playlists.addSongsToPlaylist(id, songs);
    return <String, Object?>{'changed': changed};
  }, description: '向歌单添加曲目（id, songs: Music[]）');

  registry.register('playlist.removeSongs', (call) async {
    final id = call.requireString('id');
    final songs = _parseMusicList(call, 'songs');
    _requireUserPlaylist(playlists, id);
    await playlists.removeSongsFromPlaylist(id, songs);
    return <String, Object?>{'ok': true};
  }, description: '从用户歌单移除曲目（id, songs: Music[]）');

  registry.register('favorites.toggle', (call) async {
    final music = musicFromCall(call);
    final isFavorite = await playlists.toggleFavorite(music);
    return <String, Object?>{'isFavorite': isFavorite};
  }, description: '切换曲目收藏状态（返回最新状态）');

  // ==================== search ====================

  registry.register('search.query', (call) async {
    final query = call.requireString('query').trim();
    if (query.isEmpty) {
      throw JsonRpcException.invalidParams(
        'Parameter "query" must not be empty',
      );
    }
    final typeName = call.optionalString('type');
    final type = typeName == null
        ? null
        : _enumByName(SearchResultType.values, typeName, 'type');
    final response = await _withBiliErrors(() => api.search(query, type: type));
    return <String, Object?>{
      'keyword': response.keyword,
      'page': response.page,
      'hasMore': response.hasMore,
      'totalResults': response.totalResults,
      'results': [
        for (final result in response.results) _searchResultToJson(result),
      ],
    };
  }, description: '搜索（query，可选 type: video/album/author/bangumi/topic/upuser）');

  registry.register('search.suggest', (call) async {
    final term = call.requireString('term').trim();
    if (term.isEmpty) {
      throw JsonRpcException.invalidParams(
        'Parameter "term" must not be empty',
      );
    }
    final suggestions = await _withBiliErrors(
      () => api.fetchSearchSuggest(term),
    );
    return <String, Object?>{
      'suggestions': [
        for (final suggestion in suggestions)
          <String, Object?>{'value': suggestion.value, 'name': suggestion.name},
      ],
    };
  }, description: '搜索联想词（term）');

  // ==================== roam ====================

  registry.register(
    'roam.start',
    (call) async {
      final playlistId = call.requireString('playlistId');
      final styleName = call.optionalString('style');
      final style = styleName == null
          ? settings.roamStyle
          : _enumByName(RoamStyle.values, styleName, 'style');
      final detail = await playlists.getPlaylistDetail(playlistId);
      if (detail == null) {
        throw JsonRpcException.notFound('Playlist not found: $playlistId');
      }
      if (detail.songs.isEmpty) {
        throw JsonRpcException.invalidParams('Playlist "$playlistId" is empty');
      }
      await _withBiliErrors(() => coordinator.startRoam(playlistId, style));
      return playerState();
    },
    description: '以指定歌单为种子开始漫游（playlistId，可选 style: similar/balanced/explore）',
  );

  registry.register('roam.stop', (call) {
    coordinator.stopRoam();
    return playerState();
  }, description: '退出漫游模式');

  // ==================== settings ====================

  registry.register(
    'settings.get',
    (call) => <String, Object?>{
      'audioQuality': settings.audioQuality,
      'autoPlayNext': settings.autoPlayNext,
      'rememberPlaybackPosition': settings.rememberPlaybackPosition,
      'crossfadeEnabled': settings.crossfadeEnabled,
      'crossfadeDuration': settings.crossfadeDuration,
      'automixEnabled': settings.automixEnabled,
      'roamStyle': settings.roamStyle.name,
      'roamRefillThreshold': settings.roamRefillThreshold,
      'titleMetaFilterEnabled': settings.titleMetaFilterEnabled,
      'musicCacheLimitMb': settings.musicCacheLimitMb,
      'imageCacheLimitMb': settings.imageCacheLimitMb,
    },
    description: '读取常用设置项（只读）',
  );
}

Map<String, Object?> _playerSnapshot(
  PlayerCoordinator coordinator,
  DualAudioService audio,
) {
  final current = coordinator.currentMusic;
  return <String, Object?>{
    'isPlaying': coordinator.isPlaying,
    'currentTrack': current?.toJson(),
    'currentIndex': coordinator.currentIndex,
    'queueLength': coordinator.playlistLength,
    'positionMs': coordinator.position.value.inMilliseconds,
    'durationMs': coordinator.duration.value.inMilliseconds,
    'playMode': coordinator.playMode.value.name,
    'isRoaming': coordinator.isRoaming,
    'roamStyle': coordinator.roamStyle?.name,
    'volume': audio.volume.value,
  };
}

Map<String, Object?> _searchResultToJson(SearchResult result) {
  return <String, Object?>{
    'id': result.id,
    'type': result.type.name,
    'title': result.title,
    'subtitle': result.subtitle,
    'coverUrl': result.coverUrl,
    'artist': result.artist.toJson(),
    'pageCount': result.pageCount,
    'music': result.toMusic().toJson(),
  };
}

Music _parseMusic(Object? raw, String param) {
  if (raw is! Map) {
    throw JsonRpcException.invalidParams(
      'Parameter "$param" must be an object',
    );
  }
  final json = <String, dynamic>{};
  for (final entry in raw.entries) {
    final key = entry.key;
    if (key is! String) {
      throw JsonRpcException.invalidParams(
        'Parameter "$param" has a non-string key',
      );
    }
    json[key] = entry.value;
  }
  final duration = json['duration'];
  if (duration is num) {
    json['duration'] = duration.toString();
  }
  try {
    final music = Music.fromJson(json);
    if (music.id.isEmpty) {
      throw JsonRpcException.invalidParams('Parameter "$param.id" is required');
    }
    return music;
  } on JsonRpcException {
    rethrow;
  } on Object catch (error) {
    throw JsonRpcException.invalidParams('Invalid "$param": $error');
  }
}

List<Music> _parseMusicList(RpcCall call, String key) {
  final raw = call.requireList(key);
  final result = <Music>[];
  for (var i = 0; i < raw.length; i++) {
    result.add(_parseMusic(raw[i], '$key[$i]'));
  }
  return result;
}

T _enumByName<T extends Enum>(List<T> values, String name, String param) {
  for (final value in values) {
    if (value.name == name) return value;
  }
  throw JsonRpcException.invalidParams(
    'Parameter "$param" must be one of: '
    '${values.map((value) => value.name).join(', ')}',
  );
}

void _requireUserPlaylist(PlaylistService playlists, String id) {
  if (playlists.isSystemPlaylist(id)) {
    throw JsonRpcException.invalidParams(
      'System playlist "$id" cannot be modified here',
    );
  }
  if (playlists.getPlaylistInfo(id) == null) {
    throw JsonRpcException.notFound('Playlist not found: $id');
  }
}

void _requirePlaylistWritable(PlaylistService playlists, String id) {
  if (playlists.isSystemPlaylist(id)) {
    if (id != 'recommended') {
      throw JsonRpcException.invalidParams(
        'System playlist "$id" cannot be modified here',
      );
    }
    return;
  }
  if (playlists.getPlaylistInfo(id) == null) {
    throw JsonRpcException.notFound('Playlist not found: $id');
  }
}

Future<T> _withBiliErrors<T>(Future<T> Function() action) async {
  try {
    return await action();
  } on BiliException catch (error) {
    throw JsonRpcException(
      JsonRpcErrorCode.unavailable,
      'Bilibili request failed: ${error.message}',
      data: <String, Object?>{
        'code': error.code,
        'statusCode': error.statusCode,
      },
    );
  }
}
