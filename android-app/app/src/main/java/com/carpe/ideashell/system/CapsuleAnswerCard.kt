package com.carpe.ideashell.system

import android.content.ClipData
import android.content.ClipboardManager
import android.content.Context
import android.content.Intent
import android.content.res.ColorStateList
import android.graphics.Typeface
import android.graphics.drawable.GradientDrawable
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
import com.carpe.ideashell.data.voice.VoiceSearch
import kotlinx.coroutines.launch

/**
 * 助手回答 / 搜索结果的卡片（贴右边缘的侧边卡）：
 * 顶部一行「助手」小标签 + 复制 / 关闭；正文第一行是结论（大一号加粗），后面的条目带圆点或序号，
 * 控制家里设备的结果是「✓ 名称 + 结果」逐行；出处 / 笔记 / 待办是下面一排带标签的可点行。内容多了可以滚动。
 */
private val BULLET = Regex("""^\s*(?:[·•\-*]\s+|(\d{1,2})[.、)）]\s*)(.+)$""")
private val DEVICE_LINE = Regex("""^(.{1,28}?)：(已.+)$""")

/** 内容太高时限制高度、可滚动 */
internal class MaxHeightScroll(context: Context, private val maxPx: Int) : ScrollView(context) {
    override fun onMeasure(widthMeasureSpec: Int, heightMeasureSpec: Int) {
        super.onMeasure(widthMeasureSpec, MeasureSpec.makeMeasureSpec(maxPx, MeasureSpec.AT_MOST))
    }
}

private fun VoiceCapsuleService.subColor(): Int = ColorUtils.setAlphaComponent(pal.text, 150)

private fun VoiceCapsuleService.text(value: CharSequence, sp: Float, bold: Boolean = false, color: Int = pal.text): TextView =
    TextView(this).apply {
        text = value
        setTextColor(color)
        setTextSize(TypedValue.COMPLEX_UNIT_SP, sp)
        setLineSpacing(dp(3).toFloat(), 1f)
        if (bold) typeface = Typeface.DEFAULT_BOLD
    }

