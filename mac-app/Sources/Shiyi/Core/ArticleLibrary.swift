import Foundation

/*
 * 文章库：给「跨文章问答」用。
 * 收藏 = 加了星标的文章 + 和 AI 聊过的文章。每篇收藏生成一张很小的「索引卡」（标题 + 100 字摘要 + 关键词）存在本机，
 * 不存整篇正文；提问时拿索引卡去检索，让模型从里面找出相关的文章。
 * 索引卡由设置里的 AI 模型在后台生成（一篇一次小请求，排队慢慢做）；没生成好之前先用标题和订阅源自带的摘要顶着。
 */

struct ArticleCard: Codable, Identifiable, Equatable {
    var key: String
    var title: String
    var url: String
    var summary = ""
    var keywords: [String] = []
    /// 还没生成索引卡时，用来生成的原始文字（生成好就清掉）
    var seed = ""
    var indexed = false
    /// 索引卡是用整篇正文生成的（不是订阅源的短摘要 / 聊天记录）
    var full = false
    var updated = Date()

    var id: String { key }
    var host: String { URL(string: url)?.host?.replacingOccurrences(of: "www.", with: "") ?? "" }
}

@MainActor
final class ArticleLibrary: ObservableObject {
    static let shared = ArticleLibrary()

    @Published private(set) var cards: [String: ArticleCard] = [:]
    /// 正在排队 / 生成的索引卡数量
    @Published private(set) var pending = 0

    private static let file = "article-library.json"
    private var queue: [String] = []
    private var running = false
    /// 这次运行里生成失败的，不再自动重试（下次启动再来）
    private var failed: Set<String> = []
    private var saveTask: Task<Void, Never>?

    private init() {
        if let text = LocalStore.read(Self.file), let d = text.data(using: .utf8),
           let list = try? JSONDecoder().decode([ArticleCard].self, from: d) {
            cards = Dictionary(list.map { ($0.key, $0) }, uniquingKeysWith: { a, _ in a })
        }
    }

    // MARK: 收进来

    /// 加星标时调用：`text` 是手头最好的文字（订阅全文 / 摘要 / 已打开文章的正文）
    func noteStarred(title: String, link: String, text: String, full: Bool = false) {
        guard let key = ReaderCache.key(URL(string: link)) else { return }
        note(key: key, title: title, url: link, text: text, full: full)
    }

    /// 和 AI 聊过之后调用：这时拿得到整篇正文，索引卡比订阅摘要准得多
    func noteChatted(key: String, title: String, text: String) {
        note(key: key, title: title, url: key, text: text, full: true)
    }

    private func note(key: String, title: String, url: String, text: String, full: Bool) {
        let t = text.trimmingCharacters(in: .whitespacesAndNewlines)
        var c = cards[key] ?? ArticleCard(key: key, title: title, url: url)
        let seed = String(t.prefix(6500))
        // 已经有用整篇正文做的索引卡 / 正在排队做，就不重复；手头只有短摘要时也不覆盖正文
        if c.indexed && c.full { return }
        if c.full && !full { return }
        if full && c.full && c.seed == seed { return }
        if c.title.isEmpty { c.title = title }
        if !t.isEmpty, full || c.seed.isEmpty || t.count > c.seed.count { c.seed = seed }
        if full { c.full = true; c.indexed = false }
        cards[key] = c
        enqueue(key)
        scheduleSave()
    }

    /// 当前的收藏集合：星标过的 + 聊过的。库里还没有的补一张只有标题和摘要的基础卡，并排进生成队列（一次最多 40 张，免得一下子请求太多）
    func syncMembers() {
        var added = 0
        for it in FeedStore.shared.items where it.starred {
            guard let key = ReaderCache.key(URL(string: it.link)), cards[key] == nil else { continue }
            cards[key] = ArticleCard(key: key, title: it.title, url: it.link, seed: it.summary)
            if added < 40 { enqueue(key); added += 1 }
        }
        for r in ReaderChatHistory.shared.records where cards[r.url] == nil {
            let seed = r.turns.map { ($0.summary && !$0.prompt.isEmpty) ? $0.prompt : $0.text }.joined(separator: "\n")
            cards[r.url] = ArticleCard(key: r.url, title: r.title, url: r.url, seed: String(seed.prefix(1500)))
            if added < 40 { enqueue(r.url); added += 1 }
        }
        // 还没生成的老卡也排上
        for c in cards.values where !c.indexed && added < 40 && !queue.contains(c.key) && !failed.contains(c.key) {
            enqueue(c.key)
            added += 1
        }
        if added > 0 { scheduleSave() }
    }

