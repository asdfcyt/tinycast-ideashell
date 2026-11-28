package com.carpe.ideashell.system

import android.animation.ValueAnimator
import android.graphics.Canvas
import android.graphics.ColorFilter
import android.graphics.LinearGradient
import android.graphics.Paint
import android.graphics.Path
import android.graphics.PixelFormat
import android.graphics.Rect
import android.graphics.RectF
import android.graphics.Shader
import android.graphics.drawable.Drawable
import android.view.View
import android.view.animation.DecelerateInterpolator
import android.widget.LinearLayout

/**
 * 出票：录音 / 整理的时候，面板是一台小票机——顶上一条墨色的出纸口，纸从口里往下吐，
 * 说完、整理完，这张票就是后面的确认卡片 / 回答。
 */
internal const val PRINTER_SLOT_DP = 12
internal const val PRINTER_INSET_DP = 8
internal const val PRINTER_MARGIN_END_DP = 12

/** 吐出来的纸：从出纸口中线往下 [feed]（0..1）那么长，底边是锯齿 */
internal class PrinterPaper(
    fill: Int,
    stroke: Int,
    private val inset: Float,
    private val slotH: Float,
    private val teethW: Float,
    private val teethH: Float,
    strokePx: Float,
) : Drawable() {
    private val path = Path()
    private val fillPaint = Paint(Paint.ANTI_ALIAS_FLAG).apply { style = Paint.Style.FILL; color = fill }
    private val strokePaint = Paint(Paint.ANTI_ALIAS_FLAG).apply { style = Paint.Style.STROKE; strokeWidth = strokePx; color = stroke }

    var feed = 1f
        set(v) {
            val nv = v.coerceIn(0f, 1f)
            if (field == nv) return
            field = nv
            rebuild()
            invalidateSelf()
        }

    override fun onBoundsChange(bounds: Rect) = rebuild()

    private fun rebuild() {
        path.reset()
        val b = bounds
        if (b.isEmpty) return
        val l = b.left + inset
        val r = b.right - inset
        val top = b.top + slotH / 2
        val full = b.bottom.toFloat()
        val bt = top + (full - top) * feed
        if (bt - top < teethH) return
        val base = bt - teethH
        path.moveTo(l, top)
        path.lineTo(r, top)
        path.lineTo(r, base)
        val n = ((r - l) / teethW).toInt().coerceAtLeast(1)
        val w = (r - l) / n
        for (i in 0 until n) {
            val x0 = r - i * w
            path.lineTo(x0 - w / 2, bt)
            path.lineTo(x0 - w, base)
        }
        path.close()
    }

    override fun draw(canvas: Canvas) {
        if (path.isEmpty) return
        canvas.drawPath(path, fillPaint)
        canvas.drawPath(path, strokePaint)
    }

    override fun setAlpha(alpha: Int) {}
    override fun setColorFilter(colorFilter: ColorFilter?) {}
    @Suppress("OVERRIDE_DEPRECATION")
    override fun getOpacity(): Int = PixelFormat.TRANSLUCENT
}

/** 出纸口：画在最上层，盖住纸的上沿，下面一小段阴影落在纸上 */
internal class PrinterSlot(private val ink: Int, private val slotH: Float, private val density: Float) : Drawable() {
    private val body = Paint(Paint.ANTI_ALIAS_FLAG).apply { style = Paint.Style.FILL; color = ink }
    private val slit = Paint(Paint.ANTI_ALIAS_FLAG).apply { style = Paint.Style.FILL; color = 0xCC000000.toInt() }
    private val shine = Paint(Paint.ANTI_ALIAS_FLAG).apply { style = Paint.Style.FILL; color = 0x22FFFFFF }
    private val shade = Paint()

    override fun onBoundsChange(bounds: Rect) {
        shade.shader = LinearGradient(
            0f, bounds.top + slotH, 0f, bounds.top + slotH + 5 * density,
            0x33000000, 0x00000000, Shader.TileMode.CLAMP,
        )
    }

    override fun draw(canvas: Canvas) {
        val b = bounds
        val l = b.left.toFloat()
        val r = b.right.toFloat()
        val t = b.top.toFloat()
        // 纸上的阴影（比出纸口窄一点）
        canvas.drawRect(l + slotH / 2, t + slotH, r - slotH / 2, t + slotH + 5 * density, shade)
        // 机身
        canvas.drawRoundRect(RectF(l, t, r, t + slotH), slotH / 2, slotH / 2, body)
        // 高光
        canvas.drawRoundRect(RectF(l + slotH / 2, t + 1.5f * density, r - slotH / 2, t + 3.5f * density), density, density, shine)
        // 出纸缝
        val sy = t + slotH * 0.62f
        canvas.drawRoundRect(RectF(l + slotH * 0.6f, sy - density, r - slotH * 0.6f, sy + density), density, density, slit)
    }

    override fun setAlpha(alpha: Int) {}
    override fun setColorFilter(colorFilter: ColorFilter?) {}
    @Suppress("OVERRIDE_DEPRECATION")
    override fun getOpacity(): Int = PixelFormat.TRANSLUCENT
}

/** 面板外壳现在是不是小票机的样子 */
internal fun android.widget.FrameLayout.isPrinting(): Boolean = background is PrinterPaper

/**
 * 把主面板外壳切成「小票机」或「普通回执纸」。
 * 外壳比内容多出：左右各一点（纸比出纸口窄）、顶上一条出纸口、右边留一点空（机器不贴屏幕边）。
 */
internal fun VoiceCapsuleService.applyPrinting(on: Boolean) {
    val s = surface ?: return
    if (on == s.isPrinting()) return
    val lp = s.layoutParams as? LinearLayout.LayoutParams
    if (on) {
        s.background = PrinterPaper(
            pal.bg, pal.stroke, dp(PRINTER_INSET_DP).toFloat(), dp(PRINTER_SLOT_DP).toFloat(),
            dp(10).toFloat(), dp(PAPER_TEETH_DP).toFloat(), dp(1).toFloat(),
        )
        s.foreground = PrinterSlot(pal.text, dp(PRINTER_SLOT_DP).toFloat(), resources.displayMetrics.density)
        s.setPadding(dp(PRINTER_INSET_DP), dp(PRINTER_SLOT_DP), dp(PRINTER_INSET_DP), dp(PAPER_TEETH_DP))
        lp?.marginEnd = dp(PRINTER_MARGIN_END_DP)
    } else {
        s.background = paperBackground()
        s.foreground = null
        s.setPadding(0, 0, 0, dp(PAPER_TEETH_DP))
        lp?.marginEnd = 0
    }
    s.layoutParams = lp
}

/** 新面板进来时的「吐纸」动画：刚开始出票（[first]）纸从出纸口慢慢吐长；换内容只是纸往下走一小段 */
internal fun VoiceCapsuleService.feedPaper(content: View, first: Boolean) {
    val s = surface ?: return
    val paper = s.background as? PrinterPaper ?: return
    val travel = if (first) dp(56).toFloat() else dp(12).toFloat()
    if (first) paper.feed = 0f
    content.translationY = -travel
    ValueAnimator.ofFloat(0f, 1f).apply {
        duration = if (first) 460 else 220
        interpolator = DecelerateInterpolator(1.8f)
        addUpdateListener {
            val f = it.animatedValue as Float
            if (first) paper.feed = f
            content.translationY = -travel * (1f - f)
        }
        start()
    }
}
