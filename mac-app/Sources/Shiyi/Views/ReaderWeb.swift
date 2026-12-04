import AppKit
import SwiftUI
import UniformTypeIdentifiers
import WebKit

/*
 * 阅读页右边的内嵌浏览器：加载财新的文章页，你自己扫码登录（登录状态留在本机），读的就是你订阅的内容。
 * 「重排版」只是在页面上叠一层样式：藏掉导航 / 广告，把正文排成窄栏大字号（纸张 / 白 / 深色）；
 * 页面本身的脚本照常跑（登录后才下发的全文、分页都不受影响），不抓取、不保存任何正文。
 */

@MainActor
final class ReaderController: NSObject, ObservableObject, WKNavigationDelegate, WKUIDelegate, WKScriptMessageHandler {
    static let shared = ReaderController()

    let webView: WKWebView
    private let ucc: WKUserContentController

    @Published var loading = false
    @Published var canGoBack = false
    @Published var url: URL?
    /// 当前页是不是财新文章页（才套阅读样式）
    @Published var article = false
    /// 文章页只给了预览（没登录 / 没订阅周刊）
    @Published var locked = false
    @Published var loggedIn = false
    /// 三联是否已登录：从页面上读（右上角是「登录」还是别的），上次的结果记在本机
    @Published var lifeweekLoggedIn = UserDefaults.standard.bool(forKey: "reader.lifeweekLogin")
    @Published var onLogin = false
    // 阅读排版（都存在本机，改了立刻作用到当前页）
    @Published var size: Double { didSet { save(size, "size") } }
    /// paper / white / dark
    @Published var theme: String { didSet { save(theme, "theme") } }
    /// song 宋体 / hei 黑体 / kai 楷体
    @Published var font: String { didSet { save(font, "font") } }
    /// 自定义字体的字体族名（font == "custom" 时用）
    @Published var customFont: String { didSet { save(customFont, "customFont") } }
    /// 行距（倍数）
    @Published var leading: Double { didSet { save(leading, "leading") } }
    /// 正文栏宽（px）
    @Published var width: Double { didSet { save(width, "width") } }
    /// 左右页边距（px）
    @Published var pad: Double { didSet { save(pad, "pad") } }
    /// 当前页是从订阅（RSS）打开的：任何站点都尝试通用重排
    var generic = false {
        didSet { if oldValue != generic { installScript() } }
    }
    /// 段首空两格（页面自带的全角空格会先去掉，由样式统一排）
    @Published var indent: Bool { didSet { save(indent, "indent") } }
    /// 两端对齐
    @Published var justify: Bool { didSet { save(justify, "justify") } }

    // MARK: 翻译 / AI 摘要

    enum TranslateMode { case off, both, only }
    enum TranslateEngine { case ai, local }
    @Published var translateMode: TranslateMode = .off
    @Published var translating = false
    /// 每次要求「本机翻译」加一，翻译宿主视图据此启动
    @Published var translateTick = 0
    /// 页面上现在有没有 AI 摘要卡片
    @Published var hasSummary = false
    /// 本次页面里收集到的外文段落（序号对应页面上的标记），和其中还没有缓存、要去翻的那部分
    var collected: [String] = []
    var pendingItems: [(Int, String)] = []
    private var hasTranslation = false
    /// 每次换文章 / 收起译文加一：还在路上的流式译文据此丢弃
    var trGen = 0
    private var restoring = false
    private static let modeKey = "reader.trMode"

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

    private func beginTranslate(_ engine: TranslateEngine) async {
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

    /// 页面里当前选中的文字（右键菜单用；AI 助手也据此显示「引用」）
    @Published private(set) var selection = ""

    /// 选区在网页里的位置（第一行和最后一行的矩形，已换算成视图坐标），选区旁的 AI 浮条用
    struct SelRect: Equatable { var first: CGRect; var last: CGRect }
    @Published private(set) var selectionRect: SelRect?
    /// 点过浮条上的按钮：这一段选中的文字不再弹浮条（选别的文字才会再弹）
    private var barDismissed = ""
    func dismissSelectionBar() {
        barDismissed = selection
        selectionRect = nil
    }

    /// 这篇文章的 AI 对话（换文章就清空）
    let chat = ReaderChat()
    /// 每次要求打开 AI 助手条加一（右键菜单、工具栏之外的入口用）
    @Published var aiBarTick = 0

    /// 历史对话里点了一次：同一篇文章直接换成它；别的文章先打开那篇文章，打开好了再带出这次对话
    func openConversation(_ r: ReaderChatRecord) {
        if article, ReaderCache.key(url) == r.url { chat.load(r); return }
        chat.pendingLoad = r.id
        AppModel.current?.pendingArticle = r.url
    }

    /// 从右键菜单 / 别处发起 AI：打开助手条，并马上开始（`.ask("")` 只是打开输入框，引用的是页面上选中的文字）
    func askAI(_ action: ReaderChat.Action, quote: String = "") {
        guard article else { return }
        aiBarTick += 1
        if case let .ask(q) = action, q.trimmed.isEmpty { return }
        chat.start(action, quote: quote)
    }

    private func save(_ v: Any, _ key: String) {
        UserDefaults.standard.set(v, forKey: "reader." + key)
        push()
    }

    /// 恢复出厂的排版
    func resetTypography() {
        size = 19; font = "song"; customFont = ""; leading = 1.95; width = 680; pad = 28; indent = true; justify = true
    }

    private static let ua = "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/17.5 Safari/605.1.15"

    override init() {
        Self.registerSavedFonts()
        let ud = UserDefaults.standard
        let d = ud.double(forKey: "reader.size")
        size = d >= 14 ? d : 19
        theme = ud.string(forKey: "reader.theme") ?? "paper"
        font = ud.string(forKey: "reader.font") ?? "song"
        customFont = ud.string(forKey: "reader.customFont") ?? ""
        let l = ud.double(forKey: "reader.leading")
        leading = l >= 1.4 ? l : 1.95
        let w = ud.double(forKey: "reader.width")
        width = w >= 480 ? w : 680
        pad = ud.object(forKey: "reader.pad") as? Double ?? 28
        indent = ud.object(forKey: "reader.indent") as? Bool ?? true
        justify = ud.object(forKey: "reader.justify") as? Bool ?? true
        let uc = WKUserContentController()
        let cfg = WKWebViewConfiguration()
        cfg.websiteDataStore = .default()
        cfg.userContentController = uc
        ucc = uc
        let wv = ReaderWKWebView(frame: .zero, configuration: cfg)
        webView = wv
        super.init()
        chat.reader = self
        wv.controller = self
        webView.customUserAgent = Self.ua
        webView.navigationDelegate = self
        webView.uiDelegate = self
        webView.allowsBackForwardNavigationGestures = false
        ucc.add(self, name: "reader")
        installScript()
        let t = Timer(timeInterval: 4, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.savePosition() }
        }
        RunLoop.main.add(t, forMode: .common)
        // 用的是导入字体：启动时就在后台读好，打开文章不用等
        if font == "custom" { embedCustomFont() }
    }

    // MARK: 自定义字体

    private static let fontFilesKey = "reader.fontFiles"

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
    private static var familyFiles: [String: URL] = [:]

    private static func importedFile(for family: String) -> URL? {
        // 解析字体文件要读盘，结果记下来，调字号 / 行距时不用每次重读
        if let u = familyFiles[family], FileManager.default.fileExists(atPath: u.path) { return u }
        for path in UserDefaults.standard.stringArray(forKey: fontFilesKey) ?? [] {
            let u = URL(fileURLWithPath: path)
            if families(in: u).contains(family) { familyFiles[family] = u; return u }
        }
        return nil
    }

