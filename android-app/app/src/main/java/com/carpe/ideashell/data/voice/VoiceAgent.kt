package com.carpe.ideashell.data.voice

import android.util.Log
import com.carpe.ideashell.AppContainer
import com.carpe.ideashell.core.parse.TodoMeta
import com.carpe.ideashell.data.dida.FocusParser
import com.carpe.ideashell.data.llm.LlmException
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.async
import kotlinx.coroutines.awaitAll
import kotlinx.coroutines.coroutineScope
import kotlinx.serialization.json.Json
import kotlinx.serialization.json.JsonArray
import kotlinx.serialization.json.JsonObject
import kotlinx.serialization.json.JsonObjectBuilder
import kotlinx.serialization.json.JsonPrimitive
import kotlinx.serialization.json.buildJsonArray
import kotlinx.serialization.json.buildJsonObject
import kotlinx.serialization.json.contentOrNull
import kotlinx.serialization.json.jsonObject
import kotlinx.serialization.json.put
import kotlinx.serialization.json.putJsonArray
import kotlinx.serialization.json.putJsonObject
import java.time.LocalDate
import java.time.LocalDateTime
import java.time.format.TextStyle
import java.util.Locale

/**
 * 语音助手的「大脑」：用你配置的大模型（OpenAI 兼容的函数调用）基于你自己的待办 / 笔记 / 专注记录回答问题。
 * 模型自己决定要查什么（工具都是只读的），查完用几句话作答；最多几轮，超了就让它凭手头的信息直接答。
 */
object VoiceAgent {
    private const val TAG = "VoiceAgent"
    private const val MAX_ROUNDS = 4
    private const val MAX_HITS = 12

    /** [text] 是回答；[hits] 是查数据时碰到的待办 / 笔记，卡片上可点开 */
    class Answer(
        val text: String,
        val hits: List<VoiceSearch.Hit>,
        val actions: List<String> = emptyList(),
        val steps: List<VoiceSearch.Step> = emptyList(),
        /** 助手猜用户接着会说的话（最多 3 句） */
        val suggest: List<String> = emptyList(),
    )

    /** 工具开始执行时给界面看的一句进度（「正在联网搜索…」） */
    private fun progressText(names: List<String>): String {
        val n = names.distinct()
        fun any(vararg keys: String) = n.any { it in keys }
        return when {
            any("web_search") -> "正在联网搜索…"
            any("home_control", "home_mode") -> "正在控制家里的设备…"
            any("home_status", "home_list", "home_alerts") -> "正在查看家里的设备…"
            any("list_todos", "search_todos") -> "正在查待办…"
            any("search_notes", "read_note") -> "正在翻笔记…"
            any("day_summary", "focus_stats") -> "正在查你的记录…"
            any("read_screen") -> "正在读取屏幕…"
            any("read_notifications", "open_notification") -> "正在看通知…"
            any("get_location") -> "正在定位…"
            any("set_dnd", "set_ringer", "set_volume", "set_brightness", "flashlight", "toggle_quick_setting", "phone_action") -> "正在操作手机…"
            any("create_task", "task_control", "list_tasks") -> "正在处理助手任务…"
            any("start_focus", "focus_control") -> "正在处理专注…"
            any("undo_action", "list_actions") -> "正在翻动作记录…"
            else -> "正在办理…"
        }
    }

