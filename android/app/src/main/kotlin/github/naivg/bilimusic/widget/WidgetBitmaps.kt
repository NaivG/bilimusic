package github.naivg.bilimusic.widget

import android.graphics.Bitmap
import android.graphics.BitmapFactory
import android.graphics.BitmapShader
import android.graphics.Canvas
import android.graphics.Color
import android.graphics.LinearGradient
import android.graphics.Matrix
import android.graphics.Paint
import android.graphics.RectF
import android.graphics.Shader
import android.util.LruCache
import java.io.File

/**
 * 小组件用到的位图：封面中心裁切、无封面时的主色渐变背景。
 *
 * **刻意使用 RGB_565 且不在这里做圆角**：
 * RemoteViews 的 Bitmap 会随 Binder 事务一起传输，ARGB_8888 的大尺寸封面
 * 很容易越过 1 MB TransactionTooLarge 阈值；圆角交给布局根节点与封面
 * ImageView 的 `clipToOutline` 裁切，位图本身不需要 Alpha 通道，继续用
 * RGB_565 即可。
 */
internal object WidgetBitmaps {
    private const val CACHE_BYTES = 24 * 1024 * 1024

    private val cache = object : LruCache<String, Bitmap>(CACHE_BYTES) {
        override fun sizeOf(key: String, value: Bitmap): Int = value.allocationByteCount
    }

    fun cover(path: String, width: Int, height: Int): Bitmap? {
        if (width <= 0 || height <= 0) return null
        val file = File(path)
        if (!file.exists()) return null
        val key = "cover|$path|$width|$height|${file.lastModified()}"
        cache.get(key)?.let { return it }

        return try {
            val source = decodeSampled(path, maxOf(width, height)) ?: return null
            val output = centerCrop(source, width, height)
            if (output !== source) source.recycle()
            cache.put(key, output)
            output
        } catch (_: Exception) {
            null
        }
    }

    /** 没有封面时用封面主色铺底，避免小组件变成一块死黑。 */
    fun accent(width: Int, height: Int, color: Int): Bitmap {
        if (width <= 0 || height <= 0) {
            return Bitmap.createBitmap(1, 1, Bitmap.Config.RGB_565)
        }
        val key = "accent|$width|$height|$color"
        cache.get(key)?.let { return it }

        val output = Bitmap.createBitmap(width, height, Bitmap.Config.RGB_565)
        val canvas = Canvas(output)
        val paint = Paint(Paint.ANTI_ALIAS_FLAG or Paint.FILTER_BITMAP_FLAG)
        val top = scaleColor(color, 0.72f)
        val bottom = scaleColor(color, 0.32f)
        paint.shader = LinearGradient(
            0f,
            0f,
            0f,
            height.toFloat(),
            top,
            bottom,
            Shader.TileMode.CLAMP,
        )
        canvas.drawRect(RectF(0f, 0f, width.toFloat(), height.toFloat()), paint)
        cache.put(key, output)
        return output
    }

    private fun decodeSampled(path: String, targetSize: Int): Bitmap? {
        val bounds = BitmapFactory.Options().apply { inJustDecodeBounds = true }
        BitmapFactory.decodeFile(path, bounds)
        if (bounds.outWidth <= 0 || bounds.outHeight <= 0) return null

        var sampleSize = 1
        val target = targetSize.coerceAtLeast(1)
        while (
            bounds.outWidth / (sampleSize * 2) >= target &&
            bounds.outHeight / (sampleSize * 2) >= target
        ) {
            sampleSize *= 2
        }
        val options = BitmapFactory.Options().apply {
            inSampleSize = sampleSize
            inPreferredConfig = Bitmap.Config.RGB_565
        }
        return BitmapFactory.decodeFile(path, options)
    }

    private fun centerCrop(source: Bitmap, width: Int, height: Int): Bitmap {
        val output = Bitmap.createBitmap(width, height, Bitmap.Config.RGB_565)
        val canvas = Canvas(output)
        val paint = Paint(Paint.ANTI_ALIAS_FLAG or Paint.FILTER_BITMAP_FLAG)
        val shader = BitmapShader(source, Shader.TileMode.CLAMP, Shader.TileMode.CLAMP)
        val scale = maxOf(width.toFloat() / source.width, height.toFloat() / source.height)
        val matrix = Matrix().apply {
            setScale(scale, scale)
            postTranslate(
                (width - source.width * scale) / 2f,
                (height - source.height * scale) / 2f,
            )
        }
        shader.setLocalMatrix(matrix)
        paint.shader = shader
        canvas.drawRect(RectF(0f, 0f, width.toFloat(), height.toFloat()), paint)
        return output
    }

    private fun scaleColor(color: Int, factor: Float): Int {
        val alpha = Color.alpha(color)
        val red = (Color.red(color) * factor).toInt().coerceIn(0, 255)
        val green = (Color.green(color) * factor).toInt().coerceIn(0, 255)
        val blue = (Color.blue(color) * factor).toInt().coerceIn(0, 255)
        return Color.argb(alpha, red, green, blue)
    }
}
