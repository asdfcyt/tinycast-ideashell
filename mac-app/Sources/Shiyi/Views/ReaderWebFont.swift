import AppKit
import SwiftUI
import UniformTypeIdentifiers
import WebKit

// 阅读器：自定义字体（导入、登记、塞进网页）
extension ReaderController {
    // MARK: 自定义字体

    static let fontFilesKey = "reader.fontFiles"

    /// 以前导入过的字体文件：每次启动重新登记（只在当前用户会话里生效，不会装进系统字体册）
    static func registerSavedFonts() {
        for path in UserDefaults.standard.stringArray(forKey: fontFilesKey) ?? [] where FileManager.default.fileExists(atPath: path) {
            CTFontManagerRegisterFontsForURL(URL(fileURLWithPath: path) as CFURL, .user, nil)
        }
    }

    /// 导入过的字体文件里的字体族名
    static func importedFamilies() -> [String] {
        var out: [String] = []
        for path in UserDefaults.standard.stringArray(forKey: fontFilesKey) ?? [] {
            for f in Self.families(in: URL(fileURLWithPath: path)) where !out.contains(f) { out.append(f) }
        }
        return out
    }

    /// 导入的字体文件里哪个含有这个字体族（系统自带的字体族返回 nil）
    static var familyFiles: [String: URL] = [:]

    static func importedFile(for family: String) -> URL? {
        // 解析字体文件要读盘，结果记下来，调字号 / 行距时不用每次重读
        if let u = familyFiles[family], FileManager.default.fileExists(atPath: u.path) { return u }
        for path in UserDefaults.standard.stringArray(forKey: fontFilesKey) ?? [] {
            let u = URL(fileURLWithPath: path)
            if families(in: u).contains(family) { familyFiles[family] = u; return u }
        }
        return nil
    }

    func embedCustomFont() {
        guard font == "custom", !customFont.isEmpty, let u = Self.importedFile(for: customFont) else {
            if injectedFace != nil {
                injectedFace = nil
                webView.evaluateJavaScript("(function(){var o=document.getElementById('sy-custom-face');if(o){o.remove();}})()", completionHandler: nil)
            }
            return
        }
        let fam = customFont.replacingOccurrences(of: "\\", with: "").replacingOccurrences(of: "\"", with: "").replacingOccurrences(of: "'", with: "")
        let key = fam + "|" + u.path
        if injectedFace == key { return }
        // 本机页面（书架里的章节）：字体文件由 shiyi-font 协议按需提供，不再把几十 MB 的 base64 塞进每一页
        if webView.url?.isFileURL == true {
            injectedFace = key
            let token = ReaderFontScheme.shared.register(u)
            let ext = u.pathExtension.lowercased() == "otf" ? "otf" : "ttf"
            let js = "(function(){var s=document.getElementById('sy-custom-face');"
                + "if(!s){s=document.createElement('style');s.id='sy-custom-face';(document.head||document.documentElement).appendChild(s);}"
                + "s.textContent='@font-face{font-family:\"\(fam)\";src:url(\(ReaderFontScheme.scheme)://f/\(token).\(ext));font-display:swap}';})()"
            webView.evaluateJavaScript(js, completionHandler: nil)
            return
        }
        guard let cache = embedCache, cache.path == u.path else {
            guard embedLoading != u.path else { return }
            embedLoading = u.path
            let path = u.path
            Task.detached(priority: .userInitiated) { [weak self] in
                let b64 = (try? Data(contentsOf: URL(fileURLWithPath: path), options: .mappedIfSafe))?.base64EncodedString()
                await MainActor.run {
                    guard let self else { return }
                    self.embedLoading = nil
                    guard let b64 else { return }
                    self.embedCache = (path, b64)
                    self.embedCustomFont()
                }
            }
            return
        }
        injectedFace = key
        let mime = u.pathExtension.lowercased() == "otf" ? "font/otf" : "font/ttf"
        let js = "(function(){var s=document.getElementById('sy-custom-face');"
            + "if(!s){s=document.createElement('style');s.id='sy-custom-face';(document.head||document.documentElement).appendChild(s);}"
            + "s.textContent='@font-face{font-family:\"\(fam)\";src:url(data:\(mime);base64,\(cache.b64));font-display:swap}';})()"
        webView.evaluateJavaScript(js, completionHandler: nil)
    }

    /// 字体文件里的字体族名：解析要读几十 MB 的文件，按路径记下来
    static var familyCache: [String: [String]] = [:]

    static func families(in url: URL) -> [String] {
        if let hit = familyCache[url.path] { return hit }
        let out = scanFamilies(in: url)
        familyCache[url.path] = out
        return out
    }

