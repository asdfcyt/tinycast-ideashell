import Foundation

/*
 * RSSHub：给没有订阅源的网站（微博、B 站、知乎、Telegram、X……）生成订阅源。
 * 订阅源地址存成 `rsshub://路由`（例如 rsshub://bilibili/user/video/2267573），刷新时再拼上当前设置的实例地址——
 * 换实例（比如改用自己搭的）不用重新订阅。
 */
enum RSSHub {
    static let defaultBase = "https://rsshub.app"
    static let baseKey = "feeds.rsshubBase"
    static let docs = URL(string: "https://docs.rsshub.app/zh/routes/new-media")!

    /// 当前用的 RSSHub 实例地址（没填就用公共实例）
    nonisolated static var base: String {
        var s = (UserDefaults.standard.string(forKey: baseKey) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        if s.isEmpty { return defaultBase }
        if !s.contains("://") { s = "https://" + s }
        while s.hasSuffix("/") { s.removeLast() }
        return s
    }

    nonisolated static var host: String { URL(string: base)?.host ?? "rsshub.app" }

    static func isRoute(_ url: String) -> Bool { url.hasPrefix("rsshub://") }

    /// `rsshub://a/b` → `https://实例/a/b`；别的地址原样返回
    nonisolated static func resolve(_ url: String) -> String {
        guard url.hasPrefix("rsshub://") else { return url }
        return base + "/" + url.dropFirst("rsshub://".count)
    }

    /// 用户粘贴的内容 → `rsshub://路由`。认不出来返回 nil（走普通的网址 / 订阅源发现）
    /// 认得：`rsshub://…`、`/路由`、rsshub.app / 当前实例的链接，以及常见网站的主页链接
    static func route(from input: String) -> String? {
        let s = input.trimmingCharacters(in: .whitespacesAndNewlines)
        if s.hasPrefix("rsshub://") { return s.count > "rsshub://".count ? s : nil }
        if s.hasPrefix("/"), s.count > 1, !s.contains(" "), !s.contains("://") { return "rsshub:/" + s }

        var t = s
        if !t.contains("://") { t = "https://" + t }
        guard let u = URL(string: t), let rawHost = u.host?.lowercased() else { return nil }
        let host = rawHost.hasPrefix("www.") ? String(rawHost.dropFirst(4)) : rawHost
        let parts = u.path.split(separator: "/").map(String.init)
        let query = u.query.map { "?" + $0 } ?? ""

        // 本身就是 RSSHub 的链接：只留路由，实例以后可以换
        if host == "rsshub.app" || host == Self.host.lowercased(), !parts.isEmpty {
            return "rsshub://" + parts.joined(separator: "/") + query
        }

        func digits(_ x: String) -> Bool { !x.isEmpty && x.allSatisfy(\.isNumber) }
        switch host {
        case "space.bilibili.com":
            if let id = parts.first, digits(id) { return "rsshub://bilibili/user/video/" + id }
        case "weibo.com", "m.weibo.cn":
            if parts.count >= 2, parts[0] == "u", digits(parts[1]) { return "rsshub://weibo/user/" + parts[1] }
            if parts.count >= 1, digits(parts[0]) { return "rsshub://weibo/user/" + parts[0] }
        case "zhihu.com":
            if parts.count >= 2, parts[0] == "people" { return "rsshub://zhihu/people/activities/" + parts[1] }
            if parts.count >= 2, parts[0] == "column" { return "rsshub://zhihu/zhuanlan/" + parts[1] }
        case "zhuanlan.zhihu.com":
            if let id = parts.first, id != "p" { return "rsshub://zhihu/zhuanlan/" + id }
        case "t.me":
            if parts.count >= 2, parts[0] == "s" { return "rsshub://telegram/channel/" + parts[1] }
            if parts.count >= 1, parts[0] != "s", parts[0] != "joinchat" { return "rsshub://telegram/channel/" + parts[0] }
        case "twitter.com", "x.com":
            let reserved: Set<String> = ["home", "i", "search", "explore", "notifications", "messages", "settings", "intent", "share", "hashtag"]
            if let n = parts.first, !reserved.contains(n.lowercased()) { return "rsshub://twitter/user/" + n }
        case "web.okjike.com", "okjike.com":
            if parts.count >= 2, parts[0] == "u" || parts[0] == "users" { return "rsshub://jike/user/" + parts[1] }
        default:
            break
        }
        return nil
    }
}
