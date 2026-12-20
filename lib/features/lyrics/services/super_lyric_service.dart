import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';

/// Android 原生侧 SuperLyricApi 发布桥的 Dart 客户端。
///
/// 原生实现见 `android/app/src/main/kotlin/github/naivg/bilimusic/superlyric/`。
/// 文档构建在 `SuperLyricDocumentBuilder`，推送时机由 `superLyricSyncProvider`
/// 负责；这里只做通道调用与失败降级，任何原生异常都不能影响播放。
class SuperLyricService {
  SuperLyricService({MethodChannel? channel})
    : _channel = channel ?? const MethodChannel(channelName);

  static const String channelName = 'github.naivg.bilimusic/super_lyric';

  final MethodChannel _channel;

  /// 发布一首歌的完整歌词文档。
  Future<void> publish(Map<String, Object?> document) async {
    try {
      await _channel.invokeMethod<void>('publish', document);
    } on MissingPluginException catch (error) {
      debugPrint('[SuperLyric] 原生发布通道不可用: $error');
    } on PlatformException catch (error) {
      debugPrint('[SuperLyric] 发布歌词失败: $error');
    }
  }

  /// 清除已发布的歌词。
  Future<void> clear() async {
    try {
      await _channel.invokeMethod<void>('clear');
    } on MissingPluginException catch (error) {
      debugPrint('[SuperLyric] 原生发布通道不可用: $error');
    } on PlatformException catch (error) {
      debugPrint('[SuperLyric] 清除歌词失败: $error');
    }
  }
}
