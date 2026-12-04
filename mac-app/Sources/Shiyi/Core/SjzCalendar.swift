import SwiftUI

// MARK: - 日历里的结审数据（只读展示）
//
// 结审的任务 / 线索 / 想法 / 取证单 / 资料清单 / 工作小结只用来在日历里「看」：
// 数据只放在本机内存里，不会写进滴答清单，也不会写进闪念贝壳。

/// 结审里的一件事（线索 / 想法 / 取证单 / 资料清单 / 工作小结），落在日历的某一天
struct SjzCalItem: Identifiable, Hashable {
    enum Kind: String { case clue, idea, evidence, dataRequest, summary, doc }

    let id: String
    let kind: Kind
    let project: String
    let projectTitle: String
    var title: String
    var detail: String = ""
    /// 落在日历的哪一天（线索 / 想法：记录日；取证单：发出日；资料清单：要求提供日；小结：统计期间的最后一天）
    var day: String
    /// 有跨度的事项（资料清单：发出日 → 要求提供日）的起点
    var startDay: String?
    /// 已经逾期（资料清单过了要求提供日还没收回）
    var overdue = false
    /// 已经处理完（线索已排除 / 已出取证单）：淡色显示
    var settled = false
    /// 这是「编辑节点」：线索 / 想法在创建之后又改过，落在编辑那天（创建那天另有一个创建节点）；文书落在最近更新那天
    var edited = false
    /// HH:mm：线索 / 想法的记录时间、编辑时间、小结的更新时间；没有具体时间（取证单 / 资料清单 / 文书）为空
    var clock = ""
    var docPath: String?
    var capture: SjzCapture?
    var outstanding: SjzOutstanding?
    var summary: SjzSummary?

    var kindLabel: String {
        switch kind {
        case .clue: return "疑点线索"
        case .idea: return "想法"
        case .evidence: return "取证单"
        case .dataRequest: return "资料清单"
        case .summary: return "工作小结"
        case .doc: return "文书更新"
        }
    }

    var icon: String {
        if edited && kind != .doc { return "pencil.circle.fill" }
        switch kind {
        case .doc: return "doc.text.fill"
        case .clue: return "lightbulb.fill"
        case .idea: return "text.bubble.fill"
        case .evidence: return "tray.and.arrow.up.fill"
        case .dataRequest: return "list.clipboard.fill"
        case .summary: return "doc.richtext.fill"
        }
    }

    var color: Color { Self.color(for: kind) }

    static func color(for kind: Kind) -> Color {
        switch kind {
        case .clue: return Color(red: 0.86, green: 0.62, blue: 0.10)
        case .idea: return Color(red: 0.17, green: 0.69, blue: 0.75)
        case .evidence: return Color(red: 0.61, green: 0.45, blue: 0.88)
        case .dataRequest: return Color(red: 0.36, green: 0.55, blue: 0.94)
        case .summary: return Color(red: 0.25, green: 0.64, blue: 0.49)
        case .doc: return Color(red: 0.82, green: 0.42, blue: 0.55)
        }
    }

    /// 同一天里的先后：逾期的在前，然后线索、取证单、资料清单、想法、小结
    var rank: Int {
        if overdue { return 0 }
        switch kind {
        case .clue: return 1
        case .evidence: return 2
        case .dataRequest: return 3
        case .idea: return 4
        case .summary: return 5
        case .doc: return 6
        }
    }

    /// 一行放得下的说明：类型 · 状态 / 日期 · 项目名（项目名放最后并截短，放不下先被截掉）
    var subtitle: String {
        let short = kindLabel.replacingOccurrences(of: "疑点", with: "").replacingOccurrences(of: "工作", with: "")
        var parts = [short + (edited && kind != .doc ? "·编辑" : "")]
        if !detail.isEmpty { parts.append(detail) }
        parts.append(projectTitle.count > 7 ? String(projectTitle.prefix(7)) + "…" : projectTitle)
        return parts.joined(separator: " · ")
    }
}

// MARK: - 读取

