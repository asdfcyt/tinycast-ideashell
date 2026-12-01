import AppKit
import SwiftUI

/*
 * 阅读器里的 AI 助手：针对当前这篇文章的连续对话。
 * 参考 Sider / Monica / Brave Leo / 豆包 / Kimi 浏览器助手这类「网页阅读 AI」的共同做法：
 * · 连续对话：上一轮的问答都带着，追问「那它呢」「再说详细点」也能接上；
 * · 划词即上下文：在文章里选中文字，输入条上方出现「引用」，问的就是这一段（结合全文解释）；
 * · 追问建议：每次回答后给几个可以接着问的问题，点一下就问；
 * · 右键菜单里直接 AI 解释 / 白话 / 翻译选中的文字；
 * · 回答可复制、摘到便签、重新生成；摘要同时放在文章最上面。
 * · 对话记录存在本机：再打开同一篇文章会带出上次的对话，输入条上的「历史对话」可以翻看、继续或删除任何一次。
 * 文章文字只在发起提问时读一次发给设置里的 AI 服务，不保存；本机只存问答。
 */

// MARK: - 历史对话（按次保存在本机）

struct ReaderChatRecord: Codable, Identifiable, Equatable {
    var id: String
    /// 文章链接（去掉 # 之后的部分，和 ReaderCache 的键一致）
    var url: String
    var title: String
    var generic: Bool
    var updated: Date
    var turns: [ReaderChat.Turn]

    var firstQuestion: String { turns.first(where: { $0.role == .user })?.text ?? "" }
}

@MainActor
final class ReaderChatHistory: ObservableObject {
    static let shared = ReaderChatHistory()

    /// 新的在前
    @Published private(set) var records: [ReaderChatRecord] = []
    private var saveTask: Task<Void, Never>?
    private static let file = "reader-chats.json"
    private static let limit = 200

    private init() {
        if let text = LocalStore.read(Self.file), let d = text.data(using: .utf8),
           let list = try? JSONDecoder().decode([ReaderChatRecord].self, from: d) { records = list }
    }

    func record(_ id: String) -> ReaderChatRecord? { records.first { $0.id == id } }
    func latest(forKey key: String) -> ReaderChatRecord? { records.first { $0.url == key } }

    func save(_ r: ReaderChatRecord) {
        records.removeAll { $0.id == r.id }
        records.insert(r, at: 0)
        if records.count > Self.limit { records.removeLast(records.count - Self.limit) }
        scheduleSave()
    }

    func remove(_ id: String) {
        records.removeAll { $0.id == id }
        scheduleSave()
    }

    private func scheduleSave() {
        saveTask?.cancel()
        saveTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: 500_000_000)
            guard !Task.isCancelled, let self else { return }
            if let d = try? JSONEncoder().encode(self.records), let text = String(data: d, encoding: .utf8) {
                LocalStore.write(Self.file, text)
            }
        }
    }
}

// MARK: - 对话状态（跟着阅读器走：收起助手条后继续生成，再打开还在）

@MainActor
final class ReaderChat: ObservableObject {
    struct Turn: Identifiable, Equatable, Codable {
        enum Role: String, Codable { case user, assistant }
        var id = UUID()
        var role: Role
        /// 显示给用户看的文字
        var text: String
        /// 用户轮：真正发给模型的内容（含指令和引用）
        var prompt = ""
        /// 用户轮：这一问引用的选中文字
        var quote = ""
        /// 摘要那一问（用户轮），以及它的回答（助手轮：对话里只写「已生成」，摘要内容放在 prompt 里，供后面的追问参考）
        var summary = false
        /// 助手轮：模型建议的追问
        var follow: [String] = []
    }

    enum Action {
        case summary, plain, explain, translate
        case ask(String)
    }

    weak var reader: ReaderController?
    @Published private(set) var turns: [Turn] = []
    @Published private(set) var busy = false
    @Published private(set) var status = ""
    @Published var error: String?
    private var job: Task<Void, Never>?
    private var gen = 0
    private static let marker = "===追问==="

