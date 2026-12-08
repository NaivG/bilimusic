package github.naivg.bilimusic.widget

import android.app.PendingIntent
import android.appwidget.AppWidgetManager
import android.content.Context
import android.content.Intent
import android.net.Uri
import android.os.Build
import android.os.Bundle
import android.util.Log
import android.view.View
import android.widget.RemoteViews
import com.ryanheise.audioservice.AudioServiceActivity
import github.naivg.bilimusic.R

/** 把一份 [WidgetData.Snapshot] 渲染成 RemoteViews。 */
internal object WidgetRenderer {
    private const val TAG = "PlayerWidgetRenderer"

    /** 必须与 home_widget 的 HomeWidgetLaunchIntent.HOME_WIDGET_LAUNCH_ACTION 一致。 */
    private const val WIDGET_LAUNCH_ACTION = "es.antonborri.home_widget.action.LAUNCH"

    private data class LayoutSpec(
        val defaultWidthDp: Int,
        val defaultHeightDp: Int,
        /** 播放时的全局压暗比例；暂停 / 缓冲时会再加深，用来暗示当前状态。 */
        val dimAlpha: Float,
    )

    private val specs: Map<Int, LayoutSpec> = mapOf(
        R.layout.widget_player_compact to LayoutSpec(
            defaultWidthDp = 110,
            defaultHeightDp = 110,
            dimAlpha = 0.10f,
        ),
        R.layout.widget_player_medium to LayoutSpec(
            defaultWidthDp = 180,
            defaultHeightDp = 180,
            dimAlpha = 0.12f,
        ),
        R.layout.widget_player_expanded to LayoutSpec(
            defaultWidthDp = 250,
            defaultHeightDp = 250,
            dimAlpha = 0.14f,
        ),
        R.layout.widget_player_landscape to LayoutSpec(
            defaultWidthDp = 250,
            defaultHeightDp = 110,
            dimAlpha = 0.14f,
        ),
    )

    fun render(
        context: Context,
        appWidgetManager: AppWidgetManager,
        appWidgetId: Int,
        layoutRes: Int,
        options: Bundle?,
    ) {
        val spec = specs[layoutRes] ?: return
        val data = WidgetData.load(context)
        val views = RemoteViews(context.packageName, layoutRes)

        val viewsRoot = R.id.widget_root
        views.setOnClickPendingIntent(
            viewsRoot,
            openAppPendingIntent(context, appWidgetId),
        )
        views.setOnClickPendingIntent(
            R.id.widget_prev,
            controlPendingIntent(context, appWidgetId, PlayerWidgetActionReceiver.ACTION_PREV, 1),
        )
        views.setOnClickPendingIntent(
            R.id.widget_play,
            controlPendingIntent(context, appWidgetId, PlayerWidgetActionReceiver.ACTION_TOGGLE, 0),
        )
        views.setOnClickPendingIntent(
            R.id.widget_next,
            controlPendingIntent(context, appWidgetId, PlayerWidgetActionReceiver.ACTION_NEXT, 2),
        )

        if (data.hasTrack) {
            bindTrack(context, views, data, spec, options)
            views.setViewVisibility(R.id.widget_top, View.VISIBLE)
            views.setViewVisibility(R.id.widget_content, View.VISIBLE)
            views.setViewVisibility(R.id.widget_empty, View.GONE)
            // 暂停 / 缓冲时压暗一点，和右上角状态文字一起暗示当前状态。
            val dimAlpha = if (data.isPlaying && !data.isBuffering) {
                spec.dimAlpha
            } else {
                (spec.dimAlpha + 0.16f).coerceAtMost(0.5f)
            }
            views.setFloat(R.id.widget_dim, "setAlpha", dimAlpha)
            views.setFloat(R.id.widget_scrim, "setAlpha", 1f)
            views.setFloat(R.id.widget_top_scrim, "setAlpha", 1f)
        } else {
            views.setViewVisibility(R.id.widget_top, View.GONE)
            views.setViewVisibility(R.id.widget_background, View.GONE)
            views.setViewVisibility(R.id.widget_content, View.GONE)
            views.setViewVisibility(R.id.widget_empty, View.VISIBLE)
            views.setFloat(R.id.widget_dim, "setAlpha", 0f)
            views.setFloat(R.id.widget_scrim, "setAlpha", 0f)
            views.setFloat(R.id.widget_top_scrim, "setAlpha", 0f)
            views.setTextViewText(
                R.id.widget_empty_title,
                context.getString(R.string.widget_empty_title),
            )
        }

        appWidgetManager.updateAppWidget(appWidgetId, views)
    }