extension AppModel {
    /// 读结审各项目的线索 / 想法 / 取证单 / 资料清单 / 工作小结。5 分钟内不重复读；某个项目读失败就保留它原来的内容
    func loadSjzCalendar(force: Bool = false) async {
        guard hasSjz else {
            if !sjzCalItems.isEmpty { sjzCalItems = [] }
            return
        }
        if sjzOverview == nil { await refreshSjzOverview() }
        guard let projects = sjzOverview?.projects, !projects.isEmpty else { return }
        if !force, let at = sjzCalAt, Date().timeIntervalSince(at) < 300 { return }
        guard !sjzCalLoading else { return }
        sjzCalLoading = true
        defer { sjzCalLoading = false }

        var fresh: [SjzCalItem] = []
        var keep: Set<String> = []
        let today = Day.today()
        for p in projects {
            let title = p.title.isEmpty ? p.name : p.title
            do {
                // 五类内容并行读取，比逐个等快得多；任何一类失败，该项目整体沿用旧内容
                async let cluesT = sjz.captures(project: p.name, kind: "clue", limit: 300)
                async let ideasT = sjz.captures(project: p.name, kind: "idea", limit: 300)
                async let outsT = sjz.outstanding(project: p.name)
                async let sumsT = sjz.summaries(project: p.name, limit: 60)
                async let docsT = sjz.documents(project: p.name, perType: 20)
                let (clues, ideas, outs, sums, docs) = try await (cluesT, ideasT, outsT, sumsT, docsT)
                for c in clues where c.parentId.isEmpty { fresh += Self.calItems(capture: c, project: p.name, title: title) }
                for c in ideas where c.parentId.isEmpty { fresh += Self.calItems(capture: c, project: p.name, title: title) }
                var seen = Set<String>()
                for ph in docs.phases { for ty in ph.items { for d in ty.docs where seen.insert(d.path).inserted {
                    if let it = Self.calItem(doc: d, type: ty.label, project: p.name, title: title) { fresh.append(it) }
                } } }
                for o in outs { if let it = Self.calItem(outstanding: o, project: p.name, title: title, today: today) { fresh.append(it) } }
                for s in sums { if let it = Self.calItem(summary: s, project: p.name, title: title) { fresh.append(it) } }
            } catch {
                keep.insert(p.name)
            }
        }
        let names = Set(projects.map(\.name))
        let kept = sjzCalItems.filter { keep.contains($0.project) && names.contains($0.project) }
        // 本次读失败的项目沿用旧内容；全部失败时不更新「读取时间」，下次进日历再试
        if keep.count < projects.count { sjzCalAt = Date() }
        sjzCalItems = fresh + kept
        await loadSjzDoneTasks(projects: projects)
    }

    /// 已完成的结审任务：读失败的项目沿用旧的；还有改动没发给结审时先不读（服务端还没记上刚完成的那条，读回来会把它丢掉）
    func loadSjzDoneTasks(projects: [SjzProjectStat]) async {
        guard !SjzSyncQueue.shared.isBusy else { return }
        var fresh: [DidaTask] = []
        var failed: Set<String> = []
        for p in projects {
            do { fresh += try await sjz.completedTasks(project: p.name, title: p.title.isEmpty ? p.name : p.title) }
            catch { failed.insert(p.name) }
        }
        let names = Set(projects.map(\.name))
        let kept = sjzDoneTasks.filter { t in
            guard let pn = SjzTasks.parse(t.id)?.project else { return false }
            return failed.contains(pn) && names.contains(pn)
        }
        guard !SjzSyncQueue.shared.isBusy else { return }
        let all = fresh + kept
        if all != sjzDoneTasks { sjzDoneTasks = all }
    }

    private static func firstLine(_ s: String) -> String {
        s.split(separator: "\n", omittingEmptySubsequences: true).first.map(String.init)?.trimmed ?? ""
    }

    /// 一条线索 / 想法：创建那天一个节点；如果之后又编辑过（编辑日晚于创建日），编辑那天再有一个编辑节点，
    /// 两个节点互相写明对方的日期，翻日历就能顺着看到「创建 → 编辑」
    private static func calItems(capture c: SjzCapture, project: String, title: String) -> [SjzCalItem] {
        guard var made = calItem(capture: c, project: project, title: title) else { return [] }
        guard let ed = c.editedDate, Day.string(ed) > made.day else { return [made] }
        let editDay = Day.string(ed)
        let edit = SjzCalItem(id: "cap-edit:\(project):\(c.id)", kind: made.kind, project: project, projectTitle: title, title: made.title,
                          detail: "创建于 \(made.day.dropFirst(5)) · " + (made.detail.isEmpty ? "编辑" : made.detail),
                          day: editDay, settled: made.settled, edited: true, clock: clockText(ed), capture: c)
        made.detail = (made.detail.isEmpty ? "" : made.detail + " · ") + "\(editDay.dropFirst(5)) 编辑过"
        return [made, edit]
    }

