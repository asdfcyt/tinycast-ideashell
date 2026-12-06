package com.carpe.ideashell.data.voice

import com.carpe.ideashell.AppContainer
import com.carpe.ideashell.core.parse.CaptureKind
import com.carpe.ideashell.data.assistant.AssistantRunner
import com.carpe.ideashell.data.assistant.AssistantTask
import com.carpe.ideashell.data.assistant.DeviceControl
import com.carpe.ideashell.data.assistant.ScreenContext
import com.carpe.ideashell.data.assistant.SystemActions
import com.carpe.ideashell.data.assistant.TaskTime
import com.carpe.ideashell.system.PhoneControl
import com.carpe.ideashell.system.AssistantScheduler
import kotlinx.serialization.json.JsonArray
import kotlinx.serialization.json.JsonObject
import kotlinx.serialization.json.JsonPrimitive
import kotlinx.serialization.json.buildJsonArray
import kotlinx.serialization.json.contentOrNull
import kotlinx.serialization.json.intOrNull
import kotlinx.serialization.json.put
import kotlinx.serialization.json.putJsonObject
import java.time.LocalDate
import java.time.LocalDateTime
import java.time.ZoneId

/**
 * 语音助手除了「查」之外能「做」的事：记忆、助手任务（定时 / 条件）、技能（快捷指令）、读屏幕、记笔记、系统动作（闹钟 / 倒计时 / 拨号 / 导航 / 音乐）、
 * 智能家居（home_list / home_control / home_status / home_mode / home_alerts，经 Home Assistant 控制米家等）、设备控制（勿扰 / 铃声 / 音量 / 亮度 / 手电筒 / 打开应用 / 系统设置页 / 返回回桌面截屏 / 控制中心开关）。
 * 每个工具返回一句给模型看的结果；出错也返回文字，不抛异常。
 */
internal object AssistantTools {
    /** 定时任务里不能用的：要有人在场（读屏幕 / 打开别的应用），或会让任务自己改任务 */
    val NOT_FOR_SCHEDULED = setOf(
        "read_screen", "dial", "navigate", "create_task", "task_control", "set_timer",
        "open_app", "open_settings", "phone_action", "toggle_quick_setting", "save_skill", "delete_skill", "undo_action",
        "open_notification",
    )

    private fun JsonObject.arg(key: String): String? =
        (this[key] as? JsonPrimitive)?.contentOrNull?.trim()?.takeIf { it.isNotEmpty() && !it.equals("null", true) }

    private fun JsonObject.int(key: String): Int? = (this[key] as? JsonPrimitive)?.let { it.intOrNull ?: it.contentOrNull?.toDoubleOrNull()?.toInt() }

    private fun JsonObject.ints(key: String): List<Int> = (this[key] as? JsonArray)?.mapNotNull { (it as? JsonPrimitive)?.intOrNull }.orEmpty()

    private fun enum(vararg values: String) = buildJsonArray { values.forEach { add(JsonPrimitive(it)) } }

