import Foundation

enum CaptureKind: String, CaseIterable, Identifiable {
    case todo = "待办", daily = "Daily Note", note = "笔记"
    /// 结审（开启并连接后才出现），直接存进当前钉住的审计项目：
    /// 线索（独立 Markdown，可转疑点）/ 想法（阅读笔记，写进当天工作日志）/ 证据 / 法规 / 待办（结审项目里的任务，不走滴答）
    case idea = "结审想法", evidence = "结审证据", regulation = "结审法规", clue = "结审线索", sjzTodo = "结审待办"
    /// 派活：不是记录，而是把这段话交给 Agent（WorkBuddy / opencode）去做；有可用的 Agent 时才出现
    case agent = "派活"
    var id: String { rawValue }

    var isSjz: Bool { self == .clue || self == .idea || self == .evidence || self == .regulation || self == .sjzTodo }

    static func available(sjz: Bool, agent: Bool = false) -> [CaptureKind] {
        allCases.filter { ($0.isSjz ? sjz : true) && ($0 != .agent || agent) }
    }

    var icon: String {
        switch self {
        case .todo: return "checkmark.circle"
        case .daily: return "text.append"
        case .note: return "note.text"
        case .clue: return "lightbulb"
        case .idea: return "text.bubble"
        case .evidence: return "doc.badge.plus"
        case .regulation: return "book.closed"
        case .sjzTodo: return "checklist"
        case .agent: return "paperplane"
        }
    }
}

struct CaptureAnalysis {
    /// 去掉强制前缀后的原文（保留 #标签），追加到 Daily Note 时使用
    var text: String
    /// 再去掉 #标签 后的正文，笔记和待办使用
    var body: String
    var tags: [String]
    var folderName: String?
    var todo: ParsedTodo
    /// 用户用前缀明确指定的类型
    var forced: CaptureKind?
    /// 自动判断的类型
    var recommended: CaptureKind
    /// 开头写了 @WorkBuddy / @opencode：交给谁
    var agentTarget: DispatchTarget? = nil

    var kind: CaptureKind { forced ?? recommended }
}

