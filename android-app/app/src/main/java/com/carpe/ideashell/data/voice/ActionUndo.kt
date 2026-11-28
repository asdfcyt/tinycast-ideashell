package com.carpe.ideashell.data.voice

import com.carpe.ideashell.AppContainer
import com.carpe.ideashell.data.assistant.ActionRecord
import com.carpe.ideashell.data.assistant.AssistantTask
import com.carpe.ideashell.data.assistant.DeviceControl
import com.carpe.ideashell.system.AssistantScheduler
import kotlinx.serialization.encodeToString
import kotlinx.serialization.json.Json

/** 撤销助手办过的事：按 [ActionRecord.tool] 取 [ActionRecord.undo] 里记下的数据，把东西还原；只能撤销一次。 */
object ActionUndo {
    private val json = Json { ignoreUnknownKeys = true }

    fun taskJson(task: AssistantTask): String = json.encodeToString(task)

    /** 撤销 [id] 那一条；返回给人看的结果 */
    suspend fun undo(container: AppContainer, id: String): String {
        val rec = container.actionLog.get(id) ?: return "没有找到这条动作记录"
        if (!rec.undoable) return "「${rec.text.take(30)}」没法撤销"
        if (rec.undone) return "「${rec.text.take(30)}」已经撤销过了"
        val result = try {
            apply(container, rec)
        } catch (e: kotlinx.coroutines.CancellationException) {
            throw e
        } catch (e: Exception) {
            "没能撤销（${e.message ?: e.javaClass.simpleName}）"
        }
        // 只有真的还原了才标成已撤销；没权限 / 连不上的，留着下次再试
        if (!FAILED.containsMatchIn(result)) container.actionLog.markUndone(rec.id)
        return result
    }

    private val FAILED = Regex("没能|没有「|没法|连不上|没有可以|没有这个|出错|令牌|失败")

    private suspend fun apply(container: AppContainer, rec: ActionRecord): String {
        val ctx = container.appContext
        val d = rec.undo
        return when (rec.tool) {
            "remember" -> { d.forEach { container.assistantMemory.remove(it) }; "已撤销：忘掉刚记的这条" }
            "forget" -> { d.forEach { container.assistantMemory.add(it) }; "已撤销：把忘掉的 ${d.size} 条记忆记回来了" }
            "create_task" -> {
                val t = d.firstOrNull()?.let { container.assistantTasks.get(it) } ?: return "这个任务已经不在了"
                container.assistantTasks.remove(t.id)
                AssistantScheduler.reschedule(ctx)
                "已撤销：删除了刚建的任务「${t.title}」"
            }
            "task_control" -> when (d.firstOrNull()) {
                "resume", "pause" -> {
                    val enable = d[0] == "resume"
                    val t = container.assistantTasks.get(d.getOrNull(1).orEmpty()) ?: return "这个任务已经不在了"
                    container.assistantTasks.update(t.id) { it.copy(enabled = enable) }
                    AssistantScheduler.reschedule(ctx)
                    "已撤销：任务「${t.title}」已${if (enable) "恢复" else "暂停"}"
                }
                "restore" -> {
                    val t = json.decodeFromString<AssistantTask>(d.getOrNull(1).orEmpty())
                    container.assistantTasks.add(t).onFailure { return "没能还原任务（${it.message}）" }
                    AssistantScheduler.reschedule(ctx)
                    "已撤销：任务「${t.title}」已恢复"
                }
                else -> "没法撤销这个操作"
            }
            "save_skill" -> {
                val name = d.getOrNull(0).orEmpty()
                val old = d.getOrNull(1).orEmpty()
                if (old.isBlank()) { container.assistantSkills.removeByName(name); "已撤销：删除了刚存的快捷指令「$name」" }
                else container.assistantSkills.save(name, old).fold({ "已撤销：「$name」恢复成之前的步骤" }, { "没能还原快捷指令（${it.message}）" })
            }
            "delete_skill" -> container.assistantSkills.save(d.getOrNull(0).orEmpty(), d.getOrNull(1).orEmpty())
                .fold({ "已撤销：快捷指令「${it.name}」恢复了" }, { "没能还原快捷指令（${it.message}）" })
            "set_dnd" -> DeviceControl.restoreDnd(ctx, d.firstOrNull()?.toIntOrNull() ?: return "没有记下之前的勿扰状态")
            "set_ringer" -> DeviceControl.restoreRinger(ctx, d.firstOrNull()?.toIntOrNull() ?: return "没有记下之前的铃声模式")
            "set_volume" -> DeviceControl.restoreVolume(ctx, d.getOrNull(0).orEmpty(), d.getOrNull(1)?.toIntOrNull() ?: return "没有记下之前的音量")
            "set_brightness" -> DeviceControl.restoreBrightness(ctx, d.getOrNull(0)?.toIntOrNull() ?: return "没有记下之前的亮度", d.getOrNull(1)?.toIntOrNull() ?: return "没有记下之前的亮度")
            "flashlight" -> DeviceControl.flashlight(ctx, d.firstOrNull() == "on")
            "home_control", "home_mode" -> container.homeAssistant.restore(d)
            else -> "没法撤销这个操作"
        }
    }
}