    val defs: List<JsonObject> = listOf(
        VoiceAgent.tool(
            "remember",
            "把一条关于用户的事实 / 偏好记进助手记忆（只在用户明确说「记住……」时用）。一条一句话，写成第三方陈述，如「用户周三不开会」「老张是用户的同事」。密码 / 验证码 / 卡号一律不记。",
            props = { putJsonObject("text") { put("type", "string") } },
            required = listOf("text"),
        ),
        VoiceAgent.tool(
            "forget",
            "删除助手记忆里包含某个关键词的条目（用户说「忘掉……」「别再记……」时用）。",
            props = { putJsonObject("keyword") { put("type", "string") } },
            required = listOf("keyword"),
        ),
        VoiceAgent.tool(
            "create_task",
            "创建助手任务：到点自动让助手办一件事并推一条通知。prompt 写成脱离上下文也能执行的完整指令，日期用「今天 / 本周」这类相对说法，不要写死日期；有触发条件（「有逾期待办超过 3 个才提醒」）就填 condition。普通的「提醒我做某事」不要用它，那是待办。",
            props = {
                putJsonObject("title") { put("type", "string"); put("description", "任务名，10 字以内") }
                putJsonObject("prompt") { put("type", "string"); put("description", "到点交给助手的完整指令") }
                putJsonObject("time") { put("type", "string"); put("description", "HH:mm，24 小时制") }
                putJsonObject("days") { put("type", "array"); put("items", kotlinx.serialization.json.buildJsonObject { put("type", "integer") }); put("description", "每周哪几天（1=周一…7=周日）；不填 = 每天；与 date 二选一") }
                putJsonObject("date") { put("type", "string"); put("description", "只执行一次的日期 yyyy-MM-dd") }
                putJsonObject("condition") { put("type", "string"); put("description", "触发条件，可不填") }
            },
            required = listOf("title", "prompt", "time"),
        ),
        VoiceAgent.tool("list_tasks", "列出所有助手任务（id、什么时候、是否启用、上次结果）。"),
        VoiceAgent.tool(
            "task_control",
            "管理助手任务：pause 暂停、resume 恢复、delete 删除、run_now 立即执行一次。id 来自 list_tasks。",
            props = {
                putJsonObject("id") { put("type", "string") }
                putJsonObject("action") { put("type", "string"); put("enum", enum("pause", "resume", "delete", "run_now")) }
            },
            required = listOf("id", "action"),
        ),
        VoiceAgent.tool(
            "read_screen",
            "读取用户此刻正在看的屏幕内容（文字和选中的文字；页面是图片 / 自绘内容读不到文字时，会自动截屏做文字识别）。用户说「这页 / 这段 / 这篇 / 屏幕上 / 这个」时先用它。读不到会说明原因。",
        ),
        VoiceAgent.tool(
            "read_notifications",
            "读取最近收到的手机通知（只有用户开启「通知读取」之后收到的；放在内存里，最多 24 小时）。用户问「有什么新通知 / 谁找我 / 微信说了什么 / 快递到了吗 / 验证码是多少 / 取件码多少」时用。每条带编号（给 open_notification 用），验证码 / 取件码会单独标出。app 填应用名（如「微信」），keyword 填内容关键词（如「验证码」「取件」），minutes 默认 180。",
            props = {
                putJsonObject("app") { put("type", "string") }
                putJsonObject("keyword") { put("type", "string") }
                putJsonObject("minutes") { put("type", "integer") }
            },
        ),
        VoiceAgent.tool(
            "open_notification",
            "点开某条通知对应的页面（回复消息 / 看快递详情）。id 来自 read_notifications 的编号。",
            props = { putJsonObject("id") { put("type", "integer") } },
            required = listOf("id"),
        ),
        VoiceAgent.tool(
            "copy_text",
            "把一段文字复制到剪贴板（用户说「把验证码复制一下」「复制取件码」时用）。text 只写要复制的那一小段（如 123456）。",
            props = { putJsonObject("text") { put("type", "string") } },
            required = listOf("text"),
        ),
        VoiceAgent.tool(
            "create_todo",
            "新建一条待办。普通的「提醒我……」系统会直接处理，不用它；只有内容来自你读到的通知 / 屏幕、需要你整理后再记（「把这条消息提醒我回复」「这个取件码明天提醒我去取」）时才用。content 写成一句脱离通知也能照着办的完整待办：含对象和要点；快递 / 取餐类必须带上取件点（驿站 / 柜机 + 地址）和取件码，多个包裹合并成一条逐个列出；通知里没有的信息不要编。date yyyy-MM-dd 和 time HH:mm 可选，没说时间就不填。note 是写进这条待办「备注」的详细信息（标题写不下的都放这里）：取件码 / 取件点 / 柜号、验证码以外的订单号、屏幕或通知里读到的关键原文、联系人和电话、地址、链接、注意事项……一条一行，信息要完整照抄，不要编；只有用户明说「备注」或来源里确实有这类细节时才写，没有就不填。",
            props = {
                putJsonObject("content") { put("type", "string"); put("description", "待办标题，一句话") }
                putJsonObject("date") { put("type", "string") }
                putJsonObject("time") { put("type", "string") }
                putJsonObject("note") { put("type", "string"); put("description", "写进待办备注的详细信息，多行用换行分隔，可不填") }
            },
            required = listOf("content"),
        ),
        VoiceAgent.tool(
            "save_skill",
            "把用户反复要做的一串事存成一句话快捷指令（技能）。用户说「把这个存成快捷指令」「以后我说『下班』就帮我……」「记成一个技能」时用。name 是以后一句话叫出它的名字（2~8 个字，如「下班」「睡前」「开会模式」）；steps 写成脱离上下文也能照做的完整步骤，按顺序一步一行（可以用你有的任何能力：勿扰、音量、亮度、闹钟、打开应用、查待办……），日期用相对说法。不含密码 / 验证码。同名会覆盖。",
            props = {
                putJsonObject("name") { put("type", "string") }
                putJsonObject("steps") { put("type", "string") }
            },
            required = listOf("name", "steps"),
        ),
        VoiceAgent.tool(
            "run_skill",
            "取出一个快捷指令的步骤。用户一句话叫出了已有的快捷指令（见系统提示里的快捷指令名）时先调用它，拿到步骤后你依次办完，最后用一句话汇报做了什么。",
            props = { putJsonObject("name") { put("type", "string") } },
            required = listOf("name"),
        ),
        VoiceAgent.tool(
            "delete_skill",
            "删除一个快捷指令（用户说「删掉 / 取消 X 快捷指令」时用）。",
            props = { putJsonObject("name") { put("type", "string") } },
            required = listOf("name"),
        ),
        VoiceAgent.tool(
            "set_dnd",
            "开 / 关勿扰模式。mode：off 关闭 / priority 只响重要提醒（默认用它）/ alarms 只响闹钟 / silence 完全静音。minutes 可选：开启后多少分钟自动关闭（「勿扰一小时」= 60）。没有权限时会自动打开授权页并告诉用户。",
            props = {
                putJsonObject("mode") { put("type", "string"); put("enum", enum("off", "priority", "alarms", "silence")) }
                putJsonObject("minutes") { put("type", "integer") }
            },
            required = listOf("mode"),
        ),
        VoiceAgent.tool(
            "set_ringer",
            "切换铃声模式：normal 响铃 / vibrate 震动 / silent 静音。",
            props = { putJsonObject("mode") { put("type", "string"); put("enum", enum("normal", "vibrate", "silent")) } },
            required = listOf("mode"),
        ),
        VoiceAgent.tool(
            "set_volume",
            "调音量。stream：media 媒体（默认）/ ring 铃声 / alarm 闹钟 / call 通话；action：set（要给 percent 0~100）/ up / down / mute。",
            props = {
                putJsonObject("stream") { put("type", "string"); put("enum", enum("media", "ring", "alarm", "call")) }
                putJsonObject("action") { put("type", "string"); put("enum", enum("set", "up", "down", "mute")) }
                putJsonObject("percent") { put("type", "integer") }
            },
            required = listOf("action"),
        ),
        VoiceAgent.tool(
            "set_brightness",
            "调屏幕亮度：percent 1~100；或 auto = true 改回自动亮度。",
            props = {
                putJsonObject("percent") { put("type", "integer") }
                putJsonObject("auto") { put("type", "boolean") }
            },
        ),
        VoiceAgent.tool(
            "flashlight",
            "开 / 关手电筒。",
            props = { putJsonObject("on") { put("type", "boolean") } },
            required = listOf("on"),
        ),
        VoiceAgent.tool(
            "open_app",
            "按名字打开手机上的应用（微信、支付宝、相机、设置……）。",
            props = { putJsonObject("name") { put("type", "string") } },
            required = listOf("name"),
        ),
        VoiceAgent.tool(
            "open_settings",
            "打开系统设置的某一页（要用户自己动手切换时，如连 WLAN / 蓝牙 / 定位）。",
            props = {
                putJsonObject("page") {
                    put("type", "string")
                    put("enum", enum("wifi", "bluetooth", "nfc", "hotspot", "airplane", "display", "sound", "battery", "location", "apps", "accessibility", "date", "storage", "notifications"))
                }
            },
            required = listOf("page"),
        ),
        VoiceAgent.tool(
            "phone_action",
            "做一个系统手势：back 返回 / home 回桌面 / recents 最近任务 / notifications 拉下通知栏 / quick_settings 拉下控制中心 / lock_screen 锁屏 / screenshot 截屏 / power_menu 电源菜单。需要无障碍服务。",
            props = {
                putJsonObject("action") {
                    put("type", "string")
                    put("enum", enum("back", "home", "recents", "notifications", "quick_settings", "lock_screen", "screenshot", "power_menu"))
                }
            },
            required = listOf("action"),
        ),
        VoiceAgent.tool(
            "toggle_quick_setting",
            "点一下控制中心里的开关来切换它（WLAN、蓝牙、飞行模式、移动数据、NFC、自动旋转、热点……；手电筒 / 勿扰 / 亮度 / 音量请用专门的工具）。name 写磁贴上的名字，如「蓝牙」「WLAN」。会返回点完之后的状态；找不到会如实说。需要无障碍服务。",
            props = { putJsonObject("name") { put("type", "string") } },
            required = listOf("name"),
        ),
        VoiceAgent.tool(
            "home_list",
            "列出家里的智能设备（米家等，经 Home Assistant）及当前状态：entity_id | 名称（前面是房间）| 状态。系统提示里已经有设备目录时，控制设备不用先调它；要查当前状态 / 温湿度读数，或目录里找不到时才用。可按类型（domain）和关键词（房间名 / 设备名）筛选。",
            props = {
                putJsonObject("domain") { put("type", "string"); put("description", "设备类型：light 灯 / switch 开关插座 / climate 空调 / cover 窗帘 / fan 风扇 / media_player 音箱电视 / vacuum 扫地机 / humidifier 加湿器 / sensor 传感器（读温湿度）") }
                putJsonObject("keyword") { put("type", "string"); put("description", "房间名或设备名里包含的词，多个词用空格隔开") }
            },
        ),
        VoiceAgent.tool(
            "home_control",
            "控制家里的智能设备（灯、开关、空调、窗帘、风扇、扫地机、音箱、场景……）。选目标三种方式：① entity_id（精确设备，多个用逗号隔开）；② domain（类型）+ 可选 area（房间）——「关闭全家所有的灯」= domain=light、action=off、不给 area；「书房的灯都打开」= domain=light、area=书房；③ 只给 area（房间 / 名字关键词，不限类型）。同类型一次发出，批量要用 ②，不要自己一个个列。action：on / off / toggle / open / close / stop；set 要给 value（灯亮度 0~100、空调温度、窗帘位置 0~100、风扇风速 0~100、音量 0~100）；mode 的 value 是空调模式（cool / heat / auto / dry / fan_only / off）；场景和脚本用 entity_id + on 触发。不能控制门锁 / 报警 / 摄像头。",
            props = {
                putJsonObject("entity_id") { put("type", "string") }
                putJsonObject("domain") { put("type", "string"); put("enum", enum("light", "switch", "climate", "cover", "fan", "media_player", "vacuum", "humidifier")) }
                putJsonObject("area") { put("type", "string"); put("description", "房间名或设备名里的词，如「书房」「卧室」") }
                putJsonObject("action") { put("type", "string"); put("enum", enum("on", "off", "toggle", "open", "close", "stop", "set", "mode")) }
                putJsonObject("value") { put("type", "string") }
            },
            required = listOf("action"),
        ),
        VoiceAgent.tool(
            "list_actions",
            "列出你最近替用户办过的事（开关灯、勿扰、音量、建任务、记忆……，最近 10 条，哪些能撤销）。用户问「你刚才做了什么」「你都帮我办了什么」时用。",
        ),
        VoiceAgent.tool(
            "undo_action",
            "撤销你办过的一件事（把灯重新打开、关掉刚开的勿扰、删掉刚建的任务、音量调回去……）。用户说「撤销」「撤回刚才那个」「刚才那个不要了」「还原」时用：不填 id = 撤销最近一条能撤销的；要撤销更早的，先 list_actions 拿到 id。做完用一句话说撤销了什么。",
            props = { putJsonObject("id") { put("type", "string"); put("description", "list_actions 里方括号中的 id，可不填") } },
        ),
        VoiceAgent.tool(
            "get_location",
            "获取用户此刻大致在哪（省市区 + 街道，不含经纬度）。用户问「我在哪」，或回答需要精确到街道的位置（附近、离我多远、从这里怎么走）时用；系统提示里已经有「用户大致位置」时，问天气 / 本地信息直接按那个城市处理，不必调它。失败会说明原因（没授权 / 定位没开 / 超时）。",
        ),
        VoiceAgent.tool(
            "home_status",
            "播报家里设备的当前状态：每类设备开了几个（开着的列名字）、离线几个，全家总览还带各房间温湿度。用来回答「灯都关了吗」「客厅开着什么」「家里温度多少」「空调现在开着吗」。可按房间（area）和类型（domain）收窄；都不填 = 全家总览。",
            props = {
                putJsonObject("area") { put("type", "string"); put("description", "房间名或设备名里的词，如「客厅」") }
                putJsonObject("domain") { put("type", "string"); put("enum", enum("light", "switch", "climate", "cover", "fan", "media_player", "vacuum", "humidifier")) }
            },
        ),
        VoiceAgent.tool(
            "home_mode",
            "家庭模式：away 离家 / home 回家 / sleep 睡觉。优先触发 Home Assistant 里名字带「离家 / 回家 / 睡觉」的场景或脚本；没有时离家、睡觉按默认关掉开着的灯（离家还关空调、风扇、加湿器、播放器），回家不擅自开设备。用户说「离家模式」「我出门了」「回家模式」「晚安」「睡觉了」时用。",
            props = { putJsonObject("mode") { put("type", "string"); put("enum", enum("away", "home", "sleep")) } },
            required = listOf("mode"),
        ),
        VoiceAgent.tool(
            "home_alerts",
            "检查家里设备有没有异常：电量低、温湿度超范围、设备离线；没有异常会说「一切正常」。阈值默认电量 ≤ 20%、温度 > 30 或 < 10 度、湿度 > 75% 或 < 25%，用户指定了数值就传。定时任务里用它做「有异常才提醒」。",
            props = {
                putJsonObject("battery_below") { put("type", "number") }
                putJsonObject("temp_above") { put("type", "number") }
                putJsonObject("temp_below") { put("type", "number") }
                putJsonObject("humidity_above") { put("type", "number") }
                putJsonObject("humidity_below") { put("type", "number") }
            },
        ),
        VoiceAgent.tool(
            "create_note",
            "把一段整理好的文字存成笔记（kind=note）或写进今天的日记（kind=daily）。只在用户明确要「记成笔记 / 记下来 / 存起来」时用；content 是最终要存的完整内容。",
            props = {
                putJsonObject("content") { put("type", "string") }
                putJsonObject("kind") { put("type", "string"); put("enum", enum("note", "daily")) }
            },
            required = listOf("content"),
        ),
        VoiceAgent.tool(
            "set_alarm",
            "设一个系统闹钟（不是待办提醒）。days 为重复的星期（1=周一…7=周日），不填 = 只响一次。",
            props = {
                putJsonObject("hour") { put("type", "integer") }
                putJsonObject("minute") { put("type", "integer") }
                putJsonObject("label") { put("type", "string") }
                putJsonObject("days") { put("type", "array"); put("items", kotlinx.serialization.json.buildJsonObject { put("type", "integer") }) }
            },
            required = listOf("hour", "minute"),
        ),
        VoiceAgent.tool(
            "set_timer",
            "开始一个系统倒计时。",
            props = {
                putJsonObject("seconds") { put("type", "integer"); put("description", "总秒数") }
                putJsonObject("label") { put("type", "string") }
            },
            required = listOf("seconds"),
        ),
        VoiceAgent.tool(
            "dial",
            "打开拨号盘并填好号码（不会直接拨出）。target 是号码，或通讯录里的名字。",
            props = { putJsonObject("target") { put("type", "string") } },
            required = listOf("target"),
        ),
        VoiceAgent.tool(
            "navigate",
            "在地图应用里搜索 / 导航到一个地点。",
            props = { putJsonObject("destination") { put("type", "string") } },
            required = listOf("destination"),
        ),
        VoiceAgent.tool(
            "media_control",
            "控制正在播放的音乐 / 视频。",
            props = { putJsonObject("action") { put("type", "string"); put("enum", enum("play_pause", "play", "pause", "next", "previous")) } },
            required = listOf("action"),
        ),
    )