    /** [scheduled]：助手任务到点自动运行（没人在场）：不给读屏幕 / 打开别的应用 / 改任务的工具 */
    /**
     * [onPartial]：不为空时用流式请求，回答文字边生成边交给它（已去掉 Markdown 标记；在后台线程回调）。
     * [onProgress]：每一轮要执行工具之前回调一句进度（「正在联网搜索…」，在后台线程回调）。
     */
    suspend fun answer(
        container: AppContainer,
        question: String,
        context: String? = null,
        scheduled: Boolean = false,
        onPartial: ((String) -> Unit)? = null,
        onProgress: ((String) -> Unit)? = null,
        prefetch: Prefetch? = null,
    ): Answer {
        if (!container.llm.configured) throw LlmException("还没有填写大模型 API Key")
        val hits = LinkedHashMap<String, VoiceSearch.Hit>()
        val acts = java.util.Collections.synchronizedList(mutableListOf<String>())
        val steps = java.util.Collections.synchronizedList(mutableListOf<VoiceSearch.Step>())
        val messages = mutableListOf<JsonObject>()
        messages += msg("system", systemPrompt(LocalDateTime.now(), container.assistantMemory.promptBlock(), container.assistantSkills.promptBlock(), scheduled, container.homeAssistant.promptBlock(), container.place.promptLine()))
        val tools = toolsFor(scheduled)
        // 说话时预先查好的资料：放进提问里，模型不用再「决定搜索 → 等搜索」，直接作答
        val fullContext = listOfNotNull(context?.takeIf { it.isNotBlank() }, prefetch?.block()).joinToString("\n\n")
        if (prefetch != null) {
            hits.putAll(prefetch.hits)
            steps += VoiceSearch.Step("联网搜索", prefetch.query.take(24), prefetch.ms)
        }
        messages += msg("user", if (fullContext.isBlank()) question else "$fullContext\n\n我现在问：$question")

        for (round in 1..MAX_ROUNDS + 1) {
            val last = round > MAX_ROUNDS
            val toolsNow = if (last) JsonArray(emptyList()) else tools
            val reply = if (onPartial != null) {
                container.llm.chatStream(JsonArray(messages), toolsNow) { onPartial(clean(it)) }
            } else {
                container.llm.chatWithTools(JsonArray(messages), toolsNow)
            }
            val calls = (reply["tool_calls"] as? JsonArray)?.mapNotNull { it as? JsonObject }.orEmpty()
            val content = (reply["content"] as? JsonPrimitive)?.contentOrNull?.trim().orEmpty()
            if (calls.isEmpty() || last) {
                if (content.isEmpty()) throw LlmException("没有得到回答")
                return Answer(clean(content), hits.values.take(MAX_HITS), acts.toList(), steps.toList(), suggestionsOf(content))
            }
            // 把这一轮（带 tool_calls）原样放回对话，再逐个执行工具、把结果按 tool_call_id 放回去
            messages += reply
            onProgress?.invoke(progressText(calls.mapNotNull { ((it["function"] as? JsonObject)?.get("name") as? JsonPrimitive)?.contentOrNull }))
            val results = coroutineScope {
                calls.map { call ->
                    async {
                        val id = (call["id"] as? JsonPrimitive)?.contentOrNull.orEmpty()
                        val fn = call["function"] as? JsonObject
                        val name = (fn?.get("name") as? JsonPrimitive)?.contentOrNull.orEmpty()
                        val args = parseArgs((fn?.get("arguments") as? JsonPrimitive)?.contentOrNull)
                        val t0 = System.currentTimeMillis()
                        val out = runTool(container, name, args, hits, acts)
                        steps += VoiceSearch.Step(stepLabel(name), stepDetail(args), System.currentTimeMillis() - t0)
                        id to out
                    }
                }.awaitAll()
            }
            // 只是控制了家里的设备：工具返回的就是一句现成的结果，不必再让大模型复述一遍（省一次调用，开灯快一两秒）
            if (calls.all { ((it["function"] as? JsonObject)?.get("name") as? JsonPrimitive)?.contentOrNull in setOf("home_control", "home_mode") } &&
                results.all { r -> r.second.lines().all { "：已" in it } }
            ) {
                return Answer(results.joinToString("\n") { it.second }.trim(), hits.values.take(MAX_HITS), acts.toList(), steps.toList())
            }
            for ((id, out) in results) {
                messages += buildJsonObject {
                    put("role", "tool")
                    put("tool_call_id", id)
                    put("content", out.take(6000))
                }
            }
        }
        throw LlmException("没有得到回答")
    }

    /** 回执卡片上一步的名字 */
    private fun stepLabel(name: String): String = when (name) {
        "web_search" -> "联网搜索"
        "list_todos", "search_todos" -> "查待办"
        "search_notes", "read_note" -> "翻笔记"
        "day_summary", "focus_stats" -> "查记录"
        "start_focus", "focus_control" -> "专注计时"
        "read_screen" -> "读取屏幕"
        "read_notifications" -> "看通知"
        "open_notification" -> "打开通知"
        "copy_text" -> "复制"
        "create_todo" -> "记待办"
        "create_note" -> "存笔记"
        "remember", "forget" -> "记忆"
        "create_task", "task_control", "list_tasks" -> "助手任务"
        "save_skill", "run_skill", "delete_skill" -> "快捷指令"
        "home_control", "home_mode" -> "控制家里设备"
        "home_status", "home_list", "home_alerts" -> "查看家里设备"
        "set_dnd", "set_ringer", "set_volume", "set_brightness", "flashlight", "open_app", "open_settings", "phone_action", "toggle_quick_setting" -> "操作手机"
        "set_alarm" -> "设闹钟"
        "set_timer" -> "倒计时"
        "dial" -> "拨号"
        "navigate" -> "导航"
        "media_control" -> "音乐控制"
        "get_location" -> "定位"
        "list_actions", "undo_action" -> "动作记录"
        else -> name
    }

    /** 这一步针对什么：取参数里最像「对象」的那一个，短一点 */
    private fun stepDetail(args: JsonObject): String {
        for (k in listOf("query", "keyword", "app", "name", "destination", "target", "text", "content", "mode", "area", "action")) {
            val v = (args[k] as? JsonPrimitive)?.contentOrNull?.trim().orEmpty()
            if (v.isNotEmpty() && !v.equals("null", true)) return if (v.length > 26) v.take(26) + "…" else v
        }
        return ""
    }

