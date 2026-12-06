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

/** 回答卡片内部的内容宽度（卡片 264dp 减去左 16 / 右 8 的内边距） */
internal const val ANSWER_INNER_DP = PRINT_PANEL_DP - 24

/**
 * 一行放不下就左右滑动的横条（「接着问」胶囊、底部按钮）。
 * 卡片自己有「向右滑收起」，所以按在横条上、且内容确实滑得动时，先不让外面抢；明显是上下滑时再还给外面（上滑撕掉）。
 */
internal class SwipeRow(context: Context) : android.widget.HorizontalScrollView(context) {
    private val slop = ViewConfiguration.get(context).scaledTouchSlop
    private var downX = 0f
    private var downY = 0f

    init {
        isHorizontalScrollBarEnabled = false
        overScrollMode = OVER_SCROLL_NEVER
        isHorizontalFadingEdgeEnabled = true
        setFadingEdgeLength((resources.displayMetrics.density * 22).toInt())
        clipToPadding = false
    }

    private fun scrollable(): Boolean = getChildAt(0)?.let { it.width > width - paddingLeft - paddingRight } == true

    override fun dispatchTouchEvent(e: MotionEvent): Boolean {
        when (e.actionMasked) {
            MotionEvent.ACTION_DOWN -> {
                downX = e.rawX; downY = e.rawY
                if (scrollable()) parent?.requestDisallowInterceptTouchEvent(true)
            }
            MotionEvent.ACTION_MOVE -> {
                val dy = abs(e.rawY - downY)
                if (dy > slop && dy > abs(e.rawX - downX) * 1.5f) parent?.requestDisallowInterceptTouchEvent(false)
            }
        }
        return super.dispatchTouchEvent(e)
    }
}

/** 内容太高时限制高度、可滚动 */
internal class MaxHeightScroll(context: Context, private val maxPx: Int) : ScrollView(context) {
    /** 开始滚动了（外面据此取消「长按」） */
    var onScrolled: (() -> Unit)? = null

    override fun onMeasure(widthMeasureSpec: Int, heightMeasureSpec: Int) {
        super.onMeasure(widthMeasureSpec, MeasureSpec.makeMeasureSpec(maxPx, MeasureSpec.AT_MOST))
    }

    override fun onScrollChanged(l: Int, t: Int, oldl: Int, oldt: Int) {
        super.onScrollChanged(l, t, oldl, oldt)
        if (t != oldt) onScrolled?.invoke()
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
    val maxText = dp(ANSWER_INNER_DP)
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
        layoutParams = LinearLayout.LayoutParams(dp(ANSWER_INNER_DP), LinearLayout.LayoutParams.WRAP_CONTENT)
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
    /** 底部的用法提示（↑ 上滑撕掉 · 长按反馈） */
    val hint: TextView,
) {
    /** 还在生成：关闭卡片要连带放弃这次回答 */
    var streaming = true
    var text = ""

    /** 整张回执的纯文字（复制 / 存笔记用）：第一问 + 每次追问，各打在一起 */
    val plainParts = ArrayList<String>()
    val plain: String get() = plainParts.joinToString("\n\n")

    /** 正在填充的容器：第一问是 [inner]，追问是它自己那一段 */
    var target: LinearLayout = inner

    /** 第一问的原话（「放大」进 AI 对话时带上） */
    var firstQuestion = ""

    /** 这张回执上的对话，问、答、问、答……交替存放，「放大」时整个带进 AI 对话窗口 */
    val turnLog = ArrayList<String>()

    /** 回执编号（第一问出结果时才定下来）、问了几轮 */
    var receiptNo = ""
    var turns = 0

    /** 最近一轮的结果（印章按钮按它来做；追问失败时据此复原） */
    var lastRes: VoiceSearch.Result? = null

    /** 能撤销的动作：最近一次带动作的那一轮 */
    var undoable: List<String> = emptyList()

    /** 正在打的追问（录音中 / 整理中 / 生成中）；没有 = null */
    var pending: PendingTurn? = null

    /** 「接着问」小条 */
    var chips: View? = null

    /** 还没有文字时占位的那一行（转圈 + 「正在思考…」） */
    var waitingText: TextView? = null
    var progressFresh = false

    /** 钉住：不自动消失 */
    var pinned = false
}

/** 正在打的一次追问：[q] 是问的话，[live] 是边说边听出来的字，[answer] 是回答填进去的地方 */
internal class PendingTurn(val box: LinearLayout, val q: TextView, val live: TextView, val answer: LinearLayout)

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

