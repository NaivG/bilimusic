package github.naivg.bilimusic.superlyric

import android.os.Build
import android.util.Log
import com.hchen.superlyricapi.Publisher
import com.hchen.superlyricapi.SuperLyric
import com.hchen.superlyricapi.model.Line
import com.hchen.superlyricapi.model.Lyric
import com.hchen.superlyricapi.model.Word
import io.flutter.plugin.common.BinaryMessenger
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel
import java.util.concurrent.Executors
import java.util.concurrent.RejectedExecutionException
import java.util.concurrent.TimeUnit

/**
 * Android 原生侧的 SuperLyricApi 发布桥。
 *
 * Dart 侧只把整理好的歌词文档经 MethodChannel 送进来；这里在单独的
 * worker 线程上调用 [SuperLyric.publisher]（API 标注了 `@WorkerThread`，
 * binder 调用不能阻塞主线程）。连续到达的多帧只保留最新一帧，避免切歌 /
 * 切歌词源时旧请求反超新请求。
 */
object SuperLyricBridge : MethodChannel.MethodCallHandler {
    private const val TAG = "SuperLyricBridge"
    private const val CHANNEL = "github.naivg.bilimusic/super_lyric"

    /**
     * 媒体会话元数据在系统侧落地可能比 Dart 侧通知晚一点；服务端按
     * 「title / duration 与当前会话一致」校验，命中 TRACK_MISMATCH 时
     * 退避重试。新请求会递增版本号，旧的退避任务自动作废。
     */
    private val RETRY_DELAYS_MS = longArrayOf(200L, 500L, 1000L, 2000L, 4000L, 4000L)

    private sealed class Operation {
        class Publish(val payload: Map<*, *>) : Operation()
        object Clear : Operation()
    }

    private data class Queued(
        val operation: Operation,
        val version: Long,
        val attempt: Int = 0,
    )

    private val lock = Any()
    private var pending: Queued? = null
    private var workerScheduled = false
    private var requestVersion = 0L

    private val worker = Executors.newSingleThreadScheduledExecutor { runnable ->
        Thread(runnable, "SuperLyricPublisher").apply { isDaemon = true }
    }

    private var channel: MethodChannel? = null

    /** 在 FlutterEngine 上注册发布通道；重复调用会替换住旧引擎的通道。 */
    fun register(messenger: BinaryMessenger) {
        channel = MethodChannel(messenger, CHANNEL).also {
            it.setMethodCallHandler(this)
        }
    }

    override fun onMethodCall(call: MethodCall, result: MethodChannel.Result) {
        when (call.method) {
            "publish" -> {
                val arguments = call.arguments
                if (arguments !is Map<*, *>) {
                    result.error("INVALID_ARGUMENT", "publish expects a lyric document map", null)
                    return
                }
                enqueue(Operation.Publish(arguments))
                result.success(null)
            }
            "clear" -> {
                enqueue(Operation.Clear)
                result.success(null)
            }
            else -> result.notImplemented()
        }
    }

    private fun enqueue(operation: Operation) {
        if (Build.VERSION.SDK_INT < Build.VERSION_CODES.O) {
            // SuperLyricApi 的 minSdk 是 26；低版本系统上静默跳过，不能影响播放。
            return
        }
        synchronized(lock) {
            requestVersion++
            pending = Queued(operation, requestVersion)
            if (workerScheduled) return
            workerScheduled = true
        }
        scheduleDrain()
    }

    private fun scheduleDrain() {
        try {
            worker.execute(::drain)
        } catch (error: RejectedExecutionException) {
            Log.w(TAG, "无法调度发布线程", error)
            synchronized(lock) {
                pending = null
                workerScheduled = false
            }
        }
    }

    private fun drain() {
        while (true) {
            val next = synchronized(lock) {
                val current = pending
                pending = null
                if (current == null) workerScheduled = false
                current
            }
            if (next == null) return
            when (val operation = next.operation) {
                is Operation.Publish -> publish(operation.payload, next)
                Operation.Clear -> clear()
            }
        }
    }

