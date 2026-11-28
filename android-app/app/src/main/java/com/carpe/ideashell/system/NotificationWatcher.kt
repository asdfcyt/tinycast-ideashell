package com.carpe.ideashell.system

import android.app.Notification
import android.app.PendingIntent
import android.content.ComponentName
import android.content.Context
import android.provider.Settings
import android.service.notification.NotificationListenerService
import android.service.notification.StatusBarNotification
import androidx.core.app.NotificationManagerCompat

/**
 * 通知读取（给语音助手「看通知」用）：只把最近收到的通知文字放在**内存**里（最多 [MAX_ITEMS] 条、[KEEP_MS] 内），
 * 不落盘、不上传；只有用户问「有什么新通知 / 验证码多少 / 取件码」时助手才会读。
 * 不记录：拾忆自己的通知、常驻 / 进度 / 媒体类通知、分组汇总、银行 / 支付 / 系统类应用。
 */
class NotificationWatcher : NotificationListenerService() {
    class Item(
        val id: Int,
        val key: String,
        val pkg: String,
        val app: String,
        val title: String,
        val text: String,
        val at: Long,
        val open: PendingIntent?,
    ) {
        /** 文字里的验证码 / 取件码 */
        val codes: List<String> = extractCodes("$title $text")
    }

    override fun onListenerConnected() {
        instance = this
        runCatching { activeNotifications?.forEach { record(it, seed = true) } }
    }

    override fun onListenerDisconnected() {
        if (instance === this) instance = null
    }

    override fun onNotificationPosted(sbn: StatusBarNotification?) {
        if (sbn != null) record(sbn, seed = false)
    }

    private fun record(sbn: StatusBarNotification, seed: Boolean) {
        val n = sbn.notification ?: return
        val pkg = sbn.packageName ?: return
        if (pkg == packageName || isSensitive(pkg)) return
        if (n.flags and (Notification.FLAG_ONGOING_EVENT or Notification.FLAG_GROUP_SUMMARY) != 0) return
        when (n.category) {
            Notification.CATEGORY_TRANSPORT, Notification.CATEGORY_PROGRESS, Notification.CATEGORY_SERVICE,
            Notification.CATEGORY_SYSTEM, Notification.CATEGORY_STATUS, Notification.CATEGORY_ALARM -> return
        }
        val ex = n.extras ?: return
        val title = ex.getCharSequence(Notification.EXTRA_TITLE)?.toString().orEmpty().trim()
        val text = (ex.getCharSequence(Notification.EXTRA_BIG_TEXT) ?: ex.getCharSequence(Notification.EXTRA_TEXT))?.toString().orEmpty().trim()
        if (title.isEmpty() && text.isEmpty()) return
        val at = if (seed) sbn.postTime else System.currentTimeMillis()
        synchronized(lock) {
            val last = items.lastOrNull { it.key == sbn.key }
            if (last != null && last.title == title && last.text == text) return
            items.add(Item(++seq, sbn.key, pkg, appLabel(pkg), title.take(80), text.take(400), at, n.contentIntent))
            prune()
        }
    }

    private fun appLabel(pkg: String): String = runCatching {
        packageManager.getApplicationLabel(packageManager.getApplicationInfo(pkg, 0)).toString()
    }.getOrDefault(pkg)

    companion object {
        private const val MAX_ITEMS = 60
        private const val KEEP_MS = 24L * 60 * 60 * 1000
        private val lock = Any()
        private val items = ArrayList<Item>()
        private var seq = 0

        @Volatile
        var instance: NotificationWatcher? = null
            private set

        private val SENSITIVE_PKGS = setOf(
            "com.eg.android.AlipayGphone", "com.unionpay", "com.tencent.mm.plugin.wallet",
            "com.android.settings", "com.android.systemui", "android",
        )

        private fun isSensitive(pkg: String) =
            pkg in SENSITIVE_PKGS || pkg.contains("bank", ignoreCase = true) || pkg.contains("pay", ignoreCase = true)

        private fun prune() {
            val cut = System.currentTimeMillis() - KEEP_MS
            items.removeAll { it.at < cut }
            while (items.size > MAX_ITEMS) items.removeAt(0)
        }

        /** 系统设置里是否已允许本应用读取通知 */
        fun isEnabled(context: Context): Boolean =
            NotificationManagerCompat.getEnabledListenerPackages(context).contains(context.packageName)

        /** 已允许但服务没在跑（被系统回收）时请求重新绑定 */
        fun rebindIfNeeded(context: Context) {
            if (isEnabled(context) && instance == null) {
                runCatching { NotificationListenerService.requestRebind(ComponentName(context, NotificationWatcher::class.java)) }
            }
        }

        fun openSettings(context: Context) {
            runCatching {
                context.startActivity(
                    android.content.Intent(Settings.ACTION_NOTIFICATION_LISTENER_SETTINGS).addFlags(android.content.Intent.FLAG_ACTIVITY_NEW_TASK),
                )
            }
        }

        /** 最近 [minutes] 分钟内的通知，新的在前；[app] / [keyword] 按应用名 / 包名 / 文字过滤 */
        fun recent(app: String?, keyword: String?, minutes: Int, limit: Int = 12): List<Item> {
            val since = System.currentTimeMillis() - minutes.coerceIn(1, 24 * 60) * 60_000L
            val a = app?.trim()?.lowercase()?.takeIf { it.isNotEmpty() }
            val k = keyword?.trim()?.lowercase()?.takeIf { it.isNotEmpty() }
            return synchronized(lock) {
                prune()
                items.asReversed().asSequence()
                    .filter { it.at >= since }
                    .filter { a == null || it.app.lowercase().contains(a) || it.pkg.lowercase().contains(a) }
                    .filter { k == null || it.title.lowercase().contains(k) || it.text.lowercase().contains(k) }
                    .take(limit).toList()
            }
        }

        fun byId(id: Int): Item? = synchronized(lock) { items.lastOrNull { it.id == id } }

        private val RE_CODE = Regex("(?:验证码|校验码|动态码|确认码|安全码|登录码|code)[^0-9A-Za-z]{0,8}([0-9]{4,8})|([0-9]{4,8})(?:\\s*(?:为|是))?\\s*(?:（|\\()?(?:你的|您的)?(?:验证码|校验码|动态码)", RegexOption.IGNORE_CASE)
        private val RE_PICKUP = Regex("(?:取件码|取货码|提货码|取餐码|凭)[^0-9A-Za-z]{0,6}([0-9A-Za-z]{1,4}(?:-[0-9A-Za-z]{1,5}){1,3}|[0-9]{4,8})")

        fun extractCodes(text: String): List<String> {
            val out = ArrayList<String>()
            RE_CODE.findAll(text).forEach { m -> (m.groupValues[1].ifEmpty { m.groupValues[2] }).takeIf { it.isNotEmpty() }?.let { out += "验证码 $it" } }
            RE_PICKUP.findAll(text).forEach { m -> m.groupValues[1].takeIf { it.isNotEmpty() }?.let { out += "取件码 $it" } }
            return out.distinct()
        }
    }
}
