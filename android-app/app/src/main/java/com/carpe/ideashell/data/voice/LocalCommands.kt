package com.carpe.ideashell.data.voice

import android.content.Context
import com.carpe.ideashell.core.voice.LocalCall
import com.carpe.ideashell.data.assistant.DeviceControl
import kotlinx.serialization.json.buildJsonObject
import kotlinx.serialization.json.put
import kotlin.math.roundToInt

/**
 * 本机指令：一句话明确是在「操作手机」（打开应用、手电筒、勿扰、音量、亮度、铃声模式、回桌面 / 截屏、音乐上一首下一首、倒计时、闹钟、打电话、导航）时，
 * 直接用规则认出来、本机执行，不经过大模型——不用联网、不花额度，说完几乎立刻就办好（和以前的语音助手一样）。
 *
 * 只认「整句就是一条简短指令」的说法；带了别的意图（提醒 / 待办 / 笔记）、有好几件事、拿不准的一律返回 null，仍交给大模型。
 * 执行走 [AssistantTools.run]，和大模型调工具是同一套实现（动作记录、撤销都一样）。
 */
internal object LocalCommands {

    private const val NUM = "(?:\\d+(?:\\.\\d+)?|[零〇一二两三四五六七八九十百]+)"

    private val LEAD = Regex("^(?:请你?|麻烦你?|你好|喂|嘿|那个|帮我|给我|替我|帮忙|能不能|可不可以|可以|我想要?|我要|想要|你)+")
    private val TAIL = Regex("(?:一下子?|吧|啊|呀|哦|嘛|谢谢|好吗|可以吗|行吗|好不好|了)+$")
    private val OTHER_INTENT = Regex("然后|并且|而且|同时|另外|还有|接着|之后|以后|提醒|待办|笔记|日记|记得|别忘|记一|记住|记下|问一下|查一下|搜索|如果|要是")

    /** 说的是「这句话本身」是指令；认不出来返回 null */
    fun match(context: Context, raw: String, skills: List<String> = emptyList(), homeReady: Boolean = false): LocalCall? {
        val text = raw.trim().replace(Regex("(\\d{1,2})[:：](\\d{2})"), "$1点$2分")
        var t = text.filter { it.isLetterOrDigit() || it == '%' || it == '％' }
        if (t.isEmpty() || t.length > 28) return null
        if (OTHER_INTENT.containsMatchIn(t)) return null
        if (skills.any { it.isNotBlank() && t.contains(it) }) return null
        t = t.replace("打开一下", "打开").replace("开一下", "打开")
        t = LEAD.replace(t, "")
        t = TAIL.replace(t, "")
        if (t.isEmpty()) return null

        return flashlight(t) ?: dnd(t) ?: ringer(t) ?: volume(context, t) ?: brightness(context, t) ?: phoneAction(t) ?: media(t)
            ?: timer(t) ?: alarm(t) ?: dial(t) ?: navigate(t) ?: (if (homeReady) home(t) else null) ?: openApp(context, t)
    }

    /** 结果文字是不是办成了（没办成的会换成一条红色提示，而不是「已完成」） */
    fun succeeded(out: String): Boolean = !Regex("没能|没找到|没有找到|没有说|没有指定|没有这个设备|还没有|不让|需要「|需要通讯录|打不开|出错|失败|读不了|只能是|不对|没有手电筒|连不上|不支持|超过一次").containsMatchIn(out)

    private fun call(tool: String, label: String, detail: String = "", fallback: Boolean = false, build: kotlinx.serialization.json.JsonObjectBuilder.() -> Unit = {}): LocalCall =
        LocalCall(tool, buildJsonObject(build), label, detail, fallback)

    // ───────────────────────── 手电筒 / 勿扰 / 铃声 ─────────────────────────

