package com.carpe.ideashell.system

import android.content.Context
import android.graphics.Canvas
import android.graphics.Color
import android.graphics.Paint
import android.graphics.RectF
import android.graphics.Typeface
import android.graphics.drawable.GradientDrawable
import android.os.SystemClock
import android.util.TypedValue
import android.view.Gravity
import android.view.MotionEvent
import android.view.View
import android.widget.FrameLayout
import android.widget.LinearLayout
import android.widget.TextView
import kotlin.math.PI
import kotlin.math.abs
import kotlin.math.cos
import kotlin.math.exp
import kotlin.math.sin
import kotlin.math.sqrt

/** 语音胶囊用到的小控件与样式：文字 / 按钮 / 胶囊背景、停止键、录音声波。 */
internal const val CAPSULE_RED = 0xFFFF4D4F.toInt()
internal const val CAPSULE_ACCENT = 0xFFE8794A.toInt()
internal const val CAPSULE_ON_ACCENT = 0xFF24150C.toInt()

/** 录音声波最宽多少 dp */
internal const val WAVE_MAX_DP = 84



/** 小纸条：保存结果 / 提示 / 倒计时用的一小条回执（底边是撕口的锯齿，所以底部多留一点空） */
internal fun VoiceCapsuleService.smallPill(): LinearLayout = LinearLayout(this).apply {
    orientation = LinearLayout.HORIZONTAL
    gravity = Gravity.CENTER_VERTICAL
    minimumWidth = dp(PRINT_PANEL_DP)
    background = paperBackground()
    setPadding(dp(14), dp(9), dp(12), dp(9) + PAPER_TEETH_DP.let { dp(it) })
}

/** 锯齿高度（dp） */
internal const val PAPER_TEETH_DP = 4

/** 回执纸：左上一点点圆角、右边贴屏幕边、底边锯齿；没有投影，靠细描边和背景分开 */
internal fun VoiceCapsuleService.paperBackground(): ReceiptBackground =
    ReceiptBackground(pal.bg, pal.stroke, pal.accentSoft, dp(4).toFloat(), dp(1).toFloat(), 0f, dp(10).toFloat(), dp(PAPER_TEETH_DP).toFloat())

/** 墨色底的小票头标签（「助手」「确认」「撤销」这类类别名） */
internal fun VoiceCapsuleService.inkTag(value: String, bg: Int = pal.text): TextView = TextView(this).apply {
    text = value
    setTextColor(pal.paper)
    setTextSize(TypedValue.COMPLEX_UNIT_SP, 11f)
    typeface = Typeface.DEFAULT_BOLD
    maxLines = 1
    setPadding(dp(8), dp(2), dp(8), dp(2))
    background = GradientDrawable().apply { setColor(bg); cornerRadius = dp(9).toFloat() }
}

/** 圆形图标按钮（印章）：细描边的圆里一个线条图标 */
internal fun VoiceCapsuleService.stampButton(icon: Int, desc: String, color: Int = pal.text, sizeDp: Int = 34, onClick: (android.widget.ImageView) -> Unit): android.widget.ImageView =
    android.widget.ImageView(this).apply {
        setImageResource(icon)
        imageTintList = android.content.res.ColorStateList.valueOf(color)
        contentDescription = desc
        scaleType = android.widget.ImageView.ScaleType.CENTER_INSIDE
        setPadding(dp(9), dp(9), dp(9), dp(9))
        background = GradientDrawable().apply {
            shape = GradientDrawable.OVAL
            setColor(Color.TRANSPARENT)
            setStroke((resources.displayMetrics.density * 1.5f).toInt().coerceAtLeast(1), (color and 0x00FFFFFF) or 0xAA000000.toInt())
        }
        minimumWidth = dp(sizeDp)
        minimumHeight = dp(sizeDp)
        pressable()
        setOnClickListener { onClick(this) }
    }

