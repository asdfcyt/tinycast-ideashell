import Foundation

extension AppModel {
    func openQuickAdd(text: String = "", kind: CaptureKind? = nil, date: String? = nil, time: String? = nil, material: String? = nil) {
        quickAddText = text
        quickAddMaterial = material
        quickAddKind = kind
        quickAddDate = date
        quickAddTime = time
        showQuickAdd = true
    }

    /// 有没有能接活的 Agent（右键菜单里「派活」是否可用）
    var canDispatch: Bool { !DispatchTarget.available.isEmpty }

    /// 把一段内容（想法 / Daily Note / 笔记）带进「调度」页：内容作为「资料」附上（和指令分开），
    /// 输入框里只写要它做什么（留空 = 处理资料），再选新开还是继续对话，⌘↩ 派出去。`target` = 右键二级菜单里选的 Agent
    func openDispatch(with text: String, target: DispatchTarget) {
        let t = text.trimmed
        guard !t.isEmpty else { return }
        UserDefaults.standard.set(target.rawValue, forKey: "dispatch.lastTarget")
        let draft = WorkbenchDraft.shared
        draft.targetId = target.rawValue
        draft.material = t
        draft.continueChat = false
        draft.error = nil
        // 等右键菜单收起来再切页：两个动画叠在一起、同时还要重排整个列表，会卡
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) { [weak self] in
            self?.section = .workbench
            draft.focusTick += 1
        }
    }

    /// 标题栏的加号 / ⌘N：在日历里按「添加待办」处理（带上选中的日子），其他页面是普通的万能输入
    func openQuickAddHere() {
        if section == .calendar {
            openQuickAdd(kind: .todo, date: calendarDay >= Day.today() ? calendarDay : nil)
        } else {
            openQuickAdd()
        }
    }

    /// 万能输入的提交：按类型分流（待办 → 滴答；Daily Note → 追加到今天；笔记 → 新建，可带标签 / 文件夹）。返回给用户看的结果文案。
    /// `priority`：只对待办有效；`defaultDate`：待办没写日期时用（日历里点「添加待办」带进来）。
    func submitCapture(_ a: CaptureAnalysis, kind: CaptureKind, priority: Int = 0, defaultDate: String? = nil, defaultTime: String? = nil, images: [ComposerImage] = [], newNote: String? = nil) async throws -> String {
        switch kind {
        case .agent:
            throw McpError.tool("「派活」不走这里")
        case .todo:
            let title = a.todo.content.trimmed
            guard !title.isEmpty else { throw McpError.tool("待办内容为空") }
            let date = a.todo.date ?? defaultDate
            // 自己写了日期就按自己写的；没写日期、用的是日历带进来的日子，就用点出来的时间
            let time = date == nil ? nil : (a.todo.time ?? (a.todo.date == nil ? defaultTime : nil))
            if hasDida {
                if let t = try await dida.createTask(title: title, date: date, time: time, priority: priority, tags: a.tags.map { $0.trimmingCharacters(in: CharacterSet(charactersIn: "# ")) }.filter { !$0.isEmpty }) { lastCreated = .todo(t) }
                invalidateHistory()
                Task {
                    await loadOverview(silent: true)
                    if section == .calendar { await loadCalendar() }
                }
            } else if hasIdeashell {
                try await ideashell.createTodo(title, date: date, time: time)
            } else {
                throw McpError.noCredential
            }
            return "已添加待办" + (date.map { " · " + Day.label($0) + (time.map { " " + $0 } ?? "") } ?? "")

        case .daily:
            guard hasIdeashell else { throw McpError.noCredential }
            let fitted = try await fitNoteImages(images)
            var text = ComposerImage.stripMarker(a.text).trimmed
            guard !text.isEmpty || !fitted.isEmpty else { throw McpError.tool("内容为空") }
            // 只贴了图没写字：条目里留一个占位，图片作为附件挂在今天的 Daily Note 上
            if text.isEmpty { text = "[图片 \(fitted.count) 张]" }
            let now = Date()
            try await daily.append(text, at: now, images: fitted)
            let c = Day.cal.dateComponents([.hour, .minute], from: now)
            let flat = text.components(separatedBy: .newlines).map(\.trimmed).filter { !$0.isEmpty }.joined(separator: " ")
            lastCreated = .daily(date: Day.string(now), entry: DailyEntry(time: String(format: "%02d:%02d", c.hour ?? 0, c.minute ?? 0), text: flat))
            invalidateHistory()
            Task { await loadDailyToday(ifStale: false) }
            Task { if section == .calendar { await loadCalendar() } }
            return "已记入今天的 Daily Note" + (fitted.isEmpty ? "" : " · \(fitted.count) 张图片")

        case .sjzTodo:
            // 结审待办：直接在当前钉住的审计项目里新建任务（不经过滴答），关联钉住的线索
            guard hasSjz else { throw McpError.tool("先到「设置」开启并连接结审") }
            let title = a.todo.content.trimmed
            guard !title.isEmpty else { throw McpError.tool("待办内容为空") }
            await refreshSjzTarget()
            let project = sjzPin.project
            guard !project.isEmpty else { throw McpError.tool("请先在设置里钉住项目") }
            let date = a.todo.date ?? defaultDate
            let time = date == nil ? nil : (a.todo.time ?? (a.todo.date == nil ? defaultTime : nil))
            let level = priority >= 5 ? "high" : (priority >= 3 ? "medium" : (priority >= 1 ? "low" : "medium"))
            let id = try await sjz.createTask(project: project, subject: title, description: time.map { "时间 " + $0 } ?? "",
                                              dueDate: date ?? "", priority: level, related: sjzPin.clueId.isEmpty ? [] : [sjzPin.clueId])
            lastCreated = .sjzTask(project: project, id: id)
            Task { await loadOverview(silent: true) }
            let place = sjzTargetTitle.isEmpty ? "" : "（\(sjzTargetTitle)）"
            return "已添加结审待办" + (date.map { " · " + Day.label($0) + (time.map { " " + $0 } ?? "") } ?? "") + place

        case .clue, .idea, .evidence, .regulation:
            // 结审：不经过闪念贝壳 / 滴答，直接存进钉住的审计项目；文字和图片按顺序混排
            guard hasSjz else { throw McpError.tool("先到「设置」开启并连接结审") }
            guard !a.text.trimmed.isEmpty || !images.isEmpty else { throw McpError.tool("内容为空") }
            return try await submitSjzCompose(text: a.text, tags: a.tags, images: images, kind: kind, newNote: newNote)

        case .note:
            guard hasIdeashell else { throw McpError.noCredential }
            let fitted = try await fitNoteImages(images)
            let body = ComposerImage.stripMarker(a.body).trimmed
            guard !body.isEmpty || !fitted.isEmpty else { throw McpError.tool("内容为空") }
            var folder: IdeashellApi.Folder?
            var folderNote = ""
            let folders = (try? await ideashell.listFolders()) ?? []
            if let name = a.folderName {
                folder = CaptureParser.matchFolder(name, folders: folders)
                if folder == nil { folderNote = "（文件夹「\(name)」不存在，已放在未归档）" }
            } else {
                folder = CaptureParser.inferFolder(body, folders: folders)
            }
            let first = body.split(whereSeparator: \.isNewline).first.map(String.init)?.trimmed ?? body
            let title = first.isEmpty ? "图片笔记 " + Self.clockLabel(Date()) : String(first.prefix(30))
            try await ideashell.createNote(title: title, body: body, tags: a.tags, folderId: folder?.id, images: fitted)
            invalidateHistory()
            Task {
                await loadTimeline(silent: true)
                if section == .calendar { await loadCalendar() }
            }
            return "已保存笔记" + (fitted.isEmpty ? "" : " · \(fitted.count) 张图片") + (folder.map { " 📁" + $0.name } ?? "") + folderNote
        }
    }

    private static func clockLabel(_ d: Date) -> String {
        let c = Day.cal.dateComponents([.month, .day, .hour, .minute], from: d)
        return String(format: "%02d-%02d %02d:%02d", c.month ?? 0, c.day ?? 0, c.hour ?? 0, c.minute ?? 0)
    }

    /// 笔记 / Daily Note 的图片附件：压到服务端的上限内（单张 ≤ 5MB、最多 9 张）
    private func fitNoteImages(_ images: [ComposerImage]) async throws -> [(name: String, data: Data)] {
        guard !images.isEmpty else { return [] }
        guard images.count <= DropImages.maxImages else { throw McpError.tool("一次最多带 \(DropImages.maxImages) 张图片") }
        let fitted = await Task.detached(priority: .userInitiated) {
            images.enumerated().compactMap { i, im -> (name: String, data: Data)? in
                let name = im.name.trimmed.isEmpty ? "图片-\(i + 1)" : im.name
                guard let r = DropImages.fit(im.data, name: name) else { return nil }
                return (name: r.name, data: r.data)
            }
        }.value
        guard !fitted.isEmpty else { throw McpError.tool("图片读取失败，请换一张试试") }
        return fitted
    }

    /// 主窗口里的短暂提示
    func showNotice(_ text: String) {
        notice = text
        Task {
            try? await Task.sleep(nanoseconds: 3_000_000_000)
            if notice == text { notice = nil }
        }
    }
}