    /// 网页进程看不到我们登记的字体：导入的字体文件以 @font-face（data 地址）塞进当前页面。
    /// 大字体（中文字体动辄几十 MB）的体积处理：
    /// · 读盘 + 转 base64 放到后台线程，只做一次并缓存，界面不卡
    /// · 每个页面只塞一次（换文章 / 重新加载才再塞），调字号、行距、主题都不重复传
    private var embedCache: (path: String, b64: String)?
    private var embedLoading: String?
    /// 当前页面里已经塞进去的字体（字体族 + 文件）；页面一提交新内容就清空
    private var injectedFace: String?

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

    private static func families(in url: URL) -> [String] {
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
        embedCache = nil
        injectedFace = nil
        var files = UserDefaults.standard.stringArray(forKey: Self.fontFilesKey) ?? []
        if !files.contains(dest.path) { files.append(dest.path); UserDefaults.standard.set(files, forKey: Self.fontFilesKey) }
        customFont = family
        font = "custom"
        AppModel.current?.showNotice("已导入字体：" + family)
    }

    // MARK: 阅读位置：每篇读到哪里，下次打开自动滚回去

    /// 当前这篇的记录用的键（打开时的地址）
    private var positionKey: String?
    /// 当前这篇文章的键（手动勾选「读完」用）
    var currentArticleKey: String? { article ? positionKey : nil }
    /// 打开时读到的上次位置，页面加载完再滚过去
    private var restoreRatio: Double?
    /// 还没滚回去之前不记位置（否则页面刚加载的 0 会把上次的位置盖掉）
    private var posRestoring = false
    /// [滚动位置占全文的比例, 正文字数]
    private static let ratioJS = "(function(){var e=document.scrollingElement||document.documentElement;var r=document.querySelector('.sy-root')||document.body;return [e.scrollTop/Math.max(1,e.scrollHeight-window.innerHeight),((r&&r.innerText)||'').length];})()"
    /// 这一篇已经滚到过结尾（读完还要再看读的时间够不够）
    private var reachedEndKey: String?

    private func beginPosition(_ key: String) {
        savePosition()
        positionKey = key
        reachedEndKey = nil
        restoreRatio = ReaderPositions.shared.ratio(for: key)
        posRestoring = restoreRatio != nil
    }

    /// 把当前滚动位置记下来（每几秒一次，换文章 / 回到列表 / 离开阅读页时也记）
    func savePosition() {
        guard !posRestoring, article, let key = positionKey,
              let cur = webView.url, cur.path == URL(string: key)?.path else { return }
        webView.evaluateJavaScript(Self.ratioJS) { [weak self] r, _ in
            guard let a = r as? [NSNumber], a.count == 2, a[0].doubleValue.isFinite else { return }
            let v = a[0].doubleValue
            let chars = a[1].intValue
            MainActor.assumeIsolated {
                ReaderPositions.shared.set(v, for: key)
                guard let self else { return }
                if v >= 0.95 { self.reachedEndKey = key }
                // 读完 = 滚到过结尾 + 累计读的时间够这篇的长度（扫一眼拖到底不算）
                if self.reachedEndKey == key, !ReaderPositions.shared.isDone(key),
                   ReadingLog.shared.currentArticleSeconds >= ReaderPositions.needSeconds(chars: chars) {
                    ReaderPositions.shared.markDone(key)
                }
            }
        }
    }

