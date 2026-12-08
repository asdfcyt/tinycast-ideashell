import AppKit
import SwiftUI
import WebKit

// 阅读器：网页导航 / 弹窗代理
extension ReaderController {
    // MARK: WKNavigationDelegate

    func webView(_ webView: WKWebView, decidePolicyFor navigationAction: WKNavigationAction, decisionHandler: @escaping (WKNavigationActionPolicy) -> Void) {
        guard let u = navigationAction.request.url else { decisionHandler(.allow); return }
        // 书架里的章节：本机文件只在书里跳转；点链接（含上一章 / 下一章）交给书架处理，其余（章节自己加载）放行
        if let h = bookLink, u.isFileURL || u.scheme == "shiyi-book" {
            if u.scheme == "shiyi-book" || navigationAction.navigationType == .linkActivated {
                decisionHandler(h(u) ? .cancel : .allow)
            } else {
                decisionHandler(.allow)
            }
            return
        }
        // 微信 / 应用内协议之类：交给系统，不在这里打开
        if let s = u.scheme, !["http", "https", "about", "blob", "data"].contains(s) {
            NSWorkspace.shared.open(u)
            decisionHandler(.cancel)
            return
        }
        // 链接要求新窗口：就在这个浏览器里打开
        if navigationAction.targetFrame == nil {
            webView.load(navigationAction.request)
            decisionHandler(.cancel)
            return
        }
        decisionHandler(.allow)
    }

    func webView(_ webView: WKWebView, didStartProvisionalNavigation navigation: WKNavigation!) {
        loading = true
        article = false
        locked = false
        hlEdit = nil
        selection = ""
        selectionRect = nil
        barDismissed = ""
        trGen += 1
        translateMode = .off
        translating = false
        hasTranslation = false
        hasSummary = false
        chat.reset()
        if let u = webView.url { url = u; onLogin = u.host == "u.caixin.com" }
    }

    func webView(_ webView: WKWebView, didCommit navigation: WKNavigation!) {
        injectedFace = nil
        if pendingRoot, let item = webView.backForwardList.currentItem {
            root = item
            pendingRoot = false
        }
        updateBack()
    }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        loading = false
        updateBack()
        if let u = webView.url { url = u; onLogin = u.host == "u.caixin.com" }
        Task { await refreshLogin() }
        embedCustomFont()
        applyHighlights()
        if posRestoring, let key = positionKey, webView.url?.path == URL(string: key)?.path { restorePosition() }
    }

    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
        loading = false
        posRestoring = false
        updateBack()
    }

    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
        loading = false
        posRestoring = false
        updateBack()
    }

    // MARK: WKUIDelegate

    func webView(_ webView: WKWebView, createWebViewWith configuration: WKWebViewConfiguration, for navigationAction: WKNavigationAction, windowFeatures: WKWindowFeatures) -> WKWebView? {
        if let u = navigationAction.request.url { webView.load(URLRequest(url: u)) }
        return nil
    }

    func webView(_ webView: WKWebView, runJavaScriptAlertPanelWithMessage message: String, initiatedByFrame frame: WKFrameInfo, completionHandler: @escaping () -> Void) {
        let a = NSAlert()
        a.messageText = message
        a.addButton(withTitle: "好")
        a.runModal()
        completionHandler()
    }

    func webView(_ webView: WKWebView, runJavaScriptConfirmPanelWithMessage message: String, initiatedByFrame frame: WKFrameInfo, completionHandler: @escaping (Bool) -> Void) {
        let a = NSAlert()
        a.messageText = message
        a.addButton(withTitle: "确定")
        a.addButton(withTitle: "取消")
        completionHandler(a.runModal() == .alertFirstButtonReturn)
    }
}
