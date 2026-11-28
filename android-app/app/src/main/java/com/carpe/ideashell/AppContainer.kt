package com.carpe.ideashell

import android.app.Application
import android.content.Context
import com.carpe.ideashell.data.backup.BackupService
import com.carpe.ideashell.data.calendar.HolidayRepository
import com.carpe.ideashell.data.capture.CaptureProcessor
import com.carpe.ideashell.data.capture.CaptureRepository
import com.carpe.ideashell.data.capture.CaptureScheduler
import com.carpe.ideashell.system.SyncNotifier
import com.carpe.ideashell.data.db.AppDatabase
import com.carpe.ideashell.data.dida.DaySummaryService
import com.carpe.ideashell.data.dida.DidaApi
import com.carpe.ideashell.data.dida.HabitRepository
import com.carpe.ideashell.data.dida.TodoRepository
import com.carpe.ideashell.data.ideashell.DailyNoteService
import com.carpe.ideashell.data.ideashell.FolderRepository
import com.carpe.ideashell.data.ideashell.IdeashellApi
import com.carpe.ideashell.data.mcp.McpClient
import com.carpe.ideashell.data.mcp.McpEndpoints
import com.carpe.ideashell.data.notes.NotesRepository
import com.carpe.ideashell.data.ocr.TencentOcr
import com.carpe.ideashell.data.project.ProjectService
import com.carpe.ideashell.data.project.WorkspaceStore
import com.carpe.ideashell.data.revisit.RevisitRepository
import com.carpe.ideashell.system.RevisitNotifier
import com.carpe.ideashell.system.CloudBackupScheduler
import com.carpe.ideashell.system.DirectShare
import com.carpe.ideashell.system.RevisitReminderScheduler
import com.carpe.ideashell.data.secure.CredentialStore
import com.carpe.ideashell.data.secure.SecureStore
import com.carpe.ideashell.data.focus.FocusRepository
import com.carpe.ideashell.system.ExtraWidgets
import com.carpe.ideashell.system.FocusNotifier
import com.carpe.ideashell.system.DaySummaryAuto
import com.carpe.ideashell.system.DaySummaryScheduler
import com.carpe.ideashell.system.TodoRefreshScheduler
import com.carpe.ideashell.system.TodoOpFlushScheduler
import com.carpe.ideashell.system.TodoSurfaces
import com.carpe.ideashell.data.settings.SettingsStore
import java.time.LocalDate
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.FlowPreview
import kotlinx.coroutines.flow.combine
import kotlinx.coroutines.flow.debounce
import kotlinx.coroutines.flow.distinctUntilChanged
import kotlinx.coroutines.flow.map
import kotlinx.coroutines.launch
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.SupervisorJob
import okhttp3.OkHttpClient
import java.io.File
import java.util.concurrent.TimeUnit

class IdeashellApp : Application() {
    lateinit var container: AppContainer
        private set

    override fun onCreate() {
        super.onCreate()
        container = AppContainer(this)
        // 后台预热文件夹缓存，输入框里的 @文件夹 预览和保存都用它
        container.folders.refreshIfStale()
        // 助手任务：重排下一次闹钟，并补跑错过的（应用被杀 / 重启后）
        runCatching {
            com.carpe.ideashell.system.AssistantScheduler.reschedule(this)
            if (container.assistantTasks.state.value.any { it.enabled }) com.carpe.ideashell.system.AssistantScheduler.runNow(this)
        }
    }
}

/** 手写依赖容器。后续里程碑引入 Hilt 后由它取代。 */
class AppContainer(context: Context) {
    /** 进程级协程作用域：不随界面销毁而取消（保存后的同步要继续跑完） */
    val appScope = CoroutineScope(SupervisorJob() + Dispatchers.Default)

    val credentials = CredentialStore(SecureStore(context))
    val settings = SettingsStore(context)

    /** 快记面板写到一半的文字 */
    val captureDraft = com.carpe.ideashell.data.capture.CaptureDraft(context)

    /** 快记面板最近保存成的那篇笔记（「追加」按钮的目标） */
    val lastNote = com.carpe.ideashell.data.capture.LastNoteStore(context)

    /** 重温时手动挖的空 */
    val clozeManual = com.carpe.ideashell.data.revisit.ClozeManualStore(context)

