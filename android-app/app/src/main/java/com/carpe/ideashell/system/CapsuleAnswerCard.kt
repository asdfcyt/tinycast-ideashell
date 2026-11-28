package com.carpe.ideashell.system

import android.content.ClipData
import android.content.ClipboardManager
import android.content.Context
import android.content.Intent
import android.content.res.ColorStateList
import android.graphics.Canvas
import android.graphics.Color
import android.graphics.ColorFilter
import android.graphics.DashPathEffect
import android.graphics.Outline
import android.graphics.Paint
import android.graphics.Path
import android.graphics.PixelFormat
import android.graphics.Rect
import android.graphics.RectF
import android.graphics.Typeface
import android.graphics.drawable.Drawable
import android.graphics.drawable.GradientDrawable
import android.text.SpannableStringBuilder
import android.text.Spanned
import android.text.style.ForegroundColorSpan
import android.os.SystemClock
import android.view.MotionEvent
import android.view.ViewConfiguration
import android.widget.FrameLayout
import android.widget.ImageView
import com.carpe.ideashell.R
import android.net.Uri
import android.text.TextUtils
import android.util.TypedValue
import android.view.Gravity
import android.view.View
import android.widget.LinearLayout
import android.widget.ProgressBar
import android.widget.ScrollView
import android.widget.TextView
import androidx.core.graphics.ColorUtils
import com.carpe.ideashell.IdeashellApp
import com.carpe.ideashell.core.parse.CaptureKind
import com.carpe.ideashell.data.voice.VoiceSearch
import kotlinx.coroutines.launch
import kotlin.math.abs

/**
 * 助手回答 / 搜索结果的「回执」卡片（贴右边缘的侧边卡，从屏幕边缘递出来）：
 * 顶部「助手」小标签 + 回执时间 + 钉住 / 关闭；「N 步 · 用时」可展开看助手办这件事的过程；
 * 正文第一行是结论（大一号加粗），后面的条目带短横或序号，控制家里设备的结果是「✓ 名称 + 结果」逐行；
 * 出处 / 笔记 / 待办是下面一排带标签的可点行，内容多了可以滚动；
 * 虚线（两侧有缺口，像票据的撕口）下面是一排「印章」按钮：撤销 / 追问 / 存笔记 / 复制。
 * 手势：向右滑动收起；钉住后不会自动消失。配色沿用语音胶囊（深 / 浅色跟随主题），「纸」比普通面板略暖。
 */
/** 回执的配色：始终是「纸」的颜色（深色模式下略暗一点，不刺眼），字是深褐墨色，和胶囊其它面板的强调色 / 绿色一致 */
internal object RP {
    @Volatile var dark = true
    val paper get() = if (dark) 0xFFEDE3D1.toInt() else 0xFFFBF4E8.toInt()
    val ink = 0xFF2A2019.toInt()
    val inkSub = 0xFF6E5F50.toInt()
    val accent = 0xFFC4561F.toInt()
    val ok = 0xFF2F8A57.toInt()
    val line = 0x332A2019
    val chipBg = 0x1FE8794A
}

private val BULLET = Regex("""^\s*(?:[·•\-*]\s+|(\d{1,2})[.、)）]\s*)(.+)$""")
private val DEVICE_LINE = Regex("""^(.{1,28}?)：(已.+)$""")

/** 回执的「纸」：左边圆头、右边贴屏幕边；虚线那一行两侧各咬掉一个半圆（票据撕口），钉住时描边变成强调色 */
internal class ReceiptBackground(
    private val fill: Int,
    private val stroke: Int,
    private val accent: Int,
    private val radius: Float,
    private val strokePx: Float,
    private val notchR: Float,
    private val teethW: Float,
    private val teethH: Float,
) : Drawable() {
    private val path = Path()
    private val fillPaint = Paint(Paint.ANTI_ALIAS_FLAG).apply { style = Paint.Style.FILL; color = fill }
    private val strokePaint = Paint(Paint.ANTI_ALIAS_FLAG).apply { style = Paint.Style.STROKE; strokeWidth = strokePx; color = stroke }

    /** 缺口的纵向位置（相对卡片顶边）；< 0 = 没有缺口 */
    var notchY = -1f
        set(v) {
            if (field == v) return
            field = v
            rebuild()
            invalidateSelf()
        }
    var pinned = false
        set(v) {
            if (field == v) return
            field = v
            strokePaint.color = if (v) accent else stroke
            strokePaint.strokeWidth = if (v) strokePx * 1.6f else strokePx
            invalidateSelf()
        }

    override fun onBoundsChange(bounds: Rect) = rebuild()

    private fun rebuild() {
        path.reset()
        val b = bounds
        if (b.isEmpty) return
        val l = b.left.toFloat()
        val t = b.top.toFloat()
        val rt = b.right.toFloat()
        val bt = b.bottom.toFloat()
        val r = radius
        val base = bt - teethH
        // 左上只留一点点圆角、右边贴屏幕边、底边是撕下来的锯齿
        path.moveTo(l, t + r)
        path.arcTo(RectF(l, t, l + 2 * r, t + 2 * r), 180f, 90f)
        path.lineTo(rt, t)
        path.lineTo(rt, base)
        val n = ((rt - l) / teethW).toInt().coerceAtLeast(1)
        val w = (rt - l) / n
        for (i in 0 until n) {
            val x0 = rt - i * w
            path.lineTo(x0 - w / 2, bt)
            path.lineTo(x0 - w, base)
        }
        path.close()
        if (notchY > 0f) {
            val holes = Path().apply {
                addCircle(l, t + notchY, notchR, Path.Direction.CW)
                addCircle(rt, t + notchY, notchR, Path.Direction.CW)
            }
            path.op(holes, Path.Op.DIFFERENCE)
        }
    }

    override fun draw(canvas: Canvas) {
        canvas.drawPath(path, fillPaint)
        canvas.drawPath(path, strokePaint)
    }

    override fun getOutline(outline: Outline) {
        // 右边的圆角画到屏幕外面去，阴影就是「左圆右平」
        val b = bounds
        outline.setRoundRect(b.left, b.top, b.right + radius.toInt(), b.bottom - (teethH / 2).toInt(), radius)
    }

    override fun setAlpha(alpha: Int) {}
    override fun setColorFilter(colorFilter: ColorFilter?) {}
    @Suppress("OVERRIDE_DEPRECATION")
    override fun getOpacity(): Int = PixelFormat.TRANSLUCENT
}

