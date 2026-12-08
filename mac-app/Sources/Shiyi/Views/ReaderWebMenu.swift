import AppKit
import SwiftUI
import WebKit

// 阅读器：右键菜单、SwiftUI 承载视图
extension ReaderController {
    // MARK: 右键菜单

    /// 精简网页自带的右键菜单：去掉刷新 / 前进后退 / 检查元素 / 新窗口 / 下载 / 朗读 / 分享，补上阅读用的几项
    func customize(_ menu: NSMenu) {
        let drop = ["reload", "goback", "goforward", "inspect", "newwindow", "download", "speech", "share", "openframe", "openmedia"]
        menu.items.removeAll { item in
            let id = (item.identifier?.rawValue ?? "").lowercased()
            return drop.contains { id.contains($0) }
        }
        // 去掉头尾和连续的分隔线
        func tidy() {
            while let f = menu.items.first, f.isSeparatorItem { menu.removeItem(f) }
            while let l = menu.items.last, l.isSeparatorItem { menu.removeItem(l) }
            var i = 1
            while i < menu.items.count {
                if menu.items[i].isSeparatorItem && menu.items[i - 1].isSeparatorItem { menu.removeItem(at: i) } else { i += 1 }
            }
        }
        tidy()

        func add(_ title: String, _ icon: String, _ sel: Selector, at index: Int? = nil) -> NSMenuItem {
            let it = NSMenuItem(title: title, action: sel, keyEquivalent: "")
            it.target = self
            it.image = NSImage(systemSymbolName: icon, accessibilityDescription: nil)
            if let index { menu.insertItem(it, at: index) } else { menu.addItem(it) }
            return it
        }

        let hasSel = !selection.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        if hasSel {
            // 选中了文字：摘录放在最前面，接着是 AI（只有文章页才有 AI 助手条）
            var i = 0
            _ = add("摘到便签（带出处）", "note.text.badge.plus", #selector(menuClip), at: i); i += 1
            _ = add("复制为引用", "text.quote", #selector(menuCopyQuote), at: i); i += 1
            if article {
                menu.insertItem(.separator(), at: i); i += 1
                _ = add("AI 解释", "sparkles", #selector(menuAIExplain), at: i); i += 1
                _ = add("AI 翻译成中文", "character.bubble", #selector(menuAITranslate), at: i); i += 1
                _ = add("问 AI…", "bubble.left.and.text.bubble.right", #selector(menuAIAsk), at: i); i += 1
            }
            menu.insertItem(.separator(), at: i)
        } else if menu.items.isEmpty {
            // 空白处：浏览和阅读设置
            if canGoBack { _ = add("返回", "chevron.left", #selector(menuBack)) }
            _ = add("刷新", "arrow.clockwise", #selector(menuReload))
            menu.addItem(.separator())
            if article {
                _ = add(hasSummary ? "AI 重新摘要" : "AI 摘要整篇", "sparkles", #selector(menuAISummary))
                _ = add("问 AI…", "bubble.left.and.text.bubble.right", #selector(menuAIAsk))
                menu.addItem(.separator())
                _ = add("字号加大", "textformat.size.larger", #selector(menuBigger))
                _ = add("字号减小", "textformat.size.smaller", #selector(menuSmaller))
                let theme = NSMenuItem(title: "阅读外观", action: nil, keyEquivalent: "")
                theme.image = NSImage(systemSymbolName: "circle.lefthalf.filled", accessibilityDescription: nil)
                let sub = NSMenu()
                for (k, name) in [("paper", "纸张"), ("white", "白色"), ("dark", "深色")] {
                    let it = NSMenuItem(title: name, action: #selector(menuTheme(_:)), keyEquivalent: "")
                    it.target = self
                    it.representedObject = k
                    it.state = self.theme == k ? .on : .off
                    sub.addItem(it)
                }
                theme.submenu = sub
                menu.addItem(theme)
                menu.addItem(.separator())
            }
            _ = add("复制本页链接", "link", #selector(menuCopyLink))
            _ = add("在浏览器中打开", "safari", #selector(menuOpenBrowser))
        }
        tidy()
    }

    @objc func menuClip() { Task { await clipSelectionToSticky() } }
    @objc func menuAIExplain() { askAI(.explain, quote: selection) }
    @objc func menuAIPlain() { askAI(.plain, quote: selection) }
    @objc func menuAITranslate() { askAI(.translate, quote: selection) }
    @objc func menuAIAsk() { askAI(.ask("")) }
    @objc func menuAISummary() { askAI(.summary) }
    @objc func menuBack() { goBack() }
    @objc func menuReload() { webView.reload() }
    @objc func menuBigger() { size = min(size + 1, 30) }
    @objc func menuSmaller() { size = max(size - 1, 14) }
    @objc func menuOpenBrowser() { openInBrowser() }
    @objc func menuTheme(_ s: NSMenuItem) { if let k = s.representedObject as? String { theme = k } }
    @objc func menuCopyLink() {
        guard let u = webView.url else { return }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(u.absoluteString, forType: .string)
    }
    @objc func menuCopyQuote() {
        let sel = selection.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !sel.isEmpty else { return }
        var text = sel
        if let u = webView.url {
            let title = (webView.title ?? u.host ?? "原文").replacingOccurrences(of: "最新财新周刊｜", with: "")
            text += "\n——《\(title)》\(u.absoluteString)"
        }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
    }
}

/// 把控制器里那一个 WKWebView 摆进 SwiftUI（切走页面再回来，打开的文章和登录状态都还在）
struct ReaderWebView: NSViewRepresentable {
    let controller: ReaderController

    func makeNSView(context: Context) -> WKWebView { controller.webView }
    func updateNSView(_ nsView: WKWebView, context: Context) {}
}

/// 带自定义右键菜单的 WKWebView
final class ReaderWKWebView: WKWebView {
    weak var controller: ReaderController?

    override func willOpenMenu(_ menu: NSMenu, with event: NSEvent) {
        super.willOpenMenu(menu, with: event)
        MainActor.assumeIsolated { controller?.customize(menu) }
    }
}