    private val http: OkHttpClient = OkHttpClient.Builder()
        .connectTimeout(15, TimeUnit.SECONDS)
        .readTimeout(40, TimeUnit.SECONDS)
        .callTimeout(60, TimeUnit.SECONDS)
        .build()

    /** 腾讯云文字识别：相机页拍照 / 选图后识别文字 */
    val ocr = TencentOcr(http = http, credentials = credentials)

    /** 语音回答：把助手的回答念出来（系统语音 / 腾讯云语音合成） */
    val speech = com.carpe.ideashell.data.tts.SpeechOut(
        context = context.applicationContext,
        settings = settings,
        tencent = com.carpe.ideashell.data.tts.TencentTts(http = http, credentials = credentials),
        scope = appScope,
    )

    /** 腾讯云一句话识别：快记面板「按住说话」的转写 */
    val asr = com.carpe.ideashell.data.asr.TencentAsr(http = http, credentials = credentials)

    /** 本地 SenseVoice（断网兜底）：模型在设置里开启时才下载 */
    val localAsr = com.carpe.ideashell.data.asr.LocalSenseVoice(context = context, http = http, scope = appScope)

    /** 本机声纹（CAM++）：录完先和录入的声音比对，不像就不识别；模型在设置里打开开关时下载 */
    val voicePrint = com.carpe.ideashell.data.asr.VoicePrint(context = context, http = http, scope = appScope)

    /** 语音词库：热词 + 替换规则（纠错学习的结果也存在这里） */
    val lexicon = com.carpe.ideashell.data.asr.Lexicon(context)

    /** 语音历史：最近几条的原话、结果和原始录音，识别错了可重新识别 / 整理 */
    val voiceHistory = com.carpe.ideashell.data.asr.VoiceHistory(context)

    /** 应用级 Context（助手工具要打开系统闹钟 / 拨号盘、推通知时用） */
    val appContext: Context = context.applicationContext

    /** 语音助手记忆：用户让它记住的事实，只在本机 */
    val assistantMemory = com.carpe.ideashell.data.assistant.AssistantMemory(context)

    /** 助手技能（快捷指令）：高频多步任务存成一句话 */
    val homeAssistant = com.carpe.ideashell.data.assistant.HomeAssistant(http = http, credentials = credentials)

    /** 用户大致在哪（系统定位 + 地址反查）：告诉助手，问天气 / 附近时不用反问 */
    val place = com.carpe.ideashell.data.assistant.PlaceContext(context.applicationContext, http)
    val assistantSkills = com.carpe.ideashell.data.assistant.AssistantSkills(context)

    /** 助手办过的事（能撤销的带撤销数据） */
    val actionLog = com.carpe.ideashell.data.assistant.ActionLog(context)

    /** 语音助手任务（定时 / 条件）：有变化就重排闹钟 */
    val assistantTasks = com.carpe.ideashell.data.assistant.AssistantTasks(context) {
        runCatching { com.carpe.ideashell.system.AssistantScheduler.reschedule(context.applicationContext) }
    }

    /** 语音意图回归集：自己攒的样本（语音历史里「加入回归集」） */
    val intentCases = com.carpe.ideashell.data.voice.IntentCases(context)

    /** 大模型（OpenAI 兼容）：把转写整理成待办 / 日记 / 笔记，并推算日期时间 */
    val llm = com.carpe.ideashell.data.llm.LlmClient(http = http, credentials = credentials, settings = settings)

    /** 笔记详情里的图片：下载 + 内存缓存 */
    val noteImages = com.carpe.ideashell.data.ideashell.NoteImageLoader(http = http, credentials = credentials)

    val ideashell = McpClient(
        endpoint = McpEndpoints.IDEASHELL,
        http = http,
        tokenProvider = { credentials.ideashellKey },
    )

    val dida = McpClient(
        endpoint = McpEndpoints.DIDA,
        http = http,
        tokenProvider = { credentials.didaToken },
    )

    private val ideashellApi = IdeashellApi(ideashell)
    private val didaApi = DidaApi(dida)
    private val database = AppDatabase.create(context)
    private val dailyNotes = DailyNoteService(ideashellApi, settings)