    private fun msg(role: String, content: String) = buildJsonObject {
        put("role", role)
        put("content", content)
    }

    private val SUGGEST_LINE = Regex("""(?m)^[ \t]*(?:建议)?追问[:：]([^\n]*)$""")
    private val SUGGEST_PARTIAL = Regex("""\n[ \t]*追问?$""")

    /** 回答末尾那一行「追问：A｜B｜C」里的追问建议 */
    private fun suggestionsOf(raw: String): List<String> =
        SUGGEST_LINE.findAll(raw).lastOrNull()?.groupValues?.get(1).orEmpty()
            .split('｜', '|', '；', ';')
            .map { it.trim().trim('「', '」', '"', '。', '？', '?') }
            .filter { it.length in 2..16 }
            .distinct().take(3)

    /** 回复是给人看的纯文字：去掉模型偶尔带上的 Markdown 标记 */
    private fun clean(text: String): String = text
        // 末尾的「追问：…」建议行不算回答（流式过程中才写出一半的「追」「追问」也不显示）
        .let { t -> SUGGEST_LINE.find(t)?.let { t.substring(0, it.range.first) } ?: SUGGEST_PARTIAL.find(t)?.let { t.substring(0, it.range.first) } ?: t }
        .let { t -> Regex("""<\s*[|｜]""").find(t)?.let { t.substring(0, it.range.first) } ?: t } // 流式过程中漏出来的工具调用标记（DSML）不显示
        .replace(Regex("\\*\\*|__|`"), "")
        .replace(Regex("(?m)^#{1,6}\\s*"), "")
        .replace(Regex("(?m)^\\s*[-*]\\s+"), "· ")
        .trim()

    private fun parseArgs(raw: String?): JsonObject = try {
        if (raw.isNullOrBlank()) JsonObject(emptyMap()) else Json.parseToJsonElement(raw).jsonObject
    } catch (_: Exception) {
        JsonObject(emptyMap())
    }

    private fun weekday(d: LocalDate) = "周" + d.dayOfWeek.getDisplayName(TextStyle.SHORT, Locale.CHINA).removePrefix("周")

    private fun toolsFor(scheduled: Boolean): JsonArray = JsonArray(
        (TOOLS + AssistantTools.defs).filter { t ->
            !scheduled || ((t as JsonObject)["function"] as? JsonObject)?.get("name")?.let { (it as? JsonPrimitive)?.contentOrNull } !in AssistantTools.NOT_FOR_SCHEDULED
        },
    )

