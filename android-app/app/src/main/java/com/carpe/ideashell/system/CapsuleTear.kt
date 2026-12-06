package com.carpe.ideashell.system

import android.animation.Animator
import android.animation.AnimatorListenerAdapter
import android.animation.ValueAnimator
import android.content.Context
import android.view.MotionEvent
import android.view.View
import android.view.ViewGroup
import android.view.ViewConfiguration
import android.view.animation.AccelerateInterpolator
import android.view.animation.DecelerateInterpolator
import android.widget.LinearLayout
import kotlin.math.abs

/**
 * 助手面板那一列：在「结果」状态下（回答卡片 / 保存结果 / 提示）
 * - 向上滑 = 像撕小票一样撕掉（超过一小段或快速一甩就撕掉，不够就弹回）；
 * - 长按 = 「判错了」，把这句话加进意图回归集。
 * 里面有滚动区的卡片（回答太长要滚动）从滚动区开始的上滑留给滚动，不会误撕。
 */
internal class TearColumn(private val svc: VoiceCapsuleService) : LinearLayout(svc) {
    private val slop = ViewConfiguration.get(svc).scaledTouchSlop
    private var downX = 0f
    private var downY = 0f
    private var lastY = 0f
    private var lastT = 0L
    private var velocity = 0f
    private var eligible = false
    private var dragging = false
    private var longFired = false
    private val longPress = Runnable {
        if (!dragging && svc.canReportNow()) {
            longFired = true
            performHapticFeedback(android.view.HapticFeedbackConstants.LONG_PRESS)
            svc.renderReport()
        }
    }

    /** 外面的滚动区开始滚了：不再算长按 */
    fun abortLongPress() {
        removeCallbacks(longPress)
    }

    /**
     * 每一个触摸事件都先经过这里（不管里面的按钮有没有把事件「占住」）：手指抬起 / 取消 / 挪动超过一小段就取消长按。
     * 以前只在 [onInterceptTouchEvent] 里取消，而点底部的印章（朗读 / 存笔记 / 复制）时，横向滑动条会禁止外层拦截，
     * 抬起事件到不了这里，长按的计时没被取消，半秒多之后就莫名其妙弹出「判错了」反馈。
     */
    override fun dispatchTouchEvent(e: MotionEvent): Boolean {
        when (e.actionMasked) {
            MotionEvent.ACTION_MOVE -> if (abs(e.rawX - downX) > slop || abs(e.rawY - downY) > slop) removeCallbacks(longPress)
            MotionEvent.ACTION_UP, MotionEvent.ACTION_CANCEL -> removeCallbacks(longPress)
        }
        return super.dispatchTouchEvent(e)
    }

    /** 里面的控件（按住追问的药丸、横向滑动条）要独占这次触摸：那就不是在长按卡片，取消长按 */
    override fun requestDisallowInterceptTouchEvent(disallowIntercept: Boolean) {
        if (disallowIntercept) removeCallbacks(longPress)
        super.requestDisallowInterceptTouchEvent(disallowIntercept)
    }

    /** 手指落在一个有点击处理的控件（按钮、可点的条目）上：这是在点它，不是在长按卡片 */
    private fun onClickableChild(rawX: Float, rawY: Float): Boolean {
        var v: View = this
        val loc = IntArray(2)
        while (v is ViewGroup) {
            var hit: View? = null
            for (i in v.childCount - 1 downTo 0) {
                val c = v.getChildAt(i)
                if (c.visibility != View.VISIBLE) continue
                c.getLocationOnScreen(loc)
                if (rawX >= loc[0] && rawX < loc[0] + c.width && rawY >= loc[1] && rawY < loc[1] + c.height) {
                    hit = c
                    break
                }
            }
            v = hit ?: return false
            if (v.hasOnClickListeners()) return true
        }
        return false
    }

    override fun onInterceptTouchEvent(e: MotionEvent): Boolean {
        when (e.actionMasked) {
            MotionEvent.ACTION_DOWN -> {
                downX = e.rawX; downY = e.rawY; lastY = e.rawY; lastT = e.eventTime
                velocity = 0f; dragging = false; longFired = false
                eligible = svc.canTearFrom(e.rawX, e.rawY)
                removeCallbacks(longPress)
                if (svc.canReportNow() && !onClickableChild(e.rawX, e.rawY)) postDelayed(longPress, ViewConfiguration.getLongPressTimeout().toLong() + 250)
            }
            MotionEvent.ACTION_MOVE -> {
                val dx = e.rawX - downX
                val dy = e.rawY - downY
                if (abs(dx) > slop || abs(dy) > slop) removeCallbacks(longPress)
                if (!dragging && eligible && dy < -slop * 1.5f && -dy > abs(dx) * 1.3f) {
                    dragging = true
                    removeCallbacks(longPress)
                    parent?.requestDisallowInterceptTouchEvent(true)
                }
            }
            MotionEvent.ACTION_UP, MotionEvent.ACTION_CANCEL -> removeCallbacks(longPress)
        }
        // 长按已经触发：后面的事件不再送给里面的按钮
        return dragging || longFired
    }