/** 虚线（票据的撕口线 / 过程时间线） */
internal class DashedLine(context: Context, color: Int, private val vertical: Boolean, private val insetPx: Float = 0f, dash: Float = 5f, gap: Float = 4f) : View(context) {
    private val density = resources.displayMetrics.density
    private val paint = Paint(Paint.ANTI_ALIAS_FLAG).apply {
        this.color = color
        style = Paint.Style.STROKE
        strokeWidth = 1.5f * density
        pathEffect = DashPathEffect(floatArrayOf(dash * density, gap * density), 0f)
    }
    private val path = Path()

    /** 不要被「最多多大」撑满：自己没有尺寸，只跟着父布局给的确切大小走 */
    override fun onMeasure(widthMeasureSpec: Int, heightMeasureSpec: Int) {
        setMeasuredDimension(
            if (MeasureSpec.getMode(widthMeasureSpec) == MeasureSpec.EXACTLY) MeasureSpec.getSize(widthMeasureSpec) else suggestedMinimumWidth,
            if (MeasureSpec.getMode(heightMeasureSpec) == MeasureSpec.EXACTLY) MeasureSpec.getSize(heightMeasureSpec) else suggestedMinimumHeight,
        )
    }

    override fun onDraw(canvas: Canvas) {
        path.reset()
        if (vertical) {
            path.moveTo(width / 2f, 0f); path.lineTo(width / 2f, height.toFloat())
        } else {
            path.moveTo(insetPx, height / 2f); path.lineTo(width - insetPx, height / 2f)
        }
        canvas.drawPath(path, paint)
    }
}

/** 卡片本体：向右滑动超过三分之一宽度（或快速一甩）就收起，不够就弹回；纵向滑动留给里面的滚动区 */
internal class ReceiptCard(context: Context, private val onDismiss: () -> Unit) : LinearLayout(context) {
    private val slop = ViewConfiguration.get(context).scaledTouchSlop
    private var downX = 0f
    private var downY = 0f
    private var dragging = false
    private var lastX = 0f
    private var lastT = 0L
    private var velocity = 0f

    init {
        isClickable = true // 自己接住按下，后面的移动才会送到这里
    }

    override fun onInterceptTouchEvent(e: MotionEvent): Boolean {
        when (e.actionMasked) {
            MotionEvent.ACTION_DOWN -> {
                downX = e.rawX; downY = e.rawY; lastX = e.rawX; lastT = e.eventTime; velocity = 0f; dragging = false
            }
            MotionEvent.ACTION_MOVE -> {
                val dx = e.rawX - downX
                val dy = e.rawY - downY
                if (!dragging && dx > slop * 1.5f && dx > abs(dy) * 1.5f) {
                    dragging = true
                    parent?.requestDisallowInterceptTouchEvent(true)
                }
            }
        }
        return dragging
    }

    override fun onTouchEvent(e: MotionEvent): Boolean {
        when (e.actionMasked) {
            MotionEvent.ACTION_MOVE -> if (dragging) {
                val dt = (e.eventTime - lastT).coerceAtLeast(1L)
                velocity = (e.rawX - lastX) / dt
                lastX = e.rawX; lastT = e.eventTime
                translationX = (e.rawX - downX).coerceAtLeast(0f)
                alpha = (1f - translationX / (width * 1.6f)).coerceIn(0.4f, 1f)
                return true
            }
            MotionEvent.ACTION_UP, MotionEvent.ACTION_CANCEL -> if (dragging) {
                dragging = false
                if (translationX > width / 3f || velocity > 1.2f) onDismiss()
                else animate().translationX(0f).alpha(1f).setDuration(160).start()
                return true
            }
        }
        return super.onTouchEvent(e)
    }
}

/** 内容太高时限制高度、可滚动 */
internal class MaxHeightScroll(context: Context, private val maxPx: Int) : ScrollView(context) {
    override fun onMeasure(widthMeasureSpec: Int, heightMeasureSpec: Int) {
        super.onMeasure(widthMeasureSpec, MeasureSpec.makeMeasureSpec(maxPx, MeasureSpec.AT_MOST))
    }
}

private fun VoiceCapsuleService.subColor(): Int = RP.inkSub