    private fun bindTrack(
        context: Context,
        views: RemoteViews,
        data: WidgetData.Snapshot,
        spec: LayoutSpec,
        options: Bundle?,
    ) {
        val density = context.resources.displayMetrics.density
        val widthDp = options?.getInt(AppWidgetManager.OPTION_APPWIDGET_MAX_WIDTH, 0)
            ?.takeIf { it > 0 }
            ?: options?.getInt(AppWidgetManager.OPTION_APPWIDGET_MIN_WIDTH, 0)
                ?.takeIf { it > 0 }
            ?: spec.defaultWidthDp
        val heightDp = options?.getInt(AppWidgetManager.OPTION_APPWIDGET_MAX_HEIGHT, 0)
            ?.takeIf { it > 0 }
            ?: options?.getInt(AppWidgetManager.OPTION_APPWIDGET_MIN_HEIGHT, 0)
                ?.takeIf { it > 0 }
            ?: spec.defaultHeightDp

        val widthPx = (widthDp * density).toInt().coerceIn(160, 600)
        val heightPx = (heightDp * density).toInt().coerceIn(120, 600)
        // 主色背景只是平滑渐变，半分辨率足够，能少占一半 Binder 传输量。
        val accentWidthPx = (widthPx / 2).coerceAtLeast(120)
        val accentHeightPx = (heightPx / 2).coerceAtLeast(60)

        val background = try {
            data.coverPath
                ?.let { WidgetBitmaps.cover(it, widthPx, heightPx) }
                ?: WidgetBitmaps.accent(accentWidthPx, accentHeightPx, data.accent)
        } catch (error: Exception) {
            Log.w(TAG, "封面渲染失败", error)
            WidgetBitmaps.accent(accentWidthPx, accentHeightPx, data.accent)
        }
        views.setImageViewBitmap(R.id.widget_background, background)
        views.setViewVisibility(R.id.widget_background, View.VISIBLE)

        views.setTextViewText(
            R.id.widget_title,
            oneLine(data.title).ifBlank { context.getString(R.string.widget_unknown_title) },
        )
        views.setTextViewText(
            R.id.widget_artist,
            oneLine(data.artist).ifBlank { context.getString(R.string.widget_unknown_artist) },
        )

        val isPlaying = data.isPlaying
        views.setImageViewResource(
            R.id.widget_play,
            if (isPlaying) R.drawable.ic_widget_pause else R.drawable.ic_widget_play,
        )
        views.setContentDescription(
            R.id.widget_play,
            context.getString(
                if (isPlaying) R.string.widget_action_pause else R.string.widget_action_play,
            ),
        )

        // 播放中只显示队列位置；暂停 / 缓冲才补一行状态，避免顶部常驻文字。
        val statusRes = when {
            data.isBuffering -> R.string.widget_status_buffering
            isPlaying -> null
            else -> R.string.widget_status_paused
        }
        if (statusRes != null) {
            views.setTextViewText(R.id.widget_status, context.getString(statusRes))
            views.setViewVisibility(R.id.widget_status, View.VISIBLE)
        } else {
            views.setViewVisibility(R.id.widget_status, View.GONE)
        }

        val queue = if (
            data.queueLength > 1 &&
            data.queueIndex >= 0 &&
            data.queueIndex < data.queueLength
        ) {
            "${data.queueIndex + 1} / ${data.queueLength}"
        } else {
            ""
        }
        if (queue.isNotEmpty()) {
            views.setTextViewText(R.id.widget_queue, queue)
            views.setViewVisibility(R.id.widget_queue, View.VISIBLE)
        } else {
            views.setViewVisibility(R.id.widget_queue, View.GONE)
        }
    }

    private fun oneLine(text: String): String =
        text.replace(Regex("\\s+"), " ").trim()

    private fun openAppPendingIntent(context: Context, appWidgetId: Int): PendingIntent {
        val intent = Intent(context, AudioServiceActivity::class.java).apply {
            action = WIDGET_LAUNCH_ACTION
            data = Uri.parse("bilimusic://widget/open/$appWidgetId")
        }
        var flags = PendingIntent.FLAG_UPDATE_CURRENT
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.M) {
            flags = flags or PendingIntent.FLAG_IMMUTABLE
        }
        return PendingIntent.getActivity(context, appWidgetId, intent, flags)
    }

    private fun controlPendingIntent(
        context: Context,
        appWidgetId: Int,
        action: String,
        offset: Int,
    ): PendingIntent {
        val intent = Intent(context, PlayerWidgetActionReceiver::class.java).apply {
            this.action = action
            data = Uri.parse("bilimusic://widget/action/$offset/$appWidgetId")
            putExtra(PlayerWidgetActionReceiver.EXTRA_APP_WIDGET_ID, appWidgetId)
        }
        var flags = PendingIntent.FLAG_UPDATE_CURRENT
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.M) {
            flags = flags or PendingIntent.FLAG_IMMUTABLE
        }
        return PendingIntent.getBroadcast(context, appWidgetId * 10 + offset, intent, flags)
    }
}