    // 当前这次对话在历史里的身份
    private var convoID = UUID().uuidString
    private var convoKey: String?
    private var convoTitle = ""
    private var convoGeneric = false
    /// 从历史列表点了别的文章里的对话：文章打开后用它
    var pendingLoad: String?
    /// 这次打开的文章已经试过带出上次的对话了（免得点了「新对话」之后又被带回来）
    private var restoreTried = false

    var currentID: String { convoID }

    // MARK: 发起

    /// `quote`：用户在文章里选中的文字（解释 / 翻译必须有；白话和提问有就带上）
    func start(_ action: Action, quote: String = "") {
        guard !busy, let reader else { return }
        guard let m = AppModel.current, m.hasLlm else {
            error = "还没有设置 AI 模型：到「设置」里填 API Key 之后就能用。"
            return
        }
        let q = quote.trimmed
        let display: String, instruction: String, wait: String
        var isSummary = false
        switch action {
        case .summary:
            isSummary = true
            display = "摘要"
            instruction = "给整篇文章做摘要。摘要部分严格按这个格式：第一行是一句话核心结论（不超过 60 字，不加序号和符号）；之后每行以「- 」开头，共 3 到 5 条要点，每条不超过 40 字。"
            wait = "正在通读这篇文章…"
        case .plain:
            if q.isEmpty {
                display = "白话讲讲"
                instruction = "用通俗的大白话把这篇文章讲给不熟悉这个领域的人听，必要时解释专业词，控制在 300 字内。"
            } else {
                display = "白话解释这段"
                instruction = "用通俗的大白话解释用户选中的这段文字，必要时解释专业词，控制在 200 字内。"
            }
            wait = "正在组织语言…"
        case .explain:
            guard !q.isEmpty else { error = "先在文章里选中要解释的文字"; return }
            display = "解释这段"
            instruction = "解释用户选中的那段文字：它在说什么、涉及的背景或术语，结合全文语境，控制在 200 字内。"
            wait = "正在理解这段文字…"
        case .translate:
            guard !q.isEmpty else { error = "先在文章里选中要翻译的文字"; return }
            display = "翻译这段"
            instruction = "把用户选中的文字翻译成流畅、准确的简体中文，保留专有名词和数字；如果它本来就是中文，就翻译成英文。先给译文，如有需要留意的术语再用一句话点出。"
            wait = "正在翻译…"
        case let .ask(text):
            let t = text.trimmed
            guard !t.isEmpty else { return }
            display = t
            instruction = t
            wait = "正在查阅这篇文章…"
        }
        guard ReaderAIGate.confirm(reader.url, action: "回答") else { return }
        error = nil
        var user = Turn(role: .user, text: display)
        user.prompt = instruction + (q.isEmpty ? "" : "\n\n用户选中的文字：\n" + q)
        user.quote = q
        user.summary = isSummary
        if turns.isEmpty {
            convoKey = ReaderCache.key(reader.url)
            convoGeneric = reader.generic
            convoTitle = ""
        }
        turns.append(user)
        begin(m.llm, isSummary: isSummary, wait: wait)
    }

    /// 最后一条回答不满意：丢掉它，用同样的问题再答一次
    func regenerate() {
        guard !busy, let m = AppModel.current, m.hasLlm, turns.count >= 2,
              turns[turns.count - 1].role == .assistant, turns[turns.count - 2].role == .user else { return }
        let u = turns[turns.count - 2]
        turns.removeLast()
        error = nil
        begin(m.llm, isSummary: u.summary, wait: "正在重新组织回答…")
    }

    func stop() {
        job?.cancel()
        gen += 1
        busy = false
        if let last = turns.last, last.role == .assistant, last.text.isEmpty { turns.removeLast() }
        persist()
    }

    /// 开新对话：当前这次留在历史里
    func clear() {
        guard !turns.isEmpty || busy || error != nil else { return }
        wipe()
        restoreTried = true
    }

    /// 换文章：当前对话留在历史里，新文章打开后再带出它自己的上次对话
    func reset() {
        restoreTried = false
        guard !turns.isEmpty || busy || error != nil else { return }
        wipe()
    }