    private val FLASH_ON = Regex("^(?:打开|开启|开|点亮)(?:手电筒|手电|闪光灯)$|^(?:手电筒|手电)(?:打开|开启)$")
    private val FLASH_OFF = Regex("^(?:关闭|关掉|关上|关)(?:手电筒|手电|闪光灯)$|^(?:手电筒|手电)(?:关闭|关掉)$")

    private fun flashlight(t: String): LocalCall? = when {
        FLASH_ON.matches(t) -> call("flashlight", "手电筒", "打开") { put("on", true) }
        FLASH_OFF.matches(t) -> call("flashlight", "手电筒", "关闭") { put("on", false) }
        else -> null
    }

    private val DND_ON = Regex("^(?:打开|开启|开|进入|启用)勿扰(?:模式)?$|^勿扰(?:模式)?(?:打开|开启)?$")
    private val DND_OFF = Regex("^(?:关闭|关掉|关|退出|取消|解除|停用)勿扰(?:模式)?$")

    private fun dnd(t: String): LocalCall? = when {
        DND_OFF.matches(t) -> call("set_dnd", "勿扰模式", "关闭") { put("mode", "off") }
        DND_ON.matches(t) -> call("set_dnd", "勿扰模式", "开启") { put("mode", "priority") }
        else -> null
    }

    private val RINGER = Regex("^(?:手机)?(?:调成|调到|切到|切换到|切换成|改成|设为|设成|开启|打开|进入)?(静音|震动|振动|响铃)(?:模式)?$")
    private val RINGER_NORMAL = Regex("^(?:取消|关闭|关掉|解除|退出)(?:静音|震动|振动)(?:模式)?$|^(?:恢复|调回)(?:响铃|铃声)(?:模式)?$")

    private fun ringer(t: String): LocalCall? {
        if (RINGER_NORMAL.matches(t)) return call("set_ringer", "铃声模式", "响铃") { put("mode", "normal") }
        val m = RINGER.matchEntire(t) ?: return null
        val (mode, label) = when (m.groupValues[1]) {
            "静音" -> "silent" to "静音"
            "响铃" -> "normal" to "响铃"
            else -> "vibrate" to "震动"
        }
        return call("set_ringer", "铃声模式", label) { put("mode", mode) }
    }

    // ───────────────────────── 音量 / 亮度 ─────────────────────────

    /** 说的百分比：50% / 百分之五十 / 一半 / 最大 / 最小；没说返回 null */
    private fun percentOf(t: String): Int? {
        Regex("百分之($NUM)").find(t)?.let { return parseNumber(it.groupValues[1])?.roundToInt()?.coerceIn(0, 100) }
        Regex("(\\d{1,3})[%％]").find(t)?.let { return it.groupValues[1].toInt().coerceIn(0, 100) }
        if (t.contains("一半")) return 50
        if (Regex("最大|最高|最响|最亮|满格|拉满|开到最").containsMatchIn(t)) return 100
        if (Regex("最小|最低|最暗|最轻").containsMatchIn(t)) return 0
        // 「音量调到 30」：调到 / 设为 后面直接跟数字
        Regex("(?:调到|调成|设为|设置为|设置成|开到|设成)(\\d{1,3}|[零〇一二两三四五六七八九十百]+)$").find(t)?.let {
            return parseNumber(it.groupValues[1])?.roundToInt()?.coerceIn(0, 100)
        }
        return null
    }

    private val UP = Regex("调大|调高|增大|加大|提高|增加|大一点|大点|大些|高一点|高点|高些|调响|开大|大声|响一点|响点")
    private val DOWN = Regex("调小|调低|降低|减小|减少|小一点|小点|小些|低一点|低点|低些|开小|小声|轻一点|轻点")