private fun VoiceCapsuleService.chip(value: String, color: Int = pal.accentSoft): TextView = TextView(this).apply {
    text = value
    setTextColor(color)
    setTextSize(TypedValue.COMPLEX_UNIT_SP, 11f)
    typeface = Typeface.DEFAULT_BOLD
    setPadding(dp(8), dp(2), dp(8), dp(2))
    background = GradientDrawable().apply {
        setColor(pal.chipBg)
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
            row.addView(text("✓", 14f, bold = true, color = pal.green).apply { setPadding(0, 0, dp(8), 0) })
            val col = LinearLayout(this).apply { orientation = LinearLayout.VERTICAL }
            col.addView(text(m.groupValues[1], 15f, bold = true).apply { maxWidth = maxText - dp(24) })
            col.addView(text(m.groupValues[2], 13f, color = subColor()).apply { maxWidth = maxText - dp(24) })
            row.addView(col)
            add(row, 8)
        }
        return body
    }

    var rest = lines
    val first = lines.first()
    val isHead = BULLET.matches(first).not() && (lines.size > 1 || first.length <= 60)
    if (isHead) {
        add(text(first, if (lines.size > 1) 16f else 15.5f, bold = lines.size > 1).apply { maxWidth = maxText })
        rest = lines.drop(1)
    }
    for (l in rest) {
        val m = BULLET.find(l)
        if (m != null) {
            val row = LinearLayout(this).apply { orientation = LinearLayout.HORIZONTAL; gravity = Gravity.TOP }
            val number = m.groupValues[1]
            if (number.isNotEmpty()) {
                row.addView(text(number, 13f, bold = true, color = pal.accentSoft).apply {
                    gravity = Gravity.CENTER_HORIZONTAL
                    minWidth = dp(16)
                    setPadding(0, 0, dp(6), 0)
                })
            } else {
                // 圆点和第一行文字的中线对齐
                row.addView(dot(pal.accentSoft), LinearLayout.LayoutParams(dp(5), dp(5)).apply { topMargin = dp(9); marginEnd = dp(10); marginStart = dp(2) })
            }
            row.addView(text(m.groupValues[2], 14f).apply { maxWidth = maxText - dp(22) })
            add(row, 5)
        } else {
            add(text(l, 14f, color = ColorUtils.setAlphaComponent(pal.text, 225)).apply { maxWidth = maxText }, if (isHead && rest.first() === l) 8 else 5)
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

/** 回答卡片上会随生成过程更新的控件（卡片一出现就在，边生成边填，最后原地补上出处 / 记录 / 撤销） */
internal class AnswerCardViews(
    val card: LinearLayout,
    val chip: TextView,
    val status: TextView,
    val scroll: ScrollView,
    val inner: LinearLayout,
    val copy: TextView,
) {
    /** 还在生成：关闭卡片要连带放弃这次回答 */
    var streaming = true
    var text = ""
    var plain = ""

    /** 还没有文字时占位的那一行（转圈 + 「正在思考…」） */
    var waitingText: TextView? = null
    var progressFresh = false
}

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

    val card = LinearLayout(this).apply {
        orientation = LinearLayout.VERTICAL
        background = capsuleBackground(24)
        setPadding(dp(16), dp(10), dp(8), dp(10))
        elevation = dp(10).toFloat()
        minimumWidth = dp(232)
    }

    // 顶部：标签 + 进度 + 复制 / 关闭
    val head = LinearLayout(this).apply { orientation = LinearLayout.HORIZONTAL; gravity = Gravity.CENTER_VERTICAL }
    val chipView = chip(if (isAnswer) "助手" else "搜索结果")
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
    val copy = text("复制", 12f, color = subColor()).apply {
        gravity = Gravity.CENTER
        setPadding(dp(10), dp(6), dp(8), dp(6))
        pressable()
    }
    head.addView(copy)
    val close = text("✕", 15f, color = subColor()).apply {
        gravity = Gravity.CENTER
        setPadding(dp(8), dp(6), dp(10), dp(6))
        contentDescription = "关闭"
        pressable()
    }
    head.addView(close)
    card.addView(head, LinearLayout.LayoutParams(LinearLayout.LayoutParams.MATCH_PARENT, LinearLayout.LayoutParams.WRAP_CONTENT))

    // 正文 + 条目放进可滚动区域（长回答最多占屏幕一半多一点）
    val inner = LinearLayout(this).apply { orientation = LinearLayout.VERTICAL; setPadding(0, dp(2), dp(10), 0) }
    val scroll = MaxHeightScroll(this, (resources.displayMetrics.heightPixels * 0.55f).toInt()).apply {
        isVerticalScrollBarEnabled = false
        overScrollMode = View.OVER_SCROLL_NEVER
        addView(inner)
    }
    card.addView(scroll, LinearLayout.LayoutParams(LinearLayout.LayoutParams.WRAP_CONTENT, LinearLayout.LayoutParams.WRAP_CONTENT))

    val views = AnswerCardViews(card, chipView, status, scroll, inner, copy)
    views.streaming = streaming
    copy.setOnClickListener {
        (getSystemService(Context.CLIPBOARD_SERVICE) as ClipboardManager).setPrimaryClip(ClipData.newPlainText("助手回答", views.plain.ifBlank { views.text }))
        copy.text = "已复制"
        copy.setTextColor(pal.green)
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
        v.status.visibility = View.VISIBLE
        v.progressFresh = true
    }
    recenter()
}

/** 回答 / 搜索结果的最终卡片：流式的那张卡片原地补全；没有就新建一张 */
internal fun VoiceCapsuleService.showAnswerCard(res: VoiceSearch.Result) {
    val v = answerCard?.takeIf { it.card.parent != null } ?: attachCard(res.isAnswer, streaming = false)
    v.streaming = false
    answerCard = null
    shown = CapsuleShown.MESSAGE
    handler.removeCallbacksAndMessages(null)
    v.status.visibility = View.GONE
    v.waitingText = null
    v.text = res.text
    v.plain = (res.text + res.hits.filter { it.url != null }.joinToString("") { "\n" + it.title + " " + it.url }).trim()
    v.chip.text = if (res.isAnswer) "助手" else "搜索结果"
    val inner = v.inner
    inner.removeAllViews()
    inner.addView(buildBody(res.text))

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
        inner.addView(View(this).apply { setBackgroundColor(pal.stroke) }, LinearLayout.LayoutParams(LinearLayout.LayoutParams.MATCH_PARENT, dp(1)).apply { topMargin = dp(10) })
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
            inner.addView(text("查看全部 ${records.size} 条 ›", 13f, bold = true, color = pal.accentSoft).apply {
                setPadding(0, dp(8), dp(4), dp(4))
                pressable()
                setOnClickListener { open(com.carpe.ideashell.ui.MainActivity.EXTRA_OPEN_SEARCH, res.keyword) }
            })
        }
    }
    // 这次办成了能撤销的事：底部一个「撤销」，点一下按相反顺序全部还原
    if (res.actions.isNotEmpty()) {
        section(null)
        val row = LinearLayout(this).apply { orientation = LinearLayout.HORIZONTAL; gravity = Gravity.CENTER_VERTICAL }
        val undo = text("撤销", 14f, bold = true, color = pal.accentSoft).apply {
            setPadding(0, dp(8), dp(12), dp(4))
            pressable()
        }
        row.addView(undo)
        row.addView(text(if (res.actions.size > 1) "这次办的 ${res.actions.size} 件事" else "还原刚才这一步", 12f, color = subColor()).apply { setPadding(0, dp(4), 0, 0) })
        undo.setOnClickListener {
            undo.isEnabled = false
            undo.text = "撤销中…"
            handler.removeCallbacksAndMessages(null)
            scope.launch {
                val container = (application as com.carpe.ideashell.IdeashellApp).container
                val out = res.actions.reversed().map { com.carpe.ideashell.data.voice.ActionUndo.undo(container, it) }
                showMessage(out.joinToString("\n"), error = false, durationMs = 4000L)
            }
        }
        inner.addView(row)
    }
    recenter()
    // 回答越长留得越久；有可点的条目 / 能撤销的至少停留久一点
    val base = if (res.hits.isNotEmpty()) 60_000L else (12_000L + res.text.length * 120L).coerceIn(15_000L, 60_000L)
    val stay = if (res.actions.isNotEmpty()) maxOf(base, 12_000L) else base
    handler.postDelayed({ dismissWithSlide() }, stay)
}
