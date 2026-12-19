package github.naivg.bilimusic

import com.ryanheise.audioservice.AudioServiceActivity
import github.naivg.bilimusic.superlyric.SuperLyricBridge
import io.flutter.embedding.engine.FlutterEngine

/// 继承 audio_service 的 Activity 以复用后台播放服务同一个 FlutterEngine；
/// 所有插件已由 FlutterEngine 自动注册，这里只挂 SuperLyric 发布通道。
class MainActivity : AudioServiceActivity() {
    override fun configureFlutterEngine(flutterEngine: FlutterEngine) {
        super.configureFlutterEngine(flutterEngine)
        SuperLyricBridge.register(flutterEngine.dartExecutor.binaryMessenger)
    }
}