    private fun volume(context: Context, t: String): LocalCall? {
        val mentions = Regex("音量|声音|大点声|小点声|大声点|小声点|大声一点|小声一点").containsMatchIn(t)
        if (!mentions || t.contains("亮度") || t.length > 16) return null
        val stream = when {
            t.contains("铃声") -> "ring"
            t.contains("闹钟") -> "alarm"
            t.contains("通话") -> "call"
            else -> "media"
        }
        val name = when (stream) { "ring" -> "铃声音量"; "alarm" -> "闹钟音量"; "call" -> "通话音量"; else -> "媒体音量" }
        percentOf(t)?.let { p -> return call("set_volume", name, "调到 $p%") { put("stream", stream); put("action", "set"); put("percent", p) } }
        val up = UP.containsMatchIn(t)
        val down = DOWN.containsMatchIn(t)
        if (t.contains("静音") && !up && !down) return call("set_volume", name, "静音") { put("stream", stream); put("action", "mute") }
        if (up == down) return null
        return call("set_volume", name, if (up) "调大" else "调小") { put("stream", stream); put("action", if (up) "up" else "down") }
    }

    private fun brightness(context: Context, t: String): LocalCall? {
        val mentions = t.contains("亮度") || t.contains("调亮") || t.contains("调暗")
        if (!mentions || t.length > 16) return null
        if (Regex("自动亮度|亮度自动|亮度改回自动").containsMatchIn(t)) return call("set_brightness", "屏幕亮度", "自动") { put("auto", true) }
        percentOf(t)?.let { p ->
            val v = p.coerceIn(1, 100)
            return call("set_brightness", "屏幕亮度", "调到 $v%") { put("percent", v) }
        }
        val up = t.contains("调亮") || UP.containsMatchIn(t) || Regex("亮一点|亮点|亮些").containsMatchIn(t)
        val down = t.contains("调暗") || DOWN.containsMatchIn(t) || Regex("暗一点|暗点|暗些").containsMatchIn(t)
        if (up == down) return null
        // 相对调节：读当前亮度，上 / 下调 20 个百分点
        val cur = (DeviceControl.brightnessNow(context)?.second ?: return null) * 100 / 255
        val next = (cur + if (up) 20 else -20).coerceIn(1, 100)
        return call("set_brightness", "屏幕亮度", if (up) "调亮" else "调暗") { put("percent", next) }
    }

    // ───────────────────────── 系统手势 / 音乐 ─────────────────────────

    private val ACTIONS = listOf(
        "home" to Regex("^(?:返回|回到?|回去|去)(?:桌面|主屏幕|主页面|主界面)$|^(?:桌面|主屏幕)$|^按?(?:主页键|home键)$"),
        "back" to Regex("^(?:返回|后退|返回上一页|返回上一级|退回上一页|上一页)$"),
        "recents" to Regex("^(?:打开|显示|查看)?(?:最近任务|多任务|后台任务|最近使用的应用|最近应用)(?:界面|页面)?$"),
        "screenshot" to Regex("^(?:截个?屏|截个?图|屏幕截图|截取屏幕|截屏幕|截图屏幕|截一张图|截张图)$"),
        "lock_screen" to Regex("^(?:锁屏|锁定屏幕|锁住屏幕|关闭屏幕|息屏)$"),
        "notifications" to Regex("^(?:打开|下拉|拉下|显示)?(?:通知栏|通知中心|下拉通知栏|通知面板)$"),
        "quick_settings" to Regex("^(?:打开|下拉|拉下|显示)?(?:控制中心|快捷设置|快捷面板|下拉控制中心)$"),
        "power_menu" to Regex("^(?:打开|显示)?电源菜单$"),
    )
    private val ACTION_LABEL = mapOf(
        "home" to "回桌面", "back" to "返回", "recents" to "最近任务", "screenshot" to "截屏",
        "lock_screen" to "锁屏", "notifications" to "通知栏", "quick_settings" to "控制中心", "power_menu" to "电源菜单",
    )

    private fun phoneAction(t: String): LocalCall? {
        val a = ACTIONS.firstOrNull { it.second.matches(t) }?.first ?: return null
        return call("phone_action", ACTION_LABEL[a].orEmpty()) { put("action", a) }
    }

