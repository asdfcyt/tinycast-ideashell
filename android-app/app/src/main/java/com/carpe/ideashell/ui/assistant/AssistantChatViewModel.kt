package com.carpe.ideashell.ui.assistant

import androidx.lifecycle.ViewModel
import androidx.lifecycle.ViewModelProvider
import androidx.lifecycle.viewModelScope
import androidx.lifecycle.ViewModelProvider.AndroidViewModelFactory.Companion.APPLICATION_KEY
import androidx.lifecycle.viewmodel.initializer
import androidx.lifecycle.viewmodel.viewModelFactory
import com.carpe.ideashell.AppContainer
import com.carpe.ideashell.IdeashellApp
import com.carpe.ideashell.data.voice.VoiceAgent
import com.carpe.ideashell.data.voice.VoiceSearch
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.Job
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.flow.asStateFlow
import kotlinx.coroutines.flow.update
import kotlinx.coroutines.launch

/** 对话里的一条：用户说的 / 助手答的。助手那条在生成时 [streaming] 为 true，[status] 是「正在联网搜索…」这类进度 */
data class ChatMsg(
    val id: Long,
    val fromUser: Boolean,
    val text: String,
    val streaming: Boolean = false,
    val status: String = "",
    val error: Boolean = false,
    val suggest: List<String> = emptyList(),
    val sources: List<VoiceSearch.Hit> = emptyList(),
    val actions: List<String> = emptyList(),
)

/**
 * 拾忆自己的 AI 对话窗口：和语音助手是同一个大脑（[VoiceAgent]：能查待办 / 笔记、联网、控制手机和家里的设备），
 * 只是用打字聊、可以聊很多轮。从回执卡片「放大」进来时，卡片上的问答作为开头带进来。
 */
class AssistantChatViewModel(private val container: AppContainer) : ViewModel() {
    private val _msgs = MutableStateFlow<List<ChatMsg>>(emptyList())
    val msgs: StateFlow<List<ChatMsg>> = _msgs.asStateFlow()

    private val _busy = MutableStateFlow(false)
    val busy: StateFlow<Boolean> = _busy.asStateFlow()

    private var job: Job? = null
    private var nextId = 1L
    private var seeded = false

    /** [turns] 是问、答、问、答……交替的文字；只在第一次进来时用 */
    fun seed(turns: List<String>) {
        if (seeded) return
        seeded = true
        turns.chunked(2).forEach { pair ->
            val q = pair.getOrNull(0).orEmpty().trim()
            val a = pair.getOrNull(1).orEmpty().trim()
            if (q.isNotEmpty()) add(ChatMsg(nextId++, true, q))
            if (a.isNotEmpty()) add(ChatMsg(nextId++, false, a))
        }
    }

    private fun add(m: ChatMsg) = _msgs.update { it + m }

    private fun patch(id: Long, f: (ChatMsg) -> ChatMsg) = _msgs.update { list -> list.map { if (it.id == id) f(it) else it } }

    fun send(raw: String) {
        val q = raw.trim()
        if (q.isEmpty() || _busy.value) return
        val context = historyText()
        add(ChatMsg(nextId++, true, q))
        val aid = nextId++
        add(ChatMsg(aid, false, "", streaming = true, status = "正在思考…"))
        _busy.value = true
        job = viewModelScope.launch {
            try {
                val a = VoiceAgent.answer(
                    container, q, context,
                    onPartial = { p -> patch(aid) { it.copy(text = p, status = "") } },
                    onProgress = { s -> patch(aid) { it.copy(status = s) } },
                )
                patch(aid) {
                    it.copy(
                        text = a.text, streaming = false, status = "", suggest = a.suggest,
                        sources = a.hits.filter { h -> !h.url.isNullOrBlank() }, actions = a.actions,
                    )
                }
            } catch (e: CancellationException) {
                patch(aid) { it.copy(text = it.text.ifBlank { "已停止" }, streaming = false, status = "") }
                throw e
            } catch (e: Exception) {
                patch(aid) { it.copy(text = "没能回答：" + (e.message ?: "未知错误"), streaming = false, status = "", error = true) }
            } finally {
                _busy.value = false
            }
        }
    }

    fun stop() {
        job?.cancel()
    }

    fun clear() {
        job?.cancel()
        _msgs.value = emptyList()
    }

    /** 之前的对话（最近 8 条，每条截一截），让追问「那明天呢」能接上；失败的那条不带 */
    private fun historyText(): String? {
        val list = _msgs.value.filter { !it.error && it.text.isNotBlank() }.takeLast(8)
        if (list.isEmpty()) return null
        return "这是我们在对话窗口里之前聊的（越靠后越新）：\n" + list.joinToString("\n") {
            (if (it.fromUser) "我说：" else "你答：") + it.text.take(700)
        }
    }

    companion object {
        val Factory: ViewModelProvider.Factory = viewModelFactory {
            initializer {
                val app = this[APPLICATION_KEY] as IdeashellApp
                AssistantChatViewModel(app.container)
            }
        }
    }
}