    val names: Set<String> = defs.mapNotNull { (it["function"] as? JsonObject)?.get("name")?.let { n -> (n as? JsonPrimitive)?.contentOrNull } }.toSet()

    /** 会改变状态、要记进动作记录的工具 */
    private val LOGGED = setOf(
        "remember", "forget", "create_task", "task_control", "save_skill", "delete_skill",
        "set_dnd", "set_ringer", "set_volume", "set_brightness", "flashlight",
        "home_control", "home_mode", "set_alarm", "set_timer", "create_note", "create_todo",
    )

    /**
     * 执行一个工具。会改变状态的办成之后记进 [AppContainer.actionLog]（能撤销的带上撤销数据）；
     * [acts] 不为空时，把能撤销的那些记录 id 收进去，回答卡片上据此显示「撤销」。
     */
    suspend fun run(container: AppContainer, name: String, args: JsonObject, acts: MutableList<String>? = null): String {
        when (name) {
            "list_actions" -> return listActions(container)
            "undo_action" -> {
                val id = args.arg("id") ?: container.actionLog.latestUndoable()?.id ?: return "没有可以撤销的动作"
                return ActionUndo.undo(container, id)
            }
        }
        if (name !in LOGGED) return exec(container, name, args)
        val ctx = container.appContext
        val log = container.actionLog
        fun rec(text: String, undoText: String = "", undo: List<String> = emptyList()) {
            val r = log.record(name, text.lines().filter { it.isNotBlank() }.joinToString("；"), if (undo.isEmpty()) "" else undoText, undo)
            if (r.undoable) acts?.add(r.id)
        }
        when (name) {
            "home_control" -> {
                val undo = mutableListOf<String>()
                val out = container.homeAssistant.control(args.arg("entity_id"), args.arg("domain"), args.arg("area"), args.arg("action").orEmpty(), args.arg("value"), undo)
                if ("：已" in out) rec(out, "把设备恢复成之前的状态", undo)
                return out
            }
            "home_mode" -> {
                val undo = mutableListOf<String>()
                val out = container.homeAssistant.mode(args.arg("mode").orEmpty(), undo)
                if ("已触发" in out || "已关闭" in out) rec(out, "把关掉的设备重新打开", undo)
                return out
            }
            "remember" -> {
                val t0 = System.currentTimeMillis()
                return container.assistantMemory.add(args.arg("text").orEmpty()).fold(
                    { item ->
                        if (item.at >= t0) rec("记住：${item.text}", "忘掉这条记忆", listOf(item.id))
                        "已记住：${item.text}"
                    },
                    { it.message ?: "没记成" },
                )
            }
            "forget" -> {
                val gone = container.assistantMemory.removeMatching(args.arg("keyword").orEmpty())
                if (gone.isEmpty()) return "记忆里没有相关的条目"
                rec("忘掉了 ${gone.size} 条记忆：" + gone.joinToString("；") { it.text }, "把忘掉的记忆记回来", gone.map { it.text })
                return "已忘掉 ${gone.size} 条：" + gone.joinToString("；") { it.text }
            }
            "create_task" -> {
                var made: AssistantTask? = null
                val out = createTask(container, args) { made = it }
                made?.let { rec("创建任务「${it.title}」：${it.whenText}", "删除这个任务", listOf(it.id)) }
                return out
            }
            "task_control" -> {
                val id = args.arg("id").orEmpty()
                val before = container.assistantTasks.get(id)
                val out = taskControl(container, args)
                if (before != null && out.startsWith("已") && !out.startsWith("已执行")) {
                    when (args.arg("action")) {
                        "pause" -> rec(out, "恢复这个任务", listOf("resume", id))
                        "resume" -> rec(out, "再把这个任务暂停", listOf("pause", id))
                        "delete" -> rec(out, "把任务恢复回来", listOf("restore", ActionUndo.taskJson(before)))
                    }
                }
                return out
            }
            "save_skill" -> {
                val n = args.arg("name").orEmpty().trim('「', '」', '"').take(12)
                val old = container.assistantSkills.state.value.firstOrNull { it.name.equals(n, ignoreCase = true) }
                val out = exec(container, name, args)
                if (out.startsWith("已存成")) rec(out.substringBefore("。"), if (old == null) "删掉这个快捷指令" else "恢复成之前的步骤", listOf(n, old?.steps.orEmpty()))
                return out
            }
            "delete_skill" -> {
                val s = container.assistantSkills.removeByName(args.arg("name").orEmpty()) ?: return "没有这个快捷指令"
                rec("删除了快捷指令「${s.name}」", "把快捷指令恢复回来", listOf(s.name, s.steps))
                return "已删除快捷指令「${s.name}」"
            }
            "set_dnd" -> {
                val before = DeviceControl.dndFilter(ctx)
                val out = exec(container, name, args)
                if (out.startsWith("已")) rec(out, "还原勿扰状态", listOfNotNull(before?.toString()))
                return out
            }
            "set_ringer" -> {
                val before = DeviceControl.ringerMode(ctx)
                val out = exec(container, name, args)
                if (out.startsWith("已切到")) rec(out, "还原铃声模式", listOfNotNull(before?.toString()))
                return out
            }
            "set_volume" -> {
                val stream = args.arg("stream") ?: "media"
                val before = DeviceControl.volumeNow(ctx, stream)
                val out = exec(container, name, args)
                if ("调到了" in out) rec(out, "还原音量", if (before == null) emptyList() else listOf(stream, before.toString()))
                return out
            }
            "set_brightness" -> {
                val before = DeviceControl.brightnessNow(ctx)
                val out = exec(container, name, args)
                if (out.startsWith("已改回") || out.startsWith("亮度调到了")) rec(out, "还原亮度", before?.let { listOf(it.first.toString(), it.second.toString()) }.orEmpty())
                return out
            }
            "flashlight" -> {
                val on = (args["on"] as? JsonPrimitive)?.contentOrNull != "false"
                val out = exec(container, name, args)
                if ("已打开" in out || "已关闭" in out) rec(out, if (on) "把手电筒关掉" else "把手电筒打开", listOf(if (on) "off" else "on"))
                return out
            }
            else -> {
                // 闹钟 / 倒计时 / 笔记：只记录，不撤销
                val out = exec(container, name, args)
                if (out.startsWith("已")) rec(out)
                return out
            }
        }
    }