    override fun onTouchEvent(e: MotionEvent): Boolean {
        if (longFired) return true
        if (!dragging) return super.onTouchEvent(e)
        when (e.actionMasked) {
            MotionEvent.ACTION_MOVE -> {
                val dt = (e.eventTime - lastT).coerceAtLeast(1L)
                velocity = (e.rawY - lastY) / dt
                lastY = e.rawY; lastT = e.eventTime
                svc.tearTo((e.rawY - downY).coerceAtMost(0f))
            }
            MotionEvent.ACTION_UP, MotionEvent.ACTION_CANCEL -> {
                dragging = false
                svc.tearFinish((e.rawY - downY).coerceAtMost(0f), velocity)
            }
        }
        return true
    }
}

/** 这些状态下才能撕 / 长按反馈：结果已经出来了（录音 / 整理 / 确认中不能误撕） */
private fun VoiceCapsuleService.resultShown(): Boolean = shown == CapsuleShown.MESSAGE && !stopping && !editing

internal fun VoiceCapsuleService.canReportNow(): Boolean =
    !stopping && !editing && !lastRaw.isNullOrBlank() && (shown == CapsuleShown.MESSAGE || shown == CapsuleShown.PENDING)

/** 手指落点能不能开始「撕」：落在可滚动的回答区上时留给滚动 */
internal fun VoiceCapsuleService.canTearFrom(rawX: Float, rawY: Float): Boolean {
    if (!resultShown()) return false
    val card = answerCard ?: thread
    val scroll = card?.scroll ?: return true
    if (card.card.parent == null) return true
    val loc = IntArray(2)
    scroll.getLocationOnScreen(loc)
    val inside = rawX >= loc[0] && rawX <= loc[0] + scroll.width && rawY >= loc[1] && rawY <= loc[1] + scroll.height
    val scrollable = scroll.canScrollVertically(1) || scroll.canScrollVertically(-1)
    return !(inside && scrollable)
}

/** 手指往上拖：整个窗口跟着上移、渐渐变淡 */
internal fun VoiceCapsuleService.tearTo(dy: Float) {
    val p = params ?: return
    val h = host ?: return
    p.y = panelY + dy.toInt()
    h.alpha = (1f + dy / dp(280)).coerceIn(0.3f, 1f)
    updateWindow()
}

internal fun VoiceCapsuleService.tearFinish(dy: Float, velocity: Float) {
    if (dy < -dp(72) || velocity < -1.1f) {
        tearAway()
        return
    }
    // 不够：弹回原位
    val p = params ?: return
    val h = host ?: return
    val from = p.y
    ValueAnimator.ofFloat(0f, 1f).apply {
        duration = 180
        interpolator = DecelerateInterpolator(1.8f)
        addUpdateListener { a ->
            val t = a.animatedValue as Float
            p.y = from + ((panelY - from) * t).toInt()
            h.alpha = h.alpha + (1f - h.alpha) * t
            updateWindow()
        }
        start()
    }
}

/** 撕掉：继续往上飞出屏幕，再收尾；还在生成的回答一起放弃 */
internal fun VoiceCapsuleService.tearAway() {
    val p = params
    val h = host
    if (p == null || h == null || stopping) {
        stopSelfClean()
        return
    }
    stopping = true
    handler.removeCallbacksAndMessages(null)
    resultJob?.cancel()
    // 撕过一次就不再提示用法
    getSharedPreferences("capsule_receipt", Context.MODE_PRIVATE).edit().putInt("hint", 99).apply()
    val from = p.y
    val to = -(h.height + dp(60))
    val a0 = h.alpha
    ValueAnimator.ofFloat(0f, 1f).apply {
        duration = 220
        interpolator = AccelerateInterpolator(1.4f)
        addUpdateListener { a ->
            val t = a.animatedValue as Float
            p.y = from + ((to - from) * t).toInt()
            h.alpha = a0 * (1f - t * 0.7f)
            updateWindow()
        }
        addListener(object : AnimatorListenerAdapter() {
            override fun onAnimationEnd(animation: Animator) {
                stopSelfClean()
            }
        })
        start()
    }
}

/** 用法提示还要不要显示（只提示前几次） */
internal fun VoiceCapsuleService.shouldShowTearHint(): Boolean {
    val sp = getSharedPreferences("capsule_receipt", Context.MODE_PRIVATE)
    val n = sp.getInt("hint", 0)
    if (n >= 4) return false
    sp.edit().putInt("hint", n + 1).apply()
    return true
}