private fun VoiceCapsuleService.text(value: CharSequence, sp: Float, bold: Boolean = false, color: Int = RP.ink): TextView =
    TextView(this).apply {
        text = value
        setTextColor(color)
        setTextSize(TypedValue.COMPLEX_UNIT_SP, sp)
        setLineSpacing(dp(3).toFloat(), 1f)
        if (bold) typeface = Typeface.DEFAULT_BOLD
    }

private fun VoiceCapsuleService.chip(value: String, color: Int = RP.accent): TextView = TextView(this).apply {
    text = value
    setTextColor(color)
    setTextSize(TypedValue.COMPLEX_UNIT_SP, 11f)
    typeface = Typeface.DEFAULT_BOLD
    setPadding(dp(8), dp(2), dp(8), dp(2))
    background = GradientDrawable().apply {
        setColor(RP.chipBg)
        cornerRadius = dp(9).toFloat()
    }
}

private fun VoiceCapsuleService.dot(color: Int): View = View(this).apply {
    background = GradientDrawable().apply {
        shape = GradientDrawable.OVAL
        setColor(color)
    }
}

/** 正文：把回答拆成「结论 + 条目」 */
private fun VoiceCapsuleService.buildBody(raw: String): LinearLayout {
    val body = LinearLayout(this).apply { orientation = LinearLayout.VERTICAL }
    val lines = raw.lines().map { it.trim() }.filter { it.isNotEmpty() }
    if (lines.isEmpty()) return body
    val maxText = dp(262)
    fun add(v: View, top: Int = 6) = body.addView(v, LinearLayout.LayoutParams(LinearLayout.LayoutParams.WRAP_CONTENT, LinearLayout.LayoutParams.WRAP_CONTENT).apply {
        if (body.childCount > 0) topMargin = dp(top)
    })

    // 控制设备的结果：每行「名称：已…」→ ✓ 名称 + 结果
    if (lines.all { DEVICE_LINE.matches(it) } && lines.size <= 8) {
        for (l in lines) {
            val m = DEVICE_LINE.find(l)!!
            val row = LinearLayout(this).apply { orientation = LinearLayout.HORIZONTAL; gravity = Gravity.TOP }
            row.addView(
                ImageView(this).apply {
                    setImageResource(R.drawable.rc_check)
                    imageTintList = ColorStateList.valueOf(RP.ok)
                },
                LinearLayout.LayoutParams(dp(18), dp(18)).apply { topMargin = dp(1); marginEnd = dp(8) },
            )
            val col = LinearLayout(this).apply { orientation = LinearLayout.VERTICAL }
            col.addView(text(m.groupValues[1], 15f, bold = true).apply { maxWidth = maxText - dp(24) })
            col.addView(text(m.groupValues[2], 13f, color = subColor()).apply { maxWidth = maxText - dp(24) })
            row.addView(col)
            if (body.childCount > 0) body.addView(
                DashedLine(this, ColorUtils.setAlphaComponent(RP.ink, 80), vertical = false, dash = 1.5f, gap = 3f),
                LinearLayout.LayoutParams(maxText, dp(6)).apply { topMargin = dp(4) },
            )
            add(row, 4)
        }
        return body
    }

    var rest = lines
    val first = lines.first()
    val isHead = BULLET.matches(first).not() && (lines.size > 1 || first.length <= 60)
    if (isHead) {
        add(text(first, if (lines.size > 1) 17f else 15.5f, bold = lines.size > 1).apply { maxWidth = maxText })
        rest = lines.drop(1)
    }
    for (l in rest) {
        val m = BULLET.find(l)
        if (m != null) {
            val row = LinearLayout(this).apply { orientation = LinearLayout.HORIZONTAL; gravity = Gravity.TOP }
            val number = m.groupValues[1]
            if (number.isNotEmpty()) {
                row.addView(text(number, 13f, bold = true, color = RP.accent).apply {
                    gravity = Gravity.CENTER_HORIZONTAL
                    minWidth = dp(16)
                    setPadding(0, 0, dp(6), 0)
                })
            } else {
                // 短横（回执上的条目符号）
                row.addView(text("—", 13f, bold = true, color = RP.accent).apply { setPadding(0, 0, dp(8), 0) })
            }
            row.addView(text(m.groupValues[2], 14f).apply { maxWidth = maxText - dp(22) })
            add(row, 5)
        } else {
            add(text(l, 14f, color = ColorUtils.setAlphaComponent(RP.ink, 225)).apply { maxWidth = maxText }, if (isHead && rest.first() === l) 8 else 5)
        }
    }
    return body
}

/** 一行可点的条目：左边小标签，中间标题，右边副文字 */
private fun VoiceCapsuleService.hitRow(tag: String, title: String, sub: String, onClick: () -> Unit): LinearLayout =
    LinearLayout(this).apply {
        orientation = LinearLayout.HORIZONTAL
        gravity = Gravity.CENTER_VERTICAL
        setPadding(0, dp(8), dp(4), dp(8))
        // 定宽：不然标题一长，整张卡片会被撑到整个屏幕宽
        layoutParams = LinearLayout.LayoutParams(dp(262), LinearLayout.LayoutParams.WRAP_CONTENT)
        pressable()
        setOnClickListener { onClick() }
        addView(chip(tag).apply { minWidth = dp(34); gravity = Gravity.CENTER }, LinearLayout.LayoutParams(LinearLayout.LayoutParams.WRAP_CONTENT, LinearLayout.LayoutParams.WRAP_CONTENT).apply { marginEnd = dp(10) })
        addView(text(title, 14f).apply {
            maxLines = 1
            ellipsize = TextUtils.TruncateAt.END
        }, LinearLayout.LayoutParams(0, LinearLayout.LayoutParams.WRAP_CONTENT, 1f))
        if (sub.isNotBlank()) addView(text(sub, 12f, color = subColor()).apply {
            maxLines = 1
            maxWidth = dp(84)
            ellipsize = TextUtils.TruncateAt.END
            setPadding(dp(8), 0, 0, 0)
        })
    }