    private fun listActions(container: AppContainer): String {
        val list = container.actionLog.state.value.take(10)
        if (list.isEmpty()) return "我还没有办过需要记录的事"
        val fmt = java.time.format.DateTimeFormatter.ofPattern("M月d日 HH:mm")
        return list.joinToString("\n") { r ->
            val at = LocalDateTime.ofInstant(java.time.Instant.ofEpochMilli(r.at), ZoneId.systemDefault()).format(fmt)
            "· [${r.id}] $at ${r.text}" + when {
                r.undone -> "（已撤销）"
                r.undoable -> "（可撤销：${r.undoText}）"
                else -> ""
            }
        }
    }

    private suspend fun exec(container: AppContainer, name: String, args: JsonObject): String = when (name) {
        "remember" -> container.assistantMemory.add(args.arg("text").orEmpty()).fold({ "已记住：${it.text}" }, { it.message ?: "没记成" })
        "forget" -> {
            val gone = container.assistantMemory.removeMatching(args.arg("keyword").orEmpty())
            if (gone.isEmpty()) "记忆里没有相关的条目" else "已忘掉 ${gone.size} 条：" + gone.joinToString("；") { it.text }
        }
        "create_task" -> createTask(container, args)
        "list_tasks" -> listTasks(container)
        "task_control" -> taskControl(container, args)
        "read_screen" -> readScreen(container)
        "read_notifications" -> readNotifications(container, args)
        "open_notification" -> openNotification(args)
        "copy_text" -> copyText(container, args)
        "create_todo" -> createTodo(container, args)
        "create_note" -> createNote(container, args)
        "set_alarm" -> SystemActions.setAlarm(container.appContext, args.int("hour") ?: -1, args.int("minute") ?: 0, args.arg("label"), args.ints("days"))
        "set_timer" -> SystemActions.setTimer(container.appContext, args.int("seconds") ?: 0, args.arg("label"))
        "dial" -> SystemActions.dial(container.appContext, args.arg("target").orEmpty())
        "navigate" -> SystemActions.navigate(container.appContext, args.arg("destination").orEmpty())
        "media_control" -> SystemActions.media(container.appContext, args.arg("action").orEmpty())
        "save_skill" -> container.assistantSkills.save(args.arg("name").orEmpty(), args.arg("steps").orEmpty())
            .fold({ "已存成快捷指令「${it.name}」。以后直接说「${it.name}」就会按这些步骤办。可以在 设置 → 语音助手 → 快捷指令 里查看 / 删除。" }, { it.message ?: "没存成" })
        "run_skill" -> runSkill(container, args.arg("name").orEmpty())
        "delete_skill" -> container.assistantSkills.removeByName(args.arg("name").orEmpty())?.let { "已删除快捷指令「${it.name}」" } ?: "没有这个快捷指令"
        "set_dnd" -> DeviceControl.setDnd(container.appContext, args.arg("mode").orEmpty(), args.int("minutes"))
        "set_ringer" -> DeviceControl.setRinger(container.appContext, args.arg("mode").orEmpty())
        "set_volume" -> DeviceControl.setVolume(container.appContext, args.arg("stream") ?: "media", args.arg("action").orEmpty(), args.int("percent"))
        "set_brightness" -> DeviceControl.setBrightness(container.appContext, args.int("percent"), (args["auto"] as? JsonPrimitive)?.contentOrNull == "true")
        "flashlight" -> DeviceControl.flashlight(container.appContext, (args["on"] as? JsonPrimitive)?.contentOrNull != "false")
        "open_app" -> DeviceControl.openApp(container.appContext, args.arg("name").orEmpty())
        "open_settings" -> DeviceControl.openSettings(container.appContext, args.arg("page").orEmpty())
        "phone_action" -> PhoneControl.globalAction(args.arg("action").orEmpty())
        "toggle_quick_setting" -> PhoneControl.toggleQuickSetting(args.arg("name").orEmpty())
        "home_list" -> container.homeAssistant.list(args.arg("keyword"), args.arg("domain"))
        "home_control" -> container.homeAssistant.control(args.arg("entity_id"), args.arg("domain"), args.arg("area"), args.arg("action").orEmpty(), args.arg("value"))
        "get_location" -> container.place.describe()
        "home_status" -> container.homeAssistant.status(args.arg("area"), args.arg("domain"))
        "home_mode" -> container.homeAssistant.mode(args.arg("mode").orEmpty())
        "home_alerts" -> container.homeAssistant.alerts(args.num("battery_below"), args.num("temp_above"), args.num("temp_below"), args.num("humidity_above"), args.num("humidity_below"))
        else -> "没有这个工具：$name"
    }

