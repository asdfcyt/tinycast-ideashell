package com.carpe.ideashell.data.voice

import com.carpe.ideashell.AppContainer
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Deferred
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.async
import kotlinx.coroutines.withTimeoutOrNull
import kotlinx.serialization.json.JsonObject
import kotlinx.serialization.json.buildJsonObject
import kotlinx.serialization.json.put

/** 说话时预先查好的资料，回答时直接带给大模型（省掉「想一轮 → 决定搜索 → 搜完」里等搜索的那一段） */
class Prefetch(val query: String, val text: String, val hits: Map<String, VoiceSearch.Hit>, val ms: Long) {
    fun block(): String =
        "【你说话的时候已经联网查好的资料（查询：$query）】\n${text.take(3500)}\n（直接用这些资料回答，不要再重复搜索；只有资料明显答非所问时才再搜一次。）"
}

/**
 * 边说边预判：录音时前几段已经听出来了（「明天天气……」），问的是纯联网查询（天气、新闻、油价、比分……），
 * 就不等说完，先在后台把搜索发出去；说完后核对最终原话（用户没有中途改口），搜索结果直接塞进提示词。
 * 只预执行「只读、无副作用」的联网搜索；改东西的工具（待办、设备、手机）一律不预执行。
 * 预判错了、没核对上、搜索超时：丢弃，走原来的流程，没有任何副作用。
 */
class Speculative(private val container: AppContainer, private val scope: CoroutineScope) {
    private class Entry(val basis: String, val query: String, val job: Deferred<Pair<String, Map<String, VoiceSearch.Hit>>>, val at: Long)

    @Volatile
    private var entry: Entry? = null

    fun reset() {
        entry?.job?.cancel()
        entry = null
    }

    /** 录音时每次听到新的字就调用一次；已经预判过一次就不再动 */
    fun onPartial(partial: String) {
        if (entry != null || !container.llm.configured) return
        val text = partial.trim()
        if (norm(text).length < 4) return
        val query = predict(text) ?: return
        val hits = LinkedHashMap<String, VoiceSearch.Hit>()
        val job = scope.async(Dispatchers.IO) {
            val out = VoiceAgent.runTool(container, "web_search", buildJsonObject { put("query", query) }, hits, mutableListOf())
            out to hits.toMap()
        }
        entry = Entry(norm(text), query, job, System.currentTimeMillis())
    }

    /** 回答前取预查结果：核对不上 / 没查出来 / 等太久，都是 null */
    suspend fun take(finalRaw: String): Prefetch? {
        val e = entry ?: return null
        entry = null
        if (!norm(finalRaw).contains(e.basis)) {
            e.job.cancel()
            return null
        }
        val result = withTimeoutOrNull(WAIT_MS) { runCatching { e.job.await() }.getOrNull() }
        if (result == null) {
            e.job.cancel()
            return null
        }
        val (text, hits) = result
        if (text.isBlank() || Regex("^(出错|缺少|没有|搜索失败|没能)").containsMatchIn(text.trim())) return null
        return Prefetch(e.query, text, hits, System.currentTimeMillis() - e.at)
    }

    private fun norm(s: String) = s.filter { it.isLetterOrDigit() }

    /** 只认「一定要联网才答得出」的话；返回要搜的关键词，不是联网查询返回 null */
    private fun predict(text: String): String? {
        // 带动作 / 个人数据的话（提醒、待办、笔记、屏幕、开关设备）不是纯查询，不预判
        if (PERSONAL.containsMatchIn(text)) return null
        val topic = TOPIC.find(text) ?: return null
        var q = text.replace(FILLER, "").trim().ifEmpty { text }
        if (topic.value in WEATHER) {
            // 天气要有地点：话里说了地点（「杭州明天天气」）就用它，没说就用手机定位的城市
            val before = text.substring(0, topic.range.first).replace(TIME_WORDS, "").replace(FILLER, "").replace(Regex("[的，,。 ]"), "")
            if (before.isEmpty()) {
                val area = container.place.cachedArea() ?: return null
                q = "$area $q"
            }
        }
        return q.take(80)
    }

    private companion object {
        const val WAIT_MS = 12_000L
        val WEATHER = setOf("天气", "气温", "下雨", "下雪", "冷不冷", "热不热", "降温", "降雨", "空气质量")
        val TOPIC = Regex("天气|气温|下雨|下雪|冷不冷|热不热|降温|降雨|空气质量|新闻|热搜|油价|汽油|柴油|汇率|股价|股市|金价|比分|赛程|票房|限行|最新消息|最近有什么")
        val PERSONAL = Regex("我的|待办|笔记|提醒|屏幕|这个页面|这页|通知|专注|日记|日程|记一|记住|记下|设一?个|打开|关闭|帮我记|发给|复制")
        val TIME_WORDS = Regex("今天|明天|后天|大后天|昨天|现在|目前|这两天|最近|本周|下周|周末|早上|上午|中午|下午|晚上|夜里|今晚|明早|一周|未来几天|这几天|未来")
        val FILLER = Regex("^(?:请问|你好|嗯|呃|啊|那个|帮我|麻烦|我想知道|我想问一下|告诉我|查一下|查查|搜一下|搜搜|看一下|看看)+|(?:怎么样|如何|是多少|多少|吗|呢|呀|啊)$")
    }
}