/** 回答卡片上会随生成过程更新的控件（卡片一出现就在，边生成边填，最后原地补上过程 / 出处 / 记录 / 印章按钮） */
internal class AnswerCardViews(
    val card: ReceiptCard,
    val chip: TextView,
    val status: TextView,
    val scroll: ScrollView,
    val inner: LinearLayout,
    val bg: ReceiptBackground,
    val pin: ImageView,
    val perf: DashedLine,
    val footer: LinearLayout,
) {
    /** 还在生成：关闭卡片要连带放弃这次回答 */
    var streaming = true
    var text = ""
    var plain = ""

    /** 还没有文字时占位的那一行（转圈 + 「正在思考…」） */
    var waitingText: TextView? = null
    var progressFresh = false

    /** 钉住：不自动消失 */
    var pinned = false
}

/** 回执编号：每出一张加一（只是个小仪式感；存在本机，满 9999 回到 1） */
private fun VoiceCapsuleService.nextReceiptNo(): String {
    val sp = getSharedPreferences("capsule_receipt", Context.MODE_PRIVATE)
    val n = (sp.getInt("no", 0) % 9999) + 1
    sp.edit().putInt("no", n).apply()
    return "%04d".format(n)
}

private fun VoiceCapsuleService.nowText(): String = java.time.LocalTime.now().let { "%02d:%02d".format(it.hour, it.minute) }

/** 建一张空卡片并滑出；[streaming] = true 表示接下来要边生成边填 */
private fun VoiceCapsuleService.attachCard(isAnswer: Boolean, streaming: Boolean): AnswerCardViews {
    stopTick()
    dotAnimator?.cancel()
    cancelCountdown()
    exitEditMode()
    // 生成中仍算「处理中」（再按录音键不会另起一条）；生成完才是「结果」
    shown = if (streaming) CapsuleShown.PROCESSING else CapsuleShown.MESSAGE
    val col = ensureColumn()
    col.removeAllViews()
    surface = null
    handler.removeCallbacksAndMessages(null)

    RP.dark = pal.bg == CapsulePalette(true).bg
    val bg = ReceiptBackground(RP.paper, RP.line, RP.accent, dp(4).toFloat(), dp(1).toFloat(), dp(7).toFloat(), dp(12).toFloat(), dp(5).toFloat())
    val card = ReceiptCard(this) { dismissWithSlide() }.apply {
        orientation = LinearLayout.VERTICAL
        background = bg
        setPadding(dp(16), dp(10), dp(8), dp(16))
        // 不要投影：纸直接贴在屏幕上，靠描边分开（投影在深色页面上会变成一团黑）
        minimumWidth = dp(232)
    }

    // 顶部：标签 + 进度 / 回执时间 + 钉住 / 关闭
    val head = LinearLayout(this).apply { orientation = LinearLayout.HORIZONTAL; gravity = Gravity.CENTER_VERTICAL }
    // 抬头：墨色底的小标签（像票头）
    val chipView = TextView(this).apply {
        text = if (isAnswer) "助手" else "搜索结果"
        setTextColor(RP.paper)
        setTextSize(TypedValue.COMPLEX_UNIT_SP, 11f)
        typeface = Typeface.DEFAULT_BOLD
        setPadding(dp(8), dp(2), dp(8), dp(2))
        background = GradientDrawable().apply { setColor(RP.ink); cornerRadius = dp(9).toFloat() }
    }
    head.addView(chipView)
    val status = text("", 11f, color = subColor()).apply {
        visibility = View.GONE
        maxLines = 1
        maxWidth = dp(130)
        ellipsize = TextUtils.TruncateAt.END
        setPadding(dp(8), 0, 0, 0)
    }
    head.addView(status)
    head.addView(View(this), LinearLayout.LayoutParams(0, 1, 1f))
    val pin = iconButton(R.drawable.rc_pin, "钉住卡片，不自动消失", subColor())
    head.addView(pin, LinearLayout.LayoutParams(dp(36), dp(36)))
    val close = iconButton(R.drawable.rc_close, "关闭", subColor())
    head.addView(close, LinearLayout.LayoutParams(dp(36), dp(36)))
    card.addView(head, LinearLayout.LayoutParams(LinearLayout.LayoutParams.MATCH_PARENT, LinearLayout.LayoutParams.WRAP_CONTENT))
    // 抬头下面的点线
    card.addView(
        DashedLine(this, ColorUtils.setAlphaComponent(RP.ink, 90), vertical = false, dash = 1.5f, gap = 3f),
        LinearLayout.LayoutParams(LinearLayout.LayoutParams.MATCH_PARENT, dp(8)).apply { marginEnd = dp(10) },
    )

    // 正文 + 条目放进可滚动区域（长回答最多占屏幕一半多一点）
    val inner = LinearLayout(this).apply { orientation = LinearLayout.VERTICAL; setPadding(0, dp(2), dp(10), 0) }
    val scroll = MaxHeightScroll(this, (resources.displayMetrics.heightPixels * 0.5f).toInt()).apply {
        isVerticalScrollBarEnabled = false
        overScrollMode = View.OVER_SCROLL_NEVER
        addView(inner)
    }
    card.addView(scroll, LinearLayout.LayoutParams(LinearLayout.LayoutParams.WRAP_CONTENT, LinearLayout.LayoutParams.WRAP_CONTENT))

    // 撕口虚线 + 印章按钮：回答完成后才出现
    val perf = DashedLine(this, ColorUtils.setAlphaComponent(RP.ink, 110), vertical = false, insetPx = dp(12).toFloat()).apply { visibility = View.GONE }
    card.addView(
        perf,
        LinearLayout.LayoutParams(LinearLayout.LayoutParams.MATCH_PARENT, dp(16)).apply { topMargin = dp(6); marginStart = -dp(16); marginEnd = -dp(8) },
    )
    val footer = LinearLayout(this).apply { orientation = LinearLayout.HORIZONTAL; gravity = Gravity.CENTER_VERTICAL; visibility = View.GONE }
    card.addView(footer, LinearLayout.LayoutParams(LinearLayout.LayoutParams.WRAP_CONTENT, LinearLayout.LayoutParams.WRAP_CONTENT).apply { topMargin = dp(2); bottomMargin = dp(2) })
    card.addOnLayoutChangeListener { _, _, _, _, _, _, _, _, _ ->
        bg.notchY = if (perf.visibility == View.VISIBLE) perf.top + perf.height / 2f else -1f
    }

    val views = AnswerCardViews(card, chipView, status, scroll, inner, bg, pin, perf, footer)
    views.streaming = streaming
    pin.setOnClickListener {
        views.pinned = !views.pinned
        bg.pinned = views.pinned
        pin.setImageResource(if (views.pinned) R.drawable.rc_pin_on else R.drawable.rc_pin)
        pin.imageTintList = ColorStateList.valueOf(if (views.pinned) RP.accent else subColor())
        handler.removeCallbacksAndMessages(null)
        if (!views.pinned && !views.streaming) handler.postDelayed({ dismissWithSlide() }, 10_000L)
    }
    close.setOnClickListener {
        // 还在生成就连这次回答一起放弃（别再白白办事 / 耗额度）
        if (views.streaming) resultJob?.cancel()
        dismissWithSlide()
    }
    addSmall(card)
    recenter()
    answerCard = views
    return views
}