/// 万能输入解析，移植自安卓端 `CaptureParser.kt`：
/// - 前缀强制类型：`待办 …` / `todo …` / `提醒我 …`、`日记 …` / `daily …`、`笔记 …` / `note …`
/// - `#标签` 会被抽出（要求前面是行首或空白，避免误伤 C#、邮箱）
/// - 开头写 `@WorkBuddy` / `@opencode`：直接派活给它（只在有可用 Agent 时识别）
/// - 自动判断：待办 = 含「今天及以后的明确时间」或「明天及以后的日期」；笔记 = 带标签；其余追加到 Daily Note
enum CaptureParser {
    /// 结审已启用并连接时，才识别「线索 / 想法 / 证据 / 法规」前缀（由 AppModel 同步）
    nonisolated(unsafe) static var sjzOn = false
    private static let sep = #"(?:\s*[:：,，]\s*|\s+)"#
    private static let prefixes: [(RX, CaptureKind)] = [
        // 结审待办：写进结审当前钉住项目的任务（不走滴答）；要放在「待办」前面，免得被当成普通待办
        (RX("^(?:结审待办|审计待办|审待办)" + sep, multiline: false, ignoreCase: true), .sjzTodo),
        (RX("^(?:待办|todo|提醒我?)" + sep, multiline: false, ignoreCase: true), .todo),
        (RX("^(?:日记|daily)" + sep, multiline: false, ignoreCase: true), .daily),
        (RX("^(?:笔记|note)" + sep, multiline: false, ignoreCase: true), .note),
        (RX("^(?:线索|clue)" + sep, multiline: false, ignoreCase: true), .clue),
        (RX("^(?:想法|idea)" + sep, multiline: false, ignoreCase: true), .idea),
        (RX("^(?:证据|evidence)" + sep, multiline: false, ignoreCase: true), .evidence),
        (RX("^(?:法规|regulation)" + sep, multiline: false, ignoreCase: true), .regulation),
        (RX("^派活" + sep, multiline: false, ignoreCase: true), .agent),
    ]
    private static let reTag = RX(#"(^|[\s\u3000])#([^\s#@]+)"#, multiline: false)
    private static let reMention = RX(#"^@([A-Za-z]+)(?![A-Za-z0-9_])(?:\s*[:：,，]\s*|\s+)?"#, multiline: false, ignoreCase: true)
    private static let reMultiSpace = RX(#"[ \t]{2,}"#, multiline: false)

    static func analyze(_ input: String, now: Date = Date(), sjz: Bool? = nil, agents: [DispatchTarget] = [], light: Bool = false) -> CaptureAnalysis {
        var text = input.trimmed
        var forced: CaptureKind?
        let sjzOn = sjz ?? Self.sjzOn
        var agentTarget: DispatchTarget?
        if let m = reMention.first(in: text), m.range.location == 0,
           let t = mentioned(m.group(1), in: agents) {
            forced = .agent
            agentTarget = t
            text = reMention.replace(in: text, with: "").trimmed
        }
        for (re, kind) in prefixes where forced == nil {
            if kind.isSjz && !sjzOn { continue }
            if kind == .agent && agents.isEmpty { continue }
            if let m = re.first(in: text), m.range.location == 0 {
                forced = kind
                text = re.replace(in: text, with: "").trimmed
                break
            }
        }

        // 派活：整段文字原样交给 Agent，不需要识别标签 / 日期（长内容上这些正则很慢，会拖慢输入框弹出）
        if light || forced == .agent {
            return CaptureAnalysis(
                text: text, body: text, tags: [], folderName: nil, todo: ParsedTodo(content: text),
                forced: forced, recommended: .agent, agentTarget: agentTarget
            )
        }

        var tags: [String] = []
        let folderName: String? = nil
        var body = reTag.replace(in: text) { m in
            tags.append(m.group(2))
            return m.group(1)
        }
        body = reMultiSpace.replace(in: body, with: " ").trimmed

        let todo = TodoParser.parse(body, now: now)
        let today = Day.today()
        var futureCue = false
        if let d = todo.date, d >= today { futureCue = todo.time != nil || d > today }

        let recommended: CaptureKind
        if futureCue { recommended = .todo }
        else if !tags.isEmpty || folderName != nil { recommended = .note }
        else { recommended = .daily }

        var seen = Set<String>()
        return CaptureAnalysis(
            text: text, body: body,
            tags: tags.filter { seen.insert($0).inserted },
            folderName: folderName, todo: todo, forced: forced, recommended: recommended, agentTarget: agentTarget
        )
    }

    /// @ 后面写的字母对应哪个 Agent：名字或简称的开头几个字母就行（@op、@wo、@oc…），有歧义不算
    private static func mentioned(_ token: String, in agents: [DispatchTarget]) -> DispatchTarget? {
        let k = token.lowercased()
        let hits = agents.filter { $0.aliases.contains { $0.hasPrefix(k) } }
        return hits.count == 1 ? hits[0] : nil
    }

    private static func normInfer(_ s: String) -> String {
        RX(#"[\s_\-·]+"#, multiline: false).replace(in: s.lowercased(), with: "")
    }

    private static func dropTrailingS(_ s: String) -> String { s.hasSuffix("s") ? String(s.dropLast()) : s }

    /// 智能推断文件夹：正文里出现了某个已有文件夹的名字（取最长匹配，排除 Daily Note 文件夹）
    static func inferFolder(_ body: String, folders: [IdeashellApi.Folder]) -> IdeashellApi.Folder? {
        let lower = body.lowercased()
        var best: IdeashellApi.Folder?
        var bestLen = 0
        for f in folders {
            let n = normInfer(f.name)
            if n.count < 2 || dropTrailingS(n) == "dailynote" { continue }
            if lower.contains(n) && n.count > bestLen {
                best = f
                bestLen = n.count
            }
        }
        return best
    }

    /// 按名称找文件夹：完全相同 → 忽略大小写 / 空格 / 末尾 s → 包含
    static func matchFolder(_ name: String?, folders: [IdeashellApi.Folder]) -> IdeashellApi.Folder? {
        guard let name, !name.trimmed.isEmpty else { return nil }
        let n = dropTrailingS(normInfer(name))
        func norm(_ f: IdeashellApi.Folder) -> String { dropTrailingS(normInfer(f.name)) }
        return folders.first { $0.name.caseInsensitiveCompare(name) == .orderedSame }
            ?? folders.first { norm($0) == n }
            ?? folders.first { norm($0).contains(n) }
    }
}