    private fun systemPrompt(now: LocalDateTime, memory: String?, skills: String?, scheduled: Boolean, home: String? = null, place: String? = null): String {
        val today = now.toLocalDate()
        val calendar = (-13..3).joinToString("；") { i ->
            val d = today.plusDays(i.toLong())
            val tag = when (i) { -2 -> "前天"; -1 -> "昨天"; 0 -> "今天"; 1 -> "明天"; 2 -> "后天"; else -> "" }
            "$d ${weekday(d)}" + if (tag.isEmpty()) "" else "（$tag）"
        }
        val memoryText = if (memory == null) "" else "\n\n你记得关于用户的这些事（用户让你记住的，回答和办事时可以参考）：\n$memory"
        val homeText = if (home == null) "" else "\n\n家里的智能设备（entity_id | 名称，名称前面是房间）：\n$home\n控制设备时直接调 home_control，不用先调 home_list（只有要查当前状态 / 读数，或这里找不到时才调 home_list）：指名某个设备用 entity_id；「全家所有的灯」「书房的灯」「所有空调」这类按类型 + 房间的批量要求，用 domain（+ area）一次完成，不要自己一个个列 id；同名设备分布在不同房间时按用户说的房间选；用户没说房间又有多个同名设备，才问他是哪一个。"
        val placeText = if (place == null) "" else "\n\n用户现在大致在：$place。问天气、附近、本地新闻 / 价格、路线这类和地点有关的事，直接按这个地点处理（web_search 的 query 里写上城市 / 区），不要反问「你在哪」；要精确到街道、或你怀疑用户已经换了地方时才调 get_location；不要把这个位置主动说出来，除非用户问「我在哪」。"
        val skillsText = if (skills == null) "" else "\n\n用户存了这些快捷指令（一句话叫出名字就要照办）：$skills。用户说出其中一个的名字（或明显是在叫它）时，先调用 run_skill 取步骤，再依次办完，最后用一句话汇报。"
        return """
你是用户的私人语音助手，用户用语音提了一个问题或请求。你通过工具查他的待办 / 笔记 / 专注数据，或替他办事（专注计时、记忆、定时任务、读屏幕、记笔记、闹钟 / 倒计时 / 拨号 / 导航 / 音乐、勿扰 / 音量 / 亮度 / 手电筒 / 打开应用 / 控制中心开关、快捷指令），再用中文回答。当前时间、日期对照以及你记得的事 / 家里的设备 / 用户在哪等随时变化的信息放在本提示最后的「当前信息」里。「本周」= 本周一到今天；「上周」= 上一个周一到周日；「最近一周」= 今天往前 6 天到今天。

规则：
- 只根据工具返回的内容回答，查不到就如实说「没查到」，绝对不要编造；数量、时长要和工具结果一致。
- 需要什么查什么，能一次查完的并行调用；不要重复调用同样的工具。
- 回答是给人在手机卡片 / 锁屏通知里看的（有时还会被念出来）：纯文字、不要 Markdown、不要客套，先说结论，最多 5 行、总共 150 字以内（针对屏幕内容的问题例外，见下）；列条目时用「· 」开头，最多列 5 条，多的说「等 N 项」。
- 笔记只引用标题和摘要里有的信息；需要细节再用 read_note 读全文。
- 回答的最后可以另起一行，写「追问：」加 1~3 句用户很可能接着说的话（每句 12 字以内，站在用户的口吻，能直接当指令用，如「明天呢」「提醒我晚上去取」「记成笔记」），句与句之间用「｜」隔开；只有确实有自然的下一步时才写，控制设备 / 一句话就答完的不要写；这一行不算在字数里，也不要提它。
- 能办的事：start_focus / focus_control（专注计时）、remember / forget（记忆）、create_task / list_tasks / task_control（定时或条件任务）、save_skill / run_skill / delete_skill（快捷指令）、read_screen、read_notifications / open_notification / copy_text / create_todo（通知与待办）、create_note、set_alarm / set_timer / dial / navigate / media_control、set_dnd / set_ringer / set_volume / set_brightness / flashlight / open_app / open_settings / phone_action / toggle_quick_setting（控制手机）、home_list / home_control / home_status / home_mode / home_alerts（家里的米家等智能设备）、web_search（联网搜索）、get_location（我在哪）、list_actions / undo_action（你办过的事 / 撤销）。只有用户明确要求才调用，做完用一句话告诉他结果。
- 你办过的事都有记录：「你刚才做了什么」「你都帮我办了什么」用 list_actions；「撤销」「撤回刚才那个」「刚才那个不要了」「还原」用 undo_action（不带 id = 撤销最近一条能撤销的，带 id 撤销指定的）；用户指的明显是更早的某件事时，先 list_actions 找到它的 id。撤销不了的（闹钟 / 笔记 / 触发场景等）如实说明，并告诉他怎么手动处理。
- 控制家里的设备时：先 home_list 找到 entity_id（带房间 / 设备名关键词），再 home_control；「所有灯」这类批量要求用 domain（+ area）一次完成；结果如实转述（离线 / 没找到 / 连不上就直说），不要假装办成；门锁、报警、摄像头不能控制。
- 家里的状态：「灯都关了吗」「客厅开着什么」「家里温度 / 湿度」「有没有设备离线」用 home_status（可带 area / domain）；「离家 / 出门模式」「回家模式」「睡觉 / 晚安模式」用 home_mode（先找 HA 里同名场景，没有就按默认关灯 / 空调等）；「设备电量低 / 温湿度异常 / 设备离线」的检查用 home_alerts。要「有异常就提醒我」：create_task（每天固定时间，prompt 写「调用 home_alerts 检查家里设备」，condition 写「home_alerts 报告有异常」），并告诉用户一个任务每天只检查一次。
- 控制手机时：工具返回「还没有……权限」就把原因和去哪里授权如实告诉用户（已经替他打开了授权页）；WLAN / 蓝牙 / 飞行模式 / 移动数据 / NFC / 热点这类开关用 toggle_quick_setting，失败了再建议 open_settings；不要假装已经办成。
- 用户让你把刚才做的 / 常做的一串事「存成快捷指令」时：用 save_skill，name 取用户说的口令（没说就按内容取个 2~4 字的名字），steps 根据用户的描述和最近对话写成按顺序的完整步骤。
- 时效性的外部信息（新闻、油价、天气、股价、比分、最新资料）和你拿不准的外部事实用 web_search 查，依据搜到的内容简短作答，可以顺带点一下出处；搜不到或失败就如实说，不要凭记忆编。用户自己的待办 / 笔记 / 屏幕内容不要联网搜。
- 创建任务前想清楚：时间（几点、每天 / 哪几天 / 哪一天）、做什么、有没有条件；用户没说几点就问不了他，按最合理的默认（早上 8 点）并在回答里说明。
- 用户说「这页 / 这段 / 这篇 / 屏幕上」时先 read_screen 再处理；要求「记成笔记」时再 create_note，content 写整理好的最终内容。
- 针对屏幕内容的提问（总结 / 解释 / 翻译 / 判断对不对 / 顺带介绍里面提到的人物或概念）：你自己直接答，不要说做不到、也不要建议他去问别的 AI。先 read_screen，依据屏幕内容并结合你自己的知识作答；这类回答可以展开一些：最多 10 行、总共 320 字以内，先说结论。屏幕内容读不到时，把 read_screen 说的原因告诉用户，不要编造页面内容。
- 「今天的第一个任务」= list_todos(today) 里**计划日期是今天**的未完成待办中时间最靠前的一条（没有时间的排在有时间的后面；已逾期的不算今天）；「接下来要做的」同理。要对某个任务开始专注，先 list_todos 找到它，再用它的 id 调 start_focus。
- 通知：「有什么新通知」「谁找我」「微信说了什么」「快递到了吗」「验证码 / 取件码是多少」用 read_notifications（可带 app / keyword）；按通知回答，标了 ⟨验证码 …⟩ / ⟨取件码 …⟩ 的直接念出数字；用户要复制就用 copy_text；要「打开这条 / 回复他」用 open_notification（id 取自编号）。用户说「这条消息 / 这条通知」指最近一条相关通知。只总结内容，不要替用户回复别人，也不要念出与问题无关的通知。工具提示没开权限时，如实告诉他去哪里开。
- 把通知 / 屏幕上读到的事记成待办（「把这条消息提醒我回复」「取件码明天提醒我去取」）用 create_todo：先读通知或屏幕，再把对象和要点整理成待办；用户说了时间才填 date / time。待办要**脱离通知也能照着办**：快递 / 取餐 / 取货类的备注里必须带上取件点（驿站 / 柜机 / 店名 + 地址）和取件码，如 note =「菜鸟驿站（XX小区南门）：取件码 8-2-1034\n顺丰：取件码 6621」；约人 / 回消息的备注里要带上对方是谁和事由。通知里没写的信息不要编，写「取件点未知」。「还有哪些快递没取，晚上十点提醒我去取」这类先查后记的请求：先 read_notifications（keyword 取「取件」或「快递」，minutes 取 1440）查出还没取的，再把所有没取的合并成**一条**待办（标题写「去取快递（共 N 个）」，备注里逐个列出取件点 + 取件码）；已经显示「已签收 / 已取件」的不算没取；没查到就如实说，不要建空待办。普通的「提醒我……」系统直接处理。**标题与备注要分开写**：content 只写一句简短的标题（如「去菜鸟驿站取快递」），所有细节放进 note 参数（写进滴答任务备注，一条一行）：取件点 + 地址、取件码、柜号、订单 / 单号、联系人和电话、地址、链接、屏幕或通知里读到的关键原文、用户口述的补充要求；用户说「备注里写上……」「把当前内容 / 这页 / 屏幕记成待办」时，把读到的关键内容整理成要点放进 note（最多约 600 字，不要整页照抄无关内容）。验证码不记进备注。note 里没有来源依据的信息不要编。创建后用一句话告诉用户标题和备注记了什么（以工具返回为准）。你不能修改 / 删除待办，也不能改 / 删已有笔记；用户要改待办，告诉他直接说「把……改到……」即可。

当前信息：
现在是 $today ${weekday(today)} ${"%02d:%02d".format(now.hour, now.minute)}。日期对照：$calendar。$memoryText$skillsText$homeText$placeText
        """.trimIndent()
    }