    RP.dark = pal.dark
    val bg = ReceiptBackground(RP.paper, RP.line, RP.accent, dp(4).toFloat(), dp(1).toFloat(), dp(7).toFloat(), dp(12).toFloat(), dp(5).toFloat())
    val card = ReceiptCard(this) { dismissWithSlide() }.apply {
        orientation = LinearLayout.VERTICAL
        background = bg
        setPadding(dp(16), dp(10), dp(8), dp(16))
        // 不要投影：纸直接贴在屏幕上，靠描边分开（投影在深色页面上会变成一团黑）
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
        maxWidth = dp(104)
        ellipsize = TextUtils.TruncateAt.END
        setPadding(dp(8), 0, 0, 0)
    }
    head.addView(status)
    head.addView(View(this), LinearLayout.LayoutParams(0, 1, 1f))
    val pin = iconButton(R.drawable.rc_pin, "钉住卡片，不自动消失", subColor())
    head.addView(pin, LinearLayout.LayoutParams(dp(32), dp(36)))
    // 放大：把这段对话带进闪念贝壳的 AI 对话窗口接着聊（卡片填好之后 [expandToAi] 才有内容可带）
    val expand = iconButton(R.drawable.rc_expand, "放大，进入 AI 对话窗口", subColor())
    head.addView(expand, LinearLayout.LayoutParams(dp(32), dp(36)))
    val close = iconButton(R.drawable.rc_close, "关闭", subColor())
    head.addView(close, LinearLayout.LayoutParams(dp(32), dp(36)))
    card.addView(head, LinearLayout.LayoutParams(LinearLayout.LayoutParams.MATCH_PARENT, LinearLayout.LayoutParams.WRAP_CONTENT))
    // 抬头下面的点线
    card.addView(
        DashedLine(this, ColorUtils.setAlphaComponent(RP.ink, 90), vertical = false, dash = 1.5f, gap = 3f),
        LinearLayout.LayoutParams(LinearLayout.LayoutParams.MATCH_PARENT, dp(8)).apply { marginEnd = dp(10) },
    )

    // 正文 + 条目放进可滚动区域（长回答最多占屏幕一半多一点）
    val inner = LinearLayout(this).apply { orientation = LinearLayout.VERTICAL; setPadding(0, dp(2), dp(10), 0) }
    val scroll = MaxHeightScroll(this, (resources.displayMetrics.heightPixels * 0.36f).toInt()).apply {
        isVerticalScrollBarEnabled = false
        overScrollMode = View.OVER_SCROLL_NEVER
        addView(inner)
        onScrolled = { (column as? TearColumn)?.abortLongPress() }
    }
    card.addView(scroll, LinearLayout.LayoutParams(LinearLayout.LayoutParams.WRAP_CONTENT, LinearLayout.LayoutParams.WRAP_CONTENT))

    // 撕口虚线 + 印章按钮：回答完成后才出现
    val perf = DashedLine(this, ColorUtils.setAlphaComponent(RP.ink, 110), vertical = false, insetPx = dp(12).toFloat()).apply { visibility = View.GONE }
    card.addView(
        perf,
        LinearLayout.LayoutParams(LinearLayout.LayoutParams.MATCH_PARENT, dp(16)).apply { topMargin = dp(6); marginStart = -dp(16); marginEnd = -dp(8) },
    )
    val footer = LinearLayout(this).apply {
        orientation = LinearLayout.HORIZONTAL; gravity = Gravity.CENTER_VERTICAL; visibility = View.GONE
        setPadding(0, dp(2), dp(8), dp(2))
    }
    // 按钮一排放不下就左右滑动（最右边的也能滑出来点到）
    val footerScroll = SwipeRow(this).apply { addView(footer, FrameLayout.LayoutParams(FrameLayout.LayoutParams.WRAP_CONTENT, FrameLayout.LayoutParams.WRAP_CONTENT)) }
    card.addView(footerScroll, LinearLayout.LayoutParams(dp(ANSWER_INNER_DP), LinearLayout.LayoutParams.WRAP_CONTENT))
    val hint = text("↑ 上滑撕掉 · 长按反馈判错", 10.5f, color = subColor()).apply {
        visibility = View.GONE
        alpha = 0.85f
        setPadding(dp(2), dp(2), 0, 0)
    }
    card.addView(hint, LinearLayout.LayoutParams(LinearLayout.LayoutParams.WRAP_CONTENT, LinearLayout.LayoutParams.WRAP_CONTENT))
    card.addOnLayoutChangeListener { _, _, _, _, _, _, _, _, _ ->
        bg.notchY = if (perf.visibility == View.VISIBLE) perf.top + perf.height / 2f else -1f
    }

