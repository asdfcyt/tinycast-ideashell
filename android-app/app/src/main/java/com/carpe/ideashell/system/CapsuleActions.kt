package com.carpe.ideashell.system

import com.carpe.ideashell.IdeashellApp
import com.carpe.ideashell.core.parse.CaptureKind
import com.carpe.ideashell.core.voice.TodoOp
import com.carpe.ideashell.core.voice.VoiceIntent
import com.carpe.ideashell.core.voice.VoiceResult
import com.carpe.ideashell.core.voice.LocalCall
import com.carpe.ideashell.data.voice.ActionUndo
import com.carpe.ideashell.data.voice.AssistantTools
import com.carpe.ideashell.data.voice.LocalCommands
import com.carpe.ideashell.data.voice.VoiceAgent
import com.carpe.ideashell.data.voice.VoiceSearch
import com.carpe.ideashell.data.voice.VoiceSession
import com.carpe.ideashell.ui.capture.voiceIntentBody
import kotlinx.coroutines.launch
import com.carpe.ideashell.ui.capture.voiceIntentSchedule

/** 语音胶囊的「动作」：把识别结果整理成草稿、保存草稿、跑语音助手，不碰界面（结果通过返回值 / 小胶囊显示）。 */
private const val ORIGIN = "voice"


/** 待办操作的一句话摘要：「开会」改到 14:40，备注加「带上办公电脑」 / 完成「开会」 / 删除「开会」 */
internal fun VoiceCapsuleService.editSummary(draft: CapsuleDraft): String {
    val task = draft.task
        ?: return "没找到要" + (when (draft.op()) { TodoOp.COMPLETE -> "完成"; TodoOp.DELETE -> "删除"; else -> "修改" }) +
            "的待办" + (draft.intent?.target?.let { "「$it」" } ?: "")
    return when (draft.op()) {
        TodoOp.COMPLETE -> "完成「${task.title.take(24)}」"
        TodoOp.DELETE -> "删除「${task.title.take(24)}」（不可恢复）"
        else -> (application as IdeashellApp).container.todoEditor.describe(task, draft.editOf())
    }
}

/** 跑一次语音助手回答；失败也返回一条能显示的文字，不抛异常。回答放进「最近对话」，下一句追问能接上 */
internal suspend fun VoiceCapsuleService.answerOf(container: com.carpe.ideashell.AppContainer, question: String, raw: String): VoiceSearch.Result = try {
    // 流式：回答边生成边显示（单纯的回答是侧边卡片原地填充，夹着待办要确认时先显示在「正在整理」小胶囊里）
    // 在回执上追问：上下文用这张回执自己的对话（不受「最近对话」5 分钟过期、只留 3 轮的限制，放了很久再追问也接得上）
    val thread = activeThread()?.takeIf { it.pending != null }
    val context = thread?.let { threadContext(it.turnLog) } ?: VoiceSession.format(VoiceSession.recent().filter { it.raw != raw })
    val a = VoiceAgent.answer(
        container, question, context,
        onPartial = { postPartial(it) },
        onProgress = { postProgress(it) },
        prefetch = speculative.take(raw),
    )
    VoiceSession.attach(raw, "回答：" + a.text)
    VoiceSearch.Result(a.text, a.hits, "", isAnswer = true, actions = a.actions, steps = a.steps, heard = question, suggest = a.suggest)
} catch (e: kotlinx.coroutines.CancellationException) {
    throw e
} catch (e: Exception) {
    VoiceSearch.Result("没能回答：" + (e.message ?: "未知错误"), emptyList(), "", isAnswer = true)
}

/** 回执上之前的对话（问、答交替；最近 4 轮，每条截一截），没有就是 null */
private fun threadContext(log: List<String>): String? {
    val pairs = log.chunked(2).filter { it.size == 2 && it[1].isNotBlank() }.takeLast(4)
    if (pairs.isEmpty()) return null
    return "这张回执上之前的对话（越靠后越新，现在的问题是接着它问的）：\n" +
        pairs.joinToString("\n") { "· 我问：${it[0].take(120)}\n  你答：${it[1].take(700)}" }
}