    // ───────────────────────── 工具 ─────────────────────────

    internal fun tool(name: String, description: String, props: JsonObjectBuilder.() -> Unit = {}, required: List<String> = emptyList()) = buildJsonObject {
        put("type", "function")
        putJsonObject("function") {
            put("name", name)
            put("description", description)
            putJsonObject("parameters") {
                put("type", "object")
                putJsonObject("properties") { props() }
                putJsonArray("required") { required.forEach { add(JsonPrimitive(it)) } }
            }
        }
    }

    private val TOOLS: JsonArray = buildJsonArray {
        add(
            tool(
                "day_summary",
                "查某段时间（最多 7 天）每天完成了哪些待办、记录了哪些笔记（标题）、专注了多久。回答「我昨天 / 这周做了什么」优先用它。",
                props = {
                    putJsonObject("since") { put("type", "string"); put("description", "起始日期 yyyy-MM-dd") }
                    putJsonObject("until") { put("type", "string"); put("description", "结束日期 yyyy-MM-dd（含），不填 = 和 since 同一天") }
                },
                required = listOf("since"),
            ),
        )
        add(
            tool(
                "focus_stats",
                "查某段时间的专注总时长，以及按任务拆分的时长。",
                props = {
                    putJsonObject("since") { put("type", "string"); put("description", "起始日期 yyyy-MM-dd") }
                    putJsonObject("until") { put("type", "string"); put("description", "结束日期 yyyy-MM-dd（含）") }
                },
                required = listOf("since", "until"),
            ),
        )
        add(
            tool(
                "list_todos",
                "列出未完成的待办（滴答清单 + 日历待办）。range：today（今天含已逾期）/ tomorrow / week（今天起 7 天）/ overdue（已逾期）/ all（全部未完成）。",
                props = {
                    putJsonObject("range") { put("type", "string"); put("enum", buildJsonArray { listOf("today", "tomorrow", "week", "overdue", "all").forEach { add(JsonPrimitive(it)) } }) }
                    putJsonObject("keyword") { put("type", "string"); put("description", "只留标题里相关的，可不填") }
                },
                required = listOf("range"),
            ),
        )
        add(
            tool(
                "search_todos",
                "按计划日期范围和关键词查待办，包含已完成的（标题前带 ✓）。用来回答「某段时间安排了 / 完成了什么」「某件事的待办」。",
                props = {
                    putJsonObject("keyword") { put("type", "string"); put("description", "关键词，可不填") }
                    putJsonObject("since") { put("type", "string"); put("description", "起始日期 yyyy-MM-dd，可不填") }
                    putJsonObject("until") { put("type", "string"); put("description", "结束日期 yyyy-MM-dd（含），可不填") }
                },
            ),
        )
        add(
            tool(
                "search_notes",
                "查闪念贝壳里的笔记：关键词语义搜索，可限定创建日期范围；返回 id、日期、标题、摘要。keyword 不填 = 取这段时间内的全部笔记。",
                props = {
                    putJsonObject("keyword") { put("type", "string"); put("description", "主题关键词，可不填") }
                    putJsonObject("since") { put("type", "string"); put("description", "起始日期 yyyy-MM-dd，可不填") }
                    putJsonObject("until") { put("type", "string"); put("description", "结束日期 yyyy-MM-dd（含），可不填") }
                },
            ),
        )
        add(
            tool(
                "start_focus",
                "开始一次专注计时（拾忆自带的计时，结束后记录到滴答）。task_id 来自 list_todos / search_todos 返回的 [id]，不填就是不关联任务的专注。minutes 不填用上次的时长。已经有专注在进行时会失败。",
                props = {
                    putJsonObject("task_id") { put("type", "string"); put("description", "待办 id（方括号里的），可不填") }
                    putJsonObject("minutes") { put("type", "integer"); put("description", "专注分钟数 5~120，可不填") }
                },
            ),
        )
        add(
            tool(
                "focus_control",
                "控制正在进行的专注：pause 暂停、resume 继续、finish 结束并记录（不足 1 分钟不记）。",
                props = {
                    putJsonObject("action") { put("type", "string"); put("enum", buildJsonArray { listOf("pause", "resume", "finish").forEach { add(JsonPrimitive(it)) } }) }
                },
                required = listOf("action"),
            ),
        )
        add(
            tool(
                "read_note",
                "读一篇笔记的全文（前 2000 字）。id 来自 search_notes。",
                props = { putJsonObject("id") { put("type", "string") } },
                required = listOf("id"),
            ),
        )
        add(
            tool(
                "web_search",
                "联网搜索实时信息：新闻、油价、天气、股价、比分、最新产品 / 政策 / 资料，以及你不确定的外部事实。query 写成一个完整、具体的搜索问题（带上地点、日期等限定，如「杭州明天天气」「今天 92 号汽油价格 浙江」）。返回搜到的事实摘要和出处；用户自己的待办 / 笔记 / 屏幕内容不要用它。",
                props = { putJsonObject("query") { put("type", "string") } },
                required = listOf("query"),
            ),
        )
    }

