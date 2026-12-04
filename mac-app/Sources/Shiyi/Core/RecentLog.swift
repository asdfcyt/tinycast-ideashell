import Foundation

/// 最近碰过的内容：编辑过 / 打开过的笔记、待办、日记。万能输入框的「最近」就读这里。
struct RecentRecord: Codable, Identifiable, Hashable {
    /// note|笔记 id、todo|任务 id、daily|日期
    var key: String
    /// note / todo / daily
    var kind: String
    /// edit = 改过，open = 打开看过
    var action: String
    var at: Double
    var title: String
    var snippet: String = ""
    /// 笔记 id；日记是那天 Daily Note 的笔记 id（可能还不知道）
    var noteId: String?
    var date: String?
    var task: DidaTask?

    var id: String { key }
}

@MainActor
final class RecentLog {
    static let shared = RecentLog()

    private(set) var records: [RecentRecord]
    private static let file = "recent-edits.json"
    private static let cap = 60

    private init() {
        if let s = LocalStore.read(Self.file), let d = s.data(using: .utf8),
           let list = try? JSONDecoder().decode([RecentRecord].self, from: d) {
            records = list
        } else {
            records = []
        }
    }

    func note(_ id: String, title: String, snippet: String = "", edited: Bool) {
        guard !id.isEmpty else { return }
        let old = records.first { $0.key == "note|" + id }
        put(RecentRecord(key: "note|" + id, kind: "note", action: edited ? "edit" : (old?.action == "edit" && Self.fresh(old) ? "edit" : "open"),
                         at: Date().timeIntervalSince1970,
                         title: title.isEmpty ? (old?.title ?? "") : title,
                         snippet: snippet.isEmpty ? (old?.snippet ?? "") : snippet, noteId: id))
    }

    func task(_ t: DidaTask, edited: Bool) {
        let old = records.first { $0.key == "todo|" + t.id }
        put(RecentRecord(key: "todo|" + t.id, kind: "todo", action: edited ? "edit" : (old?.action == "edit" && Self.fresh(old) ? "edit" : "open"),
                         at: Date().timeIntervalSince1970, title: t.cleanTitle,
                         snippet: String(t.content.replacingOccurrences(of: "\n", with: " ").trimmed.prefix(100)), task: t))
    }

    func daily(date: String, text: String, noteId: String?) {
        put(RecentRecord(key: "daily|" + date, kind: "daily", action: "edit", at: Date().timeIntervalSince1970,
                         title: String(text.prefix(60)), snippet: text.count > 60 ? String(text.dropFirst(60).prefix(100)) : "",
                         noteId: noteId, date: date))
    }

    /// 打开详情后才知道标题 / 摘要：补到已有记录上，不改时间
    func fill(noteId: String, title: String, snippet: String) {
        guard let i = records.firstIndex(where: { $0.key == "note|" + noteId }) else { return }
        var r = records[i]
        if !title.isEmpty { r.title = title }
        if !snippet.isEmpty { r.snippet = snippet }
        guard r != records[i] else { return }
        records[i] = r
        save()
    }

    /// 刚改过的（一小时内）再被「打开」时仍算编辑
    private static func fresh(_ r: RecentRecord?) -> Bool {
        guard let r else { return false }
        return Date().timeIntervalSince1970 - r.at < 3600
    }

    private func put(_ r: RecentRecord) {
        records.removeAll { $0.key == r.key }
        records.insert(r, at: 0)
        if records.count > Self.cap { records.removeLast(records.count - Self.cap) }
        save()
    }

    private func save() {
        if let d = try? JSONEncoder().encode(records), let s = String(data: d, encoding: .utf8) { LocalStore.write(Self.file, s) }
    }
}

