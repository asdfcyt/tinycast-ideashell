package com.carpe.ideashell.system

import android.animation.ValueAnimator
import android.content.Context
import android.graphics.Canvas
import android.graphics.LinearGradient
import android.graphics.Paint
import android.graphics.RectF
import android.graphics.Shader
import android.view.Gravity
import android.view.View
import android.view.animation.AccelerateDecelerateInterpolator
import android.view.animation.LinearInterpolator
import android.widget.FrameLayout
import android.widget.LinearLayout

/**
 * 出票：录音 / 整理的时候，面板还是那张回执纸，只是纸底边多了一道橙色的「印字头」一直在打印，
 * 纸随录音一点点往下长；整理时文字一行行打出来。说完、整理完，这张票就是后面的确认卡片 / 回答。
 */
internal const val PRINT_FEED_DP = 12

/** 外壳现在是不是在「出票」（录音 / 整理中） */
internal const val PRINTING_TAG = "printing"

/** 纸底边（锯齿上面）的印字头：一道橙色细线，一团亮光在上面来回扫 */
internal class PrintHead(context: Context, private val accent: Int) : View(context) {
    private val density = resources.displayMetrics.density
    private val glow = Paint()
    private val line = Paint(Paint.ANTI_ALIAS_FLAG).apply { color = accent }
    private val blob = Paint(Paint.ANTI_ALIAS_FLAG)
    private var t = 0f
    private val sweep = ValueAnimator.ofFloat(0f, 1f).apply {
        duration = 1100
        repeatMode = ValueAnimator.REVERSE
        repeatCount = ValueAnimator.INFINITE
        interpolator = AccelerateDecelerateInterpolator()
        addUpdateListener { t = it.animatedValue as Float; invalidate() }
    }

    override fun onSizeChanged(w: Int, h: Int, oldw: Int, oldh: Int) {
        glow.shader = LinearGradient(0f, 0f, 0f, h - 2 * density, 0x00000000 or (accent and 0x00FFFFFF), (accent and 0x00FFFFFF) or 0x55000000, Shader.TileMode.CLAMP)
    }

    override fun onAttachedToWindow() {
        super.onAttachedToWindow()
        sweep.start()
    }

    override fun onDetachedFromWindow() {
        sweep.cancel()
        super.onDetachedFromWindow()
    }

    override fun onDraw(canvas: Canvas) {
        val w = width.toFloat()
        val h = height.toFloat()
        val lh = 2 * density
        canvas.drawRect(0f, 0f, w, h - lh, glow)
        canvas.drawRect(0f, h - lh, w, h, line)
        // 亮光：一小段更亮的光带在线上来回扫
        val bw = 46 * density
        val x = (w - bw) * t
        blob.shader = LinearGradient(x, 0f, x + bw, 0f, intArrayOf(0x00FFD9BF, 0xE6FFD9BF.toInt(), 0x00FFD9BF), null, Shader.TileMode.CLAMP)
        canvas.drawRect(x, h - lh - 1.5f * density, x + bw, h, blob)
    }
}

/** 整理中一行行「打」出来的占位文字：从左往右打出一行，再下一行；纸随着行数往下长 */
internal class PrintLines(context: Context, private val ink: Int) : View(context) {
    private val density = resources.displayMetrics.density
    private val widths = floatArrayOf(0.92f, 0.62f, 0.78f)
    private val lineH = 8 * density
    private val gap = 9 * density
    private val paint = Paint(Paint.ANTI_ALIAS_FLAG).apply { color = (ink and 0x00FFFFFF) or 0x24000000 }
    private var p = 0f // 0..widths.size：整数部分是已打完的行数，小数部分是正在打的这行的进度
    private var shown = 0
    private val anim = ValueAnimator.ofFloat(0f, widths.size.toFloat()).apply {
        duration = 2100
        interpolator = LinearInterpolator()
        startDelay = 150
        addUpdateListener {
            p = it.animatedValue as Float
            val n = kotlin.math.ceil(p.toDouble()).toInt().coerceAtMost(widths.size)
            if (n != shown) {
                shown = n
                requestLayout()
            }
            invalidate()
        }
    }

    override fun onAttachedToWindow() {
        super.onAttachedToWindow()
        anim.start()
    }

    override fun onDetachedFromWindow() {
        anim.cancel()
        super.onDetachedFromWindow()
    }

    override fun onMeasure(widthMeasureSpec: Int, heightMeasureSpec: Int) {
        val h = if (shown == 0) 0f else shown * lineH + shown * gap
        setMeasuredDimension(MeasureSpec.getSize(widthMeasureSpec), h.toInt())
    }

    override fun onDraw(canvas: Canvas) {
        val w = width.toFloat()
        for (i in 0 until shown) {
            val f = (p - i).coerceIn(0f, 1f)
            val top = gap + i * (lineH + gap)
            canvas.drawRoundRect(RectF(0f, top, w * widths[i] * f, top + lineH), lineH / 2, lineH / 2, paint)
        }
    }
}

/**
 * 出票面板：内容下面垫一段「还没吐出来的纸」，录音时这段纸慢慢变长（[feed]），底边贴一道印字头。
 * [first]：刚开始出票，内容从上面滑进来；换内容只是往下走一小段。
 */
internal fun VoiceCapsuleService.printSheet(content: View, feed: Boolean, first: Boolean): View {
    val spacer = View(this)
    val sheet = LinearLayout(this).apply {
        orientation = LinearLayout.VERTICAL
        addView(content)
        addView(spacer, LinearLayout.LayoutParams(1, if (feed) 0 else dp(PRINT_FEED_DP)))
    }
    if (feed) {
        val a = ValueAnimator.ofInt(0, dp(PRINT_FEED_DP)).apply {
            duration = 3800
            interpolator = LinearInterpolator()
            addUpdateListener {
                spacer.layoutParams = spacer.layoutParams.apply { height = it.animatedValue as Int }
            }
        }
        sheet.addOnAttachStateChangeListener(object : View.OnAttachStateChangeListener {
            override fun onViewAttachedToWindow(v: View) = a.start()
            override fun onViewDetachedFromWindow(v: View) = a.cancel()
        })
    }
    // 内容像纸一样从上面带着往下走一点
    val travel = if (first) dp(24).toFloat() else dp(10).toFloat()
    content.translationY = -travel
    content.animate().translationY(0f).setDuration(if (first) 420 else 240)
        .setInterpolator(android.view.animation.DecelerateInterpolator(1.8f)).start()
    return sheet
}

internal fun VoiceCapsuleService.printHead(): PrintHead = PrintHead(this, CAPSULE_ACCENT)

internal fun VoiceCapsuleService.addPrintHead(surface: FrameLayout) {
    surface.addView(
        printHead(),
        FrameLayout.LayoutParams(FrameLayout.LayoutParams.MATCH_PARENT, dp(10), Gravity.BOTTOM),
    )
}
