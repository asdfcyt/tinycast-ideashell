package com.carpe.ideashell.system

import com.carpe.ideashell.IdeashellApp
import kotlinx.coroutines.launch

/**
 * 熄屏 / 锁屏录音保存后，点通知（解锁后）在屏幕上弹出的反馈卡：
 * 刚记下的内容放回确认卡片里可以改，也可以整条撤回。记录要等 [com.carpe.ideashell.data.capture.CaptureRepository.HEADLESS_HOLD_MS]
 * 才真正同步（闪念贝壳没有删除接口，所以撤回 / 修改只能发生在同步之前），过了就只能看。
 */
internal class Revisit(
    /** 还在离线队列里、没开始同步的记录编号 */
    val liveIds: List<Long>,
    /** 同时办成的待办操作（完成 / 修改）：撤回时一起撤销 */
    val edits: List<CapsuleSaved>,
)

internal fun VoiceCapsuleService.showHeadlessResult(key: Int) {
    val r = HeadlessResults.get(key)
    if (r == null) {
        showMessage("这条结果已经过期了，去拾忆里看记录", error = true)
        return
    }
    pal = resolvePalette()
    r.answer?.let {
        showAnswerCard(it)
        return
    }
    val captures = (application as IdeashellApp).container.captures
    scope.launch {
        val live = r.items.filter { it.captureId != null && captures.isPending(it.captureId) }
        val edits = r.items.filter { it.captureId == null && it.undo != null }
        if (live.isEmpty()) {
            // 已经同步出去了（或者只有待办操作）：只能看，待办操作的「撤销」还在
            val synced = r.items.any { it.captureId != null }
            val tail = listOfNotNull(r.note, if (synced) "已经同步，不能再修改 / 撤回" else null).joinToString("；").ifBlank { null }
            showSaved(r.items.map { if (it.captureId != null) CapsuleSaved(it.tag, it.text) else it }, tail)
            return@launch
        }
        drafts.clear()
        drafts.addAll(live.mapNotNull { it.draft }.map { CapsuleDraft(it.mode, it.text, it.intent, it.task) })
        val also = edits.joinToString("；") { "另有：${it.tag} ${it.text}" }.ifBlank { null }
        renderConfirm(listOfNotNull(r.note, also).joinToString("；").ifBlank { null }, Revisit(live.mapNotNull { it.captureId }, edits))
    }
}

/** 先确认都还没开始同步，再一起拿掉：不会撤回一半 */
private suspend fun VoiceCapsuleService.discardLive(r: Revisit): Boolean {
    val captures = (application as IdeashellApp).container.captures
    if (!r.liveIds.all { captures.isPending(it) }) return false
    return r.liveIds.all { captures.undo(it) }
}

/** 整条撤回：拿掉还没同步的记录，同时撤销一起办成的待办操作 */
internal fun VoiceCapsuleService.revisitUndo(r: Revisit) {
    scope.launch {
        if (!discardLive(r)) {
            showMessage("已经同步出去了，撤回不了", error = true)
            return@launch
        }
        val msgs = r.edits.reversed().mapNotNull { it.undo?.invoke() }
            .map { res -> res.fold(onSuccess = { it }, onFailure = { "撤销失败：" + (it.message ?: "未知错误") }) }
        showMessage((listOf("已撤回刚才记下的内容") + msgs).joinToString("\n"), error = false)
    }
}

/** 保存修改：拿掉旧的、按卡片上现在的内容重新记一遍 */
internal fun VoiceCapsuleService.revisitSave(r: Revisit, note: String?) {
    val snapshot = drafts.toList()
    scope.launch {
        if (!discardLive(r)) {
            showMessage("已经同步出去了，改不了了", error = true)
            return@launch
        }
        saveAll(snapshot, note)
    }
}