/** 给文字按钮 / 印章左边放一个线条图标（跟着文字颜色走） */
private fun VoiceCapsuleService.setLeadingIcon(tv: TextView, res: Int, color: Int, sizeDp: Int = 14) {
    val d = androidx.core.content.ContextCompat.getDrawable(this, res)?.mutate() ?: return
    d.setBounds(0, 0, dp(sizeDp), dp(sizeDp))
    d.setTint(color)
    tv.setCompoundDrawablesRelative(d, null, null, null)
    tv.compoundDrawablePadding = dp(4)
}

/** 头部的图标按钮（钉住 / 关闭） */
private fun VoiceCapsuleService.iconButton(res: Int, desc: String, color: Int): ImageView = ImageView(this).apply {
    setImageResource(res)
    imageTintList = ColorStateList.valueOf(color)
    contentDescription = desc
    scaleType = ImageView.ScaleType.CENTER_INSIDE
    setPadding(dp(8), dp(8), dp(8), dp(8))
    pressable()
}

/**
 * 「按住追问」：墨色实心的小药丸（像盖章，微微歪一点）。按下就在这张卡片上开始录音——药丸变红、里面是声波、写着「松手发送」，
 * 松手就发送；按得太短（不到半秒）当作误触，取消并提示。药丸本身一直在，所以手指不会因为界面换了而丢事件。
 */
private fun VoiceCapsuleService.holdAskButton(footer: LinearLayout, onShortPress: () -> Unit): LinearLayout {
    val paper = ColorStateList.valueOf(RP.paper)
    val mic = ImageView(this).apply { setImageResource(R.drawable.rc_mic); imageTintList = paper }
    val wv = WaveView(this, RP.paper, maxDp = 52).apply { visibility = View.GONE }
    val label = TextView(this).apply {
        text = "按住追问"
        setTextColor(RP.paper)
        setTextSize(TypedValue.COMPLEX_UNIT_SP, 14f)
        typeface = Typeface.DEFAULT_BOLD
    }
    val fill = GradientDrawable().apply { setColor(RP.ink); cornerRadius = dp(20).toFloat() }
    val pill = LinearLayout(this).apply {
        orientation = LinearLayout.HORIZONTAL
        gravity = Gravity.CENTER_VERTICAL
        background = fill
        setPadding(dp(13), dp(8), dp(15), dp(8))
        rotation = -1.5f
        contentDescription = "按住说话追问"
        addView(mic, LinearLayout.LayoutParams(dp(16), dp(16)).apply { marginEnd = dp(5) })
        addView(wv, LinearLayout.LayoutParams(LinearLayout.LayoutParams.WRAP_CONTENT, dp(20)).apply { marginEnd = dp(8) })
        addView(label)
    }
    var recording = false
    var downAt = 0L

    fun enter() {
        recording = true
        fill.setColor(CAPSULE_RED)
        mic.visibility = View.GONE
        wv.visibility = View.VISIBLE
        label.text = "松手发送"
        for (i in 0 until footer.childCount) footer.getChildAt(i).let { if (it !== pill) it.visibility = View.GONE }
        wave = wv
        timerText = null
        liveText = null
        recenter()
    }

    fun leave(text: String) {
        recording = false
        fill.setColor(RP.ink)
        mic.visibility = View.VISIBLE
        wv.visibility = View.GONE
        label.text = text
        for (i in 0 until footer.childCount) footer.getChildAt(i).visibility = View.VISIBLE
        wave = null
        recenter()
    }

    @android.annotation.SuppressLint("ClickableViewAccessibility")
    pill.setOnTouchListener { v, e ->
        when (e.actionMasked) {
            MotionEvent.ACTION_DOWN -> {
                v.parent?.requestDisallowInterceptTouchEvent(true) // 别被卡片的「向右滑动收起」抢走
                downAt = SystemClock.uptimeMillis()
                handler.removeCallbacksAndMessages(null)
                exitEditMode()
                drafts.clear()
                enter()
                begin(true, inCard = true)
            }
            MotionEvent.ACTION_UP, MotionEvent.ACTION_CANCEL -> if (recording) {
                if (e.actionMasked == MotionEvent.ACTION_UP && SystemClock.uptimeMillis() - downAt >= 500) {
                    onKeyReleased() // 和松开音量键一样：结束录音，进入整理；卡片随后换成「正在整理」
                } else {
                    voice?.cancel()
                    stopTick()
                    shown = CapsuleShown.MESSAGE
                    leave("按住说话")
                    handler.postDelayed({ if (!recording) label.text = "按住追问" }, 1500)
                    onShortPress()
                }
            }
        }
        true
    }
    return pill
}