    private val MEDIA = listOf(
        "pause" to Regex("^(?:暂停播放|暂停音乐|音乐暂停|暂停歌曲|暂停播放音乐|停止播放|停止音乐|别放了|不要放了)$"),
        "play" to Regex("^(?:继续播放|继续放|播放音乐|开始播放|放音乐|恢复播放|接着放|继续放歌|放歌|放首歌)$"),
        "next" to Regex("^(?:下一首|下首|下一曲|切歌|换一首|换歌|下一首歌|切换下一首|换首歌)$"),
        "previous" to Regex("^(?:上一首|上首|上一曲|前一首|上一首歌|切换上一首)$"),
    )
    private val MEDIA_LABEL = mapOf("pause" to "暂停", "play" to "播放", "next" to "下一首", "previous" to "上一首")

    private fun media(t: String): LocalCall? {
        val a = MEDIA.firstOrNull { it.second.matches(t) }?.first ?: return null
        return call("media_control", "音乐", MEDIA_LABEL[a].orEmpty()) { put("action", a) }
    }

    // ───────────────────────── 倒计时 / 闹钟 ─────────────────────────

    private val DUR = Regex("(?:($NUM)个?)?半个?(?:小时|钟头)|($NUM)个?(?:小时|钟头)|($NUM)(?:分钟|分)|($NUM)(?:秒钟|秒)")

    private fun timer(t: String): LocalCall? {
        if (!(t.contains("倒计时") || t.contains("计时器"))) return null
        if (Regex("取消|关闭|关掉|停止|暂停|删除").containsMatchIn(t)) return null
        var sec = 0.0
        var found = false
        for (m in DUR.findAll(t)) {
            found = true
            val v = m.value
            sec += when {
                v.contains("半") -> ((m.groups[1]?.value?.let(::parseNumber) ?: 0.0) + 0.5) * 3600
                m.groups[2] != null -> (parseNumber(m.groups[2]!!.value) ?: return null) * 3600
                m.groups[3] != null -> (parseNumber(m.groups[3]!!.value) ?: return null) * 60
                else -> parseNumber(m.groups[4]!!.value) ?: return null
            }
        }
        if (!found) return null
        // 去掉时长和口令之后不该再剩什么：剩下别的字多半是另一件事
        val rest = DUR.replace(t, "").replace(Regex("倒计时|计时器|设置|设定|设|定|开始|启动|开|个|一个|的|后|帮我|钟"), "")
        if (rest.isNotEmpty()) return null
        val total = sec.roundToInt()
        if (total !in 1..86_400) return null
        return call("set_timer", "倒计时", durationText(total)) { put("seconds", total) }
    }

    private fun durationText(s: Int): String = when {
        s % 3600 == 0 -> "${s / 3600} 小时"
        s % 60 == 0 -> "${s / 60} 分钟"
        else -> "$s 秒"
    }

    private val ALARM_TIME = Regex("(凌晨|清晨|早上|早晨|上午|中午|下午|傍晚|晚上|今晚|夜里|半夜)?(\\d{1,2}|[零〇一二两三四五六七八九十]{1,3})点(半|一刻|三刻|整|(\\d{1,2}|[零〇一二三四五六七八九十]{1,3})分?)?")

