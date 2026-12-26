import 'dart:convert';

import 'package:crypto/crypto.dart';

import 'package:bilimusic/domain/music.dart';

/// 重放操作日志后得到的「仍存活的曲目」。
///
/// [activeAddIds] 是尚未被任何 removeTrack 命中的 addTrack op id；
/// [payloadOpId] 决定曲目元信息，[orderOpId] 决定顺序键，二者都按 LWW 选出。
class PlaylistTrackEntry {
  final String key;
  final Music music;
  final String orderKey;
  final List<String> activeAddIds;
  final String payloadOpId;
  final String orderOpId;

  PlaylistTrackEntry({
    required this.key,
    required this.music,
    required this.orderKey,
    required List<String> activeAddIds,
    required this.payloadOpId,
    required this.orderOpId,
  }) : activeAddIds = List.unmodifiable(activeAddIds);

  @override
  String toString() =>
      'PlaylistTrackEntry($key, order=$orderKey, adds=${activeAddIds.length})';
}

/// 歌单 CRDT 的物化状态。
class PlaylistCrdtState {
  final String playlistId;
  final String name;
  final String? description;

  /// 已按 (orderKey, key) 排好序的存活曲目。
  final List<PlaylistTrackEntry> tracks;

  PlaylistCrdtState({
    required this.playlistId,
    required this.name,
    required this.description,
    required List<PlaylistTrackEntry> tracks,
  }) : tracks = List.unmodifiable(tracks);

  PlaylistTrackEntry? track(String key) {
    for (final entry in tracks) {
      if (entry.key == key) return entry;
    }
    return null;
  }

  bool containsTrack(String key) => track(key) != null;

  List<String> get trackKeys => [for (final t in tracks) t.key];

  List<Music> get songs => [for (final t in tracks) t.music];

  /// 逻辑内容指纹（SHA-256），用于 force push 后校验各端状态一致。
  String get fingerprint => computePlaylistStateFingerprint(this);

  @override
  String toString() =>
      'PlaylistCrdtState($playlistId, name=$name, tracks=${tracks.length})';
}

/// 对状态中的逻辑字段做规范化 JSON 后取 SHA-256。
///
/// 包含顺序键与曲目 payload，不包含 op id 等日志细节：不同 op 路径只要
/// 物化结果一致，指纹就一致。
String computePlaylistStateFingerprint(PlaylistCrdtState state) {
  final canonical = {
    'playlistId': state.playlistId,
    'name': state.name,
    'description': state.description,
    'tracks': [
      for (final track in state.tracks)
        {
          'key': track.key,
          'orderKey': track.orderKey,
          // 先做一次 Music JSON 往返归一化，确保两侧对同一 payload 算出相同指纹。
          'music': Music.fromJson(track.music.toJson()).toJson(),
        },
    ],
  };
  return sha256.convert(utf8.encode(jsonEncode(canonical))).toString();
}