    val views = AnswerCardViews(card, chipView, status, scroll, inner, bg, pin, perf, footer, hint)
    views.streaming = streaming
    pin.setOnClickListener {
        views.pinned = !views.pinned
        bg.pinned = views.pinned
        pin.setImageResource(if (views.pinned) R.drawable.rc_pin_on else R.drawable.rc_pin)
        pin.imageTintList = ColorStateList.valueOf(if (views.pinned) RP.accent else subColor())
        handler.removeCallbacksAndMessages(null)
        if (!views.pinned && !views.streaming) handler.postDelayed({ dismissWithSlide() }, 10_000L)
    }
    expand.setOnClickListener { expandToAi(views) }
    close.setOnClickListener {
        // 还在生成就连这次回答一起放弃（别再白白办事 / 耗额度）
        if (views.streaming) resultJob?.cancel()
        dismissWithSlide()
    }
    addSmall(card)
    recenter()
    answerCard = views
    thread = views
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
 * 同时回执末尾先打出一行「追问 · 正在听…」，边说边把听到的字显示在下面；松手就发送（回执上变成「整理中」，答案接着往下打）；
 * 按得太短（不到半秒）当作误触，取消并提示。药丸本身一直在，所以手指不会因为界面换了而丢事件。
 */
private fun VoiceCapsuleService.holdAskButton(v: AnswerCardViews, onShortPress: () -> Unit): LinearLayout {
    val footer = v.footer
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
        v.hint.visibility = View.GONE
        // 回执末尾先打出一行「追问 · 正在听…」，听到的字随后显示在这一行下面
        val pt = beginPendingTurn(v, null)
        v.perf.visibility = View.VISIBLE
        wave = wv
        timerText = null
        liveText = pt.live
        liveShown = ""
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
        liveText = null
        discardPendingTurn(v)
        recenter()
    }