    private fun alarm(t: String): LocalCall? {
        if (!t.contains("闹钟")) return null
        if (Regex("取消|关闭|关掉|删|明天|后天|每|周|星期|重复|工作日|周末|节假日|响铃").containsMatchIn(t)) return null
        val m = ALARM_TIME.find(t) ?: return null
        val period = m.groupValues[1]
        var hour = parseNumber(m.groupValues[2])?.toInt() ?: return null
        val minute = when (val mm = m.groupValues[3]) {
            "", "整" -> 0
            "半" -> 30
            "一刻" -> 15
            "三刻" -> 45
            else -> parseNumber(m.groupValues[4].ifEmpty { mm.removeSuffix("分") })?.toInt() ?: return null
        }
        when (period) {
            "下午", "傍晚", "晚上", "今晚", "夜里" -> if (hour in 1..11) hour += 12
            "中午" -> if (hour in 1..4) hour += 12
            "凌晨", "半夜" -> if (hour == 12) hour = 0
        }
        if (hour !in 0..23 || minute !in 0..59) return null
        val rest = t.replace(m.value, "").replace(Regex("设置|设定|设个|设|定个|定|订|个|一个|的|闹钟|帮我|叫我|喊我|起床|钟"), "")
        if (rest.length > 4) return null
        return call("set_alarm", "闹钟", "%02d:%02d".format(hour, minute)) { put("hour", hour); put("minute", minute) }
    }

    // ───────────────────────── 智能家居（局域网里的 Home Assistant） ─────────────────────────

    private val HOME_DOMAIN = mapOf(
        "灯" to "light", "灯光" to "light", "电灯" to "light", "空调" to "climate", "风扇" to "fan", "电风扇" to "fan",
        "窗帘" to "cover", "加湿器" to "humidifier", "扫地机器人" to "vacuum", "扫地机" to "vacuum",
        "电视" to "media_player", "电视机" to "media_player",
    )
    /** 家里通常只有一台、不用说房间也不会认错的设备：没说房间时按名字找（「打开电视」） */
    private val HOME_UNIQUE = setOf("电视", "电视机", "扫地机", "扫地机器人")
    private val HOME_NAMES = HOME_DOMAIN.keys.sortedByDescending { it.length }.joinToString("|")
    private const val ALL_WORDS = "所有|全部|全家|整个家|家里所有|家里全部|家里"
    private const val ON_WORDS = "打开|开启|开|启动"
    private const val OFF_WORDS = "关闭|关掉|关上|关|停止"

    /** 「打开客厅的灯」「关掉所有灯」「书房空调关了」「把窗帘打开」：设备在局域网里的 Home Assistant 上，本机直接发控制，不经过大模型 */
    private val HOME_VERB_FIRST = Regex("^($ON_WORDS|$OFF_WORDS)(?:一下)?(?:($ALL_WORDS)的?)?(.{0,6}?)的?($HOME_NAMES)(?:都|全部|全都)?$")
    private val HOME_VERB_LAST = Regex("^把?(?:($ALL_WORDS)的?)?(.{0,6}?)的?($HOME_NAMES)(?:都|全部|全都)?($ON_WORDS|$OFF_WORDS)(?:了|掉|一下)?$")

    private fun home(t: String): LocalCall? {
        val verb: String
        val all: String
        val area: String
        val name: String
        val first = HOME_VERB_FIRST.matchEntire(t)
        if (first != null) {
            verb = first.groupValues[1]; all = first.groupValues[2]; area = first.groupValues[3]; name = first.groupValues[4]
        } else {
            val last = HOME_VERB_LAST.matchEntire(t) ?: return null
            all = last.groupValues[1]; area = last.groupValues[2]; name = last.groupValues[3]; verb = last.groupValues[4]
        }
        val domain = HOME_DOMAIN[name] ?: return null
        val cleanArea = area.removeSuffix("的").trim()
        // 房间含糊（一个字都没说、也没说「所有」）：不敢猜，会把全家的灯都开了，交给大模型问清楚
        if (cleanArea.isEmpty() && all.isEmpty() && name !in HOME_UNIQUE) return null
        if (Regex("把|将|帮|吗|什么|怎么").containsMatchIn(cleanArea)) return null
        val on = Regex("^($ON_WORDS)$").matches(verb)
        val action = when {
            domain == "cover" -> if (on) "open" else "close"
            on -> "on"
            else -> "off"
        }
        val where = if (cleanArea.isNotEmpty()) cleanArea else if (name in HOME_UNIQUE) "" else "全家"
        // 电视这类按名字找：「客厅 电视」两个词都要对上（房间 + 设备名）
        val areaArg = if (domain == "media_player") listOf(cleanArea, "电视").filter { it.isNotEmpty() }.joinToString(" ") else cleanArea
        return call("home_control", "智能家居", "$where$name${if (on) "打开" else "关闭"}", fallback = true) {
            put("domain", domain)
            if (areaArg.isNotEmpty()) put("area", areaArg)
            put("action", action)
        }
    }

