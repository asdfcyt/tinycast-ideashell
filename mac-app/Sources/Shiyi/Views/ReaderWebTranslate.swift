import AppKit
import SwiftUI
import WebKit

// 阅读器：翻译、AI 摘要、正文提取（给 AI 用）
extension ReaderController {
    /// 菜单选了翻译：译文按文章存在本机，翻过的段落不再重翻；已经有译文时只是切换「双语 / 仅译文」
    func setTranslate(_ mode: TranslateMode, engine: TranslateEngine = .ai) {
        if mode == .off { clearTranslation(); return }
        UserDefaults.standard.set(mode == .only ? "only" : "both", forKey: Self.modeKey)
        translateMode = mode
        if hasTranslation {
            webView.evaluateJavaScript("window.__syReader && window.__syReader.trMode(\(mode == .only))", completionHandler: nil)
            return
        }
        guard !translating else { return }
        translating = true
        Task { await beginTranslate(engine) }
    }

    /// 丢掉这篇文章已存的译文，重新翻
    func retranslate(engine: TranslateEngine = .ai) {
        let mode = translateMode == .off ? TranslateMode.both : translateMode
        ReaderCache.shared.clearTranslations(url)
        clearTranslation()
        setTranslate(mode, engine: engine)
    }

    /// 只是把页面上的译文收起来（已存的译文还在，下次打开这篇文章会自动带出）
    func clearTranslation() {
        trGen += 1
        translateMode = .off
        translating = false
        hasTranslation = false
        pendingItems = []
        webView.evaluateJavaScript("window.__syReader && window.__syReader.clearTr()", completionHandler: nil)
    }

    func beginTranslate(_ engine: TranslateEngine) async {
        let texts = await collectTexts()
        collected = texts
        guard !texts.isEmpty else { translateFinished("这一页没有需要翻译的外文"); return }
        var cached: [(Int, String)] = []
        var todo: [(Int, String)] = []
        for (i, t) in texts.enumerated() {
            if let c = ReaderCache.shared.translation(url, t) { cached.append((i, c)) } else { todo.append((i, t)) }
        }
        putTranslations(cached, store: false)
        guard !todo.isEmpty else { translateFinished(nil); return }
        pendingItems = todo
        switch engine {
        case .ai: await translateWithAI(todo)
        case .local: translateTick += 1
        }
    }

    /// 打开一篇翻过 / 摘要过的文章：把存下的译文和摘要直接带出来
    func restoreFromCache() {
        guard !translating, !restoring else { return }
        let cache = ReaderCache.shared
        let sum = cache.summary(url)
        let wantTr = translateMode == .off && cache.hasTranslation(url)
        guard sum != nil || wantTr else { return }
        restoring = true
        Task {
            defer { restoring = false }
            if let sum, !hasSummary { showSummary(sum, store: false) }
            guard wantTr else { return }
            let texts = await collectTexts()
            collected = texts
            var items: [(Int, String)] = []
            for (i, t) in texts.enumerated() { if let c = cache.translation(url, t) { items.append((i, c)) } }
            guard !items.isEmpty else { return }
            translateMode = UserDefaults.standard.string(forKey: Self.modeKey) == "only" ? .only : .both
            putTranslations(items, store: false)
        }
    }

    /// 页面里需要翻译的外文段落（已是中文的跳过）
    func collectTexts() async -> [String] {
        let r = try? await webView.evaluateJavaScript("window.__syReader ? window.__syReader.collect() : '[]'")
        guard let s = r as? String, let d = s.data(using: .utf8), let arr = try? JSONDecoder().decode([String].self, from: d) else { return [] }
        return arr
    }

    func putTranslations(_ items: [(Int, String)], store: Bool = true) {
        guard !items.isEmpty, translateMode != .off else { return }
        if store {
            let pairs = items.compactMap { i, t in i < collected.count ? (collected[i], t) : nil }
            ReaderCache.shared.setTranslations(url, pairs)
        }
        let arr = items.map { [$0.0, $0.1] as [Any] }
        guard let d = try? JSONSerialization.data(withJSONObject: arr), let js = String(data: d, encoding: .utf8) else { return }
        hasTranslation = true
        webView.evaluateJavaScript("window.__syReader && window.__syReader.putTr(\(js)); window.__syReader && window.__syReader.trMode(\(translateMode == .only))", completionHandler: nil)
    }

    func translateFinished(_ message: String?) {
        translating = false
        if let message { AppModel.current?.showNotice(message) }
        if !hasTranslation { translateMode = .off }
    }

    /// 把 AI 摘要做成一张卡片放在文章最上面
    func showSummary(_ s: ReaderCache.Summary, store: Bool = true) {
        if store { ReaderCache.shared.setSummary(url, s) }
        let obj: [String: Any] = ["lead": s.lead, "points": s.points]
        guard let d = try? JSONSerialization.data(withJSONObject: obj), let js = String(data: d, encoding: .utf8) else { return }
        hasSummary = true
        webView.evaluateJavaScript("window.__syReader && window.__syReader.putSummary(\(js), \(store))", completionHandler: nil)
    }

    func scrollToTop() {
        webView.evaluateJavaScript("window.scrollTo({ top: 0, behavior: 'smooth' })", completionHandler: nil)
    }

    func removeSummary() {
        ReaderCache.shared.setSummary(url, nil)
        hasSummary = false
        webView.evaluateJavaScript("window.__syReader && window.__syReader.clearSummary()", completionHandler: nil)
    }

    /// 当前文章按段落拆开的正文（给 AI 用；只在点了 AI 之后读一次，不保存）。
    /// 页面里的每一段同时被打上序号，序号和这里数组的下标（从 1 起）一致，AI 回答里的 [n] 才能跳回去。
    func articleParas() async -> [String] {
        let r = try? await webView.evaluateJavaScript("window.__syReader ? window.__syReader.paras() : '[]'")
        guard let s = r as? String, let d = s.data(using: .utf8),
              let arr = try? JSONSerialization.jsonObject(with: d) as? [String] else { return [] }
        return arr
    }

    /// 滚到第 n 段并高亮（点 AI 回答里的出处）
    func locateParagraph(_ n: Int) {
        webView.evaluateJavaScript("window.__syReader && window.__syReader.locate(\(n))", completionHandler: nil)
    }

    func currentSelection() async -> String {
        let r = try? await webView.evaluateJavaScript("window.getSelection().toString()")
        return ((r as? String) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
    }

    var pageTitle: String { webView.title ?? "" }
}