    val folders = FolderRepository(
        api = ideashellApi,
        settings = settings,
        scope = appScope,
        hasCredential = { !credentials.ideashellKey.isNullOrBlank() },
    )

    /** 系统日历 → 待办页（只读导入的日历事件） */
    val calendar = com.carpe.ideashell.data.calendar.SystemCalendarRepository(
        context = context,
        settings = settings,
        scope = appScope,
        localFile = File(context.filesDir, "calendar_local.json"),
    )

    val todos = TodoRepository(
        api = didaApi,
        cacheFile = File(context.filesDir, "todo_cache.json"),
        scope = appScope,
        hasCredential = { !credentials.didaToken.isNullOrBlank() },
        // 离线时记下的操作：安排一次「有网就提交」的后台任务，进程被杀后也能发出去
        onQueued = { TodoOpFlushScheduler.schedule(context.applicationContext) },
        calendarOps = calendar,
    )

    /** 语音修改之前建好的待办 */
    val todoEditor = com.carpe.ideashell.data.dida.TodoEditor(todos) { !credentials.didaToken.isNullOrBlank() }

    val surfaces = TodoSurfaces(
        context = context.applicationContext,
        todos = todos,
        settings = settings,
        credentials = credentials,
        todayFocusMin = { daySummary.todayFocus.value?.takeIf { it.first == LocalDate.now() }?.second },
    )

    val processor = CaptureProcessor(
        dao = database.captureDao(),
        credentials = credentials,
        settings = settings,
        folders = folders,
        ideashell = ideashellApi,
        dida = didaApi,
        dailyNotes = dailyNotes,
        lastNote = lastNote,
        onTodoCreated = { todos.refresh(force = true) },
        onSyncProblem = { count, reason -> SyncNotifier.show(context, count, reason) },
        onSyncHealthy = { SyncNotifier.cancel(context) },
    )

    /** 回顾：时间线（含 Daily Note 拆条）/ 搜索 / 往日回顾 / 提及概览 / 笔记全文 */
    val notes = NotesRepository(
        ideashell = ideashellApi,
        dida = didaApi,
        dailyNotes = dailyNotes,
        hasDida = { !credentials.didaToken.isNullOrBlank() },
        todoSnapshot = { todos.state.value.overview },
    )

    /** 笔记 / 日记片段的 FSRS 间隔重温（本机数据库） */
    val revisit = RevisitRepository(
        dao = database.revisitDao(),
        settings = settings,
        scope = appScope,
        loadNote = { notes.note(it) },
        ideashell = ideashellApi,
    )

    val captures = CaptureRepository(
        dao = database.captureDao(),
        folders = folders,
        scheduler = CaptureScheduler(context),
        processor = processor,
        scope = appScope,
        lastNote = lastNote,
    )

    /** 摘录模式：连续摘录写进同一篇笔记 */
    val excerpts = com.carpe.ideashell.data.capture.ExcerptNotes(ideashellApi, settings) { captures }

    /** 项目 / 任务笔记 / 模板 / 习惯打卡兜底：本机的小数据（可丢弃重建） */
    val workspace = WorkspaceStore(File(context.filesDir, "workspace.json"), appScope)

    val habits = HabitRepository(api = didaApi, workspace = workspace)

    val daySummary = DaySummaryService(
        api = didaApi,
        dailyNotes = dailyNotes,
        ideashell = ideashellApi,
        hasDida = { !credentials.didaToken.isNullOrBlank() },
    )

    /** 完成番茄 / 任务时的反馈（界面根布局显示） */
    /** 成果小票：每次完成番茄 / 任务的数据留一份在本机，事后点「最近完成」/「最近专注」还能看 */
    val tickets = com.carpe.ideashell.data.focus.TicketStore(java.io.File(context.filesDir, "tickets.json"))

    val celebrations = com.carpe.ideashell.data.focus.CelebrationCenter().also { center ->
        center.todayMinutes = {
            daySummary.todayFocus.value?.takeIf { it.first == java.time.LocalDate.now() }?.second ?: 0
        }
        center.onPost = { c -> tickets.add(c.copy(todayMin = maxOf(center.todayMinutes(), c.minutes))) }
    }