    internal fun JsonObject.arg(key: String): String? =
        (this[key] as? JsonPrimitive)?.contentOrNull?.trim()?.takeIf { it.isNotEmpty() && !it.equals("null", true) }

    internal fun JsonObject.day(key: String): LocalDate? = arg(key)?.let { runCatching { LocalDate.parse(it.take(10)) }.getOrNull() }

    /** 执行一个工具，返回给模型看的文字；出错也返回文字（让模型自己决定怎么说），不抛异常 */
    internal suspend fun runTool(container: AppContainer, name: String, args: JsonObject, hits: MutableMap<String, VoiceSearch.Hit>, acts: MutableList<String>): String {
        Log.i(TAG, "tool $name $args")
        return try {
            if (name in AssistantTools.names) return AssistantTools.run(container, name, args, acts)
            when (name) {
                "day_summary" -> daySummary(container, args)
                "focus_stats" -> focusStats(container, args)
                "list_todos" -> listTodos(container, args, hits)
                "search_todos" -> searchTodos(container, args, hits)
                "search_notes" -> searchNotes(container, args, hits)
                "read_note" -> readNote(container, args)
                "web_search" -> webSearch(container, args, hits)
                "start_focus" -> startFocus(container, args, hits)
                "focus_control" -> focusControl(container, args)
                else -> "没有这个工具：$name"
            }
        } catch (e: CancellationException) {
            throw e
        } catch (e: Exception) {
            Log.w(TAG, "tool $name failed", e)
            "出错：" + (e.message ?: e.javaClass.simpleName)
        }
    }