    /// 启动后在后台把已导入字体的族名解析好，之后读到时就不用在主线程上解析
    static func warmFontFamilies(then done: @escaping @MainActor () -> Void) {
        let paths = UserDefaults.standard.stringArray(forKey: fontFilesKey) ?? []
        guard !paths.isEmpty else { return }
        Task.detached(priority: .utility) {
            let found = paths.map { ($0, scanFamilies(in: URL(fileURLWithPath: $0))) }
            await MainActor.run {
                for (p, f) in found where familyCache[p] == nil { familyCache[p] = f }
                done()
            }
        }
    }

    nonisolated static func scanFamilies(in url: URL) -> [String] {
        let list = (CTFontManagerCreateFontDescriptorsFromURL(url as CFURL) as? [CTFontDescriptor]) ?? []
        var out: [String] = []
        for d in list {
            if let f = CTFontDescriptorCopyAttribute(d, kCTFontFamilyNameAttribute) as? String, !out.contains(f) { out.append(f) }
        }
        return out
    }

    /// 选一个字体文件（ttf / otf / ttc）导入并马上用上
    func importFontFile() {
        let p = NSOpenPanel()
        p.allowedContentTypes = [.font]
        p.allowsMultipleSelection = false
        p.message = "选一个字体文件（ttf / otf / ttc），导入后用作阅读字体"
        guard p.runModal() == .OK, let u = p.url else { return }
        guard let family = Self.families(in: u).first else {
            AppModel.current?.showNotice("这个文件里没有读到字体")
            return
        }
        // 拷一份放在应用目录里，原文件移走也不丢
        let dir = LocalStore.dir.appendingPathComponent("Fonts", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let dest = dir.appendingPathComponent(u.lastPathComponent)
        if u.path != dest.path {
            try? FileManager.default.removeItem(at: dest)
            do { try FileManager.default.copyItem(at: u, to: dest) } catch {
                AppModel.current?.showNotice("导入失败：" + error.localizedDescription)
                return
            }
        }
        CTFontManagerRegisterFontsForURL(dest as CFURL, .user, nil)
        Self.familyFiles = [:]
        Self.familyCache[dest.path] = nil
        embedCache = nil
        injectedFace = nil
        var files = UserDefaults.standard.stringArray(forKey: Self.fontFilesKey) ?? []
        if !files.contains(dest.path) { files.append(dest.path); UserDefaults.standard.set(files, forKey: Self.fontFilesKey) }
        customFont = family
        font = "custom"
        AppModel.current?.showNotice("已导入字体：" + family)
    }
}

/// 给网页里的 @font-face 提供本机字体文件（shiyi-font://f/<标记>.ttf）：网页进程按需读取，
/// 不用把几十 MB 的字体转成 base64 再塞进每一页。只提供导入过的字体文件。
final class ReaderFontScheme: NSObject, WKURLSchemeHandler {
    static let scheme = "shiyi-font"
    static let shared = ReaderFontScheme()
    private let lock = NSLock()
    private var files: [String: URL] = [:]

    func register(_ u: URL) -> String {
        var h: UInt64 = 14_695_981_039_346_656_037
        for b in u.path.utf8 { h = (h ^ UInt64(b)) &* 1_099_511_628_211 }
        let token = String(h, radix: 16)
        lock.lock(); files[token] = u; lock.unlock()
        return token
    }

    func webView(_ webView: WKWebView, start urlSchemeTask: WKURLSchemeTask) {
        guard let url = urlSchemeTask.request.url else { urlSchemeTask.didFailWithError(URLError(.badURL)); return }
        let token = url.deletingPathExtension().lastPathComponent
        lock.lock(); let file = files[token]; lock.unlock()
        guard let file, let data = try? Data(contentsOf: file, options: .mappedIfSafe) else {
            urlSchemeTask.didFailWithError(URLError(.fileDoesNotExist))
            return
        }
        let mime = file.pathExtension.lowercased() == "otf" ? "font/otf" : "font/ttf"
        let head = ["Content-Type": mime, "Content-Length": "\(data.count)", "Access-Control-Allow-Origin": "*", "Cache-Control": "max-age=31536000"]
        guard let resp = HTTPURLResponse(url: url, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: head) else {
            urlSchemeTask.didFailWithError(URLError(.cannotParseResponse))
            return
        }
        urlSchemeTask.didReceive(resp)
        urlSchemeTask.didReceive(data)
        urlSchemeTask.didFinish()
    }

    func webView(_ webView: WKWebView, stop urlSchemeTask: WKURLSchemeTask) {}
}