    private fun JsonObject.num(key: String): Double? = (this[key] as? JsonPrimitive)?.contentOrNull?.toDoubleOrNull()

    private fun runSkill(container: AppContainer, name: String): String {
        val n = name.trim().trim('「', '」')
        val list = container.assistantSkills.state.value
        val skill = list.firstOrNull { it.name.equals(n, ignoreCase = true) }
            ?: list.firstOrNull { n.isNotEmpty() && (it.name.contains(n, ignoreCase = true) || n.contains(it.name, ignoreCase = true)) }
            ?: return "没有叫「$n」的快捷指令" + if (list.isEmpty()) "" else "；现有：" + list.joinToString("、") { it.name }
        container.assistantSkills.recordUse(skill.name)
        return "快捷指令「${skill.name}」的步骤（请依次办完，办不了的步骤如实说，最后用一句话汇报）：\n${skill.steps}"
    }

    private fun createTask(container: AppContainer, args: JsonObject, onCreated: (AssistantTask) -> Unit = {}): String {
        val title = args.arg("title")?.take(20) ?: return "缺少任务名"
        val prompt = args.arg("prompt") ?: return "缺少任务指令"
        val m = Regex("^(\\d{1,2})[:：](\\d{2})").find(args.arg("time").orEmpty()) ?: return "时间要写成 HH:mm"
        val hour = m.groupValues[1].toInt()
        val minute = m.groupValues[2].toInt()
        if (hour !in 0..23 || minute !in 0..59) return "时间不对：${args.arg("time")}"
        val once = args.arg("date")?.let { runCatching { LocalDate.parse(it.take(10)) }.getOrNull() }
        val task = AssistantTask(
            id = System.currentTimeMillis().toString(),
            title = title,
            prompt = prompt,
            hour = hour,
            minute = minute,
            days = AssistantTask.maskOf(args.ints("days")),
            onceDate = once?.toString(),
            condition = args.arg("condition"),
        )
        container.assistantTasks.add(task).onFailure { return it.message ?: "没能创建" }
        onCreated(task)
        val next = TaskTime.next(task, System.currentTimeMillis())
        val nextText = next?.let { LocalDateTime.ofInstant(java.time.Instant.ofEpochMilli(it), ZoneId.systemDefault()) }
            ?.let { "${it.monthValue}月${it.dayOfMonth}日 %02d:%02d".format(it.hour, it.minute) } ?: "没有下一次"
        return "已创建任务「$title」：${task.whenText}" + (task.condition?.let { "，条件：$it" } ?: "") + "；下一次 $nextText。可以在 设置 → 语音助手 里暂停或删除。"
    }