    /** 专注：应用内倒计时，结束后写进滴答（create_focus），并把滴答里的专注读回来 */
    val focus = FocusRepository(
        context = context,
        api = didaApi,
        daySummary = daySummary,
        hasDida = { !credentials.didaToken.isNullOrBlank() },
        notifier = FocusNotifier(context.applicationContext),
        onProjectFocus = { project, startMs, endMs, taskId, title ->
            workspace.update { w ->
                val entry = com.carpe.ideashell.data.project.ProjectFocusLog(project, startMs, endMs, taskId, title)
                w.copy(focusLog = (w.focusLog + entry).takeLast(500))
            }
        },
        onCelebrate = { celebrations.post(it) },
        capturedBetween = { from, to -> database.captureDao().between(from, to).map { it.summary.ifBlank { it.body }.trim() }.filter { it.isNotEmpty() } },
        autoBreak = { settings.current.autoBreak },
        breakMinutes = { kind ->
            when (kind) {
                com.carpe.ideashell.data.focus.FocusKind.SHORT_BREAK -> settings.current.shortBreakMin
                com.carpe.ideashell.data.focus.FocusKind.LONG_BREAK -> settings.current.longBreakMin
                else -> null
            }
        },
    )

    /** 专注小部件 + 记录时间河小部件 */
    val widgets = ExtraWidgets(
        context = context.applicationContext,
        focus = focus,
        notes = notes,
        settings = settings,
        credentials = credentials,
        todayFocusMin = { daySummary.todayFocus.value?.takeIf { it.first == LocalDate.now() }?.second },
        cacheFile = File(context.filesDir, "river_widget_cache.json"),
    )

    /** 法定节假日 / 调休（联网同步，日历里显示「休 / 班」） */
    val holidays = HolidayRepository(File(context.filesDir, "holidays"), appScope)

    /** 备份与迁移：导出 / 导入文件，或存进闪念贝壳里的备份笔记 */
    val backup = BackupService(
        workspace = workspace,
        settings = settings,
        revisit = revisit,
        ideashell = ideashellApi,
        appVersion = BuildConfig.VERSION_NAME,
    )

    /** 项目 / 任务笔记 / 项目主页（防弹笔记法） */
    val projects = ProjectService(
        ideashell = ideashellApi,
        dida = didaApi,
        notes = notes,
        captures = captures,
        habits = habits,
        daySummary = daySummary,
        store = workspace,
        hasDida = { !credentials.didaToken.isNullOrBlank() },
        onTaskDone = { task, ref, review -> celebrateTaskDone(task, ref, review) },
    )

    /** 语音整理的上下文：热词（文件夹 / 项目 / 标签 / 待办标题）+ 未完成待办列表，只用本地已有的数据 */
    val voiceContext = com.carpe.ideashell.data.asr.VoiceContext(
        folders = { folders.folders.value.map { it.name } },
        projects = { projects.projects },
        todos = todos,
    )

    /** 任务完成：把这个任务一路记下的进展、累计专注、复盘汇成一张反馈卡（什么都没有就不打扰，只留「已完成」提示） */
    private fun celebrateTaskDone(task: com.carpe.ideashell.data.dida.DidaTask, ref: com.carpe.ideashell.data.project.TaskNoteRef?, review: String) {
        appScope.launch {
            val records = mutableListOf<com.carpe.ideashell.data.focus.Celebration.Entry>()
            if (ref != null) {
                val lines = runCatching { com.carpe.ideashell.core.notes.NoteSections.progressLines(ideashellApi.noteDetail(ref.noteId).content) }
                    .getOrDefault(emptyList())
                records += lines.map { line ->
                    val body = com.carpe.ideashell.core.notes.NoteSections.splitStamp(line).second
                    com.carpe.ideashell.data.focus.Celebration.Entry("进展", body)
                }
            }
            if (review.isNotBlank()) records += com.carpe.ideashell.data.focus.Celebration.Entry("复盘", review.trim())
            val tf = focus.summary.value?.byTask?.get(task.id)
            val focusMin = tf?.weekMin ?: 0
            if (records.isEmpty() && focusMin <= 0) return@launch
            val stats = buildList {
                if (focusMin > 0) add("近 7 天专注 ${if (focusMin >= 60) "${focusMin / 60} 小时" + (if (focusMin % 60 > 0) " ${focusMin % 60} 分钟" else "") else "$focusMin 分钟"}")
                if (records.isNotEmpty()) add("${records.size} 条记录")
            }
            celebrations.post(
                com.carpe.ideashell.data.focus.Celebration(
                    kind = com.carpe.ideashell.data.focus.Celebration.Kind.TASK,
                    title = com.carpe.ideashell.core.parse.TodoMeta.cleanTitle(task.title),
                    headline = "任务完成",
                    message = com.carpe.ideashell.data.focus.Cheer.task(records.isNotEmpty()),
                    stats = stats,
                    records = records,
                    weekMinutes = focusMin,
                    taskId = task.id,
                ),
            )
        }
    }