/**
 * 本机指令（见 [LocalCommands]）：不经过大模型，直接在本机把手机上的事办了（打开应用 / 手电筒 / 音量……）。
 * 办成了：小胶囊显示结果（能撤销的带「撤销」）；没办成（缺权限 / 找不到）：红色提示；在回执上接着追问时，结果续打在回执末尾。
 */
internal fun VoiceCapsuleService.runLocal(raw: String, call: LocalCall) {
    resultJob = scope.launch {
        val container = (application as IdeashellApp).container
        val acts = mutableListOf<String>()
        val t0 = android.os.SystemClock.uptimeMillis()
        val out = try {
            AssistantTools.run(container, call.tool, call.args, acts)
        } catch (e: kotlinx.coroutines.CancellationException) {
            throw e
        } catch (e: Exception) {
            "出错：" + (e.message ?: e.javaClass.simpleName)
        }
        val ms = android.os.SystemClock.uptimeMillis() - t0
        if (stopping) return@launch
        VoiceSession.attach(raw, "回答：$out")
        val ok = LocalCommands.succeeded(out)
        if (!ok) {
            // 本机规则只是猜（比如房间名没对上设备）：猜错了就交给大模型，让它去查设备目录再办
            if (call.fallbackToAi && container.llm.configured && !stopping) {
                onResult(VoiceResult(raw, raw, listOf(VoiceIntent(CaptureKind.DAILY, raw, null, null, null, emptyList(), 0, answer = true)), null))
                return@launch
            }
            showMessage(out, error = true, durationMs = 6000L)
            return@launch
        }
        // 在回执上追问：结果续打在回执末尾
        if (activeThread()?.pending != null) {
            showResults(VoiceSearch.Result(out, emptyList(), "", isAnswer = true, actions = acts, steps = listOf(VoiceSearch.Step(call.label, call.detail, ms)), heard = raw))
            return@launch
        }
        val undo: (suspend () -> Result<String>)? = if (acts.isEmpty()) null else ({
            Result.success(acts.reversed().map { ActionUndo.undo(container, it) }.joinToString("\n"))
        })
        showSaved(listOf(CapsuleSaved(call.label, out, undo)), null)
    }
}

internal suspend fun VoiceCapsuleService.buildDrafts(result: VoiceResult): List<CapsuleDraft> {
    val editor = (application as IdeashellApp).container.todoEditor
    if (result.intents.isEmpty()) {
        return listOf(CapsuleDraft(if (result.appendToLast) CapsuleMode.APPEND else CapsuleMode.AUTO, result.cleaned, null))
    }
    return result.intents.map { intent ->
        if (intent.edit) return@map CapsuleDraft(CapsuleMode.EDIT, intent.content, intent, editor.find(intent.target))
        val mode = when {
            intent.ask -> CapsuleMode.ASK
            intent.append -> CapsuleMode.APPEND
            else -> when (intent.type) {
                CaptureKind.TODO -> CapsuleMode.TODO
                CaptureKind.DAILY -> CapsuleMode.DAILY
                CaptureKind.NOTE -> CapsuleMode.NOTE
            }
        }
        CapsuleDraft(mode, intent.content, intent)
    }
}