    private fun listTasks(container: AppContainer): String {
        val list = container.assistantTasks.state.value
        if (list.isEmpty()) return "还没有助手任务"
        return list.joinToString("\n") { t ->
            val last = t.runs.firstOrNull()?.let { "；上次：${it.text.take(30)}" }.orEmpty()
            "· [${t.id}] ${t.title}｜${t.whenText}｜" + (if (t.enabled) "启用" else "已暂停") + (t.condition?.let { "｜条件：$it" } ?: "") + last
        }
    }

    private suspend fun taskControl(container: AppContainer, args: JsonObject): String {
        val id = args.arg("id") ?: return "缺少 id"
        val task = container.assistantTasks.get(id) ?: return "没有这个任务，先用 list_tasks 查"
        return when (args.arg("action")) {
            "pause" -> { container.assistantTasks.update(id) { it.copy(enabled = false) }; "已暂停「${task.title}」" }
            "resume" -> { container.assistantTasks.update(id) { it.copy(enabled = true) }; "已恢复「${task.title}」" }
            "delete" -> { container.assistantTasks.remove(id); "已删除「${task.title}」" }
            "run_now" -> {
                val r = AssistantRunner.run(container, task, System.currentTimeMillis(), manual = true)
                "已执行「${task.title}」：" + r.text.take(80)
            }
            else -> "action 只能是 pause / resume / delete / run_now"
        }.also { AssistantScheduler.reschedule(container.appContext) }
    }