/** 自动换行的横排（追问小条 / 类型选择） */
internal class FlowLayout(context: Context, private val hGap: Int, private val vGap: Int) : android.view.ViewGroup(context) {
    override fun onMeasure(widthMeasureSpec: Int, heightMeasureSpec: Int) {
        val maxW = MeasureSpec.getSize(widthMeasureSpec)
        var x = 0
        var y = 0
        var rowH = 0
        var usedW = 0
        for (i in 0 until childCount) {
            val c = getChildAt(i)
            if (c.visibility == GONE) continue
            measureChild(c, MeasureSpec.makeMeasureSpec(maxW, MeasureSpec.AT_MOST), MeasureSpec.UNSPECIFIED)
            if (x > 0 && x + c.measuredWidth > maxW) {
                x = 0; y += rowH + vGap; rowH = 0
            }
            x += c.measuredWidth + hGap
            rowH = maxOf(rowH, c.measuredHeight)
            usedW = maxOf(usedW, x - hGap)
        }
        setMeasuredDimension(if (MeasureSpec.getMode(widthMeasureSpec) == MeasureSpec.EXACTLY) maxW else usedW, y + rowH)
    }

    override fun onLayout(changed: Boolean, l: Int, t: Int, r: Int, b: Int) {
        val maxW = r - l
        var x = 0
        var y = 0
        var rowH = 0
        for (i in 0 until childCount) {
            val c = getChildAt(i)
            if (c.visibility == GONE) continue
            if (x > 0 && x + c.measuredWidth > maxW) {
                x = 0; y += rowH + vGap; rowH = 0
            }
            c.layout(x, y, x + c.measuredWidth, y + c.measuredHeight)
            x += c.measuredWidth + hGap
            rowH = maxOf(rowH, c.measuredHeight)
        }
    }
}

internal fun VoiceCapsuleService.label(value: String, sp: Float, bold: Boolean = false) = TextView(this).apply {
    text = value
    setTextColor(pal.text)
    setTextSize(TypedValue.COMPLEX_UNIT_SP, sp)
    if (bold) typeface = Typeface.DEFAULT_BOLD
}

internal fun VoiceCapsuleService.textButton(value: String, onClick: () -> Unit) = label(value, 14.5f).apply {
    alpha = 0.75f
    gravity = Gravity.CENTER
    setPadding(dp(11), dp(9), dp(11), dp(9))
    pressable()
    setOnClickListener { onClick() }
}

/**
 * 回执风格的按钮（确认卡 / 判错了卡 / 回答卡的「按住追问」同一套）：
 * [primary] = 墨色实心药丸（微微歪一点，像盖章）；否则是墨色描边的空心药丸。
 */
internal fun VoiceCapsuleService.styleReceiptButton(tv: TextView, primary: Boolean) = tv.apply {
    setTextSize(TypedValue.COMPLEX_UNIT_SP, 14f)
    typeface = if (primary) Typeface.DEFAULT_BOLD else Typeface.DEFAULT
    gravity = Gravity.CENTER
    maxLines = 1
    setTextColor(if (primary) pal.paper else pal.text)
    background = GradientDrawable().apply {
        if (primary) setColor(pal.text) else {
            setColor(Color.TRANSPARENT)
            setStroke(dp(1), (pal.text and 0x00FFFFFF) or 0x96000000.toInt())
        }
        cornerRadius = dp(20).toFloat()
    }
    setPadding(dp(14), dp(8), dp(14), dp(8))
    rotation = if (primary) -1.5f else 0f
    pressable()
}

internal fun VoiceCapsuleService.receiptButton(value: String, primary: Boolean = false, onClick: () -> Unit): TextView =
    styleReceiptButton(label(value, 14f), primary).apply { setOnClickListener { onClick() } }

/** 录音面板上的停止键：红色圆里一个白色圆角方块 */
internal fun VoiceCapsuleService.stopButton(): View = FrameLayout(this).apply {
    background = GradientDrawable().apply {
        shape = GradientDrawable.OVAL
        setColor(CAPSULE_RED)
    }
    contentDescription = "完成"
    addView(Square(this@stopButton), FrameLayout.LayoutParams(dp(12), dp(12), Gravity.CENTER))
    pressable()
    setOnClickListener { voice?.finish() }
}

/** 按下时轻轻缩小一点，松手弹回（点击回调不受影响） */
@android.annotation.SuppressLint("ClickableViewAccessibility")
internal fun View.pressable() {
    setOnTouchListener { v, event ->
        when (event.actionMasked) {
            MotionEvent.ACTION_DOWN -> v.animate().scaleX(0.92f).scaleY(0.92f).setDuration(80).start()
            MotionEvent.ACTION_UP, MotionEvent.ACTION_CANCEL -> v.animate().scaleX(1f).scaleY(1f).setDuration(140).start()
        }
        false
    }
}