/** 圆形图标按钮：细描边的圆（印章），点完可以换图标 / 颜色 */
private fun VoiceCapsuleService.roundStamp(icon: Int, desc: String, onClick: (ImageView) -> Unit): ImageView = ImageView(this).apply {
    setImageResource(icon)
    imageTintList = ColorStateList.valueOf(RP.ink)
    contentDescription = desc
    scaleType = ImageView.ScaleType.CENTER_INSIDE
    setPadding(dp(9), dp(9), dp(9), dp(9))
    background = GradientDrawable().apply {
        shape = GradientDrawable.OVAL
        setColor(Color.TRANSPARENT)
        setStroke((resources.displayMetrics.density * 1.5f).toInt().coerceAtLeast(1), ColorUtils.setAlphaComponent(RP.ink, 170))
    }
    pressable()
    setOnClickListener { onClick(this) }
}

/** 圆形按钮做完事后：换成绿色对勾 */
private fun VoiceCapsuleService.markDone(b: ImageView) {
    b.setImageResource(R.drawable.rc_check)
    b.imageTintList = ColorStateList.valueOf(RP.ok)
    (b.background as? GradientDrawable)?.setStroke((resources.displayMetrics.density * 1.5f).toInt().coerceAtLeast(1), RP.ok)
}

/** 一步过程：空心圆点 + 做了什么（针对什么） + 用时 */
private fun VoiceCapsuleService.stepRow(step: VoiceSearch.Step): LinearLayout = LinearLayout(this).apply {
    orientation = LinearLayout.HORIZONTAL
    gravity = Gravity.CENTER_VERTICAL
    setPadding(0, dp(4), 0, dp(4))
    addView(
        View(this@stepRow).apply {
            background = GradientDrawable().apply {
                shape = GradientDrawable.OVAL
                setColor(RP.paper or 0xFF000000.toInt())
                setStroke(dp(2), RP.ok)
            }
        },
        LinearLayout.LayoutParams(dp(9), dp(9)).apply { marginStart = dp(0); marginEnd = dp(10) },
    )
    val line = SpannableStringBuilder(step.label)
    if (step.detail.isNotBlank()) {
        val start = line.length
        line.append("  ").append(step.detail)
        line.setSpan(ForegroundColorSpan(subColor()), start, line.length, Spanned.SPAN_EXCLUSIVE_EXCLUSIVE)
    }
    addView(
        TextView(this@stepRow).apply {
            text = line
            setTextColor(RP.ink)
            setTextSize(TypedValue.COMPLEX_UNIT_SP, 12.5f)
            maxLines = 1
            ellipsize = TextUtils.TruncateAt.END
            maxWidth = dp(200)
        },
        LinearLayout.LayoutParams(0, LinearLayout.LayoutParams.WRAP_CONTENT, 1f),
    )
    if (step.ms > 0) addView(text("%.1fs".format(step.ms / 1000f), 11f, color = subColor()).apply { typeface = Typeface.MONOSPACE; setPadding(dp(8), 0, 0, 0) })
}

