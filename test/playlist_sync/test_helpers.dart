import 'package:bilimusic/domain/artist.dart';
import 'package:bilimusic/domain/music.dart';

Music testMusic(String id, {String cid = '', String title = ''}) {
  return Music(
    id: id,
    cid: cid,
    title: title.isEmpty ? '歌 $id' : title,
    artist: const Artist(name: '测试歌手'),
    album: '测试专辑',
    coverUrl: '',
    audioUrl: '',
    duration: const Duration(seconds: 180),
  );
}