internal class Square(context: Context) : View(context) {
    private val paint = Paint(Paint.ANTI_ALIAS_FLAG).apply { color = Color.WHITE }
    override fun onDraw(canvas: Canvas) {
        canvas.drawRoundRect(RectF(0f, 0f, width.toFloat(), height.toFloat()), width * 0.22f, height * 0.22f, paint)
    }
}

/**
 * 声波：一排竖条，靠右（停止键一侧）对齐，宽度固定（录音越久，变长的是下面的纸，不是这一条）。
 * 竖条位置固定、只有高度在动：音量先做「起得快、落得慢」的平滑，每根有自己的起伏相位、中间的更高，
 * 每一帧按真实帧间隔让高度指数式靠近目标；变长时左边新出现的竖条是渐显的。
 * 宽度只是视图在窗口里长大（窗口是预先开到最宽的），不触发系统重排悬浮窗。
 */
internal class WaveView(context: Context, color: Int, maxDp: Int = WAVE_MAX_DP) : View(context) {
    private val density = resources.displayMetrics.density
    private val paint = Paint(Paint.ANTI_ALIAS_FLAG).apply {
        this.color = color
        strokeCap = Paint.Cap.ROUND
        strokeWidth = 2.6f * density
    }
    private val slot = 5.2f * density
    private val minW = 26f * density
    private val maxW = maxDp * density
    private val maxBars = (maxW / slot).toInt() + 2
    private val heights = FloatArray(maxBars)
    private val phases = FloatArray(maxBars) { i -> ((i * 37) % 11) * 0.57f }
    private var desiredW = maxW
    private var live = 0f
    private var clock = 0f
    private var lastNow = 0L

    fun update(level: Float, elapsedMs: Long) {
        val now = SystemClock.uptimeMillis()
        val dt = (if (lastNow == 0L) 16L else (now - lastNow).coerceIn(1L, 50L)) / 1000f
        lastNow = now

        val tau = if (level > live) 0.05f else 0.28f
        live += (level.coerceIn(0f, 1f) - live) * (1f - exp(-dt / tau))
        val amp = sqrt(live)
        clock += dt
        val follow = 1f - exp(-dt / 0.07f)
        val half = (desiredW / 2).coerceAtLeast(1f)
        for (i in 0 until maxBars) {
            val x = desiredW - slot / 2 - i * slot
            val centerWeight = 0.55f + 0.45f * cos(((x - half) / half).coerceIn(-1f, 1f) * (PI / 2)).toFloat()
            val wobble = 0.5f + 0.5f * sin(clock * 6f + i * 0.75f + phases[i])
            val target = amp * centerWeight * (0.3f + 0.7f * wobble)
            heights[i] += (target - heights[i]) * follow
        }
        invalidate()
    }

    override fun onMeasure(widthMeasureSpec: Int, heightMeasureSpec: Int) {
        val w = if (MeasureSpec.getMode(widthMeasureSpec) == MeasureSpec.EXACTLY) MeasureSpec.getSize(widthMeasureSpec).toFloat() else minW
        desiredW = w.coerceAtMost(maxW)
        setMeasuredDimension(w.toInt(), MeasureSpec.getSize(heightMeasureSpec).takeIf { it > 0 } ?: (30 * density).toInt())
    }

    override fun onDraw(canvas: Canvas) {
        val minH = 3.5f * density
        val w = width.toFloat()
        for (i in 0 until maxBars) {
            val x = w - slot / 2 - i * slot
            if (x < slot / 4) break
            val h = (minH + (height - minH) * heights[i].coerceIn(0f, 1f)).coerceAtMost(height.toFloat())
            // 左边缘新长出来的竖条渐显
            paint.alpha = (255 * (x / (slot * 2.5f)).coerceIn(0f, 1f)).toInt()
            canvas.drawLine(x, (height - h) / 2, x, (height + h) / 2, paint)
        }
    }
}

internal fun VoiceCapsuleService.dp(v: Int): Int = (v * resources.displayMetrics.density + 0.5f).toInt()