    private fun publish(payload: Map<*, *>, queued: Queued) {
        val lyric = try {
            parseLyric(payload)
        } catch (error: Exception) {
            Log.w(TAG, "解析歌词载荷失败", error)
            null
        }
        if (lyric == null) {
            Log.w(TAG, "跳过无效歌词载荷")
            return
        }
        try {
            val result = SuperLyric.publisher().publish(lyric)
            if (result == Publisher.PublishResult.OK) {
                Log.d(TAG, "已发布 ${lyric.id}（${lyric.lineCount} 行）")
            } else {
                Log.w(
                    TAG,
                    "发布被拒绝: $result（id=${lyric.id}, title=${lyric.title}）",
                )
                if (result == Publisher.PublishResult.REJECTED_TRACK_MISMATCH &&
                    queued.attempt < RETRY_DELAYS_MS.size
                ) {
                    scheduleRetry(queued)
                }
            }
        } catch (error: Exception) {
            Log.w(TAG, "发布歌词失败", error)
        }
    }

    private fun scheduleRetry(queued: Queued) {
        val nextAttempt = queued.attempt + 1
        val delayMs = RETRY_DELAYS_MS[queued.attempt]
        try {
            worker.schedule({
                var needsDrain = false
                synchronized(lock) {
                    if (queued.version == requestVersion && pending == null) {
                        pending = Queued(queued.operation, queued.version, nextAttempt)
                        if (!workerScheduled) {
                            workerScheduled = true
                            needsDrain = true
                        }
                    }
                }
                if (needsDrain) scheduleDrain()
            }, delayMs, TimeUnit.MILLISECONDS)
        } catch (error: RejectedExecutionException) {
            Log.w(TAG, "无法调度重试任务", error)
        }
    }

    private fun clear() {
        try {
            SuperLyric.publisher().clear()
            Log.d(TAG, "已清除歌词")
        } catch (error: Exception) {
            Log.w(TAG, "清除歌词失败", error)
        }
    }

    private fun parseLyric(payload: Map<*, *>): Lyric? {
        val id = (payload["id"] as? String)?.takeIf { it.isNotBlank() } ?: return null
        val title = payload["title"] as? String ?: return null
        if (title.isBlank()) return null
        val artist = payload["artist"] as? String ?: ""
        val album = payload["album"] as? String ?: ""
        val duration = number(payload["durationMs"]).coerceAtLeast(0L)

        val rawLines = payload["lines"] as? List<*> ?: return null
        val lines = ArrayList<Line>(rawLines.size)
        for (rawLine in rawLines) {
            val line = rawLine as? Map<*, *> ?: continue
            val text = line["text"] as? String ?: ""
            val start = number(line["startMs"]).coerceAtLeast(0L)
            val end = number(line["endMs"], start).coerceAtLeast(start)
            val words = (line["words"] as? List<*>)
                ?.mapNotNull { rawWord ->
                    val word = rawWord as? Map<*, *> ?: return@mapNotNull null
                    val wordText = word["text"] as? String ?: return@mapNotNull null
                    val wordStart = number(word["startMs"]).coerceAtLeast(0L)
                    val wordEnd = number(word["endMs"], wordStart).coerceAtLeast(wordStart)
                    Word(wordText, wordStart, wordEnd)
                }
                ?.sortedBy { it.start }
                ?.takeIf { it.isNotEmpty() }
            val translation = (line["translation"] as? String)?.takeIf { it.isNotEmpty() }
            val phonetic = (line["phonetic"] as? String)?.takeIf { it.isNotEmpty() }
            lines.add(Line(text, start, end, words, translation, phonetic))
        }
        if (lines.isEmpty()) return null
        lines.sortBy { it.start }
        return Lyric(id, title, artist, album, duration, lines)
    }

    private fun number(value: Any?, fallback: Long = 0L): Long =
        (value as? Number)?.toLong() ?: fallback
}
