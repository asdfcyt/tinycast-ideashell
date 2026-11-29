package com.carpe.ideashell.system

import android.app.KeyguardManager
import android.content.BroadcastReceiver
import android.content.Context
import android.content.Intent
import android.content.IntentFilter
import android.media.AudioManager
import android.media.VolumeProvider
import android.media.session.MediaSession
import android.media.session.PlaybackState
import android.os.Handler
import android.os.Looper
import android.os.PowerManager
import android.os.SystemClock
import android.util.Log
import android.view.KeyEvent
import androidx.core.content.ContextCompat
import com.carpe.ideashell.data.settings.SettingsStore
import com.carpe.ideashell.data.settings.VoiceKey

/**
 * 熄屏时接管音量键 / 耳机键。
 *
 * 熄屏后系统不再把音量键交给无障碍服务（`AccessibilityInputFilter` 只处理带 `FLAG_PASS_TO_USER` 的按键，
 * 熄屏时的音量键没有这个标志），唯一的通路是「当前在播放的媒体会话」：
 * 熄屏时让一个使用远程音量（`VolumeProvider`）的 `MediaSession` 处于「播放中」，系统就会把音量键变成 [VolumeProvider.onAdjustVolume]：
 * 按下 = 方向（`ADJUST_LOWER` / `ADJUST_RAISE`），抬起 = `ADJUST_SAME`；没有长按连发，所以按住时长要自己计。
 * 亮屏时关掉会话，按键交回给无障碍服务（[VoiceKeyHandler]）。
 *
 * 别的 App 正在放音乐时系统会优先把音量键给音乐，这里收不到，也不去抢；耳机键同理，放音乐时原样放行给音乐 App。
 *
 * 持有它的是 [VoiceCapsuleService]（守候模式下常驻的前台服务）：麦克风前台服务不能在后台新建，所以提前在前台启动好。
 */