/** 「N 步 · 用时 1.2s · 展开」：点开是助手这次办事的过程（听到 → 每个工具 → 整理回答） */
private fun VoiceCapsuleService.stepsBlock(res: VoiceSearch.Result): LinearLayout {
    val all = buildList {
        if (res.heard.isNotBlank()) add(VoiceSearch.Step("听到", "「" + res.heard.take(24) + "」", 0))
        addAll(res.steps)
        add(VoiceSearch.Step("整理回答", "", 0))
    }
    val total = res.steps.sumOf { it.ms }
    val summaryText = "${all.size} 步 · 已完成" + if (total > 0) " · %.1fs".format(total / 1000f) else ""
    val box = LinearLayout(this).apply { orientation = LinearLayout.VERTICAL }
    val summary = text("$summaryText · 展开", 11.5f, color = subColor()).apply {
        typeface = Typeface.MONOSPACE
        setPadding(0, dp(4), dp(10), dp(4))
        pressable()
    }
    box.addView(summary)
    val line = DashedLine(this, ColorUtils.setAlphaComponent(RP.ink, 110), vertical = true)
    val rows = LinearLayout(this).apply {
        orientation = LinearLayout.VERTICAL
        setPadding(dp(0), 0, 0, 0)
        all.forEach { addView(stepRow(it)) }
    }
    val timeline = FrameLayout(this).apply {
        visibility = View.GONE
        // 圆点的中线：虚线穿过它们
        addView(line, FrameLayout.LayoutParams(dp(2), FrameLayout.LayoutParams.MATCH_PARENT).apply { marginStart = dp(4); topMargin = dp(10); bottomMargin = dp(10) })
        addView(rows)
    }
    box.addView(timeline, LinearLayout.LayoutParams(LinearLayout.LayoutParams.WRAP_CONTENT, LinearLayout.LayoutParams.WRAP_CONTENT).apply { bottomMargin = dp(4) })
    summary.setOnClickListener {
        val open = timeline.visibility != View.VISIBLE
        timeline.visibility = if (open) View.VISIBLE else View.GONE
        summary.text = summaryText + if (open) " · 收起" else " · 展开"
        recenter()
    }
    return box
}

/** 回答要开始了：先滑出一张空卡片，里面转圈 +「正在思考…」，生成的文字随后一点点填进去 */
internal fun VoiceCapsuleService.beginAnswerCard() {
    val v = attachCard(isAnswer = true, streaming = true)
    val row = LinearLayout(this).apply { orientation = LinearLayout.HORIZONTAL; gravity = Gravity.CENTER_VERTICAL; setPadding(0, dp(6), 0, dp(4)) }
    row.addView(
        ProgressBar(this).apply {
            isIndeterminate = true
            indeterminateTintList = ColorStateList.valueOf(CAPSULE_ACCENT)
        },
        LinearLayout.LayoutParams(dp(16), dp(16)).apply { marginEnd = dp(10) },
    )
    val waiting = text("正在思考…", 14f, color = subColor())
    row.addView(waiting)
    v.inner.addView(row)
    v.waitingText = waiting
}

/** 流式：回答的最新全文（主线程） */
internal fun VoiceCapsuleService.updateAnswerStream(text: String) {
    val v = answerCard ?: return
    if (!v.streaming || v.card.parent == null || text.isBlank() || text == v.text) return
    if (v.progressFresh) {
        v.status.visibility = View.GONE
        v.progressFresh = false
    }
    v.text = text
    v.waitingText = null
    v.inner.removeAllViews()
    v.inner.addView(buildBody(text))
    v.scroll.post { v.scroll.fullScroll(View.FOCUS_DOWN) }
    recenter()
}

/** 工具开始执行：还没有文字时写在占位行，已经有文字时显示在标题行 */
internal fun VoiceCapsuleService.updateAnswerProgress(text: String) {
    val v = answerCard ?: return
    if (!v.streaming || v.card.parent == null) return
    val waiting = v.waitingText
    if (waiting != null) {
        waiting.text = text
    } else {
        v.status.text = text
        v.status.typeface = Typeface.DEFAULT
        v.status.visibility = View.VISIBLE
        v.progressFresh = true
    }
    recenter()
}

