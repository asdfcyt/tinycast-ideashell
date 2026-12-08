import AppKit
import SwiftUI
import WebKit

// 阅读器：网页脚本发来的消息
extension ReaderController {
    // MARK: WKScriptMessageHandler

    func userContentController(_ c: WKUserContentController, didReceive message: WKScriptMessage) {
        guard let d = message.body as? [String: Any] else { return }
        if let id = d["hl"] as? String {
            if let a = d["rect"] as? [Double], let vw = d["w"] as? Double, let r = viewRect(a, width: vw) { hlEdit = HLEdit(id: id, rect: r) }
            return
        }
        if d["hlClose"] != nil { hlEdit = nil; return }
        if let s = d["sel"] as? String {
            if selection != s { selection = s; barDismissed = ""; if !s.isEmpty { hlEdit = nil } }
            var r: SelRect?
            let t = s.trimmingCharacters(in: .whitespacesAndNewlines)
            if t.count >= 2, barDismissed != s, let a = d["rect"] as? [Double], a.count == 8, let vw = d["w"] as? Double, vw > 0 {
                let k = Double(webView.bounds.width) / vw
                r = SelRect(first: CGRect(x: a[0] * k, y: a[1] * k, width: a[2] * k, height: a[3] * k),
                            last: CGRect(x: a[4] * k, y: a[5] * k, width: a[6] * k, height: a[7] * k))
            }
            if selectionRect != r { selectionRect = r }
            return
        }
        if let ref = d["fnRef"] as? String {
            let n = (d["fnId"] as? Int) ?? 0
            guard let u = URL(string: ref), let f = bookNote else { webView.evaluateJavaScript("window.__syFn&&window.__syFn.reply(\(n),null)", completionHandler: nil); return }
            Task { [weak self] in
                let t = await f(u)
                let arg = t.flatMap { try? JSONSerialization.data(withJSONObject: [$0]) }.flatMap { String(data: $0, encoding: .utf8) } ?? "[null]"
                self?.webView.evaluateJavaScript("window.__syFn&&window.__syFn.reply(\(n),\(arg)[0])", completionHandler: nil)
            }
            return
        }
        if d["sumClose"] != nil { removeSummary(); return }
        if let c = d["pacerSpeed"] as? Double { if pacerCPM != c { pacerCPM = c }; return }
        if d["assistExit"] != nil { assistMode = "off"; return }
        if let out = d["lwOut"] as? Bool {
            if lifeweekLoggedIn == out {
                lifeweekLoggedIn = !out
                UserDefaults.standard.set(!out, forKey: "reader.lifeweekLogin")
            }
            return
        }
        let a = (d["article"] as? Bool) ?? false
        let l = (d["locked"] as? Bool) ?? false
        if article != a { article = a }
        if locked != l { locked = l }
        if a {
            restoreFromCache()
            chat.restore()
        }
    }
}