/** [quiet]：自动保存倒计时结束后的保存，小胶囊原地变成 ✓ 很快收起，不再重复滑出 */
internal suspend fun VoiceCapsuleService.saveAll(list: List<CapsuleDraft>, note: String?, quiet: Boolean = false) {
    val app = application as IdeashellApp
    val captures = app.container.captures
    val saved = mutableListOf<CapsuleSaved>()
    val asks = mutableListOf<String>()
    val failures = mutableListOf<String>()
    // 在确认卡片里把同音错字改对了：记下来，下次识别 / 整理自动改对
    val learned = list.filter { it.mode != CapsuleMode.EDIT && it.text != it.original }
        .mapNotNull { app.container.lexicon.learnFromEdit(it.original, it.text) }
        .map { "已记住「${it.first}→${it.second}」" }
    list.filter { it.isValid() }.forEach { draft ->
        val text = draft.text.trim()
        if (draft.mode == CapsuleMode.EDIT) {
            val task = draft.task
            if (task == null) {
                failures += editSummary(draft)
            } else {
                val editor = app.container.todoEditor
                val op = draft.op()
                val edit = draft.editOf()
                val result = when (op) {
                    TodoOp.COMPLETE -> editor.complete(task)
                    TodoOp.DELETE -> editor.delete(task)
                    else -> editor.apply(task, edit)
                }
                // 完成 / 修改可以撤销；删除不可恢复，没有撤销
                val undo: (suspend () -> Result<String>)? = when (op) {
                    TodoOp.COMPLETE -> ({ editor.undoComplete(task) })
                    TodoOp.DELETE -> null
                    else -> ({ editor.undoApply(task, edit) })
                }
                result
                    .onSuccess { saved += CapsuleSaved(op.label, it, undo) }
                    .onFailure { failures += "${op.label}失败：" + (it.message ?: "未知错误") }
            }
            return@forEach
        }
        if (draft.mode == CapsuleMode.ASK) {
            asks += text
            return@forEach
        }
        val intent = draft.intent
        val kind = when (draft.mode) {
            CapsuleMode.TODO -> CaptureKind.TODO
            CapsuleMode.DAILY -> CaptureKind.DAILY
            CapsuleMode.NOTE, CapsuleMode.APPEND -> CaptureKind.NOTE
            else -> null
        }
        val body = if (intent != null) voiceIntentBody(intent.copy(content = text)) else text
        val isTodo = draft.mode == CapsuleMode.TODO && intent != null
        val schedule = if (isTodo) voiceIntentSchedule(intent!!) else null
        // 熄屏 / 锁屏保存：缓冲拉长，点通知回来还能改、撤回；平时还是 5 秒
        val hold = if (headless) com.carpe.ideashell.data.capture.CaptureRepository.HEADLESS_HOLD_MS else com.carpe.ideashell.data.capture.CaptureRepository.UNDO_WINDOW_MS
        val receipt = captures.submitText(body, kind, ORIGIN, schedule = schedule, appendToLast = draft.mode == CapsuleMode.APPEND, holdMs = hold)
        if (receipt != null) {
            val whenText = if (isTodo) scheduleText(intent!!.date, intent.time) else ""
            saved += CapsuleSaved(
                modeLabel(draft.mode, saved = true), (if (whenText.isNotEmpty()) "$whenText · " else "") + text,
                captureId = receipt.id, draft = CapsuleDraft(draft.mode, text, intent, draft.task),
            )
        }
    }
    if (asks.isNotEmpty()) {
        // 和快速输入面板一致：交给闪念贝壳 AI（无障碍开着就自动点发送）；转交失败就记成一条笔记，不丢
        val question = asks.joinToString("\n")
        // 说到「这页 / 这段」：把当时屏幕上的文字一起带给对面的 AI（它看不到我们的屏幕）
        val withScreen = com.carpe.ideashell.data.assistant.ScreenContext.attachTo(question) { jpeg ->
            app.container.ocr.recognize(jpeg).joinToString("\n") { it.text }
        }
        if (IdeashellBridge.askAi(this, withScreen, preferAutoSend = true)) {
            saved += CapsuleSaved("问 AI", question)
        } else if (captures.submitText(question, CaptureKind.NOTE, ORIGIN) != null) {
            saved += CapsuleSaved("笔记", question)
        }
    }
    if (saved.isEmpty()) {
        showMessage(failures.firstOrNull() ?: "没有可保存的内容", error = true)
        return
    }
    val tail = (listOfNotNull(note) + failures + learned).joinToString("；").ifBlank { null }
    showSaved(saved, tail, quiet && failures.isEmpty() && learned.isEmpty() && saved.none { it.undo != null })
}
