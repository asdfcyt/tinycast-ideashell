import Foundation

/// 文章里的一处划线（可带批注）。`prefix` / `suffix` 是前后各 24 个字，下次打开同一篇时用来在页面里重新找到这一句
struct Highlight: Codable, Identifiable, Hashable {
    var id: String
    var text: String
    var prefix: String
    var suffix: String
    var note: String = ""
    var created: Date
    /// PDF 的划线：第一处所在的页（从 0 起），和每一行的位置 [页, x, y, 宽, 高]（PDF 页面坐标）
    var page: Int?
    var rects: [[Double]]?
}

struct HighlightedArticle: Codable {
    var title: String
    var link: String
    var items: [Highlight]
}

/// 划线与批注：按文章（打开时的地址）记在本机 highlights.json
@MainActor
final class HighlightStore: ObservableObject {
    static let shared = HighlightStore()

    @Published private(set) var articles: [String: HighlightedArticle]
    private static let file = "highlights.json"

    private init() {
        if let s = LocalStore.read(Self.file), let d = s.data(using: .utf8),
           let m = try? JSONDecoder().decode([String: HighlightedArticle].self, from: d) {
            articles = m
        } else {
            articles = [:]
        }
    }

    func items(_ key: String) -> [Highlight] { articles[key]?.items ?? [] }

    func count(_ key: String) -> Int { articles[key]?.items.count ?? 0 }

    func add(key: String, title: String, link: String, _ h: Highlight) {
        var a = articles[key] ?? HighlightedArticle(title: title, link: link, items: [])
        if a.title.isEmpty { a.title = title }
        a.items.append(h)
        articles[key] = a
        save()
    }

    func setNote(key: String, id: String, note: String) {
        guard var a = articles[key], let i = a.items.firstIndex(where: { $0.id == id }), a.items[i].note != note else { return }
        a.items[i].note = note
        articles[key] = a
        save()
    }

    func remove(key: String, id: String) {
        guard var a = articles[key] else { return }
        a.items.removeAll { $0.id == id }
        articles[key] = a.items.isEmpty ? nil : a
        save()
    }

    /// 这篇的划线和批注，整理成 Markdown（复制 / 存便签用）
    func markdown(key: String) -> String {
        guard let a = articles[key], !a.items.isEmpty else { return "" }
        var out: [String] = []
        for h in a.items {
            var block = h.text.components(separatedBy: "\n").map { "> " + $0 }.joined(separator: "\n")
            if !h.note.isEmpty { block += "\n\n" + h.note }
            out.append(block)
        }
        var text = out.joined(separator: "\n\n")
        let title = a.title.isEmpty ? "原文" : a.title
        text += "\n\n[\(title)](\(a.link))"
        return text
    }

    private func save() {
        if let d = try? JSONEncoder().encode(articles), let s = String(data: d, encoding: .utf8) { LocalStore.write(Self.file, s) }
    }
}