    @android.annotation.SuppressLint("ClickableViewAccessibility")
    pill.setOnTouchListener { view, e ->
        when (e.actionMasked) {
            MotionEvent.ACTION_DOWN -> {
                view.parent?.requestDisallowInterceptTouchEvent(true) // 别被卡片的「向右滑动收起」/ 「上滑撕掉」抢走
                downAt = SystemClock.uptimeMillis()
                handler.removeCallbacksAndMessages(null)
                exitEditMode()
                drafts.clear()
                enter()
                begin(true, inCard = true)
            }
            MotionEvent.ACTION_UP, MotionEvent.ACTION_CANCEL -> if (recording) {
                if (e.actionMasked == MotionEvent.ACTION_UP && SystemClock.uptimeMillis() - downAt >= 500) {
                    onKeyReleased() // 和松开音量键一样：结束录音，进入整理；回执上的追问行变成「整理中」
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

/** 转圈 + 文字的占位行（还没有回答时）；接着追问时右边多一个「取消」 */
private fun VoiceCapsuleService.showSpinner(v: AnswerCardViews, label: String) {
    val row = LinearLayout(this).apply { orientation = LinearLayout.HORIZONTAL; gravity = Gravity.CENTER_VERTICAL; setPadding(0, dp(6), 0, dp(4)) }
    row.addView(
        ProgressBar(this).apply {
            isIndeterminate = true
            indeterminateTintList = ColorStateList.valueOf(CAPSULE_ACCENT)
        },
        LinearLayout.LayoutParams(dp(16), dp(16)).apply { marginEnd = dp(10) },
    )
    val waiting = text(label, 14f, color = subColor())
    row.addView(waiting)
    if (v.pending != null) {
        row.addView(
            text("取消", 12.5f, color = subColor()).apply {
                setPadding(dp(14), dp(6), dp(6), dp(6))
                pressable()
                setOnClickListener { cancelPendingTurn(v) }
            },
        )
    }
    v.target.removeAllViews()
    v.target.addView(row)
    v.waitingText = waiting
}

/** 回答要开始了：先滑出一张空卡片，里面转圈 +「正在思考…」，生成的文字随后一点点填进去；接着追问时在原来的回执上续打 */
internal fun VoiceCapsuleService.beginAnswerCard() {
    val t = activeThread()
    if (t != null && t.pending != null) {
        t.streaming = true
        answerCard = t
        shown = CapsuleShown.PROCESSING
        t.footer.visibility = View.GONE
        t.perf.visibility = View.GONE
        t.hint.visibility = View.GONE
        if (t.waitingText == null) showSpinner(t, "正在思考…")
        return
    }
    val v = attachCard(isAnswer = true, streaming = true)
    showSpinner(v, "正在思考…")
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
    v.target.removeAllViews()
    v.target.addView(buildBody(text))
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

// ───────────────────────── 接着追问：同一张回执往下续打 ─────────────────────────

/**
 * 在回执末尾打出一次追问：虚线 + 「追问 · 问的话」；[question] 为 null = 正在听（听到的字显示在下面）；
 * 不为 null = 问题已经有了（点「接着问」小条），直接进入「正在思考」。
 */
internal fun VoiceCapsuleService.beginPendingTurn(v: AnswerCardViews, question: String?): PendingTurn {
    discardPendingTurn(v)
    // 「接着问」小条先收起来，答案出来后再换一批
    v.chips?.let { (it.parent as? android.view.ViewGroup)?.removeView(it) }
    val box = LinearLayout(this).apply { orientation = LinearLayout.VERTICAL }
    box.addView(
        DashedLine(this, ColorUtils.setAlphaComponent(RP.ink, 90), vertical = false, dash = 1.5f, gap = 3f),
        LinearLayout.LayoutParams(dp(ANSWER_INNER_DP), dp(10)).apply { topMargin = dp(8) },
    )
    val qRow = LinearLayout(this).apply { orientation = LinearLayout.HORIZONTAL; gravity = Gravity.TOP; setPadding(0, dp(4), 0, 0) }
    qRow.addView(text("追问", 11f, bold = true, color = RP.accent).apply { setPadding(0, dp(2), dp(8), 0) })
    val q = text(question ?: "正在听…", 13.5f, color = subColor()).apply { maxWidth = dp(ANSWER_INNER_DP) - dp(40) }
    qRow.addView(q)
    box.addView(qRow)
    val live = text("", 14f).apply {
        visibility = View.GONE
        maxWidth = dp(ANSWER_INNER_DP)
        maxLines = 4
        ellipsize = TextUtils.TruncateAt.END
        setPadding(0, dp(4), 0, 0)
    }
    box.addView(live)
    val answer = LinearLayout(this).apply { orientation = LinearLayout.VERTICAL }
    box.addView(answer)
    v.inner.addView(box)
    val pt = PendingTurn(box, q, live, answer)
    v.pending = pt
    v.target = answer
    if (question != null) showSpinner(v, "正在思考…")
    v.scroll.post { v.scroll.fullScroll(View.FOCUS_DOWN) }
    recenter()
    return pt
}

/** 放弃这次追问（误触 / 取消 / 失败）：把打了一半的那段擦掉，「接着问」小条放回去 */
internal fun VoiceCapsuleService.discardPendingTurn(v: AnswerCardViews) {
    v.pending?.let { v.inner.removeView(it.box) }
    v.pending = null
    v.target = v.inner
    v.waitingText = null
    v.chips?.let { if (it.parent == null) v.inner.addView(it) }
}

/** 松手后录音在整理（识别 + 分类）：留在这张回执上，追问行变成「整理中」；返回 false = 不是在回执上追问 */
internal fun VoiceCapsuleService.enterThreadProcessing(): Boolean {
    val v = activeThread() ?: return false
    val pt = v.pending ?: return false
    shown = CapsuleShown.PROCESSING
    wave = null
    liveText = null
    pt.q.text = "听写整理中…"
    pt.live.visibility = View.GONE
    v.footer.visibility = View.GONE
    v.perf.visibility = View.GONE
    v.hint.visibility = View.GONE
    if (v.target.childCount == 0) showSpinner(v, "正在思考…")
    recenter()
    return true
}

/** 识别出了这次追问的原话：写在追问行上 */
internal fun VoiceCapsuleService.setPendingQuestion(raw: String) {
    val pt = activeThread()?.pending ?: return
    pt.q.text = raw
    pt.live.visibility = View.GONE
}

/** 点「取消」：放弃这次追问，回执恢复成追问之前的样子 */
private fun VoiceCapsuleService.cancelPendingTurn(v: AnswerCardViews) {
    voice?.cancel()
    resultJob?.cancel()
    stopTick()
    answerCard = null
    v.streaming = false
    discardPendingTurn(v)
    shown = CapsuleShown.MESSAGE
    restoreFooter(v)
    if (!v.pinned) handler.postDelayed({ dismissWithSlide() }, 15_000L)
    recenter()
}

private fun VoiceCapsuleService.restoreFooter(v: AnswerCardViews) {
    v.lastRes?.let { buildFooter(v, it) }
    v.perf.visibility = View.VISIBLE
    v.footer.visibility = View.VISIBLE
}

/** 追问没成功（没听清 / 太短 / 出错）：在回执上用红字说一声，几秒后擦掉，回执恢复原样；返回 false = 不在回执上 */
internal fun VoiceCapsuleService.failPendingTurn(message: String): Boolean {
    val v = activeThread() ?: return false
    val pt = v.pending ?: return false
    stopTick()
    wave = null
    liveText = null
    answerCard = null
    v.streaming = false
    v.waitingText = null
    pt.live.visibility = View.GONE
    pt.answer.removeAllViews()
    pt.q.text = message
    pt.q.setTextColor(pal.error)
    shown = CapsuleShown.MESSAGE
    restoreFooter(v)
    handler.removeCallbacksAndMessages(null)
    handler.postDelayed({
        if (v.pending === pt) discardPendingTurn(v)
        recenter()
    }, 2600L)
    if (!v.pinned) handler.postDelayed({ dismissWithSlide() }, 15_000L)
    recenter()
    return true
}

/** 点「接着问」小条：不用再说一遍，直接把这句话发出去 */
internal fun VoiceCapsuleService.submitFollowUp(text: String) {
    val v = activeThread() ?: return
    if (v.pending != null || v.streaming) return
    val controller = ensureController()
    if (controller.phase != com.carpe.ideashell.ui.components.VoicePhase.IDLE) return
    handler.removeCallbacksAndMessages(null)
    (application as IdeashellApp).container.speech.stop()
    stopping = false
    holdMode = false
    headless = false
    drafts.clear()
    cancelCountdown()
    shown = CapsuleShown.PROCESSING
    wave = null
    liveText = null
    beginPendingTurn(v, text)
    v.footer.visibility = View.GONE
    v.perf.visibility = View.GONE
    v.hint.visibility = View.GONE
    controller.forceAnswer = true
    controller.submitText(text)
}

/** 回答下面的「接着问」小条：助手猜你接着会说的话，点一下就发出去 */
private fun VoiceCapsuleService.addChips(v: AnswerCardViews, suggest: List<String>) {
    v.chips?.let { (it.parent as? android.view.ViewGroup)?.removeView(it) }
    v.chips = null
    if (suggest.isEmpty()) return
    val box = LinearLayout(this).apply { orientation = LinearLayout.VERTICAL; setPadding(0, dp(10), 0, 0) }
    box.addView(text("接着问", 11f, color = subColor()))
    val row = LinearLayout(this).apply { orientation = LinearLayout.HORIZONTAL; setPadding(0, 0, dp(10), 0) }
    suggest.forEach { s ->
        row.addView(
            TextView(this).apply {
                text = s
                setTextColor(RP.ink)
                setTextSize(TypedValue.COMPLEX_UNIT_SP, 13.5f)
                maxLines = 1
                maxWidth = dp(ANSWER_INNER_DP)
                ellipsize = TextUtils.TruncateAt.END
                setPadding(dp(11), dp(6), dp(11), dp(6))
                background = GradientDrawable().apply {
                    setColor(Color.TRANSPARENT)
                    setStroke(dp(1), ColorUtils.setAlphaComponent(RP.ink, 150))
                    cornerRadius = dp(15).toFloat()
                }
                contentDescription = "接着问：$s"
                pressable()
                setOnClickListener { submitFollowUp(s) }
            },
            LinearLayout.LayoutParams(LinearLayout.LayoutParams.WRAP_CONTENT, LinearLayout.LayoutParams.WRAP_CONTENT).apply {
                if (row.childCount > 0) marginStart = dp(6)
            },
        )
    }
    // 一行放不下就左右滑动，不换行也不裁掉
    val scroller = SwipeRow(this).apply { addView(row) }
    box.addView(scroller, LinearLayout.LayoutParams(dp(ANSWER_INNER_DP), LinearLayout.LayoutParams.WRAP_CONTENT).apply { topMargin = dp(6) })
    v.inner.addView(box)
    v.chips = box
}

/**
 * 「放大」：把这张回执上的整段对话（第一问 + 回答 + 追问）带进拾忆自己的 AI 对话窗口（独立的应用窗口，不去闪念贝壳），接着往下聊。
 */
internal fun VoiceCapsuleService.expandToAi(v: AnswerCardViews) {
    if (v.turnLog.none { it.isNotBlank() }) {
        showMessage("回答还没出来，等一下再放大", error = false)
        return
    }
    val intent = com.carpe.ideashell.ui.assistant.AssistantChatActivity.intent(this, v.turnLog.toList())
    val ok = runCatching { startActivity(intent) }.isSuccess
    if (ok) dismissWithSlide() else showMessage("没能打开 AI 对话窗口", error = true)
}

private fun plainOf(res: VoiceSearch.Result): String =
    (res.text + res.hits.filter { it.url != null }.joinToString("") { "\n" + it.title + " " + it.url }).trim()

/** 撕口虚线下面的印章：左边「按住追问」，右边几个圆形图标（撤销 / 朗读 / 存笔记 / 复制） */
private fun VoiceCapsuleService.buildFooter(v: AnswerCardViews, res: VoiceSearch.Result) {
    val footer = v.footer
    footer.removeAllViews()
    fun addTo(view: View, w: Int, h: Int) = footer.addView(view, LinearLayout.LayoutParams(w, h).apply {
        if (footer.childCount > 0) marginStart = dp(5)
    })
    val circle = dp(34)
    if (res.isAnswer || v.turns > 1) {
        // 刚才这一问一答在「最近对话」里，助手接得上；误触（按得太短）时把自动消失的计时接着走
        val ask = holdAskButton(v) {
            if (!v.pinned) handler.postDelayed({ dismissWithSlide() }, 15_000L)
        }
        addTo(ask, LinearLayout.LayoutParams.WRAP_CONTENT, LinearLayout.LayoutParams.WRAP_CONTENT)
        (ask.layoutParams as LinearLayout.LayoutParams).marginEnd = dp(3)
    }
    if (v.undoable.isNotEmpty()) {
        addTo(
            roundStamp(R.drawable.rc_undo, "撤销") { b ->
                val acts = v.undoable
                v.undoable = emptyList()
                b.isEnabled = false
                b.alpha = 0.5f
                handler.removeCallbacksAndMessages(null)
                scope.launch {
                    val container = (application as IdeashellApp).container
                    val out = acts.reversed().map { com.carpe.ideashell.data.voice.ActionUndo.undo(container, it) }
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
}

/** 回答 / 搜索结果的最终卡片：流式的那张卡片原地补全；接着追问就在回执末尾续打；都没有就新建一张 */
internal fun VoiceCapsuleService.showAnswerCard(res: VoiceSearch.Result) {
    val turn = activeThread()?.takeIf { it.pending != null }
    val v = turn ?: answerCard?.takeIf { it.card.parent != null } ?: attachCard(res.isAnswer, streaming = false)
    val pt = if (turn != null && v === turn) v.pending else null
    val wasPinned = v.pinned
    v.streaming = false
    answerCard = null
    shown = CapsuleShown.MESSAGE
    handler.removeCallbacksAndMessages(null)
    v.waitingText = null
    v.progressFresh = false
    v.text = res.text
    v.lastRes = res
    if (res.actions.isNotEmpty()) v.undoable = res.actions
    v.turns++
    val container: LinearLayout
    if (pt != null) {
        container = pt.answer
        pt.live.visibility = View.GONE
        v.plainParts += "追问：" + pt.q.text + "\n" + plainOf(res)
        if (!res.text.startsWith("没能回答")) {
            v.turnLog += pt.q.text.toString()
            v.turnLog += res.text
        }
        v.status.text = "No." + v.receiptNo + " · 第" + v.turns + "问"
        v.status.typeface = Typeface.MONOSPACE
        v.status.visibility = View.VISIBLE
    } else {
        container = v.inner
        v.firstQuestion = lastRaw.orEmpty().ifBlank { res.heard }
        v.plainParts.clear()
        v.plainParts += plainOf(res)
        v.turnLog.clear()
        v.turnLog += v.firstQuestion
        v.turnLog += res.text
        v.chip.text = if (res.isAnswer) "助手" else "搜索结果"
        // 回执时间（等宽小字）
        v.receiptNo = if (res.isAnswer) nextReceiptNo() else ""
        v.status.text = (if (res.isAnswer) "No." + v.receiptNo else "搜索") + " · " + nowText()
        v.status.typeface = Typeface.MONOSPACE
        v.status.visibility = View.VISIBLE
    }
    container.removeAllViews()
    container.addView(buildBody(res.text))

    // 过程：助手办这件事的几步（有用到工具时才有）
    if (res.isAnswer && res.steps.isNotEmpty()) {
        val lp = LinearLayout.LayoutParams(LinearLayout.LayoutParams.WRAP_CONTENT, LinearLayout.LayoutParams.WRAP_CONTENT)
        if (pt != null) pt.box.addView(stepsBlock(res), pt.box.indexOfChild(pt.answer), lp) else v.card.addView(stepsBlock(res), 1, lp)
    }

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
        container.addView(View(this).apply { setBackgroundColor(RP.line) }, LinearLayout.LayoutParams(LinearLayout.LayoutParams.MATCH_PARENT, dp(1)).apply { topMargin = dp(10) })
        if (title != null) container.addView(text(title, 11f, color = subColor()).apply { setPadding(0, dp(8), 0, 0) })
    }
    if (sources.isNotEmpty()) {
        section("出处")
        sources.take(4).forEach { hit ->
            container.addView(hitRow("来源", hit.title, hit.sub) {
                runCatching { startActivity(Intent(Intent.ACTION_VIEW, Uri.parse(hit.url)).addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)) }
                dismissWithSlide()
            })
        }
    }
    if (records.isNotEmpty()) {
        section(if (res.isAnswer) "相关记录" else null)
        records.take(VoiceSearch.MAX_LINES).forEach { hit ->
            container.addView(hitRow(if (hit.isNote) "笔记" else "待办", hit.title, hit.sub) {
                if (hit.isNote) open(com.carpe.ideashell.ui.MainActivity.EXTRA_OPEN_NOTE, hit.id)
                else open(com.carpe.ideashell.ui.MainActivity.EXTRA_OPEN_TASK, hit.id)
            })
        }
        if (res.keyword.isNotBlank() && records.size > VoiceSearch.MAX_LINES) {
            container.addView(text("查看全部 ${records.size} 条 ›", 13f, bold = true, color = RP.accent).apply {
                setPadding(0, dp(8), dp(4), dp(4))
                pressable()
                setOnClickListener { open(com.carpe.ideashell.ui.MainActivity.EXTRA_OPEN_SEARCH, res.keyword) }
            })
        }
    }

    // 这一轮打完了
    v.pending = null
    v.target = v.inner
    if (res.isAnswer) addChips(v, res.suggest) else v.chips?.let { if (it.parent == null) v.inner.addView(it) }
    buildFooter(v, res)
    v.perf.visibility = View.VISIBLE
    v.footer.visibility = View.VISIBLE
    v.hint.visibility = if (v.turns == 1 && shouldShowTearHint()) View.VISIBLE else View.GONE

    recenter()
    v.scroll.post { v.scroll.fullScroll(View.FOCUS_DOWN) }
    // 回答越长留得越久；有可点的条目 / 能撤销的至少停留久一点；钉住的不自动消失
    val base = if (res.hits.isNotEmpty() || res.suggest.isNotEmpty()) 60_000L else (12_000L + res.text.length * 120L).coerceIn(15_000L, 60_000L)
    val stay = if (res.actions.isNotEmpty()) maxOf(base, 12_000L) else base
    if (!wasPinned) handler.postDelayed({ dismissWithSlide() }, stay)
}