/** 回答 / 搜索结果的最终卡片：流式的那张卡片原地补全；没有就新建一张 */
internal fun VoiceCapsuleService.showAnswerCard(res: VoiceSearch.Result) {
    val v = answerCard?.takeIf { it.card.parent != null } ?: attachCard(res.isAnswer, streaming = false)
    val wasPinned = v.pinned
    v.streaming = false
    answerCard = null
    shown = CapsuleShown.MESSAGE
    handler.removeCallbacksAndMessages(null)
    v.waitingText = null
    v.progressFresh = false
    v.text = res.text
    v.plain = (res.text + res.hits.filter { it.url != null }.joinToString("") { "\n" + it.title + " " + it.url }).trim()
    v.chip.text = if (res.isAnswer) "助手" else "搜索结果"
    // 回执时间（等宽小字）
    v.status.text = (if (res.isAnswer) "No." + nextReceiptNo() else "搜索") + " · " + nowText()
    v.status.typeface = Typeface.MONOSPACE
    v.status.visibility = View.VISIBLE
    val inner = v.inner
    inner.removeAllViews()
    inner.addView(buildBody(res.text))

    // 过程：助手办这件事的几步（有用到工具时才有）
    if (res.isAnswer && res.steps.isNotEmpty()) v.card.addView(stepsBlock(res), 1, LinearLayout.LayoutParams(LinearLayout.LayoutParams.WRAP_CONTENT, LinearLayout.LayoutParams.WRAP_CONTENT))

    fun open(extra: String, value: String) {
        startActivity(
            Intent(this, com.carpe.ideashell.ui.MainActivity::class.java)
                .addFlags(Intent.FLAG_ACTIVITY_NEW_TASK or Intent.FLAG_ACTIVITY_CLEAR_TOP)
                .putExtra(extra, value),
        )
        dismissWithSlide()
    }

    val sources = res.hits.filter { it.url != null }
    val records = res.hits.filter { it.url == null }
    fun section(title: String?) {
        inner.addView(View(this).apply { setBackgroundColor(RP.line) }, LinearLayout.LayoutParams(LinearLayout.LayoutParams.MATCH_PARENT, dp(1)).apply { topMargin = dp(10) })
        if (title != null) inner.addView(text(title, 11f, color = subColor()).apply { setPadding(0, dp(8), 0, 0) })
    }
    if (sources.isNotEmpty()) {
        section("出处")
        sources.take(4).forEach { hit ->
            inner.addView(hitRow("来源", hit.title, hit.sub) {
                runCatching { startActivity(Intent(Intent.ACTION_VIEW, Uri.parse(hit.url)).addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)) }
                dismissWithSlide()
            })
        }
    }
    if (records.isNotEmpty()) {
        section(if (res.isAnswer) "相关记录" else null)
        records.take(VoiceSearch.MAX_LINES).forEach { hit ->
            inner.addView(hitRow(if (hit.isNote) "笔记" else "待办", hit.title, hit.sub) {
                if (hit.isNote) open(com.carpe.ideashell.ui.MainActivity.EXTRA_OPEN_NOTE, hit.id)
                else open(com.carpe.ideashell.ui.MainActivity.EXTRA_OPEN_TASK, hit.id)
            })
        }
        if (res.keyword.isNotBlank() && records.size > VoiceSearch.MAX_LINES) {
            inner.addView(text("查看全部 ${records.size} 条 ›", 13f, bold = true, color = RP.accent).apply {
                setPadding(0, dp(8), dp(4), dp(4))
                pressable()
                setOnClickListener { open(com.carpe.ideashell.ui.MainActivity.EXTRA_OPEN_SEARCH, res.keyword) }
            })
        }
    }

    // 撕口虚线下面的印章：左边「按住追问」，右边几个圆形图标（撤销 / 朗读 / 存笔记 / 复制）
    val footer = v.footer
    footer.removeAllViews()
    fun addTo(view: View, w: Int, h: Int) = footer.addView(view, LinearLayout.LayoutParams(w, h).apply {
        if (footer.childCount > 0) marginStart = dp(5)
    })
    val circle = dp(34)
    if (res.isAnswer) {
        // 刚才这一问一答在「最近对话」里，助手接得上；误触（按得太短）时把自动消失的计时接着走
        val ask = holdAskButton(footer) {
            if (!v.pinned) handler.postDelayed({ dismissWithSlide() }, 15_000L)
        }
        addTo(ask, LinearLayout.LayoutParams.WRAP_CONTENT, LinearLayout.LayoutParams.WRAP_CONTENT)
        (ask.layoutParams as LinearLayout.LayoutParams).marginEnd = dp(3)
    }
    if (res.actions.isNotEmpty()) {
        addTo(
            roundStamp(R.drawable.rc_undo, "撤销") { b ->
                b.isEnabled = false
                b.alpha = 0.5f
                handler.removeCallbacksAndMessages(null)
                scope.launch {
                    val container = (application as IdeashellApp).container
                    val out = res.actions.reversed().map { com.carpe.ideashell.data.voice.ActionUndo.undo(container, it) }
                    showMessage(out.joinToString("\n"), error = false, durationMs = 4000L)
                }
            }.apply {
                // 撤销用强调色，提醒这是「刚办的事可以反悔」
                imageTintList = ColorStateList.valueOf(RP.accent)
                (background as? GradientDrawable)?.setStroke((resources.displayMetrics.density * 1.5f).toInt().coerceAtLeast(1), RP.accent)
            },
            circle, circle,
        )
    }
    if (res.isAnswer) {
        var speaking = false
        addTo(
            roundStamp(R.drawable.rc_speaker, "朗读") { b ->
                val speech = (application as IdeashellApp).container.speech
                if (speaking) {
                    speech.stop()
                } else {
                    speaking = true
                    b.setImageResource(R.drawable.rc_stop)
                    b.imageTintList = ColorStateList.valueOf(RP.accent)
                    speech.preview(res.text) {
                        speaking = false
                        b.setImageResource(R.drawable.rc_speaker)
                        b.imageTintList = ColorStateList.valueOf(RP.ink)
                    }
                }
            },
            circle, circle,
        )
    }
    addTo(
        roundStamp(R.drawable.rc_note, "存成笔记") { b ->
            b.isEnabled = false
            b.alpha = 0.6f
            scope.launch {
                val container = (application as IdeashellApp).container
                val ok = runCatching { container.captures.submitText(v.plain.ifBlank { res.text }, CaptureKind.NOTE, "voice") != null }.getOrDefault(false)
                b.alpha = 1f
                if (ok) markDone(b) else b.isEnabled = true
            }
        },
        circle, circle,
    )
    addTo(
        roundStamp(R.drawable.rc_copy, "复制") { b ->
            (getSystemService(Context.CLIPBOARD_SERVICE) as ClipboardManager).setPrimaryClip(ClipData.newPlainText("助手回答", v.plain.ifBlank { v.text }))
            markDone(b)
        },
        circle, circle,
    )
    v.perf.visibility = View.VISIBLE
    footer.visibility = View.VISIBLE

    recenter()
    // 回答越长留得越久；有可点的条目 / 能撤销的至少停留久一点；钉住的不自动消失
    val base = if (res.hits.isNotEmpty()) 60_000L else (12_000L + res.text.length * 120L).coerceIn(15_000L, 60_000L)
    val stay = if (res.actions.isNotEmpty()) maxOf(base, 12_000L) else base
    if (!wasPinned) handler.postDelayed({ dismissWithSlide() }, stay)
}