    private func wipe() {
        job?.cancel()
        gen += 1
        persist()
        turns = []
        busy = false
        error = nil
        status = ""
        convoID = UUID().uuidString
        convoKey = nil
        convoTitle = ""
    }

    /// 文章打开好了：带出这篇文章上次的对话（或历史列表里点的那一次）
    func restore() {
        guard let reader, !busy, turns.isEmpty, !restoreTried else { return }
        restoreTried = true
        let key = ReaderCache.key(reader.url)
        let history = ReaderChatHistory.shared
        if let id = pendingLoad {
            pendingLoad = nil
            if let r = history.record(id), r.url == key {
                adopt(r)
                reader.aiBarTick += 1
            }
            return
        }
        if let key, let r = history.latest(forKey: key) { adopt(r) }
    }

    /// 历史列表里点了同一篇文章的某次对话：换成它
    func load(_ r: ReaderChatRecord) {
        if busy { stop() }
        persist()
        adopt(r)
        restoreTried = true
        reader?.aiBarTick += 1
    }

    private func adopt(_ r: ReaderChatRecord) {
        turns = r.turns
        convoID = r.id
        convoKey = r.url
        convoTitle = r.title
        convoGeneric = r.generic
        error = nil
        status = ""
    }

    private func persist() {
        guard let key = convoKey else { return }
        let kept = turns.filter { !($0.role == .assistant && $0.text.isEmpty) }
        guard !kept.isEmpty else { return }
        if let reader, ReaderCache.key(reader.url) == key {
            let t = reader.pageTitle.replacingOccurrences(of: "最新财新周刊｜", with: "").trimmed
            if !t.isEmpty { convoTitle = t }
        }
        if convoTitle.isEmpty { convoTitle = URL(string: key)?.host ?? "文章" }
        ReaderChatHistory.shared.save(ReaderChatRecord(id: convoID, url: key, title: convoTitle, generic: convoGeneric, updated: Date(), turns: kept))
    }

    // MARK: 生成

    private func begin(_ llm: LlmClient, isSummary: Bool, wait: String) {
        let a = Turn(role: .assistant, text: "")
        turns.append(a)
        gen += 1
        let myGen = gen
        busy = true
        status = wait
        job = Task { await run(llm, id: a.id, isSummary: isSummary, myGen: myGen) }
    }

    private func run(_ llm: LlmClient, id: UUID, isSummary: Bool, myGen: Int) async {
        guard let reader else { return }
        let article = await reader.articleText()
        guard myGen == gen else { return }
        guard !article.isEmpty else { fail(id, "读不到这页的正文", myGen); return }
        guard let idx = turns.firstIndex(where: { $0.id == id }) else { return }
        // 带上之前的来回（最近 6 轮），第一条必须是用户说的
        var history: [(role: String, content: String)] = []
        for t in turns[..<idx].suffix(12) {
            let c = t.role == .user ? t.prompt : (t.prompt.isEmpty ? t.text : t.prompt)
            if !c.isEmpty { history.append((role: t.role == .user ? "user" : "assistant", content: c)) }
        }
        while history.first?.role == "assistant" { history.removeFirst() }
        let system = Self.system(title: reader.pageTitle, article: article)
        var acc = ""
        do {
            for try await d in llm.streamChat(system: system, messages: history) {
                guard myGen == gen else { return }
                acc += d
                // 摘要不在对话里重复显示（写好后直接放在文章最上面），所以这里只在写完时处理
                if !isSummary { apply(id, acc, streaming: true) }
            }
            guard myGen == gen else { return }
            let parts = Self.split(acc, streaming: false)
            if parts.body.isEmpty { fail(id, "AI 没有返回内容", myGen); return }
            if isSummary, reader.article, let s = Self.parseSummary(parts.body) {
                reader.showSummary(s)
                if let i = turns.firstIndex(where: { $0.id == id }) {
                    turns[i].text = "摘要已经生成，放在文章最上面了。"
                    turns[i].prompt = parts.body
                    turns[i].summary = true
                    turns[i].follow = parts.follow
                }
            } else {
                apply(id, acc, streaming: false)
            }
            busy = false
            persist()
        } catch {
            guard myGen == gen else { return }
            fail(id, error.localizedDescription, myGen)
        }
    }

