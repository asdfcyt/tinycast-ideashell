package com.carpe.ideashell.data.assistant

import android.content.Context
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.flow.asStateFlow
import kotlinx.serialization.Serializable
import kotlinx.serialization.encodeToString
import kotlinx.serialization.json.Json
import java.io.File

/**
 * 助手办过的一件事。[text] 是给人看的结果；[undo] 是撤销要用的数据（格式随 [tool] 而定，见 ActionUndo）；
 * [undoText] 是撤销会做什么（「把灯重新打开」）；没有 [undoable] 的只记录、不能撤销。
 */
@Serializable
data class ActionRecord(
    val id: String,
    val at: Long,
    val tool: String,
    val text: String,
    val undoable: Boolean = false,
    val undoText: String = "",
    val undo: List<String> = emptyList(),
    val undone: Boolean = false,
)

/**
 * 助手的动作记录：每次真的办成了一件会改变状态的事（开关灯、勿扰、音量、建任务、记忆……）就记一条，只存在本机，最多 [MAX_ITEMS] 条。
 * 用来回答「你刚才做了什么」，以及「撤销刚才那个」。
 */
class ActionLog(context: Context) {
    private val file = File(context.filesDir, "assistant_actions.json")
    private val json = Json { ignoreUnknownKeys = true }
    private val _state = MutableStateFlow(load())
    private var seq = 0

    /** 最新的在前面 */
    val state: StateFlow<List<ActionRecord>> = _state.asStateFlow()

    @Synchronized
    fun record(tool: String, text: String, undoText: String = "", undo: List<String> = emptyList()): ActionRecord {
        val now = System.currentTimeMillis()
        val rec = ActionRecord(
            id = now.toString() + "-" + (seq++),
            at = now,
            tool = tool,
            text = text.trim().take(MAX_TEXT),
            undoable = undoText.isNotEmpty(),
            undoText = undoText,
            undo = undo,
        )
        publish((listOf(rec) + _state.value).take(MAX_ITEMS))
        return rec
    }

    fun get(id: String): ActionRecord? = _state.value.firstOrNull { it.id == id }

    /** 最近一条还没撤销、能撤销的 */
    fun latestUndoable(): ActionRecord? = _state.value.firstOrNull { it.undoable && !it.undone }

    @Synchronized
    fun markUndone(id: String) = publish(_state.value.map { if (it.id == id) it.copy(undone = true) else it })

    @Synchronized
    fun clear() = publish(emptyList())

    private fun publish(list: List<ActionRecord>) {
        _state.value = list
        runCatching { file.writeText(json.encodeToString(list)) }
    }

    private fun load(): List<ActionRecord> = runCatching {
        if (!file.isFile) emptyList() else json.decodeFromString<List<ActionRecord>>(file.readText())
    }.getOrDefault(emptyList())

    private companion object {
        const val MAX_ITEMS = 50
        const val MAX_TEXT = 120
    }
}