    private static func calItem(doc d: SjzDocItem, type: String, project: String, title: String) -> SjzCalItem? {
        let day = String(d.updated.prefix(10))
        guard Day.parse(day) != nil else { return nil }
        var name = d.title.isEmpty ? d.docNo : d.title
        if name.isEmpty { name = type }
        var parts: [String] = [type]
        if !d.docNo.isEmpty, d.docNo != name { parts.append(d.docNo) }
        if !d.statusLabel.isEmpty { parts.append(d.statusLabel) }
        return SjzCalItem(id: "doc:\(project):\(d.path)", kind: .doc, project: project, projectTitle: title, title: name,
                          detail: parts.joined(separator: " · "), day: day, edited: true, docPath: d.path)
    }

    private static func calItem(capture c: SjzCapture, project: String, title: String) -> SjzCalItem? {
        guard let d = c.date else { return nil }
        let kind: SjzCalItem.Kind = c.kind == "clue" ? .clue : .idea
        var name = firstLine(c.title)
        if name.isEmpty { name = firstLine(c.summary) }
        if name.isEmpty { name = kind == .clue ? "（线索）" : "（想法）" }
        var detail = c.statusLabel
        if kind == .idea, !c.toClue.isEmpty { detail = "已转线索" }
        return SjzCalItem(id: "cap:\(project):\(c.id)", kind: kind, project: project, projectTitle: title, title: name, detail: detail,
                          day: Day.string(d), settled: ["excluded", "converted"].contains(c.status), clock: clockText(d), capture: c)
    }

    private static func calItem(outstanding o: SjzOutstanding, project: String, title: String, today: String) -> SjzCalItem? {
        let isList = o.kind == "data_request"
        let sent = o.sentAt.isEmpty || Day.parse(o.sentAt) == nil ? nil : o.sentAt
        let due = o.dueAt.isEmpty || Day.parse(o.dueAt) == nil ? nil : o.dueAt
        // 资料清单一定按「要求提供日期」；取证单发出时填了要求收回日期的，也一样画成「发出 → 收回」的时间段
        let ranged = isList || due != nil
        guard let day = ranged ? (due ?? sent) : sent else { return nil }
        var name = o.title.isEmpty ? o.no : o.title
        if name.isEmpty { name = isList ? "资料清单" : "取证单" }
        var parts: [String] = []
        if !o.unit.isEmpty { parts.append(o.unit) }
        if let sent {
            let n = Day.diff(sent, today)
            if n > 0 { parts.append("已发出 \(n) 天未收回") }
            else { parts.append("今天发出") }
        }
        if let due { parts.append(isList ? "要求 \(due.dropFirst(5)) 前提供" : "要求 \(due.dropFirst(5)) 前收回") }
        let overdue = ranged && due.map { $0 < today } == true
        return SjzCalItem(id: "out:\(project):\(o.path)", kind: isList ? .dataRequest : .evidence, project: project, projectTitle: title,
                          title: name, detail: parts.joined(separator: " · "), day: day,
                          startDay: ranged && sent != nil && sent! < day ? sent : nil, overdue: overdue, outstanding: o)
    }

    private static func calItem(summary s: SjzSummary, project: String, title: String) -> SjzCalItem? {
        let parts = s.period.components(separatedBy: " ~ ").map { String($0.prefix(10)) }
        var day = parts.last.flatMap { Day.parse($0) != nil ? $0 : nil }
        if day == nil { day = s.date.map(Day.string) }
        guard let day else { return nil }
        let start = parts.first.flatMap { Day.parse($0) != nil && $0 < day ? $0 : nil }
        return SjzCalItem(id: "sum:\(project):\(s.path)", kind: .summary, project: project, projectTitle: title,
                          title: "\(s.kindLabel)" + (s.title.isEmpty ? "" : " · " + s.title), detail: s.shortPeriod, day: day,
                          startDay: start, summary: s)
    }

    private static func clockText(_ d: Date) -> String {
        let c = Day.cal.dateComponents([.hour, .minute], from: d)
        return String(format: "%02d:%02d", c.hour ?? 0, c.minute ?? 0)
    }
}

// MARK: - 日历里要显示的结审数据