    private func apply(_ id: UUID, _ raw: String, streaming: Bool) {
        guard let i = turns.firstIndex(where: { $0.id == id }) else { return }
        let s = Self.split(raw, streaming: streaming)
        if turns[i].text != s.body { turns[i].text = s.body }
        if turns[i].follow != s.follow { turns[i].follow = s.follow }
    }

    private func fail(_ id: UUID, _ message: String, _ myGen: Int) {
        guard myGen == gen else { return }
        if let i = turns.firstIndex(where: { $0.id == id }), turns[i].text.isEmpty { turns.remove(at: i) }
        error = message
        busy = false
        persist()
    }

    // MARK: 提示词与解析

    private static func system(title: String, article: String) -> String {
        """
        你是阅读助手，正在陪用户读一篇文章。只依据下面的文章回答，不要编造文章里没有的内容；文章里没有答案就直说，需要时可以补充常识，但要说明那是文章之外的。用简体中文，简洁清楚，可以用「- 」列表和 **加粗**。
        这是连续对话：结合前面的对话理解追问，以及「这个 / 它 / 上面那个」之类的指代；用户选中了文字时，那就是他说的「这个」；实在指代不清再反问，并给出 2 到 3 个可能的对象。
        回答写完后另起一行写 \(marker)，再给 2 到 3 个读者可能接着问的问题（每个不超过 20 字，一行一个，不加序号和符号）；没有合适的就不写。

        标题：\(title)

        正文：
        \(article)
        """
    }

    /// 把「回答 + ===追问=== + 几个问题」拆开；流式时先把可能是标记开头的尾巴藏起来，免得闪一下
    static func split(_ raw: String, streaming: Bool) -> (body: String, follow: [String]) {
        if let r = raw.range(of: marker) {
            let body = String(raw[..<r.lowerBound]).trimmed
            let follow = raw[r.upperBound...].components(separatedBy: "\n")
                .map { Self.clean($0) }
                .filter { !$0.isEmpty }
            return (body, Array(follow.prefix(3)))
        }
        var s = raw
        if streaming {
            for k in stride(from: marker.count - 1, through: 1, by: -1) where s.hasSuffix(String(marker.prefix(k))) {
                s.removeLast(k)
                break
            }
        }
        return (s.trimmed, [])
    }

    private static func clean(_ s: String) -> String {
        var t = s.trimmingCharacters(in: .whitespaces)
        for p in ["- ", "• ", "· ", "* ", "#"] where t.hasPrefix(p) { t = String(t.dropFirst(p.count)).trimmingCharacters(in: .whitespaces) }
        if let r = t.range(of: "^[0-9]+[.、)）]\\s*", options: .regularExpression) { t.removeSubrange(r) }
        return t.replacingOccurrences(of: "**", with: "").trimmingCharacters(in: .whitespaces)
    }

    /// 「一句话结论 + 若干条 - 要点」→ 文章顶部摘要卡片的内容
    private static func parseSummary(_ text: String) -> ReaderCache.Summary? {
        var lead = ""
        var points: [String] = []
        for raw in text.components(separatedBy: "\n") {
            let line = raw.trimmingCharacters(in: .whitespaces)
            if line.isEmpty { continue }
            let isPoint = ["- ", "• ", "· ", "* "].contains { line.hasPrefix($0) } || line.range(of: "^[0-9]+[.、)）]", options: .regularExpression) != nil
            let c = clean(line)
            if c.isEmpty { continue }
            if isPoint { points.append(c) } else if lead.isEmpty { lead = c } else { points.append(c) }
        }
        if lead.isEmpty, !points.isEmpty { lead = points.removeFirst() }
        return lead.isEmpty ? nil : ReaderCache.Summary(lead: lead, points: Array(points.prefix(6)))
    }
}

