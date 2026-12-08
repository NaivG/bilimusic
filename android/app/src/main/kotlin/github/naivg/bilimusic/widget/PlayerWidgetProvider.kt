package github.naivg.bilimusic.widget

import android.appwidget.AppWidgetManager
import android.appwidget.AppWidgetProvider
import android.content.ComponentName
import android.content.Context
import android.content.Intent
import android.os.Bundle
import github.naivg.bilimusic.R

/**
 * 四个尺寸共用的 provider 逻辑。
 *
 * 每个子类对应 Android 桌面小组件选择器里的一个入口；实际布局按当前
 * 单元格尺寸选择（横条 / 小方 / 中方 / 大方），所以用户把 2×2 拉大后
 * 也不会出现内容挤在一角的排版。
 */
abstract class PlayerWidgetProvider : AppWidgetProvider() {
    protected abstract val defaultLayoutRes: Int

    override fun onUpdate(
        context: Context,
        appWidgetManager: AppWidgetManager,
        appWidgetIds: IntArray,
    ) {
        appWidgetIds.forEach { appWidgetId ->
            updateWidget(context, appWidgetManager, appWidgetId)
        }
    }

    override fun onAppWidgetOptionsChanged(
        context: Context,
        appWidgetManager: AppWidgetManager,
        appWidgetId: Int,
        newOptions: Bundle,
    ) {
        updateWidget(context, appWidgetManager, appWidgetId, newOptions)
    }

    private fun updateWidget(
        context: Context,
        appWidgetManager: AppWidgetManager,
        appWidgetId: Int,
        options: Bundle? = appWidgetManager.getAppWidgetOptions(appWidgetId),
    ) {
        WidgetRenderer.render(
            context = context,
            appWidgetManager = appWidgetManager,
            appWidgetId = appWidgetId,
            layoutRes = layoutFor(options),
            options = options,
        )
    }

    private fun layoutFor(options: Bundle?): Int {
        val minWidth = options?.getInt(AppWidgetManager.OPTION_APPWIDGET_MIN_WIDTH, 0) ?: 0
        val minHeight = options?.getInt(AppWidgetManager.OPTION_APPWIDGET_MIN_HEIGHT, 0) ?: 0
        if (minWidth <= 0 || minHeight <= 0) return defaultLayoutRes

        val minSide = minOf(minWidth, minHeight)
        val ratio = minWidth.toFloat() / minHeight.toFloat()
        // 阈值按**实际单元格尺寸**而不是 appwidget-provider 的 minWidth：
        // 现代桌面的 2×2 往往就有 150–170dp，不能被误判成 3×3 的中号布局。
        return when {
            // 4×2 / 用户横向拉伸：左右分栏。
            ratio >= 1.55f -> R.layout.widget_player_landscape
            minSide < 180 -> R.layout.widget_player_compact
            minSide < 250 -> R.layout.widget_player_medium
            else -> R.layout.widget_player_expanded
        }
    }
}

/** 1:1 · 2×2 */
class PlayerWidget2x2 : PlayerWidgetProvider() {
    override val defaultLayoutRes: Int = R.layout.widget_player_compact
}

/** 1:1 · 3×3 */
class PlayerWidget3x3 : PlayerWidgetProvider() {
    override val defaultLayoutRes: Int = R.layout.widget_player_medium
}

/** 1:1 · 4×4 */
class PlayerWidget4x4 : PlayerWidgetProvider() {
    override val defaultLayoutRes: Int = R.layout.widget_player_expanded
}

/** 2:1 · 4×2 */
class PlayerWidget4x2 : PlayerWidgetProvider() {
    override val defaultLayoutRes: Int = R.layout.widget_player_landscape
}

/** 原生按钮操作后刷新所有已放置的小组件。 */
internal object WidgetUpdater {
    private val providers = listOf(
        PlayerWidget2x2::class.java,
        PlayerWidget3x3::class.java,
        PlayerWidget4x4::class.java,
        PlayerWidget4x2::class.java,
    )

    fun updateAll(context: Context) {
        val appContext = context.applicationContext
        val manager = AppWidgetManager.getInstance(appContext)
        providers.forEach { provider ->
            val ids = manager.getAppWidgetIds(ComponentName(appContext, provider))
            if (ids.isEmpty()) return@forEach
            val intent = Intent(appContext, provider).apply {
                action = AppWidgetManager.ACTION_APPWIDGET_UPDATE
                putExtra(AppWidgetManager.EXTRA_APPWIDGET_IDS, ids)
            }
            appContext.sendBroadcast(intent)
        }
    }
}