extension AppModel {
    /// 万能输入框「最近」里的内容：自己编辑 / 打开过的，加上最近新建的笔记、今天写的日记、最近新建的待办；按时间倒序
    func recentItems(limit: Int = 30) -> [SearchItem] {
        struct Row { var item: SearchItem; var at: Double }
        var rows: [String: Row] = [:]
        let projects = overview?.projects ?? [:]

        let f = DateFormatter()
        f.locale = Locale(identifier: "zh_CN")
        func stamp(_ at: Double, action: String) -> String {
            let d = Date(timeIntervalSince1970: at)
            let day = Day.string(d)
            f.dateFormat = "HH:mm"
            let hm = f.string(from: d)
            let when: String
            if day == Day.today() { when = hm }
            else if day == Day.add(Day.today(), days: -1) { when = "昨天 " + hm }
            else { f.dateFormat = "M/d HH:mm"; when = f.string(from: d) }
            return when + " " + action
        }

        // 1. 自己碰过的
        for r in RecentLog.shared.records {
            let action = r.action == "edit" ? "编辑" : "打开"
            switch r.kind {
            case "note":
                guard let id = r.noteId else { continue }
                let n = NoteInfo(id: id, title: r.title, summary: r.snippet.isEmpty ? nil : r.snippet, tags: [], createdAt: nil, text: nil)
                rows[r.key] = Row(item: SearchItem(id: "recent|" + r.key, source: .note, kind: "note", kindLabel: "笔记",
                                                   title: r.title.isEmpty ? "无标题笔记" : r.title, snippet: r.snippet,
                                                   context: stamp(r.at, action: action), score: r.at, icon: "note.text", payload: .note(n)), at: r.at)
            case "todo":
                guard var t = r.task else { continue }
                if let cur = localTask(t.id) { t = cur }
                var ctx = stamp(r.at, action: action)
                if let p = projects[t.projectId], !p.isEmpty { ctx = ctx + " · " + p }
                rows[r.key] = Row(item: SearchItem(id: "recent|" + r.key, source: .todo, kind: t.done ? "todo.done" : "todo", kindLabel: t.done ? "已完成" : "待办",
                                                   title: t.cleanTitle, snippet: r.snippet, context: ctx, score: r.at,
                                                   icon: t.done ? "checkmark.circle.fill" : "circle", payload: .todo(t)), at: r.at)
            case "daily":
                guard let date = r.date, let noteId = r.noteId ?? daily.cachedDays()[date]?.noteId ?? (date == Day.today() ? dailyToday?.noteId : nil) else { continue }
                rows[r.key] = Row(item: SearchItem(id: "recent|" + r.key, source: .daily, kind: "daily", kindLabel: "日记",
                                                   title: r.title, snippet: r.snippet, context: stamp(r.at, action: action), score: r.at,
                                                   icon: "book.pages", payload: .daily(noteId: noteId, date: date)), at: r.at)
            default: break
            }
        }

        // 2. 最近新建的（没经过拾忆里的编辑也能看到）
        for n in timeline.prefix(8) {
            let key = "note|" + n.id
            guard rows[key] == nil, let at = n.date?.timeIntervalSince1970 else { continue }
            let body = (n.summary ?? n.text ?? "").replacingOccurrences(of: "\n", with: " ").trimmed
            rows[key] = Row(item: SearchItem(id: "recent|" + key, source: .note, kind: "note", kindLabel: "笔记",
                                             title: n.title.isEmpty ? "无标题笔记" : n.title, snippet: String(body.prefix(120)),
                                             context: stamp(at, action: "新建"), score: at, icon: "note.text", payload: .note(n)), at: at)
        }
        if let d = dailyToday {
            let today = Day.today()
            let key = "daily|" + today
            if rows[key] == nil, let e = d.entries.last(where: { !$0.struck }), let at = Day.parse(today).map({ $0.timeIntervalSince1970 }) {
                let parts = e.time.split(separator: ":").compactMap { Double($0) }
                let t = at + (parts.first ?? 0) * 3600 + (parts.count > 1 ? parts[1] : 0) * 60
                rows[key] = Row(item: SearchItem(id: "recent|" + key, source: .daily, kind: "daily", kindLabel: "日记",
                                                 title: String(e.text.prefix(60)), snippet: e.text.count > 60 ? String(e.text.dropFirst(60).prefix(100)) : "",
                                                 context: stamp(t, action: "记录"), score: t, icon: "book.pages",
                                                 payload: .daily(noteId: d.noteId, date: today)), at: t)
            }
        }
        if let ov = overview {
            let cutoff = Date().addingTimeInterval(-3 * 86400).timeIntervalSince1970 * 1000
            var tasks: [DidaTask] = []
            for list in [ov.overdue, ov.upcoming, ov.undated] { tasks += list }
            let fresh = tasks.filter { !$0.id.hasPrefix(SjzTasks.prefix) && Double($0.createdAt ?? 0) >= cutoff }
                .sorted { ($0.createdAt ?? 0) > ($1.createdAt ?? 0) }.prefix(6)
            for t in fresh {
                let key = "todo|" + t.id
                guard rows[key] == nil, let ms = t.createdAt else { continue }
                let at = Double(ms) / 1000
                var ctx = stamp(at, action: "新建")
                if let p = projects[t.projectId], !p.isEmpty { ctx = ctx + " · " + p }
                rows[key] = Row(item: SearchItem(id: "recent|" + key, source: .todo, kind: "todo", kindLabel: "待办", title: t.cleanTitle,
                                                 snippet: String(t.content.replacingOccurrences(of: "\n", with: " ").trimmed.prefix(100)),
                                                 context: ctx, score: at, icon: "circle", payload: .todo(t)), at: at)
            }
        }

        return rows.values.sorted { $0.at != $1.at ? $0.at > $1.at : $0.item.id < $1.item.id }.prefix(limit).map(\.item)
    }
}
