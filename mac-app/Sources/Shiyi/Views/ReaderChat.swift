import AppKit
import SwiftUI
import UniformTypeIdentifiers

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
    /// 置顶（旧数据里没有这一项，所以是可选的）
    var pinned: Bool? = nil

    var firstQuestion: String { turns.first(where: { $0.role == .user })?.text ?? "" }

    /// 搜索：标题、链接、每一句问和答里有没有这个词
    func matches(_ q: String) -> Bool {
        if title.localizedCaseInsensitiveContains(q) || url.localizedCaseInsensitiveContains(q) { return true }
        return turns.contains { $0.text.localizedCaseInsensitiveContains(q) || $0.quote.localizedCaseInsensitiveContains(q) }
    }

    /// 搜索命中时，在列表里显示命中的那句话的前后一小段
    func snippet(_ q: String) -> String? {
        for t in turns {
            for src in [t.text, t.quote] {
                let flat = src.replacingOccurrences(of: "\n", with: " ")
                guard let fr = flat.range(of: q, options: [.caseInsensitive, .diacriticInsensitive]) else { continue }
                let a = flat.index(fr.lowerBound, offsetBy: -14, limitedBy: flat.startIndex) ?? flat.startIndex
                let b = flat.index(fr.upperBound, offsetBy: 44, limitedBy: flat.endIndex) ?? flat.endIndex
                return (a > flat.startIndex ? "…" : "") + String(flat[a ..< b]) + (b < flat.endIndex ? "…" : "")
            }
        }
        return nil
    }

    private static let dateFmt: DateFormatter = {
        let f = DateFormatter()
        f.locale = Locale(identifier: "zh_CN")
        f.dateFormat = "yyyy-MM-dd HH:mm"
        return f
    }()

    /// 导出成 Markdown：`level` 是标题层级（单次导出 1，整篇文章下的多次对话用 3）
    func markdown(level: Int = 1) -> String {
        let h = String(repeating: "#", count: level)
        var out = level == 1 ? "# \(title)\n\n> [原文](\(url)) · \(Self.dateFmt.string(from: updated))\n\n" : "\(h) \(Self.dateFmt.string(from: updated))\n\n"
        for t in turns {
            switch t.role {
            case .user:
                if !t.quote.isEmpty {
                    out += t.quote.components(separatedBy: "\n").map { "> " + $0 }.joined(separator: "\n") + "\n\n"
                }
                out += "**我：** " + t.text + "\n\n"
            case .assistant:
                let body = t.summary && !t.prompt.isEmpty ? t.prompt : t.text
                out += "**AI：**\n\n" + Self.stripCites(body) + "\n\n"
            }
        }
        return out
    }

    static func stripCites(_ s: String) -> String {
        s.replacingOccurrences(of: #"\s?\[\d{1,3}\](?!\()"#, with: "", options: .regularExpression)
    }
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
        var r = r
        r.pinned = record(r.id)?.pinned
        records.removeAll { $0.id == r.id }
        records.insert(r, at: 0)
        // 超出上限时丢最旧的，置顶的不丢
        while records.count > Self.limit, let i = records.lastIndex(where: { $0.pinned != true }) { records.remove(at: i) }
        scheduleSave()
    }

    func togglePin(_ id: String) {
        guard let i = records.firstIndex(where: { $0.id == id }) else { return }
        records[i].pinned = records[i].pinned == true ? nil : true
        scheduleSave()
    }

    /// 把一批对话按文章归在一起，整理成一份 Markdown
    static func markdown(_ list: [ReaderChatRecord]) -> String {
        if list.count == 1 { return list[0].markdown() }
        var order: [String] = []
        var groups: [String: [ReaderChatRecord]] = [:]
        for r in list {
            if groups[r.url] == nil { order.append(r.url) }
            groups[r.url, default: []].append(r)
        }
        var out = "# 拾忆 · AI 阅读对话\n\n"
        for u in order {
            guard let g = groups[u], let first = g.first else { continue }
            out += "## \(first.title)\n\n> [原文](\(u))\n\n"
            for r in g.sorted(by: { $0.updated < $1.updated }) { out += r.markdown(level: 3) }
        }
        return out
    }

    /// 存成 .md 文件
    static func export(_ list: [ReaderChatRecord], name: String) {
        guard !list.isEmpty else { return }
        let panel = NSSavePanel()
        panel.allowedContentTypes = [UTType(filenameExtension: "md") ?? .plainText]
        let safe = name.replacingOccurrences(of: "/", with: "-").replacingOccurrences(of: ":", with: "-")
        panel.nameFieldStringValue = (safe.isEmpty ? "AI 阅读对话" : String(safe.prefix(50))) + ".md"
        panel.canCreateDirectories = true
        guard panel.runModal() == .OK, let url = panel.url else { return }
        do {
            try markdown(list).write(to: url, atomically: true, encoding: .utf8)
            AppModel.current?.showNotice("已导出")
        } catch {
            AppModel.current?.showNotice("导出失败：\(error.localizedDescription)")
        }
    }

    static func copyMarkdown(_ list: [ReaderChatRecord]) {
        guard !list.isEmpty else { return }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(markdown(list), forType: .string)
        AppModel.current?.showNotice("已复制 Markdown")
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
        /// 问的是文章库（跨文章问答），不是当前这篇（可选：旧数据里没有）
        var lib: Bool? = nil
        /// 文章库回答里 [n] 对应的文章（n 从 1 起）
        var docs: [Doc]? = nil
        struct Doc: Codable, Equatable {
            var title: String
            var url: String
        }
    }

    enum Action {
        case summary, plain, explain, translate
        case ask(String)
        /// 跨文章问答：问我收藏（星标 + 聊过）的文章
        case library(String)
    }

    weak var reader: ReaderController?
    @Published private(set) var turns: [Turn] = []
    @Published private(set) var busy = false
    @Published private(set) var status = ""
    @Published var error: String?
    /// 这篇文章一共有多少段：回答里的出处标记 [n] 在 1...citeCount 范围内才可点（0 = 还没读过正文）
    @Published private(set) var citeCount = 0
    /// 长文章的「分段要点」只做一次：同一篇文章的追问直接复用
    private var digestKey = ""
    private var digestText = ""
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
            instruction = "用通俗易懂的大白话解释用户选中的那段文字：它在说什么、涉及的背景，专业术语要讲明白，结合全文语境，控制在 200 字内。"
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
        case let .library(text):
            let t = text.trimmed
            guard !t.isEmpty else { return }
            display = t
            instruction = t
            wait = "正在翻我的文章库…"
        }
        if case .library = action {} else {
            guard ReaderAIGate.confirm(reader.url, action: "回答") else { return }
        }
        error = nil
        var user = Turn(role: .user, text: display)
        if case .library = action { user.lib = true }
        user.prompt = instruction + (q.isEmpty ? "" : "\n\n用户选中的文字：\n" + q)
        user.quote = q
        user.summary = isSummary
        if turns.isEmpty {
            convoKey = ReaderCache.key(reader.url)
            convoGeneric = reader.generic
            convoTitle = ""
        }
        turns.append(user)
        begin(m.llm, isSummary: isSummary, lib: user.lib == true, wait: wait)
    }

    /// 最后一条回答不满意：丢掉它，用同样的问题再答一次
    func regenerate() {
        guard !busy, let m = AppModel.current, m.hasLlm, turns.count >= 2,
              turns[turns.count - 1].role == .assistant, turns[turns.count - 2].role == .user else { return }
        let u = turns[turns.count - 2]
        turns.removeLast()
        error = nil
        begin(m.llm, isSummary: u.summary, lib: u.lib == true, wait: "正在重新组织回答…")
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
        citeCount = 0
        digestKey = ""
        digestText = ""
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

    /// 带出旧对话后，读一下当前正文有多少段，旧回答里的 [n] 出处才能点
    private func refreshCites() {
        Task { [weak self] in
            guard let self, let reader = self.reader else { return }
            let n = await reader.articleParas().count
            if self.citeCount == 0 { self.citeCount = n }
        }
    }

    private func adopt(_ r: ReaderChatRecord) {
        refreshCites()
        turns = r.turns
        convoID = r.id
        convoKey = r.url
        convoTitle = r.title
        convoGeneric = r.generic
        error = nil
        status = ""
    }

    /// 当前这次对话的快照（保存历史、导出用）
    func snapshot() -> ReaderChatRecord? {
        guard let key = convoKey else { return nil }
        let kept = turns.filter { !($0.role == .assistant && $0.text.isEmpty) }
        guard !kept.isEmpty else { return nil }
        if let reader, ReaderCache.key(reader.url) == key {
            let t = reader.pageTitle.replacingOccurrences(of: "最新财新周刊｜", with: "").trimmed
            if !t.isEmpty { convoTitle = t }
        }
        if convoTitle.isEmpty { convoTitle = URL(string: key)?.host ?? "文章" }
        return ReaderChatRecord(id: convoID, url: key, title: convoTitle, generic: convoGeneric, updated: Date(), turns: kept)
    }

    private func persist() {
        if let r = snapshot() { ReaderChatHistory.shared.save(r) }
    }

    // MARK: 生成

    private func begin(_ llm: LlmClient, isSummary: Bool, lib: Bool = false, wait: String) {
        var a = Turn(role: .assistant, text: "")
        if lib { a.lib = true }
        turns.append(a)
        gen += 1
        let myGen = gen
        busy = true
        status = wait
        job = Task {
            if lib { await runLibrary(llm, id: a.id, myGen: myGen) } else { await run(llm, id: a.id, isSummary: isSummary, myGen: myGen) }
        }
    }

    private func run(_ llm: LlmClient, id: UUID, isSummary: Bool, myGen: Int) async {
        guard let reader else { return }
        let paras = await reader.articleParas()
        guard myGen == gen else { return }
        guard !paras.isEmpty else { fail(id, "读不到这页的正文", myGen); return }
        citeCount = paras.count
        guard let idx = turns.firstIndex(where: { $0.id == id }) else { return }
        // 带上之前的来回（最近 6 轮），第一条必须是用户说的
        var history: [(role: String, content: String)] = []
        for t in turns[..<idx].filter({ $0.lib != true }).suffix(12) {
            let c = t.role == .user ? t.prompt : (t.prompt.isEmpty ? t.text : t.prompt)
            if !c.isEmpty { history.append((role: t.role == .user ? "user" : "assistant", content: c)) }
        }
        while history.first?.role == "assistant" { history.removeFirst() }

        // 正文：不长就整篇给；太长就摘要用分段要点、提问用「要点 + 最相关的原文」，免得被截断
        var article = Self.numbered(paras, 0 ..< paras.count)
        var long = false
        if article.count > Self.directLimit {
            long = true
            let key = "\(ReaderCache.key(reader.url) ?? "")#\(paras.count)#\(article.count)"
            let question = idx > 0 ? (turns[idx - 1].quote + " " + turns[idx - 1].text) : ""
            let hits: String? = isSummary ? nil : Self.retrieve(paras, query: question, budget: Self.directLimit - 3000)
            if isSummary || hits == nil || digestKey == key {
                // 要点：同一篇已经做过就复用
                if digestKey != key {
                    do {
                        digestText = try await digest(llm, paras: paras, myGen: myGen)
                        digestKey = key
                    } catch {
                        guard myGen == gen else { return }
                        fail(id, error.localizedDescription, myGen)
                        return
                    }
                    guard myGen == gen else { return }
                }
                article = digestText
                if let hits { article += "\n\n以下是和问题最相关的原文段落（节选）：\n" + hits }
            } else if let hits {
                article = hits
            }
            status = isSummary ? "正在写摘要…" : "正在查阅这篇文章…"
        }
        let system = Self.system(title: reader.pageTitle, article: article, long: long, cite: !isSummary)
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
            // 聊过的文章进文章库：这时手上有整篇正文，索引卡可以做得准
            if let key = convoKey {
                let t = reader.pageTitle.replacingOccurrences(of: "最新财新周刊｜", with: "").trimmed
                let text = (long && !digestText.isEmpty) ? digestText : paras.joined(separator: "\n")
                ArticleLibrary.shared.noteChatted(key: key, title: t.isEmpty ? (URL(string: key)?.host ?? "文章") : t, text: text)
            }
        } catch {
            guard myGen == gen else { return }
            fail(id, error.localizedDescription, myGen)
        }
    }

    // MARK: 跨文章问答

    private static let librarySystem = """
    你是用户的文章库助手。下面是用户收藏（加过星标）或和 AI 聊过的文章的「索引卡」，每张前面有编号 [n]，包含标题、摘要和关键词（只是索引，不是全文）。
    根据用户的问题找出相关的文章：用「- **标题** [n]：一句话说明它和问题的关系」的格式列出，相关度高的在前，最多 5 篇；如果用户是想了解某个话题，再用两三句话综合这些文章的观点。
    只依据索引卡，不要编造；没有相关的就直说「文章库里没有找到相关的文章」。引用文章必须带它的编号 [n]，编号只能用下面出现过的。简体中文，简洁。
    """

    private func runLibrary(_ llm: LlmClient, id: UUID, myGen: Int) async {
        let lib = ArticleLibrary.shared
        lib.syncMembers()
        guard let idx = turns.firstIndex(where: { $0.id == id }), idx > 0 else { return }
        let question = turns[idx - 1].prompt
        let docs = lib.search(question, limit: 40)
        guard !docs.isEmpty else {
            fail(id, "文章库还是空的：给文章加星标，或者和 AI 聊一聊，它们就会进来。", myGen)
            return
        }
        if let i = turns.firstIndex(where: { $0.id == id }) {
            turns[i].docs = docs.map { Turn.Doc(title: $0.title, url: $0.url) }
        }
        var cards = ""
        for (k, c) in docs.enumerated() {
            let sum = c.summary.isEmpty ? String(c.seed.prefix(160)).replacingOccurrences(of: "\n", with: " ") : c.summary
            cards += "[\(k + 1)] \(c.title)" + (c.host.isEmpty ? "" : "（\(c.host)）") + "\n"
            if !sum.isEmpty { cards += "摘要：\(sum)\n" }
            if !c.keywords.isEmpty { cards += "关键词：\(c.keywords.joined(separator: "、"))\n" }
            cards += "\n"
        }
        var history: [(role: String, content: String)] = []
        for t in turns[..<idx].filter({ $0.lib == true }).suffix(8) {
            let c = t.role == .user ? t.prompt : t.text
            if !c.isEmpty { history.append((role: t.role == .user ? "user" : "assistant", content: c)) }
        }
        while history.first?.role == "assistant" { history.removeFirst() }
        let pending = lib.pending
        status = pending > 0 ? "正在翻文章库（还有 \(pending) 张索引卡在后台整理）…" : "正在翻文章库…"
        let system = Self.librarySystem + "\n\n文章库（共 \(docs.count) 篇）：\n\n" + cards
        var acc = ""
        do {
            for try await d in llm.streamChat(system: system, messages: history) {
                guard myGen == gen else { return }
                acc += d
                if let i = turns.firstIndex(where: { $0.id == id }), turns[i].text != acc.trimmed { turns[i].text = acc.trimmed }
            }
            guard myGen == gen else { return }
            if acc.trimmed.isEmpty { fail(id, "AI 没有返回内容", myGen); return }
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

    private static func system(title: String, article: String, long: Bool, cite: Bool) -> String {
        let cites = cite
            ? "正文每段前面有编号 [n]。回答里凡是依据正文某一段得出的内容，在那句话末尾用 [n] 标出出处（一处最多 2 个，如 [3] 或 [3][7]；只能用正文里出现过的编号，不要编造；文章之外的常识不要标）。"
            : "回答里不要出现 [n] 这样的编号。"
        let longNote = long ? "这篇文章很长，下面给你的是整理后的要点和原文节选，不一定覆盖全文；证据不足时直说，不要硬编。\n" : ""
        return """
        你是阅读助手，正在陪用户读一篇文章。只依据下面的文章回答，不要编造文章里没有的内容；文章里没有答案就直说，需要时可以补充常识，但要说明那是文章之外的。用简体中文，简洁清楚，可以用「- 」列表和 **加粗**。
        这是连续对话：结合前面的对话理解追问，以及「这个 / 它 / 上面那个」之类的指代；用户选中了文字时，那就是他说的「这个」；实在指代不清再反问，并给出 2 到 3 个可能的对象。
        \(cites)
        \(longNote)回答写完后另起一行写 \(marker)，再给 2 到 3 个读者可能接着问的问题（每个不超过 20 字，一行一个，不加序号和符号）；没有合适的就不写。

        标题：\(title)

        正文：
        \(article)
        """
    }

    // MARK: 长文章：分段要点 + 检索

    /// 整篇直接给模型的字数上限，超过就走分段 / 检索
    private static let directLimit = 12000
    private static let paraCap = 1800

    /// 给第 range 段加上编号：`[3] 正文…`
    private static func numbered(_ paras: [String], _ range: Range<Int>) -> String {
        range.map { "[\($0 + 1)] " + (paras[$0].count > paraCap ? String(paras[$0].prefix(paraCap)) + "…" : paras[$0]) }
            .joined(separator: "\n")
    }

    /// 按字数把段落切成连续的几块（每块至少一段）
    private static func chunks(_ paras: [String], size: Int) -> [Range<Int>] {
        var out: [Range<Int>] = []
        var start = 0
        var n = 0
        for i in paras.indices {
            let c = min(paras[i].count, paraCap) + 8
            if n + c > size, i > start {
                out.append(start ..< i)
                start = i
                n = 0
            }
            n += c
        }
        if start < paras.count { out.append(start ..< paras.count) }
        return out
    }

    /// 长文章先分段读：每一段让模型提炼要点（带段落编号），最多同时跑 4 段；返回按顺序拼好的要点
    private func digest(_ llm: LlmClient, paras: [String], myGen: Int) async throws -> String {
        let total = paras.reduce(0) { $0 + min($1.count, Self.paraCap) }
        let parts = Self.chunks(paras, size: max(7000, total / 24 + 1))
        var results = [String](repeating: "", count: parts.count)
        var done = 0
        status = "文章比较长，分 \(parts.count) 段阅读…"
        var next = 0
        let texts = parts.map { Self.numbered(paras, $0) }
        try await withThrowingTaskGroup(of: (Int, String).self) { group in
            func launch() {
                guard next < parts.count else { return }
                let i = next
                next += 1
                let text = texts[i]
                let sys = """
                你在帮人通读一篇长文章。下面是文章的第 \(i + 1) / \(parts.count) 部分，每段前面有编号 [n]。\
                提炼这一部分的要点：4 到 8 条，每条一行、以「- 」开头、不超过 60 字，保留关键的数字、人名、结论和转折；每条末尾用 [n] 标出依据的段落编号（1 到 2 个）。只输出要点，不要别的。
                """
                group.addTask { (i, try await llm.chatText(system: sys, user: text, timeout: 90)) }
            }
            for _ in 0 ..< min(4, parts.count) { launch() }
            while let (i, t) = try await group.next() {
                results[i] = t
                done += 1
                if myGen == gen { status = "正在分段阅读 \(done) / \(parts.count)…" }
                launch()
            }
        }
        return "文章很长，下面是按顺序整理的各部分要点（方括号里是依据的段落编号）：\n\n"
            + results.enumerated().map { "【第 \($0.offset + 1) 部分】\n" + $0.element }.joined(separator: "\n\n")
    }

    /// 按问题挑最相关的原文：文章切成小块，用问题里的字词（相邻两字）去匹配打分，取分高的几块，
    /// 开头和结尾一定带上，按原文顺序拼好。问题里没有可匹配的内容就返回 nil（调用方改用分段要点）。
    private static func retrieve(_ paras: [String], query: String, budget: Int) -> String? {
        let letters = query.lowercased().filter { $0.isLetter || $0.isNumber }
        let chars = Array(letters)
        guard chars.count >= 2 else { return nil }
        var grams = Set<String>()
        for i in 0 ..< chars.count - 1 { grams.insert(String(chars[i ... i + 1])) }
        let parts = chunks(paras, size: 1200)
        guard parts.count > 2 else { return nil }
        var score = [Int](repeating: 0, count: parts.count)
        for (k, r) in parts.enumerated() {
            let text = paras[r].joined(separator: " ").lowercased()
            score[k] = grams.reduce(0) { $0 + (text.contains($1) ? 1 : 0) }
        }
        guard (score.max() ?? 0) >= 2 else { return nil }
        var chosen: Set<Int> = [0, parts.count - 1]
        var used = parts[0].reduce(0) { $0 + min(paras[$1].count, paraCap) } + parts[parts.count - 1].reduce(0) { $0 + min(paras[$1].count, paraCap) }
        for k in score.indices.sorted(by: { score[$0] > score[$1] }) where score[k] > 0 && !chosen.contains(k) {
            let c = parts[k].reduce(0) { $0 + min(paras[$1].count, paraCap) }
            if used + c > budget { continue }
            chosen.insert(k)
            used += c
        }
        var out: [String] = []
        var prevEnd = 0
        for k in chosen.sorted() {
            if parts[k].lowerBound > prevEnd && !out.isEmpty { out.append("……（中间省略）……") }
            out.append(numbered(paras, parts[k]))
            prevEnd = parts[k].upperBound
        }
        return out.joined(separator: "\n")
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