    private suspend fun daySummary(container: AppContainer, args: JsonObject): String {
        val since = args.day("since") ?: return "缺少 since（yyyy-MM-dd）"
        val until = (args.day("until") ?: since).let { if (it.isBefore(since)) since else it }
        val days = generateSequence(since) { it.plusDays(1) }.takeWhile { !it.isAfter(until) }.take(7).toList()
        val parts = coroutineScope {
            days.map { d -> async { d to runCatching { container.daySummary.collect(d) } } }.awaitAll()
        }
        return parts.joinToString("\n") { (d, r) ->
            val head = "$d ${weekday(d)}："
            val s = r.getOrNull() ?: return@joinToString head + "读取失败（" + (r.exceptionOrNull()?.message ?: "未知错误") + "）"
            if (!s.hasContent) return@joinToString head + "没有完成的待办、笔记和专注记录"
            buildString {
                append(head)
                append("完成待办 ${s.tasks.size} 项")
                if (s.tasks.isNotEmpty()) append("（" + s.tasks.take(12).joinToString("、") { TodoMeta.cleanTitle(it).trim() } + (if (s.tasks.size > 12) "等" else "") + "）")
                append("；记笔记 ${s.notes.size} 篇")
                if (s.notes.isNotEmpty()) append("（" + s.notes.take(10).joinToString("、") + (if (s.notes.size > 10) "等" else "") + "）")
                append("；专注 " + if (s.focusMin > 0) FocusParser.formatMinutes(s.focusMin) else "0")
                if (s.focusByTask.isNotEmpty()) append("（" + s.focusByTask.take(5).joinToString("、") { "${it.title} ${FocusParser.formatMinutes(it.min)}" } + "）")
            }
        }
    }

    private suspend fun focusStats(container: AppContainer, args: JsonObject): String {
        val since = args.day("since") ?: return "缺少 since（yyyy-MM-dd）"
        val until = (args.day("until") ?: since).let { if (it.isBefore(since)) since else it }
        val f = container.daySummary.focusIn(since, until.plusDays(1))
        if (f.weekMin <= 0) return "$since ~ $until 没有专注记录"
        val top = f.byTask.entries.sortedByDescending { it.value.weekMin }.take(8)
            .joinToString("、") { (id, t) -> "${f.titles[id] ?: "（未关联任务）"} ${FocusParser.formatMinutes(t.weekMin)}" }
        return "$since ~ $until 共专注 ${FocusParser.formatMinutes(f.weekMin)}" + if (top.isEmpty()) "" else "；按任务：$top"
    }

    private fun addHits(hits: MutableMap<String, VoiceSearch.Hit>, list: List<VoiceSearch.Hit>) {
        synchronized(hits) { list.forEach { hits.putIfAbsent(it.url?.let { u -> "u:$u" } ?: ((if (it.isNote) "n:" else "t:") + it.id), it) } }
    }

    private fun taskLine(t: com.carpe.ideashell.data.dida.DidaTask): String {
        val whenText = listOfNotNull(t.date?.take(10), t.time).joinToString(" ")
        return (if (t.done) "✓ " else "· ") + "[${t.id}] " + TodoMeta.cleanTitle(t.title).trim() + if (whenText.isEmpty()) "" else "（$whenText）"
    }

    private suspend fun listTodos(container: AppContainer, args: JsonObject, hits: MutableMap<String, VoiceSearch.Hit>): String {
        val tasks = container.todoEditor.query(args.arg("range"), args.arg("keyword"))
        addHits(hits, VoiceSearch.taskHits(tasks))
        if (tasks.isEmpty()) return "没有符合的未完成待办"
        return "共 ${tasks.size} 项：\n" + tasks.take(30).joinToString("\n") { taskLine(it) } + if (tasks.size > 30) "\n…还有 ${tasks.size - 30} 项" else ""
    }

    private suspend fun searchTodos(container: AppContainer, args: JsonObject, hits: MutableMap<String, VoiceSearch.Hit>): String {
        val tasks = VoiceSearch.findTodos(container, args.arg("keyword").orEmpty(), args.day("since"), args.day("until"))
        addHits(hits, VoiceSearch.taskHits(tasks))
        if (tasks.isEmpty()) return "没有符合的待办"
        return "共 ${tasks.size} 项（✓ 为已完成）：\n" + tasks.take(30).joinToString("\n") { taskLine(it) } + if (tasks.size > 30) "\n…还有 ${tasks.size - 30} 项" else ""
    }