    // ───────────────────────── 打电话 / 导航 / 打开应用 ─────────────────────────

    private val DIAL = listOf(
        Regex("^(?:打电话给|打个电话给|拨打|呼叫|拨号给|电话打给|打给|给)([^的吗呢？?]{1,14})(?:打电话|打个电话|打电话过去)?$"),
    )

    private fun dial(t: String): LocalCall? {
        if (!(t.startsWith("打电话") || t.startsWith("打个电话") || t.startsWith("拨打") || t.startsWith("呼叫") || t.startsWith("拨号") ||
                t.startsWith("打给") || t.startsWith("电话打给") || (t.startsWith("给") && t.contains("打")))) return null
        val target = DIAL.firstNotNullOfOrNull { it.matchEntire(t)?.groupValues?.get(1) }
            ?.removeSuffix("打电话")?.removeSuffix("打个电话")?.trim().orEmpty()
        if (target.isEmpty() || Regex("什么|谁|哪").containsMatchIn(target)) return null
        return call("dial", "拨号", target) { put("target", target) }
    }

    private val NAV = Regex("^(?:导航到|导航去|导航至|导航|带我去|路线规划到|规划路线到)(.{2,20})$")

    private fun navigate(t: String): LocalCall? {
        val dest = NAV.matchEntire(t)?.groupValues?.get(1)?.trim().orEmpty()
        if (dest.isEmpty() || Regex("怎么|多久|多远|吗|什么").containsMatchIn(dest)) return null
        return call("navigate", "导航", dest) { put("destination", dest) }
    }

    private val OPEN = Regex("^(?:打开|启动|开启|进入|切到|切换到|运行)(?:我的|手机上的|手机里的)?(.{1,12}?)(?:应用|软件|app|APP|App)?$")

    private fun openApp(context: Context, t: String): LocalCall? {
        val name = OPEN.matchEntire(t)?.groupValues?.get(1)?.trim().orEmpty()
        if (name.isEmpty()) return null
        // 手机上真有这个应用才算：「打开客厅的灯」这类找不到应用的，交给大模型去控制智能家居
        val label = DeviceControl.findApp(context, name) ?: return null
        return call("open_app", "打开应用", label) { put("name", label) }
    }

    // ───────────────────────── 数字 ─────────────────────────

    private val DIGITS = mapOf('零' to 0, '〇' to 0, '一' to 1, '二' to 2, '两' to 2, '三' to 3, '四' to 4, '五' to 5, '六' to 6, '七' to 7, '八' to 8, '九' to 9)

    /** 阿拉伯数字或中文数字（到 999）→ 数；「半」= 0.5；认不出来返回 null */
    fun parseNumber(s: String): Double? {
        s.toDoubleOrNull()?.let { return it }
        if (s == "半") return 0.5
        var total = 0
        var cur = 0
        var any = false
        for (ch in s) {
            when {
                ch in DIGITS -> { cur = DIGITS.getValue(ch); any = true }
                ch == '十' -> { total += (if (cur == 0) 1 else cur) * 10; cur = 0; any = true }
                ch == '百' -> { total += (if (cur == 0) 1 else cur) * 100; cur = 0; any = true }
                else -> return null
            }
        }
        return if (any) (total + cur).toDouble() else null
    }
}