    private suspend fun readScreen(container: AppContainer): String {
        val s = ScreenContext.read { jpeg -> container.ocr.recognize(jpeg).joinToString("\n") { it.text } }
            ?: return "读不到屏幕：" + ScreenContext.lastFailure.ifBlank { "原因不明" }
        return buildString {
            append("应用：${s.label}\n")
            if (!s.selection.isNullOrBlank()) append("选中的文字：${s.selection}\n")
            append("屏幕文字：\n${s.text}")
        }
    }

    private fun readNotifications(container: AppContainer, args: JsonObject): String {
        val ctx = container.appContext
        if (!com.carpe.ideashell.system.NotificationWatcher.isEnabled(ctx)) {
            return "还没有开启通知读取权限（设置 → 语音助手 → 系统权限 → 通知读取）"
        }
        com.carpe.ideashell.system.NotificationWatcher.rebindIfNeeded(ctx)
        val minutes = args.int("minutes") ?: 180
        val list = com.carpe.ideashell.system.NotificationWatcher.recent(args.arg("app"), args.arg("keyword"), minutes)
        if (list.isEmpty()) {
            return if (com.carpe.ideashell.system.NotificationWatcher.instance == null) "通知读取服务还没在运行，请在系统通知读取设置里把拾忆关掉再打开一次"
            else "最近 ${minutes.coerceIn(1, 1440)} 分钟内没有符合的通知（只能看到开启权限之后收到的）"
        }
        val now = System.currentTimeMillis()
        return list.joinToString("\n") { n ->
            val ago = ((now - n.at) / 60_000L).toInt().let { if (it < 1) "刚刚" else if (it < 60) "${it}分钟前" else "${it / 60}小时前" }
            val who = if (n.title.isNotEmpty()) n.title + "：" else ""
            "[${n.id}] $ago｜${n.app}｜$who${n.text.replace('\n', ' ').take(240)}" + (if (n.codes.isNotEmpty()) "  ⟨" + n.codes.joinToString("、") + "⟩" else "")
        }
    }