    /// 页面加载完：滚到上次读到的位置。页面排版 / 图片还在撑高，隔几次再对一下；用户已经自己往下滚了就不动
    private func restorePosition() {
        guard let r = restoreRatio, let key = positionKey else { posRestoring = false; return }
        let js = "(function(){var e=document.scrollingElement||document.documentElement;if(e.scrollTop<40){window.scrollTo({top:\(r)*Math.max(1,e.scrollHeight-window.innerHeight),behavior:'instant'});}})()"
        for (i, delay) in [0.5, 1.4, 3.0].enumerated() {
            DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in
                guard let self, self.positionKey == key else { return }
                self.webView.evaluateJavaScript(js, completionHandler: nil)
                if i == 2 { self.restoreRatio = nil; self.posRestoring = false }
            }
        }
    }

    // MARK: 操作

    /// 每次从目录 / 列表点进来的那一页算「起点」：返回键只在起点之后的页面之间退，不会退回别的来源打开过的页面
    private var root: WKBackForwardListItem?
    private var pendingRoot = false

    private func updateBack() {
        let cur = webView.backForwardList.currentItem
        canGoBack = webView.canGoBack && root != nil && cur !== root
    }

    /// `generic`：从订阅（RSS）打开的页面，对任何站点都尝试通用重排
    func open(_ u: URL, generic: Bool = false) {
        beginPosition(u.absoluteString)
        self.generic = generic
        url = u
        root = nil
        pendingRoot = true
        canGoBack = false
        webView.load(URLRequest(url: u))
    }

    /// 订阅源自带全文：直接加载这段 HTML（`base` 用来解析图片等相对地址），套同一套通用重排
    func openHTML(_ html: String, base: URL) {
        beginPosition(base.absoluteString)
        generic = true
        url = base
        root = nil
        pendingRoot = true
        canGoBack = false
        webView.loadHTMLString(html, baseURL: base)
    }

    /// 去财新登录页（登录完会回到 `back`）
    func openLogin(back: URL? = nil) {
        let target = back ?? webView.url ?? URL(string: "https://weekly.caixin.com/")!
        let enc = target.absoluteString.addingPercentEncoding(withAllowedCharacters: .alphanumerics) ?? ""
        if let u = URL(string: "https://u.caixin.com/web/login?url=" + enc) { open(u) }
    }

    func goBack() { if canGoBack { webView.goBack() } }
    func openInBrowser() { if let u = webView.url { NSWorkspace.shared.open(u) } }

    /// 退出登录：清掉本机上财新的登录状态
    func logout() async {
        await clearSite("caixin")
        await refreshLogin()
        if article { webView.reload() }
    }

    /// 退出三联：清掉本机上三联（含中读登录）的登录状态
    func logoutLifeweek() async {
        await clearSite("lifeweek")
        await clearSite("zdline")
        lifeweekLoggedIn = false
        UserDefaults.standard.set(false, forKey: "reader.lifeweekLogin")
        if article { webView.reload() }
    }

    private func clearSite(_ key: String) async {
        let store = webView.configuration.websiteDataStore
        let records = await store.dataRecords(ofTypes: WKWebsiteDataStore.allWebsiteDataTypes())
        await store.removeData(ofTypes: WKWebsiteDataStore.allWebsiteDataTypes(), for: records.filter { $0.displayName.contains(key) })
    }

    func refreshLogin() async {
        let cookies = await webView.configuration.websiteDataStore.httpCookieStore.allCookies()
        let on = cookies.contains { $0.domain.contains("caixin.com") && ["SA_USER_UID", "USER_LOGIN_CODE"].contains($0.name) && !$0.value.isEmpty }
        if loggedIn != on { loggedIn = on }
    }

    /// 选中的文字放进一张新便签（带出处链接），读到好句子随手摘下来
    func clipSelectionToSticky() async {
        let r = try? await webView.evaluateJavaScript("window.getSelection().toString()")
        let sel = ((r as? String) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        guard !sel.isEmpty else {
            AppModel.current?.showNotice("先在文章里选中要摘录的文字")
            return
        }
        let quote = sel.components(separatedBy: "\n").map { "> " + $0 }.joined(separator: "\n")
        var text = quote
        if let u = webView.url {
            let title = (webView.title ?? u.host ?? "原文").replacingOccurrences(of: "最新财新周刊｜", with: "")
            text += "\n\n[\(title)](\(u.absoluteString))"
        }
        StickyController.shared.create(text: text)
    }

    // MARK: 划线与批注

    /// 点开的一处划线（弹批注小卡片用）：位置已换算成视图坐标
    struct HLEdit: Equatable { var id: String; var rect: CGRect }
    @Published var hlEdit: HLEdit?

    /// 当前这篇的键（划线按它存）
    var articleKey: String? { positionKey }

    /// 划线在页面里的实现：把选中的文字用 <mark> 包起来；按「全文纯文本 + 前后各 24 字」定位，下次打开同一篇再找回来。
    /// 翻译出来的段落（.sy-tr）、AI 条不算正文
    private static let hlDefine = #"""
    (function () {
      if (window.__syHL) { return; }
      var open = false;
      function post(o) { try { window.webkit.messageHandlers.reader.postMessage(o); } catch (e) {} }
      // 阅读排版给正文里所有元素都设了 `background:none !important`（选择器带 id，样式表压不过），
      // 所以高亮用行内样式 + !important
      function paint(m, note, flash) {
        m.style.setProperty('background-color', flash ? 'rgba(255,150,30,.8)' : 'rgba(255,200,40,.45)', 'important');
        m.style.setProperty('border-radius', '2px', 'important');
        m.style.setProperty('cursor', 'pointer', 'important');
        m.style.setProperty('border-bottom', note ? '2px solid #e8892b' : 'none', 'important');
      }
      function root() { return document.querySelector('.sy-root') || document.getElementById('Main_Content_Val') || document.querySelector('article') || document.body; }
      function skip(n) { var p = n.parentElement; return !p || !!p.closest('.sy-tr,.sy-ai,script,style,noscript'); }
      function flat() {
        var w = document.createTreeWalker(root(), NodeFilter.SHOW_TEXT), n, list = [], t = '', pos = 0;
        while ((n = w.nextNode())) {
          if (skip(n)) { continue; }
          list.push({ n: n, s: pos });
          t += n.nodeValue; pos += n.nodeValue.length;
        }
        return { list: list, text: t };
      }
      function offsetOf(f, node, off) {
        var i, x;
        if (node.nodeType === 3) {
          for (i = 0; i < f.list.length; i++) { if (f.list[i].n === node) { return f.list[i].s + off; } }
          return -1;
        }
        var ch = node.childNodes[off];
        if (ch) {
          for (i = 0; i < f.list.length; i++) { x = f.list[i]; if (x.n === ch || (ch.contains && ch.contains(x.n))) { return x.s; } }
          for (i = 0; i < f.list.length; i++) { x = f.list[i]; if (ch.compareDocumentPosition(x.n) & 4) { return x.s; } }
          return f.text.length;
        }
        for (i = f.list.length - 1; i >= 0; i--) { x = f.list[i]; if (node.contains(x.n)) { return x.s + x.n.nodeValue.length; } }
        return -1;
      }
      function wrap(s, e, id, note) {
        var f = flat(), i, x, segs = [], first = null;
        for (i = 0; i < f.list.length; i++) {
          x = f.list[i];
          var a = Math.max(s, x.s), b = Math.min(e, x.s + x.n.nodeValue.length);
          if (b > a) { segs.push([x.n, a - x.s, b - x.s]); }
        }
        for (i = 0; i < segs.length; i++) {
          var g = segs[i];
          if (!g[0].nodeValue.slice(g[1], g[2]).trim()) { continue; }
          var r = document.createRange();
          r.setStart(g[0], g[1]); r.setEnd(g[0], g[2]);
          var m = document.createElement('mark');
          m.className = 'sy-hl' + (note ? ' sy-hl-n' : '');
          m.setAttribute('data-hl', id);
          paint(m, note, false);
          try { r.surroundContents(m); if (!first) { first = m; } } catch (err) {}
        }
        return first;
      }
      function marks(id) { return document.querySelectorAll('mark[data-hl="' + id + '"]'); }
      function rectOf(id) {
        var m = marks(id)[0];
        if (!m) { return null; }
        var r = m.getBoundingClientRect();
        return [r.left, r.top, r.width, r.height];
      }
      function find(h) {
        var t = flat().text, p = h.prefix || '', i = t.indexOf(p + h.text + (h.suffix || ''));
        if (i >= 0) { return i + p.length; }
        i = t.indexOf(p + h.text);
        if (i >= 0) { return i + p.length; }
        return t.indexOf(h.text);
      }
      document.addEventListener('click', function (e) {
        var m = e.target && e.target.closest && e.target.closest('mark.sy-hl');
        if (!m) { if (open) { open = false; post({ hlClose: true }); } return; }
        var sel = window.getSelection();
        if (sel && !sel.isCollapsed) { return; }
        var id = m.getAttribute('data-hl'), r = rectOf(id);
        if (!r) { return; }
        open = true;
        post({ hl: id, rect: r, w: window.innerWidth });
      }, true);
      window.addEventListener('scroll', function () { if (open) { open = false; post({ hlClose: true }); } }, { passive: true });
      window.__syHL = {
        add: function (id) {
          var sel = window.getSelection();
          if (!sel || sel.rangeCount === 0 || sel.isCollapsed) { return ''; }
          var rg = sel.getRangeAt(0), f = flat();
          var s = offsetOf(f, rg.startContainer, rg.startOffset), e = offsetOf(f, rg.endContainer, rg.endOffset), t = f.text;
          if (s < 0 || e <= s) { return ''; }
          while (s < e && /\s/.test(t.charAt(s))) { s++; }
          while (e > s && /\s/.test(t.charAt(e - 1))) { e--; }
          if (e - s < 2 || e - s > 3000) { return ''; }
          var h = { id: id, text: t.slice(s, e), prefix: t.slice(Math.max(0, s - 24), s), suffix: t.slice(e, e + 24) };
          if (!wrap(s, e, id, false)) { return ''; }
          sel.removeAllRanges();
          open = true;
          h.rect = rectOf(id); h.w = window.innerWidth;
          return JSON.stringify(h);
        },
        apply: function (list) {
          for (var k = 0; k < list.length; k++) {
            var h = list[k];
            if (marks(h.id).length) { continue; }
            var i = find(h);
            if (i >= 0) { wrap(i, i + h.text.length, h.id, !!h.note); }
          }
        },
        remove: function (id) {
          var ms = marks(id);
          for (var i = 0; i < ms.length; i++) {
            var m = ms[i], p = m.parentNode;
            while (m.firstChild) { p.insertBefore(m.firstChild, m); }
            p.removeChild(m);
            p.normalize();
          }
        },
        setNote: function (id, has) {
          var ms = marks(id);
          for (var i = 0; i < ms.length; i++) { ms[i].classList.toggle('sy-hl-n', !!has); paint(ms[i], !!has, false); }
        },
        locate: function (id) {
          var ms = marks(id);
          if (!ms.length) { return; }
          ms[0].scrollIntoView({ block: 'center', behavior: 'smooth' });
          for (var i = 0; i < ms.length; i++) { paint(ms[i], ms[i].classList.contains('sy-hl-n'), true); }
          setTimeout(function () { for (var j = 0; j < ms.length; j++) { paint(ms[j], ms[j].classList.contains('sy-hl-n'), false); } }, 1400);
        }
      };
    })();
    """#

    private func viewRect(_ a: [Double], width vw: Double) -> CGRect? {
        guard a.count == 4, vw > 0 else { return nil }
        let k = Double(webView.bounds.width) / vw
        return CGRect(x: a[0] * k, y: a[1] * k, width: a[2] * k, height: a[3] * k)
    }

    /// 把选中的文字划线；`thenNote` 为真就接着弹出批注小卡片
    func addHighlight(thenNote: Bool) async {
        guard article, let key = positionKey else { return }
        let id = UUID().uuidString
        let r = try? await webView.evaluateJavaScript(Self.hlDefine + ";window.__syHL.add('\(id)')")
        guard let s = r as? String, !s.isEmpty, let d = s.data(using: .utf8),
              let o = try? JSONSerialization.jsonObject(with: d) as? [String: Any], let text = o["text"] as? String else {
            AppModel.current?.showNotice("这段文字没法划线，换个选法试试")
            return
        }
        let h = Highlight(id: id, text: text, prefix: (o["prefix"] as? String) ?? "", suffix: (o["suffix"] as? String) ?? "", created: Date())
        var title = ReadingLog.shared.currentTitle
        if title.isEmpty { title = pageTitle.replacingOccurrences(of: "最新财新周刊｜", with: "") }
        HighlightStore.shared.add(key: key, title: title, link: key, h)
        selection = ""
        selectionRect = nil
        if thenNote, let a = o["rect"] as? [Double], let vw = o["w"] as? Double, let rect = viewRect(a, width: vw) {
            hlEdit = HLEdit(id: id, rect: rect)
        }
    }

    /// 页面加载完：把这篇已有的划线画回去（页面还在重排，隔几次再补一次，已经画好的会跳过）
    func applyHighlights() {
        guard let key = positionKey, webView.url?.path == URL(string: key)?.path else { return }
        let list = HighlightStore.shared.items(key)
        guard !list.isEmpty else { return }
        let arr = list.map { ["id": $0.id, "text": $0.text, "prefix": $0.prefix, "suffix": $0.suffix, "note": $0.note.isEmpty ? "" : "1"] }
        guard let d = try? JSONSerialization.data(withJSONObject: arr), let json = String(data: d, encoding: .utf8) else { return }
        let js = Self.hlDefine + ";window.__syHL.apply(" + json + ")"
        for delay in [0.0, 1.0, 3.0] {
            DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in
                guard let self, self.positionKey == key else { return }
                self.webView.evaluateJavaScript(js, completionHandler: nil)
            }
        }
    }

    func setHighlightNote(_ id: String, _ note: String) {
        guard let key = positionKey else { return }
        let n = note.trimmingCharacters(in: .whitespacesAndNewlines)
        HighlightStore.shared.setNote(key: key, id: id, note: n)
        webView.evaluateJavaScript("window.__syHL&&window.__syHL.setNote('\(id)',\(n.isEmpty ? "false" : "true"))", completionHandler: nil)
    }

    func removeHighlight(_ id: String) {
        guard let key = positionKey else { return }
        HighlightStore.shared.remove(key: key, id: id)
        webView.evaluateJavaScript("window.__syHL&&window.__syHL.remove('\(id)')", completionHandler: nil)
        if hlEdit?.id == id { hlEdit = nil }
    }

    func locateHighlight(_ id: String) {
        webView.evaluateJavaScript("window.__syHL&&window.__syHL.locate('\(id)')", completionHandler: nil)
    }

    // MARK: 阅读样式

    private func installScript() {
        ucc.removeAllUserScripts()
        ucc.addUserScript(WKUserScript(source: Self.script(settings: settingsJSON), injectionTime: .atDocumentEnd, forMainFrameOnly: true))
    }

    private var settingsJSON: String {
        let d: [String: Any] = ["size": size, "theme": theme, "font": font, "family": customFont, "leading": leading, "width": width, "pad": pad, "indent": indent, "justify": justify, "generic": generic]
        let data = (try? JSONSerialization.data(withJSONObject: d)) ?? Data("{}".utf8)
        return String(decoding: data, as: UTF8.self)
    }

    /// 排版变了：下次打开的页面用新值，当前页立刻更新
    private func push() {
        installScript()
        embedCustomFont()
        webView.evaluateJavaScript("window.__syReader && window.__syReader.set(\(settingsJSON))", completionHandler: nil)
    }

    /*
     * 阅读样式（参考 Mozilla Readability / 赫蹏 Heti / pangu.js 的思路，但不引入它们的脚本）：
     * · 中英文间距：WebKit 的 `text-autospace`（比手敲空格更窄的 1/8 字宽间距）
     * · 避头尾：`line-break: strict`；两端对齐用 `text-justify: inter-character`
     * · 段首空两格：先去掉页面自带的全角空格，再用 `text-indent: 2em` 统一排
     * · 小标题（整段加粗的短句）、署名行单独成样式
     */
    private static func script(settings: String) -> String {
        #"""
        (function () {
          if (window.__syReader) { return; }
          var R = window.__syReader = \#(settings);
          var T = { paper: ['#f4eee0', '#2c2a24', '#8a5a14'], white: ['#ffffff', '#1d1d1f', '#a8560a'], dark: ['#1b1b1d', '#d6d2c9', '#e9a84c'] };
          var F = {
            song: '"Songti SC","Source Han Serif SC","Noto Serif CJK SC",serif',
            hei: '"PingFang SC","Source Han Sans SC","Noto Sans CJK SC",sans-serif',
            kai: '"Kaiti SC","STKaiti","KaiTi",serif'
          };
          // 自定义字体：用户选的字体族排最前，找不到的字退回宋体
          function FF() {
            if (R.font === 'custom' && R.family) { return '"' + String(R.family).replace(/"/g, '') + '",' + F.song; }
            return F[R.font] || F.song;
          }
          function HF() {
            if (R.font === 'custom' && R.family) { return FF(); }
            return R.font === 'kai' ? F.kai : F.hei;
          }
          var isAIHOT = location.hostname === 'aihot.news';
          var isCX = /(^|\.)caixin\.com$/.test(location.hostname);
          var isLWhost = /(^|\.)lifeweek\.com\.cn$/.test(location.hostname);
          // 从订阅（RSS）打开的任何站点：找页面里最像正文的那块（<article> / <main>），套同一套重排
          var isAI = isAIHOT || (!!R.generic && !isCX && !isLWhost);
          function findRoot() {
            if (isAIHOT) { return document.querySelector('main article'); }
            var feedDoc = document.querySelector('article[data-sy-feed]');
            if (feedDoc) { return feedDoc; }
            var best = null, bl = 0, as = document.querySelectorAll('article');
            for (var i = 0; i < as.length; i++) {
              var l = (as[i].innerText || '').length;
              if (l > bl) { best = as[i]; bl = l; }
            }
            if (best && bl > 300) { return best; }
            var m = document.querySelector('main, [role="main"]');
            if (m && (m.innerText || '').length > 300) { return m; }
            // 没有 <article> / <main> 的页面：按段落文字密度找最像正文的容器（思路同 Readability）
            var score = new Map(), ps = document.querySelectorAll('p');
            for (var j = 0; j < ps.length; j++) {
              var t = (ps[j].innerText || '').trim().length;
              if (t < 40) { continue; }
              var pa = ps[j].parentElement, gp = pa && pa.parentElement;
              if (pa && pa !== document.body) { score.set(pa, (score.get(pa) || 0) + t); }
              if (gp && gp !== document.body && gp !== document.documentElement) { score.set(gp, (score.get(gp) || 0) + t * 0.5); }
            }
            var top = null, ts = 0;
            score.forEach(function (v, k) { if (v > ts) { ts = v; top = k; } });
            return (top && ts > 300) ? top : null;
          }
          var isLW = /(^|\.)lifeweek\.com\.cn$/.test(location.hostname) && /^\/article\/\d+/.test(location.pathname);
          var content = isAI ? findRoot() : isLW ? document.querySelector('.acticle-content') : document.getElementById('the_content');
          var isArticle = (isAI || isLW) ? !!content : (/^\/\d{4}-\d{2}-\d{2}\/\d+\.html/.test(location.pathname) && !!content);
          function post(o) {
            try { window.webkit.messageHandlers.reader.postMessage(o); } catch (e) {}
          }
          // 三联：看页面右上角是不是还写着「登录」，来判断有没有登录（只读这一处文字）
          if (/(^|\.)lifeweek\.com\.cn$/.test(location.hostname) && !/tologin|login/i.test(location.pathname)) {
            var lwProbe = function () {
              var a = document.querySelector('.area4 .txC a, .z_hd .txC a');
              var h = document.querySelector('header.header');
              var out = null;
              if (a) { out = /登录/.test(a.textContent || '') || /tologin/.test(a.getAttribute('href') || ''); }
              else if (h && (h.textContent || '').indexOf('首页') >= 0) { out = /登录/.test(h.textContent || ''); }
              if (out !== null) { post({ lwOut: out }); }
            };
            setTimeout(lwProbe, 800); setTimeout(lwProbe, 2500); setTimeout(lwProbe, 6000); setTimeout(lwProbe, 11000);
          }
          // 不少站点会拦截右键 / 选择 / 复制：在最前面（捕获阶段）截住，让自带菜单和选择能用
          ['contextmenu', 'selectstart', 'copy', 'cut', 'dragstart'].forEach(function (t) {
            window.addEventListener(t, function (e) { e.stopImmediatePropagation(); }, true);
          });
          try { document.oncontextmenu = null; document.onselectstart = null; document.oncopy = null; } catch (e) {}
          // 选中的文字同步给原生（右键菜单用）
          // 同时带上选区的位置（选区第一行 / 最后一行的矩形），原生在选区旁边弹出 AI 浮条
          var selTimer = null, mouseDown = false, scTimer = 0;
          function selInfo() {
            var s = window.getSelection(), t = String(s).slice(0, 6000), r = null;
            if (t.trim() && s.rangeCount) {
              var rs = s.getRangeAt(0).getClientRects();
              if (rs.length) {
                var f = rs[0], l = rs[rs.length - 1];
                r = [f.left, f.top, f.width, f.height, l.left, l.top, l.width, l.height];
              }
            }
            return { sel: t, rect: r, w: window.innerWidth };
          }
          document.addEventListener('selectionchange', function () {
            clearTimeout(selTimer);
            // 鼠标还按着（正在拖选）时先不报，松开再报，浮条才不会在拖的过程中一直跳
            selTimer = setTimeout(function () { if (!mouseDown) { post(selInfo()); } }, 120);
          });
          window.addEventListener('mousedown', function (e) { if (e.button === 0) { mouseDown = true; } }, true);
          window.addEventListener('mouseup', function () {
            mouseDown = false;
            clearTimeout(selTimer);
            selTimer = setTimeout(function () { post(selInfo()); }, 30);
          }, true);
          window.addEventListener('blur', function () { mouseDown = false; });
          // 滚动时选区位置变了，浮条要跟着走
          window.addEventListener('scroll', function () {
            if (scTimer) { return; }
            scTimer = setTimeout(function () { scTimer = 0; if (String(window.getSelection())) { post(selInfo()); } }, 40);
          }, true);
          // AIHOT 的条目页 / 日报页：只留 <article>，藏掉导航栏、侧栏、底部工具条
          // 让正文容器及其祖先都跟着窗口宽度走：去掉站点自己写的固定宽度 / 左右边距 / 浮动，否则窗口一变就左右错位
          function fluid(A) {
            var H = 'html.sy-r ';
            return [
              H + '.sy-anc{display:block !important;width:auto !important;min-width:0 !important;max-width:none !important;margin:0 !important;padding:0 !important;float:none !important;position:static !important;height:auto !important;min-height:0 !important;overflow:visible !important;transform:none !important;border:0 !important}',
              A + ' div:not(.sy-ai),' + A + ' section,' + A + ' figure,' + A + ' p,' + A + ' blockquote{width:auto !important;min-width:0 !important;max-width:100% !important;margin-left:0 !important;margin-right:0 !important;padding-left:0 !important;padding-right:0 !important;float:none !important;position:static !important}',
              A + ' img{margin-left:auto !important;margin-right:auto !important}'
            ].join('\n');
          }
          function cssAI() {
            var c = T[R.theme] || T.paper, bg = c[0], fg = c[1], ac = c[2], H = 'html.sy-r ';
            var ff = FF(), A = H + '.sy-root';
            var txt = A + ' p,' + A + ' li,' + A + ' blockquote,' + A + ' td,' + A + ' th,' + A + ' dd,' + A + ' dt';
            return [
              H + ',html.sy-r body{background:' + bg + ' !important;color:' + fg + ' !important;min-width:0 !important;margin:0 !important;overflow-x:hidden !important}',
              H + '.sy-hide{display:none !important}',
              // 站点自己的手机顶栏（「‹ 精选」）、侧栏、底部工具条：用样式藏，不怕页面重渲染时把标记冲掉
              H + 'aside,' + H + 'header[data-phone-bar],' + H + 'nav[aria-label="阅读工具"],' + H + 'nav[aria-label="主导航"]{display:none !important}',
              A + '{display:block !important;max-width:' + R.width + 'px !important;margin:0 auto !important;padding:40px ' + R.pad + 'px 90px !important;box-sizing:border-box;color:' + fg + ' !important}',
              A + ' *{background:none !important;box-shadow:none !important;-webkit-user-select:text !important;user-select:text !important;text-autospace:ideograph-alpha ideograph-numeric;line-break:strict;overflow-wrap:break-word}',
              A + ' *:not(a):not(code):not(pre){color:' + fg + ' !important}',
              A + ' h1,' + A + ' h2,' + A + ' h3,' + A + ' h4{font-family:' + HF() + ' !important;font-weight:700 !important;line-height:1.4 !important;margin:1.5em 0 .6em !important}',
              A + ' h1{font-size:' + (R.size * 1.55) + 'px !important;margin-top:0 !important}',
              A + ' h2{font-size:' + (R.size * 1.3) + 'px !important}',
              A + ' h3,' + A + ' h4{font-size:' + (R.size * 1.12) + 'px !important}',
              txt + '{font-family:' + ff + ' !important;font-size:' + R.size + 'px !important;line-height:' + R.leading + ' !important;text-align:' + (R.justify ? 'justify' : 'left') + ';text-justify:inter-character;text-wrap:pretty}',
              A + ' p{margin:0 0 .95em !important}',
              A + ' a{color:' + ac + ' !important;text-decoration:none !important}',
              A + ' pre,' + A + ' code{font-family:ui-monospace,Menlo,monospace !important;font-size:' + (R.size * 0.82) + 'px !important;line-height:1.6 !important;background:rgba(127,127,127,.14) !important;border-radius:5px}',
              A + ' pre{padding:12px 14px !important;overflow-x:auto}',
              A + ' code{padding:1px 5px}',
              A + ' img{max-width:100% !important;height:auto !important;border-radius:6px}',
              fluid(A),
              A + ' nav,' + A + ' button{font-size:13px !important;opacity:.75}',
              // 评论预览、表情回应、点赞 / 评论数这类互动小部件：重排时容器宽度被放开，里面的头像和表情会被撑成巨大一块（少数派的派早报每条新闻后面都有），读文章用不到，直接藏掉
              A + ' .comment__list,' + A + ' .common__comment__brief,' + A + ' .comp__EmojiReaction,' + A + ' .community__comment__with__emoji,' + A + ' .emoji__reaction__list,' + A + ' .comment__footer__wrapper,' + A + ' .morning__paper__abstract__item__comment,' + A + ' .post__comments,' + A + ' .article__bar,' + A + ' #comments,' + A + ' #respond,' + A + ' .comments-area,' + A + ' .comment-list,' + A + ' .comment-respond,' + A + ' .ss__portrait{display:none !important}',
              A + ' .morning__paper__abstract__list{margin:0 0 1em !important;padding-left:1.4em !important}',
              A + ' .morning__paper__abstract__item{margin:0 0 .35em !important}',
              A + ' .post__body__extend__item__title{margin:1.9em 0 .6em !important}'
            ].join('\n');
          }
          // 三联官网文章页：只留 .acticle-content（标题、作者行、导语、正文）；页头 / 页脚 / 留言 / 侧边工具条都藏掉
          function cssLW() {
            var c = T[R.theme] || T.paper, bg = c[0], fg = c[1], ac = c[2], H = 'html.sy-r ';
            var ff = FF(), A = H + '.sy-root';
            var body = A + ' p,' + A + ' p *,' + A + ' li,' + A + ' section,' + A + ' section *,' + A + ' blockquote';
            return [
              H + ',html.sy-r body{background:' + bg + ' !important;color:' + fg + ' !important;min-width:0 !important;margin:0 !important;overflow-x:hidden !important}',
              H + '.sy-hide,' + H + 'header.header,' + H + '.footer-wrap,' + H + '.comment-wrap,' + H + '.left-side-box,' + H + '.big-screen,' + H + '.backtop,' + H + '.article-title,' + H + '.el-breadcrumb{display:none !important}',
              A + ' .audio-play-box,' + A + ' .tag-list,' + A + ' .prev-next-box,' + A + ' .buy-box .buy-vip,' + A + ' .buy-box .login,' + A + ' .buy-box .read_tips{display:none !important}',
              A + '{display:block !important;max-width:' + R.width + 'px !important;width:auto !important;margin:0 auto !important;padding:40px ' + R.pad + 'px 90px !important;box-sizing:border-box;background:none !important;float:none !important}',
              A + ' *{box-sizing:border-box;background:none !important;box-shadow:none !important;color:' + fg + ' !important;font-family:' + ff + ' !important;-webkit-user-select:text !important;user-select:text !important;text-autospace:ideograph-alpha ideograph-numeric;line-break:strict;overflow-wrap:break-word}',
              fluid(A),
              A + ' .header{display:block !important;height:auto !important;padding:0 !important;margin:0 0 6px !important}',
              A + ' .header .title{font:700 ' + (R.size * 1.55) + 'px/1.4 ' + HF() + ' !important;margin:0 0 10px !important;display:block !important;-webkit-line-clamp:unset !important;overflow:visible !important;height:auto !important}',
              A + ' .header .desc{font-size:' + (R.size * 1.05) + 'px !important;line-height:1.6 !important;opacity:.8;margin:0 0 10px !important;display:block !important;-webkit-line-clamp:unset !important;overflow:visible !important;height:auto !important}',
              A + ' .header .source,' + A + ' .header .source *,' + A + ' .header .author,' + A + ' .header .author *{font-size:13px !important;line-height:1.6 !important;opacity:.62;text-indent:0 !important}',
              A + ' .daodu{font-size:' + (R.size * 0.92) + 'px !important;line-height:1.8 !important;opacity:.85;margin:16px 0 22px !important;padding:0 0 0 12px !important;border-left:3px solid ' + ac + ' !important}',
              body + '{font-size:' + R.size + 'px !important;line-height:' + R.leading + ' !important;letter-spacing:normal !important}',
              A + ' p{margin:0 0 ' + (R.indent ? '.55em' : '.95em') + ' !important}',
              A + ' p:not([style*="center"]){text-indent:' + (R.indent ? '2em' : '0') + ' !important;text-align:' + (R.justify ? 'justify' : 'left') + ';text-justify:inter-character;text-wrap:pretty}',
              A + ' .header p,' + A + ' .header p *{text-indent:0 !important;font-size:13px !important}',
              A + ' strong,' + A + ' b{font-weight:700 !important}',
              A + ' a{color:' + ac + ' !important;text-decoration:none}',
              A + ' img{max-width:100% !important;height:auto !important;border-radius:6px}',
              A + ' .buy-box{margin:28px 0 0 !important;text-align:center;opacity:.7}',
              A + ' .buy-box .text-num{font-size:14px !important}'
            ].join('\n');
          }
          function css() {
            if (isAI) { return cssAI(); }
            if (isLW) { return cssLW(); }
            var c = T[R.theme] || T.paper, bg = c[0], fg = c[1], ac = c[2], H = 'html.sy-r ';
            var ff = FF(), M = H + '#Main_Content_Val';
            return [
              H + ',html.sy-r body{background:' + bg + ' !important;color:' + fg + ' !important;min-width:0 !important;margin:0 !important;overflow-x:hidden !important}',
              H + '.sy-hide{display:none !important}',
              H + ',html.sy-r *{-webkit-user-select:text !important;user-select:text !important}',
              H + '#the_content{display:block !important;float:none !important;width:auto !important;max-width:' + R.width + 'px !important;margin:0 auto !important;padding:40px ' + R.pad + 'px 90px !important;background:transparent !important;box-sizing:border-box}',
              H + '#the_content *{box-sizing:border-box}',
              H + '#conTit h1{font:700 ' + (R.size * 1.55) + 'px/1.4 ' + HF() + ' !important;color:' + fg + ' !important;margin:0 0 14px !important;padding:0 !important;height:auto !important;text-autospace:ideograph-alpha ideograph-numeric;line-break:strict}',
              H + '#artInfo,' + H + '#artInfo a{font-size:13px !important;color:' + fg + ' !important;opacity:.6}',
              H + '#subhead,' + H + '.subhead{font-size:' + (R.size * 0.9) + 'px !important;line-height:1.7 !important;color:' + fg + ' !important;opacity:.78;margin:6px 0 18px !important;padding:0 0 0 12px !important;border-left:3px solid ' + ac + ' !important;background:none !important;text-autospace:ideograph-alpha ideograph-numeric}',
              H + '#the_content .content,' + H + '.textbox,' + H + '.text{width:auto !important;float:none !important;padding:0 !important;margin:0 !important;background:none !important}',
              M + ',' + M + ' *{font-family:' + ff + ' !important;font-size:' + R.size + 'px !important;line-height:' + R.leading + ' !important;color:' + fg + ' !important;background:none !important;text-autospace:ideograph-alpha ideograph-numeric;line-break:strict;word-break:normal;overflow-wrap:break-word;text-wrap:pretty;font-kerning:normal}',
              M + ' p{margin:0 0 ' + (R.indent ? '.55em' : '.95em') + ' !important;text-indent:' + (R.indent ? '2em' : '0') + ' !important;text-align:' + (R.justify ? 'justify' : 'left') + ';text-justify:inter-character}',
              M + ' p.sy-h,' + M + ' p.sy-h *{font-size:' + (R.size * 1.08) + 'px !important;font-weight:700 !important}',
              M + ' p.sy-h{text-indent:0 !important;margin:1.7em 0 .6em !important;text-align:left}',
              M + ' p.sy-by,' + M + ' p.sy-by *{font-size:' + (R.size * 0.82) + 'px !important;opacity:.62}',
              M + ' p.sy-by{text-indent:0 !important;margin:0 0 1.4em !important;text-align:left}',
              M + ' b,' + M + ' strong{font-weight:700 !important}',
              M + ' a{color:' + ac + ' !important;text-decoration:none}',
              H + '#the_content img{max-width:100% !important;height:auto !important;border-radius:6px}',
              fluid(H + '#the_content'),
              H + '.media,' + H + '.media_pic{width:auto !important;float:none !important;margin:12px 0 !important}',
              H + '.media_pic dd{font-size:13px !important;line-height:1.6 !important;opacity:.65;color:' + fg + ' !important}',
              H + '.pip,' + H + '.pip_ad,' + H + '.bd_block,' + H + '.icon_key,' + H + '.article_topic,' + H + '.moreReport,' + H + '.content-tag,' + H + '.lanmu_textend,' + H + '#pay-layer-ad,' + H + '#pay-layer-pro-ad{display:none !important}',
              H + '#pageNext{margin:20px 0 !important}',
              H + '.idetor{font-size:13px;opacity:.55;margin-top:24px}',
              H + '#chargeWall{margin-top:18px}'
            ].join('\n');
          }
          // ── 翻译（沉浸式：译文跟在原文下面）与正文提取 ──
          function trRoot() { return content || document.querySelector('.sy-root'); }
          function trBlocks(root) {
            var els = root.querySelectorAll('h1,h2,h3,h4,p,li,blockquote'), out = [];
            for (var i = 0; i < els.length; i++) {
              var e = els[i];
              if (e.closest('.sy-tr')) { continue; }
              if ((e.tagName === 'BLOCKQUOTE' || e.tagName === 'LI') && e.querySelector('p')) { continue; }
              out.push(e);
            }
            return out;
          }
          function trStyle() {
            var c = T[R.theme] || T.paper, ac = c[2];
            var st = document.getElementById('sy-tr-style');
            if (!st) { st = document.createElement('style'); st.id = 'sy-tr-style'; document.head.appendChild(st); }
            var X = 'html .sy-tr.sy-tr.sy-tr.sy-tr';
            st.textContent = [
              X + '{display:block !important;font-family:' + F.hei + ' !important;font-size:' + (R.size * 0.88) + 'px !important;line-height:1.75 !important;color:' + ac + ' !important;margin:.15em 0 1.15em !important;padding:0 0 0 12px !important;border-left:2px solid ' + ac + '55 !important;text-indent:0 !important;text-align:left !important;font-weight:400 !important;letter-spacing:normal !important}',
              X + '.sy-trh{font-size:' + (R.size * 1.05) + 'px !important;font-weight:700 !important;margin-bottom:.9em !important}',
              'html.sy-tr-only [data-sy-t]{display:none !important}'
            ].join('\n');
          }
          R.collect = function () {
            var root = trRoot();
            if (!root) { return '[]'; }
            R.clearTr();
            var bs = trBlocks(root), out = [];
            for (var i = 0; i < bs.length; i++) {
              var t = (bs[i].innerText || '').replace(/\s+/g, ' ').trim();
              var han = (t.match(/[\u4e00-\u9fff]/g) || []).length;
              if (t.length < 3 || han / t.length > 0.3 || !/[A-Za-z\u3040-\u30ff\uac00-\ud7af\u0400-\u04ff]/.test(t)) { continue; }
              bs[i].setAttribute('data-sy-i', String(out.length));
              out.push(t.slice(0, 1800));
            }
            return JSON.stringify(out);
          };
          R.putTr = function (arr) {
            for (var k = 0; k < arr.length; k++) {
              var e = document.querySelector('[data-sy-i="' + arr[k][0] + '"]');
              if (!e || !arr[k][1]) { continue; }
              var d = e.nextElementSibling;
              if (!(d && d.classList && d.classList.contains('sy-tr') && d.getAttribute('data-for') === String(arr[k][0]))) {
                d = document.createElement('div');
                d.className = 'sy-tr' + (/^H[1-4]$/.test(e.tagName) ? ' sy-trh' : '');
                d.setAttribute('data-for', String(arr[k][0]));
                e.insertAdjacentElement('afterend', d);
              }
              d.textContent = arr[k][1];
              e.setAttribute('data-sy-t', '1');
            }
            trStyle();
          };
          R.trMode = function (only) { document.documentElement.classList.toggle('sy-tr-only', !!only); };
          R.clearTr = function () {
            var ds = document.querySelectorAll('.sy-tr');
            for (var i = 0; i < ds.length; i++) { ds[i].remove(); }
            var es = document.querySelectorAll('[data-sy-i]');
            for (var j = 0; j < es.length; j++) { es[j].removeAttribute('data-sy-i'); es[j].removeAttribute('data-sy-t'); }
            document.documentElement.classList.remove('sy-tr-only');
          };
          function sumStyle() {
            var c = T[R.theme] || T.paper, fg = c[1], ac = c[2];
            var ff = FF();
            var st = document.getElementById('sy-sum-style');
            if (!st) { st = document.createElement('style'); st.id = 'sy-sum-style'; document.head.appendChild(st); }
            var X = 'html .sy-ai.sy-ai.sy-ai', C = X + ' .sy-ai-c';
            st.textContent = [
              X + '{display:block !important;position:relative;margin:8px 0 22px !important;padding:13px 20px 6px !important;border-radius:14px !important;background:' + ac + '14 !important;border:1px solid ' + ac + '33 !important;box-sizing:border-box;width:auto !important;max-width:100% !important;text-indent:0 !important;text-align:left !important}',
              C + '{font-family:' + F.hei + ' !important;color:' + ac + ' !important;text-indent:0 !important}',
              C + '.sy-ai-h{display:flex !important;align-items:center;justify-content:space-between;margin:0 0 6px !important;padding:0 !important;font-size:11px !important;font-weight:700 !important;letter-spacing:.16em;width:auto !important}',
              C + '.sy-ai-x{cursor:pointer;opacity:.55;font-size:15px !important;line-height:1;padding:0 2px !important;margin:0 !important;width:auto !important;letter-spacing:0}',
              C + '.sy-ai-lead{font-family:' + ff + ' !important;color:' + fg + ' !important;font-size:' + (R.size * 1.0) + 'px !important;line-height:1.55 !important;font-weight:700 !important;margin:0 0 8px !important;padding:0 !important;width:auto !important}',
              C + '.sy-ai-row{display:flex !important;align-items:baseline;gap:10px;margin:0 !important;padding:5px 0 !important;border-top:1px dashed ' + ac + '40 !important;width:auto !important}',
              C + '.sy-ai-n{font-family:' + F.hei + ' !important;color:' + ac + ' !important;font-size:' + (R.size * 0.74) + 'px !important;font-weight:700 !important;min-width:1.4em;margin:0 !important;padding:0 !important;width:auto !important}',
              C + '.sy-ai-p{font-family:' + ff + ' !important;color:' + fg + ' !important;opacity:.9;font-size:' + (R.size * 0.88) + 'px !important;line-height:1.6 !important;margin:0 !important;padding:0 !important;width:auto !important}'
            ].join('\n');
          }
          R.clearSummary = function () {
            var o = document.querySelectorAll('.sy-ai');
            for (var i = 0; i < o.length; i++) { o[i].remove(); }
          };
          R.putSummary = function (s, jump) {
            var root = trRoot();
            if (!root || !s) { return; }
            R.clearSummary();
            function el(tag, cls, text) { var e = document.createElement(tag); e.className = cls; if (text) { e.textContent = text; } return e; }
            var card = el('div', 'sy-ai'), head = el('div', 'sy-ai-c sy-ai-h');
            head.appendChild(el('span', 'sy-ai-c', '\u2726  AI \u6458\u8981'));
            var x = el('span', 'sy-ai-c sy-ai-x', '\u00d7');
            x.title = '\u79fb\u9664\u6458\u8981';
            x.onclick = function () { post({ sumClose: true }); };
            head.appendChild(x);
            card.appendChild(head);
            if (s.lead) { card.appendChild(el('div', 'sy-ai-c sy-ai-lead', s.lead)); }
            var pts = s.points || [];
            for (var i = 0; i < pts.length; i++) {
              var row = el('div', 'sy-ai-c sy-ai-row');
              row.appendChild(el('span', 'sy-ai-c sy-ai-n', String(i + 1).padStart(2, '0')));
              row.appendChild(el('span', 'sy-ai-c sy-ai-p', pts[i]));
              card.appendChild(row);
            }
            // 财新：放在标题 / 导语下面（标题栏右上角有站点自己的简繁 / 听报道按钮，放最上面会和它们叠在一起）
            var tit = root.querySelector('#conTit');
            if (tit && tit.parentNode === root) { tit.insertAdjacentElement('afterend', card); }
            else { root.insertBefore(card, root.firstChild); }
            sumStyle();
            if (jump) { window.scrollTo({ top: 0, behavior: 'smooth' }); }
          };
          R.text = function () {
            var root = trRoot();
            if (!root) { return ''; }
            var bs = trBlocks(root), out = [];
            for (var i = 0; i < bs.length; i++) {
              var t = (bs[i].innerText || '').trim();
              if (t) { out.push(t); }
            }
            return out.join('\n');
          };
          // 按段落取正文：同时给每一段打上序号（data-sy-p，从 1 开始），AI 回答里的 [3] 就指向第 3 段
          R.paras = function () {
            var root = trRoot();
            if (!root) { return '[]'; }
            var olds = document.querySelectorAll('[data-sy-p]');
            for (var k = 0; k < olds.length; k++) { olds[k].removeAttribute('data-sy-p'); }
            var bs = trBlocks(root), out = [];
            for (var i = 0; i < bs.length; i++) {
              var t = (bs[i].innerText || '').replace(/\s+/g, ' ').trim();
              if (!t) { continue; }
              out.push(t);
              bs[i].setAttribute('data-sy-p', String(out.length));
            }
            return JSON.stringify(out);
          };
          // 滚到第 n 段并让它亮一下（点 AI 回答里的出处用）
          R.locate = function (n) {
            if (!document.querySelector('[data-sy-p]')) { R.paras(); }
            var e = document.querySelector('[data-sy-p="' + n + '"]');
            if (!e) { return false; }
            var r = e.getBoundingClientRect();
            window.scrollTo({ top: Math.max(0, window.scrollY + r.top - window.innerHeight * 0.28), behavior: 'smooth' });
            var c = T[R.theme] || T.paper, ac = c[2];
            if (e.__syHl) { clearTimeout(e.__syHl); }
            else { e.__syPrev = [e.style.getPropertyValue('box-shadow'), e.style.getPropertyValue('background-color'), e.style.getPropertyValue('border-radius'), e.style.getPropertyValue('transition')]; }
            e.style.setProperty('transition', 'background-color .45s ease, box-shadow .45s ease', 'important');
            e.style.setProperty('border-radius', '6px', 'important');
            e.style.setProperty('background-color', ac + '2e', 'important');
            e.style.setProperty('box-shadow', '0 0 0 6px ' + ac + '2e', 'important');
            e.__syHl = setTimeout(function () {
              var p = e.__syPrev || ['', '', '', ''];
              e.style.setProperty('background-color', p[1] || 'transparent');
              e.style.setProperty('box-shadow', p[0] || 'none');
              setTimeout(function () {
                e.style.removeProperty('background-color'); e.style.removeProperty('box-shadow');
                e.style.removeProperty('border-radius'); e.style.removeProperty('transition');
                e.__syHl = 0;
              }, 600);
            }, 2600);
            return true;
          };
          R.set = function (o) {
            for (var k in o) { R[k] = o[k]; }
            var s = document.getElementById('sy-reader-style');
            if (s) { s.textContent = css(); }
            if (document.getElementById('sy-tr-style')) { trStyle(); }
            if (document.getElementById('sy-sum-style')) { sumStyle(); }
          };
          function unapply() {
            document.documentElement.classList.remove('sy-r');
            var rs = document.querySelectorAll('.sy-root');
            for (var j = 0; j < rs.length; j++) { rs[j].classList.remove('sy-root'); }
            var hs = document.querySelectorAll('.sy-hide');
            for (var i = 0; i < hs.length; i++) { hs[i].classList.remove('sy-hide'); }
            var as = document.querySelectorAll('.sy-anc');
            for (var q = 0; q < as.length; q++) { as[q].classList.remove('sy-anc'); }
            var st = document.getElementById('sy-reader-style');
            if (st) { st.textContent = ''; }
          }
          if (isAI) {
            // AIHOT 是单页应用：站内跳转不会重新加载页面，隔一会儿看一眼当前是不是条目页
            var curArt = null, ticks = 0;
            var timer = setInterval(function () {
              ticks++;
              if (!isAIHOT && ticks > 14) { clearInterval(timer); return; }
              var a = findRoot();
              if (a && a !== curArt) { curArt = a; content = a; unapply(); apply(); report(); }
              else if (!a && curArt) { curArt = null; unapply(); post({ article: false }); }
            }, 900);
          }
          if (!isArticle) { post({ article: false }); return; }
          // 去掉段首的全角空格 / 空白，标出署名行和小标题
          function normalize() {
            var m = document.getElementById('Main_Content_Val');
            if (!m) { return; }
            var ps = m.querySelectorAll('p');
            for (var i = 0; i < ps.length; i++) {
              var p = ps[i];
              if (p.getAttribute('data-sy')) { continue; }
              var w = document.createTreeWalker(p, NodeFilter.SHOW_TEXT), n;
              while ((n = w.nextNode())) {
                n.nodeValue = n.nodeValue.replace(/^[\s\u3000]+/, '');
                if (n.nodeValue.length) { break; }
              }
              var t = (p.textContent || '').trim();
              if (!t) { continue; }
              if (/^文[｜|]/.test(t)) { p.classList.add('sy-by'); }
              else if (p.children.length === 1 && /^(B|STRONG)$/.test(p.firstElementChild.tagName) && (p.firstElementChild.textContent || '').trim() === t && t.length < 40) { p.classList.add('sy-h'); }
              p.setAttribute('data-sy', '1');
            }
          }
          function apply() {
            var st = document.getElementById('sy-reader-style');
            if (!st) { st = document.createElement('style'); st.id = 'sy-reader-style'; document.head.appendChild(st); }
            st.textContent = css();
            document.documentElement.classList.add('sy-r');
            if ((isAI || isLW) && content) { content.classList.add('sy-root'); }
            var cur = content;
            while (cur && cur !== document.body) {
              var p = cur.parentElement;
              if (!p) { break; }
              if (p !== document.body) { p.classList.add('sy-anc'); }
              for (var i = 0; i < p.children.length; i++) {
                var s = p.children[i];
                if (s !== cur && !/^(SCRIPT|STYLE|LINK|META)$/.test(s.tagName)) { s.classList.add('sy-hide'); }
              }
              cur = p;
            }
            if (!isAI && !isLW) { normalize(); }
          }
          function report() {
            if (isLW) {
              var chars = ((content && content.innerText) || '').replace(/\s/g, '').length;
              var bb = document.querySelector('.sy-root .buy-box .text-num');
              post({ article: true, chars: chars, locked: !!(bb && (bb.textContent || '').trim().length) });
              return;
            }
            if (isAI) {
              post({ article: true, chars: ((content && content.innerText) || '').replace(/\s/g, '').length, locked: false });
              return;
            }
            normalize();
            var m = document.getElementById('Main_Content_Val');
            var cw = document.getElementById('chargeWall');
            var chars = m ? (m.innerText || '').replace(/\s/g, '').length : 0;
            var locked = !!(cw && (cw.innerText || '').replace(/\s/g, '').length > 0);
            post({ article: true, chars: chars, locked: locked });
          }
          apply();
          report();
          setTimeout(report, 1500);
          setTimeout(report, 4000);
        })();
        """#
    }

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
        if d["sumClose"] != nil { removeSummary(); return }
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

    // MARK: 右键菜单

    /// 精简网页自带的右键菜单：去掉刷新 / 前进后退 / 检查元素 / 新窗口 / 下载 / 朗读 / 分享，补上阅读用的几项
    fileprivate func customize(_ menu: NSMenu) {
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

    @objc private func menuClip() { Task { await clipSelectionToSticky() } }
    @objc private func menuAIExplain() { askAI(.explain, quote: selection) }
    @objc private func menuAIPlain() { askAI(.plain, quote: selection) }
    @objc private func menuAITranslate() { askAI(.translate, quote: selection) }
    @objc private func menuAIAsk() { askAI(.ask("")) }
    @objc private func menuAISummary() { askAI(.summary) }
    @objc private func menuBack() { goBack() }
    @objc private func menuReload() { webView.reload() }
    @objc private func menuBigger() { size = min(size + 1, 30) }
    @objc private func menuSmaller() { size = max(size - 1, 14) }
    @objc private func menuOpenBrowser() { openInBrowser() }
    @objc private func menuTheme(_ s: NSMenuItem) { if let k = s.representedObject as? String { theme = k } }
    @objc private func menuCopyLink() {
        guard let u = webView.url else { return }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(u.absoluteString, forType: .string)
    }
    @objc private func menuCopyQuote() {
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

    // MARK: WKNavigationDelegate

    func webView(_ webView: WKWebView, decidePolicyFor navigationAction: WKNavigationAction, decisionHandler: @escaping (WKNavigationActionPolicy) -> Void) {
        guard let u = navigationAction.request.url else { decisionHandler(.allow); return }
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