    /// 现在算「收藏」的文章（最近的在前）
    func members() -> [ArticleCard] {
        var keys: Set<String> = []
        for it in FeedStore.shared.items where it.starred {
            if let k = ReaderCache.key(URL(string: it.link)) { keys.insert(k) }
        }
        for r in ReaderChatHistory.shared.records { keys.insert(r.url) }
        return keys.compactMap { cards[$0] }.sorted { $0.updated > $1.updated }
    }

    // MARK: 检索

    /// 问题里的字词（相邻两字）去匹配索引卡打分：标题和关键词权重高。收藏不多（≤ limit）就全给，让模型自己判断相关性（语义匹配比字面匹配准）
    func search(_ question: String, limit: Int = 40) -> [ArticleCard] {
        let all = members()
        if all.count <= limit { return all }
        var q = question.lowercased()
        for w in ["我之前读过的", "我读过的", "我之前", "之前", "读过", "哪篇", "哪些", "文章", "讲过", "提到", "关于", "有没有", "请问", "是不是", "的"] {
            q = q.replacingOccurrences(of: w, with: " ")
        }
        var grams = Set<String>()
        for seg in q.split(whereSeparator: { !($0.isLetter || $0.isNumber) }) {
            let cs = Array(seg)
            if cs.count == 1 { grams.insert(String(cs)); continue }
            for i in 0 ..< cs.count - 1 { grams.insert(String(cs[i ... i + 1])) }
        }
        guard !grams.isEmpty else { return Array(all.prefix(limit)) }
        func score(_ c: ArticleCard) -> Int {
            let head = (c.title + " " + c.keywords.joined(separator: " ")).lowercased()
            let body = (c.summary.isEmpty ? String(c.seed.prefix(400)) : c.summary).lowercased()
            return grams.reduce(0) { $0 + (head.contains($1) ? 3 : 0) + (body.contains($1) ? 1 : 0) }
        }
        let scored = all.map { ($0, score($0)) }
        let hits = scored.filter { $0.1 > 0 }.sorted { $0.1 > $1.1 }.map(\.0)
        if hits.count >= limit { return Array(hits.prefix(limit)) }
        // 命中不够，用最近收藏的补足
        let rest = all.filter { c in !hits.contains { $0.key == c.key } }
        return hits + Array(rest.prefix(limit - hits.count))
    }

    // MARK: 生成索引卡（后台排队，一次一张）

    private func enqueue(_ key: String) {
        guard let c = cards[key], !c.indexed, !failed.contains(key), !queue.contains(key) else { return }
        queue.append(key)
        pending = queue.count + (running ? 1 : 0)
        pump()
    }

    private func pump() {
        guard !running, !queue.isEmpty, let m = AppModel.current, m.hasLlm else { return }
        running = true
        let key = queue.removeFirst()
        pending = queue.count + 1
        Task { [weak self] in
            await self?.build(key, llm: m.llm)
            guard let self else { return }
            self.running = false
            self.pending = self.queue.count
            self.pump()
        }
    }

    private func build(_ key: String, llm: LlmClient) async {
        guard let c = cards[key], !c.seed.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            failed.insert(key)
            return
        }
        let system = """
        你在为一个个人文章库的索引卡生成内容。根据给你的文章（或对话记录），只返回一个 JSON 对象：
        {"summary": "100 字以内的摘要，说清这篇讲了什么、结论是什么", "keywords": ["5 到 8 个关键词：主题、人名、公司、产品、概念，用文章里的原词"]}
        不要输出别的。
        """
        let user = "标题：\(c.title)\n\n正文：\n\(c.seed)"
        do {
            let reply = try await llm.chatJSON(system: system, user: user, timeout: 60)
            guard let d = reply.data(using: .utf8),
                  let o = try? JSONSerialization.jsonObject(with: d) as? [String: Any],
                  let s = (o["summary"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines), !s.isEmpty
            else { failed.insert(key); return }
            var card = cards[key] ?? c
            card.summary = String(s.prefix(240))
            card.keywords = ((o["keywords"] as? [String]) ?? []).map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }.prefix(10).map { $0 }
            card.indexed = true
            // 生成期间如果又拿到了更完整的正文（聊过之后），保留新的 seed 让它再做一次
            if card.seed == c.seed { card.seed = "" } else { card.indexed = false }
            card.updated = Date()
            cards[key] = card
            if !card.indexed { queue.append(key) }
            scheduleSave()
        } catch {
            failed.insert(key)
        }
    }

    private func scheduleSave() {
        saveTask?.cancel()
        saveTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: 600_000_000)
            guard !Task.isCancelled, let self else { return }
            if let d = try? JSONEncoder().encode(Array(self.cards.values)), let text = String(data: d, encoding: .utf8) {
                LocalStore.write(Self.file, text)
            }
        }
    }
}