    private fun openNotification(args: JsonObject): String {
        val n = com.carpe.ideashell.system.NotificationWatcher.byId(args.int("id") ?: return "缺少 id")
            ?: return "找不到这条通知（可能已过期），先用 read_notifications 看一下"
        val pi = n.open ?: return "这条通知没有可打开的页面"
        return try {
            pi.send()
            "已打开「${n.app}」的这条通知"
        } catch (e: Exception) {
            "打不开这条通知：" + (e.message ?: "它可能已经失效")
        }
    }

    private fun copyText(container: AppContainer, args: JsonObject): String {
        val text = args.arg("text") ?: return "没有要复制的内容"
        val cm = container.appContext.getSystemService(android.content.ClipboardManager::class.java)
        return try {
            cm.setPrimaryClip(android.content.ClipData.newPlainText("拾忆", text))
            "已复制：" + (if (text.length > 24) text.take(24) + "…" else text)
        } catch (e: Exception) {
            "复制失败：" + (e.message ?: "系统不让后台写剪贴板")
        }
    }

    private suspend fun createTodo(container: AppContainer, args: JsonObject): String {
        val content = args.arg("content") ?: return "没有待办内容"
        val date = args.arg("date")?.let { runCatching { LocalDate.parse(it) }.getOrNull() }
        val time = args.arg("time")?.let { runCatching { java.time.LocalTime.parse(it) }.getOrNull() }
        val schedule = when {
            date != null -> com.carpe.ideashell.core.capture.CaptureSchedule(date, time)
            time != null -> {
                val now = LocalDateTime.now()
                com.carpe.ideashell.core.capture.CaptureSchedule(if (time.isAfter(now.toLocalTime())) now.toLocalDate() else now.toLocalDate().plusDays(1), time)
            }
            else -> null
        }
        val note = args.arg("note")
        container.captures.submitText(content, CaptureKind.TODO, "voice", schedule = schedule, note = note) ?: return "没能记成待办"
        val whenText = schedule?.let { " · ${it.date.monthValue}月${it.date.dayOfMonth}日" + (it.time?.let { t -> " %02d:%02d".format(t.hour, t.minute) } ?: "") }.orEmpty()
        // 没连接滴答时待办建在闪念贝壳里，那边没有备注栏：如实告诉模型，别让它说「备注已写入」
        val noteText = when {
            note == null -> ""
            container.credentials.didaToken.isNullOrBlank() -> "（没连接滴答清单，备注没法写入，只记了标题）"
            else -> "（备注已写入：" + note.replace('\n', ' ').take(40) + "）"
        }
        return "已记成待办：${content.take(40)}$whenText$noteText"
    }

    private suspend fun createNote(container: AppContainer, args: JsonObject): String {
        val content = args.arg("content") ?: return "没有要存的内容"
        val kind = if (args.arg("kind") == "daily") CaptureKind.DAILY else CaptureKind.NOTE
        val ok = container.captures.submitText(content, kind, "voice") != null
        return if (ok) (if (kind == CaptureKind.DAILY) "已写进今天的日记" else "已存成笔记") else "没能保存（稍后会自动重试 / 请检查连接）"
    }
}