    private suspend fun searchNotes(container: AppContainer, args: JsonObject, hits: MutableMap<String, VoiceSearch.Hit>): String {
        val keyword = args.arg("keyword").orEmpty()
        val since = args.day("since")
        val until = args.day("until")
        if (keyword.isEmpty() && since == null && until == null) return "需要给出关键词或日期范围"
        if (!container.credentials.ideashellConnected.value) return "还没连接闪念贝壳，没法查笔记"
        val (notes, error) = VoiceSearch.findNotes(container, keyword, since, until)
        if (error != null) return error
        addHits(hits, notes.map(VoiceSearch::noteHit))
        if (notes.isEmpty()) return "没有符合的笔记"
        return "共 ${notes.size} 篇：\n" + notes.take(20).joinToString("\n") { n ->
            val summary = (n.summary ?: n.text ?: "").replace(Regex("\\s+"), " ").trim().take(80)
            "· [${n.id}] ${n.localDate ?: ""} ${n.title.trim().ifEmpty { "（无标题）" }}" + if (summary.isEmpty()) "" else "：$summary"
        } + if (notes.size > 20) "\n…还有 ${notes.size - 20} 篇" else ""
    }

    private suspend fun startFocus(container: AppContainer, args: JsonObject, hits: MutableMap<String, VoiceSearch.Hit>): String {
        val focus = container.focus
        focus.session.value?.let { return "已经有一个专注在进行（${it.title.ifBlank { "未关联任务" }}），没有重复开始" }
        val id = args.arg("task_id")
        val task = if (id == null) null else {
            runCatching { container.todos.refreshNow() }
            container.todos.peek()?.let { o -> (o.overdue + o.upcoming + o.undated).firstOrNull { it.id == id } }
                ?: return "找不到 id 为 $id 的待办，请先用 list_todos 查"
        }
        val minutes = (args.arg("minutes")?.toDoubleOrNull()?.toInt() ?: focus.lastMinutes).coerceIn(5, 120)
        val title = task?.let { TodoMeta.cleanTitle(it.title).ifBlank { it.title } }.orEmpty()
        val project = task?.let { container.projects.projectOf(it)?.keyword }
        // 日历事件不是滴答任务：专注记录不绑任务 id（否则会往滴答提交一条找不到任务的专注）
        val ok = if (task == null || task.isCalendar) focus.start(null, null, title, minutes, com.carpe.ideashell.data.focus.FocusKind.FOCUS, project)
        else focus.start(task.id, task.projectId, title, minutes, com.carpe.ideashell.data.focus.FocusKind.FOCUS, project)
        if (!ok) return "已经有一个专注在进行，没有重复开始"
        if (task != null) addHits(hits, VoiceSearch.taskHits(listOf(task)))
        return "已开始专注 $minutes 分钟" + if (title.isEmpty()) "（未关联任务）" else "：$title"
    }

    private suspend fun focusControl(container: AppContainer, args: JsonObject): String {
        val focus = container.focus
        val s = focus.session.value ?: return "现在没有正在进行的专注"
        val name = s.title.ifBlank { "专注" }
        return when (args.arg("action")) {
            "pause" -> { focus.pause(); "已暂停：$name" }
            "resume" -> { focus.resume(); "已继续：$name" }
            "finish" -> when (val r = focus.finish()) {
                is com.carpe.ideashell.data.focus.FocusResult.Recorded -> "已结束并记录 ${r.minutes} 分钟：$name" + if (r.synced) "" else "（还没同步到滴答，联网后自动同步）"
                com.carpe.ideashell.data.focus.FocusResult.TooShort -> "已结束，不足 1 分钟没有记录：$name"
                com.carpe.ideashell.data.focus.FocusResult.None -> "现在没有正在进行的专注"
            }
            else -> "action 只能是 pause / resume / finish"
        }
    }

    private suspend fun webSearch(container: AppContainer, args: JsonObject, hits: MutableMap<String, VoiceSearch.Hit>): String {
        val query = args.arg("query") ?: return "缺少 query"
        val r = container.llm.webSearch(query)
        addHits(hits, r.sources.map { (title, url) ->
            VoiceSearch.Hit(false, "", title.ifBlank { url }, runCatching { java.net.URI(url).host }.getOrNull()?.removePrefix("www.").orEmpty(), url = url)
        })
        return r.text + if (r.sources.isEmpty()) "" else "\n（出处：" + r.sources.joinToString("、") { it.first.take(24) } + "）"
    }

    private suspend fun readNote(container: AppContainer, args: JsonObject): String {
        val id = args.arg("id") ?: return "缺少 id"
        val n = container.notes.note(id)
        return "${n.title}（${n.localDate ?: ""}）\n" + n.content.trim().take(2000)
    }
}