/// 日历里的一条「横条」：跨好几天的事项（有开始日的结审任务、资料清单的「发出 → 要求提供」）画成连续的条，
/// 像甘特图的横条一样直接画在日历的格子里
struct CalBar: Identifiable {
    let id: String
    let title: String
    let start: String
    let end: String
    let color: Color
    let done: Bool
    let overdue: Bool
    let icon: String?
    var task: DidaTask?
    var item: SjzCalItem?
}

extension AppModel {
    /// 日历里要显示的全部待办：滴答任务（读过的日期范围）+ 结审未完成任务（只读展示，不写进滴答）
    var calTaskPool: [DidaTask] {
        var dict = calendarTasks.filter { !SjzTasks.owns($0.key) }
        if hasSjz {
            for t in (sjzOverview?.next ?? []) + sjzLocalAdds.map(\.task) {
                let d = SjzTasks.make(t)
                dict[d.id] = d
            }
            // 已完成的：同一条在未完成列表里（刚恢复）就以未完成为准
            for t in sjzDoneTasks where dict[t.id] == nil { dict[t.id] = t }
        }
        // 结审发出取证单时生成的「收回」待办：日历里只留取证单自己的「发出 → 收回」横条，不再单独出一条待办
        return dict.values.filter { !$0.content.contains("#取证单收回") }
    }

    /// 结审的线索 / 想法 / 取证单 / 资料清单 / 小结
    var calSjzVisible: [SjzCalItem] { hasSjz ? sjzCalItems : [] }

    func calSjzItems(on day: String) -> [SjzCalItem] {
        calSjzVisible.filter { $0.day == day }.sorted { $0.rank != $1.rank ? $0.rank < $1.rank : $0.title < $1.title }
    }

    func calSjzByDay() -> [String: [SjzCalItem]] {
        Dictionary(grouping: calSjzVisible, by: \.day).mapValues { $0.sorted { $0.rank != $1.rank ? $0.rank < $1.rank : $0.title < $1.title } }
    }

    /// 要画成跨天横条的事项（开始日早于结束日）
    func calBars() -> [CalBar] {
        var out: [CalBar] = []
        let today = Day.today()
        for t in calTaskPool {
            guard let s = t.startDate, !s.isEmpty, let e = t.date, s < e else { continue }
            out.append(CalBar(id: t.id, title: t.cleanTitle, start: s, end: e, color: CalendarPalette.color(t), done: t.done,
                              overdue: !t.done && e < today, icon: nil, task: t))
        }
        for it in calSjzVisible {
            if it.kind == .dataRequest || it.kind == .evidence, let s = it.startDay, s < it.day {
                out.append(CalBar(id: it.id, title: it.title, start: s, end: it.day, color: it.color, done: it.settled, overdue: it.overdue,
                                  icon: it.icon, item: it))
            } else if it.kind == .evidence, it.outstanding != nil, it.day < today {
                // 取证单：发出那天 → 今天，还没收回的这段时间画成一条横条（收回后就不再延伸）
                out.append(CalBar(id: it.id, title: it.title, start: it.day, end: today, color: it.color, done: false, overdue: false,
                                  icon: it.icon, item: it))
            }
        }
        return out
    }

    // MARK: 打开

    /// 点一件结审事项：线索 / 想法 / 小结弹出预览窗口；取证单 / 资料清单在结审里打开
    func openCalItem(_ it: SjzCalItem) {
        switch it.kind {
        case .clue, .idea:
            if let c = it.capture { openSjzPreview(project: it.project, capture: c) }
        case .summary:
            if let s = it.summary { openSjzPreview(project: it.project, capture: s.asCapture) }
        case .evidence, .dataRequest:
            if let o = it.outstanding { openSjzDoc(project: it.project, path: o.path) }
        case .doc:
            if let p = it.docPath { openSjzDoc(project: it.project, path: p) }
        }
    }

    /// 在结审里打开
    func openCalItemInSjz(_ it: SjzCalItem) {
        switch it.kind {
        case .clue, .idea:
            if let c = it.capture { openSjzCapture(project: it.project, c) }
        case .summary:
            if let s = it.summary { openSjzDoc(project: it.project, path: s.path) }
        case .evidence, .dataRequest:
            if let o = it.outstanding { openSjzDoc(project: it.project, path: o.path) }
        case .doc:
            if let p = it.docPath { openSjzDoc(project: it.project, path: p) }
        }
    }
}
