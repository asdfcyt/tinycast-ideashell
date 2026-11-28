package com.carpe.ideashell.system

import android.content.Context
import android.graphics.Color
import android.graphics.Typeface
import android.graphics.drawable.GradientDrawable
import android.text.InputType
import android.text.TextUtils
import android.util.TypedValue
import android.view.Gravity
import android.view.MotionEvent
import android.view.View
import android.view.inputmethod.EditorInfo
import android.view.inputmethod.InputMethodManager
import android.widget.EditText
import android.widget.LinearLayout
import android.widget.TextView
import com.carpe.ideashell.IdeashellApp
import com.carpe.ideashell.data.voice.IntentKinds
import com.carpe.ideashell.data.voice.VoiceSession

/**
 * 「判错了」反馈：助手把你说的话理解错了（该答的当成了待办、一句话被拆成两件事……）时，
 * 在回执 / 小纸条上长按（或确认卡片右上角点「判错了」），挑出这句话**应该**是什么、写一句自己真正想要的，
 * 直接加进意图回归集——不用再去语音历史里翻。改完提示词跑一遍回归，就知道有没有修好。
 */
internal fun VoiceCapsuleService.renderReport() {
    val raw = lastRaw?.takeIf { it.isNotBlank() } ?: return
    val container = (application as IdeashellApp).container
    handler.removeCallbacksAndMessages(null)
    cancelCountdown()
    dotAnimator?.cancel()
    stopTick()
    exitEditMode()
    shown = CapsuleShown.CONFIRM
    answerCard = null
    thread = null
    wave = null
    timerText = null
    liveText = null
    val col = ensureColumn()
    col.removeAllViews()
    surface = null

    val initial = lastKinds.orEmpty().split(',').filter { it.isNotBlank() }
    var picked = initial.toSet()
    val already = container.intentCases.contains(raw)
    val width = minOf(dp(CARD_DP), resources.displayMetrics.widthPixels - dp(20))
    val card = LinearLayout(this).apply {
        orientation = LinearLayout.VERTICAL
        setPadding(dp(18), dp(14), dp(14), dp(18))
        minimumWidth = width
    }
    val head = LinearLayout(this).apply { orientation = LinearLayout.HORIZONTAL; gravity = Gravity.CENTER_VERTICAL }
    head.addView(inkTag("判错了"))
    head.addView(
        label(if (already) "这句话已在回归集里，保存会更新" else "加进意图回归集，改完提示词一键复测", 11.5f).apply {
            setTextColor(pal.textSub)
            maxLines = 1
            ellipsize = TextUtils.TruncateAt.END
            setPadding(dp(8), 0, 0, 0)
        },
        LinearLayout.LayoutParams(0, LinearLayout.LayoutParams.WRAP_CONTENT, 1f),
    )
    card.addView(head)
    card.addView(
        DashedLine(this, (pal.text and 0x00FFFFFF) or 0x5A000000, vertical = false, dash = 1.5f, gap = 3f),
        LinearLayout.LayoutParams(LinearLayout.LayoutParams.MATCH_PARENT, dp(8)).apply { topMargin = dp(2) },
    )

    val body = LinearLayout(this).apply { orientation = LinearLayout.VERTICAL }
    fun cap(value: String) = label(value, 11f).apply { setTextColor(pal.textSub); setPadding(0, dp(8), 0, dp(2)) }
    body.addView(cap("我说的"))
    body.addView(label(raw, 15f).apply { maxLines = 4; ellipsize = TextUtils.TruncateAt.END })
    body.addView(cap("助手当时理解成"))
    body.addView(
        label(if (initial.isEmpty()) "（没有整理，按原话处理）" else IntentKinds.labels(lastKinds.orEmpty()), 14f, bold = true).apply { setTextColor(pal.error) },
    )
    body.addView(cap("应该是（可多选）"))

    val save = label(if (already) "更新" else "加入回归集", 15f, bold = true)
    fun refreshSave() {
        save.alpha = if (picked.isEmpty()) 0.4f else 1f
    }
    val flow = FlowLayout(this, dp(6), dp(6))
    IntentKinds.ALL.forEach { (token, name) ->
        val chip = TextView(this).apply {
            text = name
            setTextSize(TypedValue.COMPLEX_UNIT_SP, 13f)
            maxLines = 1
            setPadding(dp(10), dp(5), dp(10), dp(5))
            pressable()
        }
        fun paint() {
            val on = token in picked
            chip.setTextColor(if (on) pal.paper else pal.text)
            chip.typeface = if (on) Typeface.DEFAULT_BOLD else Typeface.DEFAULT
            chip.background = GradientDrawable().apply {
                cornerRadius = dp(14).toFloat()
                if (on) setColor(pal.text) else {
                    setColor(Color.TRANSPARENT)
                    setStroke(dp(1), (pal.text and 0x00FFFFFF) or 0x80000000.toInt())
                }
            }
        }
        paint()
        chip.setOnClickListener {
            picked = if (token in picked) picked - token else picked + token
            paint()
            refreshSave()
        }
        flow.addView(chip)
    }
    body.addView(flow, LinearLayout.LayoutParams(LinearLayout.LayoutParams.MATCH_PARENT, LinearLayout.LayoutParams.WRAP_CONTENT))

    body.addView(cap("我真正想要的（可不写）"))
    val note = EditText(this).apply {
        setTextColor(pal.text)
        setHintTextColor((pal.text and 0x00FFFFFF) or 0x66000000)
        hint = "比如：把没取的快递连取件码一起记成一条待办"
        setTextSize(TypedValue.COMPLEX_UNIT_SP, 14f)
        background = GradientDrawable().apply {
            cornerRadius = dp(8).toFloat()
            setColor(Color.TRANSPARENT)
            setStroke(dp(1), (pal.text and 0x00FFFFFF) or 0x55000000)
        }
        setPadding(dp(10), dp(7), dp(10), dp(7))
        inputType = InputType.TYPE_CLASS_TEXT or InputType.TYPE_TEXT_FLAG_MULTI_LINE
        imeOptions = EditorInfo.IME_ACTION_DONE
        setHorizontallyScrolling(false)
        maxLines = 3
        setOnTouchListener { v, event ->
            if (event.actionMasked == MotionEvent.ACTION_DOWN) {
                imeTarget = v
                enterEditMode()
                v.post {
                    v.requestFocus()
                    (getSystemService(Context.INPUT_METHOD_SERVICE) as InputMethodManager).showSoftInput(v, InputMethodManager.SHOW_IMPLICIT)
                }
            }
            false
        }
        setOnEditorActionListener { _, actionId, _ ->
            if (actionId == EditorInfo.IME_ACTION_DONE) {
                exitEditMode()
                true
            } else {
                false
            }
        }
    }
    body.addView(note, LinearLayout.LayoutParams(LinearLayout.LayoutParams.MATCH_PARENT, LinearLayout.LayoutParams.WRAP_CONTENT))

    val scroll = MaxHeightScroll(this, (resources.displayMetrics.heightPixels * 0.6f).toInt()).apply {
        isVerticalScrollBarEnabled = false
        overScrollMode = View.OVER_SCROLL_NEVER
        addView(body)
    }
    card.addView(scroll, LinearLayout.LayoutParams(LinearLayout.LayoutParams.MATCH_PARENT, LinearLayout.LayoutParams.WRAP_CONTENT))

    val buttons = LinearLayout(this).apply { orientation = LinearLayout.HORIZONTAL; gravity = Gravity.CENTER_VERTICAL or Gravity.END }
    buttons.addView(textButton("取消") { exitEditMode(); dismissWithSlide() })
    save.apply {
        setTextColor(CAPSULE_ON_ACCENT)
        gravity = Gravity.CENTER
        background = GradientDrawable().apply {
            setColor(CAPSULE_ACCENT)
            cornerRadius = dp(20).toFloat()
        }
        setPadding(dp(20), dp(9), dp(20), dp(9))
        pressable()
        setOnClickListener {
            if (picked.isEmpty()) return@setOnClickListener
            val expect = if (picked == initial.toSet()) initial.sorted().joinToString(",") else picked.sorted().joinToString(",")
            // 在卡片上接着追问的话要带上前一句，回归时才测得到「这些」「它」这类指代
            val prev = if (lastFollowUp) VoiceSession.recent().lastOrNull { it.raw != raw } else null
            container.intentCases.add(raw, expect, note.text?.toString(), prev?.raw, prev?.result)
            exitEditMode()
            showMessage("已加入意图回归集", error = false, durationMs = 2200L)
        }
    }
    buttons.addView(save, LinearLayout.LayoutParams(LinearLayout.LayoutParams.WRAP_CONTENT, LinearLayout.LayoutParams.WRAP_CONTENT).apply { marginStart = dp(6) })
    card.addView(buttons, LinearLayout.LayoutParams(LinearLayout.LayoutParams.MATCH_PARENT, LinearLayout.LayoutParams.WRAP_CONTENT).apply { topMargin = dp(8) })
    refreshSave()
    swap(card)
}