class ScreenOffVoiceKeys(
    private val context: Context,
    private val settings: SettingsStore,
    /** 熄屏时按住音量键到了长按时间：开始录音 */
    private val onHoldStart: () -> Unit,
    /** 熄屏时音量键抬起（只在 [onHoldStart] 之后才会调）：结束录音 */
    private val onHoldEnd: () -> Unit,
    /** 耳机键：没在录就开始，在录就结束 */
    private val onToggle: () -> Unit,
    /** 熄屏时收到任何一次按键：先让 CPU 醒着（长按判定用的是 uptime，CPU 一睡计时就停） */
    private val onKeyActivity: () -> Unit = {},
) {
    private val handler = Handler(Looper.getMainLooper())
    private val audio = context.getSystemService(AudioManager::class.java)
    private var session: MediaSession? = null
    private var active = false
    private var passingThrough = false

    private var pressing = false
    private var holding = false
    private var otherDown = false
    private var lastTapAt = 0L

    private val startHold = Runnable {
        if (!pressing) return@Runnable
        holding = true
        onHoldStart()
    }

    /**
     * 亮屏后偶尔收不到「解锁」广播（指纹 / 面部解锁、不同 ROM 的差异），会话就一直占着音量键：
     * 屏幕上一直挂着带投屏图标的远程音量面板，真正的音量又调不了。所以接管期间亮着屏时，每隔一会儿自己核对一次状态。
     */
    private val recheck = Runnable {
        if (!active) return@Runnable
        if (!shouldBeActive()) {
            deactivate()
        } else if (isInteractive()) {
            scheduleRecheck()
        }
    }

    private fun scheduleRecheck() {
        handler.removeCallbacks(recheck)
        handler.postDelayed(recheck, RECHECK_MS)
    }

    private val keyguardListener: Any? = if (android.os.Build.VERSION.SDK_INT >= 33) {
        KeyguardManager.KeyguardLockedStateListener { locked -> handler.post { if (!locked && isInteractive()) deactivate() } }
    } else {
        null
    }

    private val reactivate = Runnable {
        passingThrough = false
        if (shouldBeActive()) activate()
    }

    private val screenReceiver = object : BroadcastReceiver() {
        override fun onReceive(c: Context?, intent: Intent?) {
            when (intent?.action) {
                Intent.ACTION_SCREEN_OFF -> activate()
                // 亮屏但还停在锁屏界面：没解锁就还是由这里接管，解锁（USER_PRESENT）后才还给无障碍服务
                Intent.ACTION_SCREEN_ON -> if (isLocked()) activate() else deactivate()
                Intent.ACTION_USER_PRESENT -> deactivate()
            }
        }
    }

    private val volume = object : VolumeProvider(VOLUME_CONTROL_RELATIVE, 100, 50) {
        override fun onAdjustVolume(direction: Int) = onVolumeKey(direction)
    }

    fun start() {
        if (session != null) return
        val s = MediaSession(context, "ShiyiVoiceKeys")
        s.setCallback(object : MediaSession.Callback() {
            override fun onMediaButtonEvent(mediaButtonIntent: Intent): Boolean = onMediaButton(mediaButtonIntent)
        })
        s.setPlaybackToRemote(volume)
        session = s
        ContextCompat.registerReceiver(
            context,
            screenReceiver,
            IntentFilter().apply {
                addAction(Intent.ACTION_SCREEN_OFF)
                addAction(Intent.ACTION_SCREEN_ON)
                addAction(Intent.ACTION_USER_PRESENT)
            },
            ContextCompat.RECEIVER_NOT_EXPORTED,
        )
        if (android.os.Build.VERSION.SDK_INT >= 33) {
            runCatching {
                context.getSystemService(KeyguardManager::class.java)
                    ?.addKeyguardLockedStateListener(ContextCompat.getMainExecutor(context), keyguardListener as KeyguardManager.KeyguardLockedStateListener)
            }
        }
        if (shouldBeActive()) activate()
    }

    fun stop() {
        handler.removeCallbacksAndMessages(null)
        runCatching { context.unregisterReceiver(screenReceiver) }
        if (android.os.Build.VERSION.SDK_INT >= 33) {
            runCatching {
                context.getSystemService(KeyguardManager::class.java)
                    ?.removeKeyguardLockedStateListener(keyguardListener as KeyguardManager.KeyguardLockedStateListener)
            }
        }
        deactivate()
        session?.release()
        session = null
    }

    private fun isInteractive(): Boolean = context.getSystemService(PowerManager::class.java)?.isInteractive != false

    /** 停在锁屏界面（没解锁） */
    private fun isLocked(): Boolean = context.getSystemService(KeyguardManager::class.java)?.isKeyguardLocked == true

    /** 熄屏，或者亮屏但没解锁：这两种状态都由这里接管 */
    private fun shouldBeActive(): Boolean = !isInteractive() || isLocked()

    /** 熄屏：让会话处于「播放中」，系统才会把音量键 / 耳机键交给它 */
    private fun activate() {
        val s = session ?: return
        if (active) return
        // 音量键功能关着：不要占着音量键（占着又什么都不做，音量就调不了了）
        if (settings.current.voiceKey == VoiceKey.OFF) return
        Log.i(TAG, "activate (interactive=${isInteractive()} locked=${isLocked()})")
        active = true
        if (isInteractive()) scheduleRecheck()
        s.setPlaybackState(
            PlaybackState.Builder()
                .setActions(PlaybackState.ACTION_PLAY or PlaybackState.ACTION_PAUSE or PlaybackState.ACTION_PLAY_PAUSE)
                .setState(PlaybackState.STATE_PLAYING, 0L, 1f)
                .build(),
        )
        s.isActive = true
    }

    /** 亮屏：关掉会话，按键回到无障碍服务；正按着的话直接结束这次录音 */
    private fun deactivate() {
        handler.removeCallbacks(startHold)
        handler.removeCallbacks(recheck)
        val wasHolding = holding
        pressing = false
        holding = false
        otherDown = false
        if (wasHolding) onHoldEnd()
        if (!active) return
        Log.i(TAG, "deactivate")
        active = false
        session?.let {
            it.isActive = false
            it.setPlaybackState(PlaybackState.Builder().setState(PlaybackState.STATE_NONE, 0L, 0f).build())
        }
    }

    /** 熄屏时的音量键：只认设置里选的那个键 */
    private fun onVolumeKey(direction: Int) {
        onKeyActivity()
        Log.i(TAG, "onVolumeKey direction=$direction pressing=$pressing otherDown=$otherDown")
        // 熄屏 / 锁屏用单独选的键（默认音量上键；荣耀等手机熄屏时会吞掉音量下键的按下）
        val key = settings.current.voiceKeyLocked
        if (key == VoiceKey.OFF || settings.current.voiceKey == VoiceKey.OFF) {
            // 功能关着却还占着音量键：至少把音量调了，并让出会话
            if (direction != AudioManager.ADJUST_SAME) stepVolume(context, direction == AudioManager.ADJUST_RAISE)
            deactivate()
            return
        }
        val mine = if (key == VoiceKey.VOLUME_UP) AudioManager.ADJUST_RAISE else AudioManager.ADJUST_LOWER
        when (direction) {
            AudioManager.ADJUST_SAME -> {
                // 抬起
                if (otherDown) {
                    // 另一个音量键的抬起：熄屏时不处理
                    otherDown = false
                    return
                }
                if (!pressing) {
                    // 没收到「按下」就收到了「抬起」：这类手机（如荣耀）熄屏时系统自己吃掉了音量下键的按下，只把抬起转给媒体会话，
                    // 没法判断按了多久，退而求其次当作「轻按」：按一下开始录音，再按一下结束。
                    // 同一次抬起系统可能转发两次，所以做个去抖
                    val now = SystemClock.uptimeMillis()
                    if (now - lastTapAt < TAP_DEBOUNCE_MS) return
                    lastTapAt = now
                    onToggle()
                    return
                }
                handler.removeCallbacks(startHold)
                val wasHolding = holding
                pressing = false
                holding = false
                if (wasHolding) onHoldEnd()
            }
            mine -> if (!pressing) {
                pressing = true
                holding = false
                handler.postDelayed(startHold, LONG_PRESS_MS)
            }
            // 另一个音量键的按下：记一下，等它抬起时别当成「没有按下的抬起」
            else -> {
                otherDown = true
                // 另一个音量键：接管期间系统不会再调音量，这里补上
                stepVolume(context, direction == AudioManager.ADJUST_RAISE)
            }
        }
    }

    /** 耳机线控 / 蓝牙耳机的播放键 */
    private fun onMediaButton(intent: Intent): Boolean {
        onKeyActivity()
        @Suppress("DEPRECATION")
        val event = intent.getParcelableExtra<KeyEvent>(Intent.EXTRA_KEY_EVENT) ?: return false
        // 正在放音乐：原样放行给音乐 App（先让出会话，再把这个键重新发出去）
        if (passingThrough || audio?.isMusicActive == true || !settings.current.voiceHeadsetKey) {
            passThrough(event)
            return true
        }
        val code = event.keyCode
        if (code == KeyEvent.KEYCODE_HEADSETHOOK || code == KeyEvent.KEYCODE_MEDIA_PLAY_PAUSE ||
            code == KeyEvent.KEYCODE_MEDIA_PLAY || code == KeyEvent.KEYCODE_MEDIA_PAUSE
        ) {
            if (event.action == KeyEvent.ACTION_DOWN && event.repeatCount == 0) onToggle()
            return true
        }
        passThrough(event)
        return true
    }

    private fun passThrough(event: KeyEvent) {
        passingThrough = true
        deactivate()
        audio?.dispatchMediaKeyEvent(event)
        handler.removeCallbacks(reactivate)
        handler.postDelayed(reactivate, 600)
    }

    private companion object {
        const val TAG = "ShiyiKeys"

        /** 按住多久算长按（和亮屏时 [VoiceKeyHandler] 一致） */
        const val LONG_PRESS_MS = 350L

        /** 「只有抬起」的轻按去抖 */
        const val TAP_DEBOUNCE_MS = 500L

        /** 接管期间亮着屏时，多久核对一次「是不是已经解锁了」 */
        const val RECHECK_MS = 1500L
    }
}