    init {
        startSurfaceSync(context.applicationContext)
        watchNetworkForPendingTodos(context.applicationContext)
        // 进程被杀后重新起来：让专注通知 / 闹钟与存盘的状态一致，并补记到点没来得及记的专注
        focus.restore()
        appScope.launch { focus.settle() }
    }

    /** 网络恢复时，把离线期间记下的待办操作提交给滴答（进程在时立刻提交，进程不在时由后台任务兜底） */
    private fun watchNetworkForPendingTodos(appContext: Context) {
        runCatching {
            val cm = appContext.getSystemService(android.net.ConnectivityManager::class.java) ?: return
            cm.registerDefaultNetworkCallback(object : android.net.ConnectivityManager.NetworkCallback() {
                override fun onAvailable(network: android.net.Network) {
                    if (todos.pendingCount.value == 0) return
                    appScope.launch {
                        if (todos.flushPending()) todos.refresh(force = true)
                    }
                }
            })
        }
    }

    /**
     * 待办数据或「常驻通知」开关一变，就重绘小部件与通知；
     * 滴答连接 / 断开时安排或取消后台定时刷新。
     */
    @OptIn(FlowPreview::class)
    private fun startSurfaceSync(appContext: Context) {
        appScope.launch {
            combine(
                todos.state.map { it.overview }.distinctUntilChanged(),
                settings.state.map { it.persistentNotification to it.focusGoalMin }.distinctUntilChanged(),
                daySummary.todayFocus,
                focus.session,
                focus.pendingBreak,
            ) { _, _, _, _, _ -> }
                .debounce(300)
                .collect {
                    surfaces.updateAll()
                    widgets.updateFocus()
                }
        }
        // 重温提醒：开关或时刻一变就重新安排（也保证每次进应用都对齐到下一个提醒时刻）
        appScope.launch {
            settings.state
                .map { it.revisitReminder to it.revisitReminderMinutes }
                .distinctUntilChanged()
                .collect { (enabled, minutes) -> RevisitReminderScheduler.apply(appContext, enabled, minutes) }
        }
        // 分享菜单第一行的「直接分享」目标：项目增删 / 改状态后重新发布
        appScope.launch {
            workspace.state
                .map { DirectShare.projectKeywords(it) }
                .distinctUntilChanged()
                .collect { DirectShare.publish(appContext, it) }
        }
        // 每周自动备份到闪念贝壳
        appScope.launch {
            settings.state
                .map { it.autoCloudBackup }
                .distinctUntilChanged()
                .collect { CloudBackupScheduler.apply(appContext, it) }
        }
        // 今天的重温都做完了，就把「今天有 N 条待重温」的提醒收掉
        appScope.launch {
            revisit.today
                .map { it.total > 0 && it.remaining == 0 }
                .distinctUntilChanged()
                .collect { finished -> if (finished) RevisitNotifier.cancel(appContext) }
        }
        appScope.launch {
            credentials.didaConnected.collect { connected ->
                if (connected) {
                    TodoRefreshScheduler.schedule(appContext)
                    DaySummaryScheduler.schedule(appContext)
                    // 进应用时已经过了 23:20 且今天还没生成：补一次
                    appScope.launch { runCatching { DaySummaryAuto.runIfDue(this@AppContainer) } }
                } else {
                    TodoRefreshScheduler.cancel(appContext)
                    DaySummaryScheduler.cancel(appContext)
                }
                surfaces.updateAll()
                widgets.updateAll()
            }
        }
    }
}
