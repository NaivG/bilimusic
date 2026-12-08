package github.naivg.bilimusic.widget

import android.content.BroadcastReceiver
import android.content.ComponentName
import android.content.Context
import android.content.Intent
import android.net.Uri
import android.os.Handler
import android.os.Looper
import android.support.v4.media.MediaBrowserCompat
import android.support.v4.media.session.MediaControllerCompat
import android.support.v4.media.session.PlaybackStateCompat
import android.util.Log
import com.ryanheise.audioservice.AudioService
import com.ryanheise.audioservice.AudioServiceActivity

/**
 * 小组件上的播放控制。
 *
 * 不经过 Flutter 后台 isolate，直接绑定 audio_service 的
 * `MediaBrowserServiceCompat` 发 transport 指令；这样即使 Activity 不在
 * 前台，上一首 / 播放暂停 / 下一首也走系统媒体会话。绑定失败时退回
 * 打开 App，避免按钮变成死键。
 */
class PlayerWidgetActionReceiver : BroadcastReceiver() {
    override fun onReceive(context: Context, intent: Intent) {
        val action = intent.action ?: return
        val appContext = context.applicationContext
        val pendingResult = goAsync()
        val data = WidgetData.load(appContext)

        if (!data.hasTrack) {
            launchApp(appContext)
            pendingResult.finish()
            return
        }

        val handler = Handler(Looper.getMainLooper())
        var browser: MediaBrowserCompat? = null
        var finished = false

        fun finish() {
            if (finished) return
            finished = true
            handler.removeCallbacksAndMessages(null)
            try {
                browser?.disconnect()
            } catch (_: Exception) {
                // 连接已经断开时 disconnect 会抛，忽略即可。
            }
            pendingResult.finish()
        }

        // 连接和传输指令都需要一点时间；超时后回退到打开 App。
        handler.postDelayed({
            if (!finished) {
                Log.w(TAG, "连接音频服务超时，改走打开 App: $action")
                launchApp(appContext)
                finish()
            }
        }, CONNECT_TIMEOUT_MS)

        val callback = object : MediaBrowserCompat.ConnectionCallback() {
            override fun onConnected() {
                if (finished) return
                try {
                    val token = browser?.sessionToken
                    if (token == null) {
                        launchApp(appContext)
                        finish()
                        return
                    }
                    val controller = MediaControllerCompat(appContext, token)
                    val playbackState = controller.playbackState
                    val hasSession =
                        (playbackState != null &&
                            playbackState.state != PlaybackStateCompat.STATE_NONE) ||
                            controller.metadata != null
                    if (!hasSession) {
                        // 服务是刚被 bind 起来的空壳（没有连上 Flutter 处理器），
                        // 此时 transport 指令会被静默丢弃，直接打开 App 更可靠。
                        launchApp(appContext)
                        finish()
                        return
                    }
                    val controls = controller.transportControls
                    when (action) {
                        ACTION_TOGGLE -> {
                            if (data.isPlaying) controls.pause() else controls.play()
                            // 指令已发出，乐观切换图标；Flutter 随后会用真实状态覆盖。
                            WidgetData.setPlaying(appContext, !data.isPlaying)
                        }
                        ACTION_PREV -> controls.skipToPrevious()
                        ACTION_NEXT -> controls.skipToNext()
                    }
                    WidgetUpdater.updateAll(appContext)
                    finish()
                } catch (error: Exception) {
                    Log.w(TAG, "媒体控制失败: $action", error)
                    launchApp(appContext)
                    finish()
                }
            }

            override fun onConnectionSuspended() {
                // 正常断开（指令已发出）时 finished 已为 true；只有意外挂起
                // 才回退打开 App，避免按钮变成死键。
                if (!finished) launchApp(appContext)
                finish()
            }

            override fun onConnectionFailed() {
                if (finished) return
                Log.w(TAG, "连接 audio_service 失败: $action")
                launchApp(appContext)
                finish()
            }
        }

        try {
            browser = MediaBrowserCompat(
                appContext,
                ComponentName(appContext, AudioService::class.java),
                callback,
                null,
            )
            browser?.connect()
        } catch (error: Exception) {
            Log.w(TAG, "无法绑定 audio_service: $action", error)
            launchApp(appContext)
            finish()
        }
    }

    private fun launchApp(context: Context) {
        val launchIntent = Intent(context, AudioServiceActivity::class.java).apply {
            action = WIDGET_LAUNCH_ACTION
            data = Uri.parse("bilimusic://widget/open/controls")
            addFlags(Intent.FLAG_ACTIVITY_NEW_TASK or Intent.FLAG_ACTIVITY_SINGLE_TOP)
        }
        try {
            context.startActivity(launchIntent)
        } catch (error: Exception) {
            Log.w(TAG, "打开 App 失败", error)
        }
    }

    companion object {
        private const val TAG = "PlayerWidgetAction"
        private const val CONNECT_TIMEOUT_MS = 3000L

        /** 与 home_widget 的 HomeWidgetLaunchIntent.HOME_WIDGET_LAUNCH_ACTION 一致。 */
        private const val WIDGET_LAUNCH_ACTION = "es.antonborri.home_widget.action.LAUNCH"

        const val ACTION_TOGGLE = "github.naivg.bilimusic.widget.action.TOGGLE"
        const val ACTION_PREV = "github.naivg.bilimusic.widget.action.PREV"
        const val ACTION_NEXT = "github.naivg.bilimusic.widget.action.NEXT"
        const val EXTRA_APP_WIDGET_ID = "app_widget_id"
    }
}
