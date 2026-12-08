package github.naivg.bilimusic.widget

import android.content.Context

/**
 * 桌面小组件读取的播放快照。
 *
 * 由 Flutter 侧 `lib/app/home_widget_service.dart` 通过
 * `home_widget` 写入 `HomeWidgetPreferences`；键名两边必须一致。
 */
internal object WidgetData {
    const val PREFERENCES = "HomeWidgetPreferences"

    const val KEY_HAS_TRACK = "widget_has_track"
    const val KEY_TITLE = "widget_title"
    const val KEY_ARTIST = "widget_artist"
    const val KEY_IS_PLAYING = "widget_is_playing"
    const val KEY_IS_BUFFERING = "widget_is_buffering"
    const val KEY_COVER_PATH = "widget_cover"
    const val KEY_ACCENT = "widget_accent"
    const val KEY_QUEUE_INDEX = "widget_queue_index"
    const val KEY_QUEUE_LENGTH = "widget_queue_length"

    const val DEFAULT_ACCENT = 0xFFFB7299.toInt()

    data class Snapshot(
        val hasTrack: Boolean,
        val title: String,
        val artist: String,
        val isPlaying: Boolean,
        val isBuffering: Boolean,
        val coverPath: String?,
        val accent: Int,
        val queueIndex: Int,
        val queueLength: Int,
    )

    fun load(context: Context): Snapshot {
        val prefs = context.getSharedPreferences(PREFERENCES, Context.MODE_PRIVATE)
        val values = prefs.all
        val cover = values[KEY_COVER_PATH] as? String
        // Flutter 的 int 会按数值范围落成 Integer 或 Long，不能直接 getLong。
        fun number(key: String, defaultValue: Long): Number =
            values[key] as? Number ?: defaultValue

        return Snapshot(
            hasTrack = values[KEY_HAS_TRACK] as? Boolean ?: false,
            title = values[KEY_TITLE] as? String ?: "",
            artist = values[KEY_ARTIST] as? String ?: "",
            isPlaying = values[KEY_IS_PLAYING] as? Boolean ?: false,
            isBuffering = values[KEY_IS_BUFFERING] as? Boolean ?: false,
            coverPath = cover?.takeIf { it.isNotBlank() },
            accent = number(KEY_ACCENT, DEFAULT_ACCENT.toLong()).toInt(),
            queueIndex = number(KEY_QUEUE_INDEX, -1L).toInt(),
            queueLength = number(KEY_QUEUE_LENGTH, 0L).toInt(),
        )
    }

    /** 原生按钮先乐观改一次播放态，让图标在 Flutter 回写前就能切换。 */
    fun setPlaying(context: Context, playing: Boolean) {
        context.getSharedPreferences(PREFERENCES, Context.MODE_PRIVATE)
            .edit()
            .putBoolean(KEY_IS_PLAYING, playing)
            .apply()
    }
}
