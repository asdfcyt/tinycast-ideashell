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
    let ucc: WKUserContentController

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

    // 阅读辅助（见 ReaderWebAssist.swift）
    /// off 关闭 / sentence 逐句聚焦 / ruler 段落阅读尺 / pacer 自动领读
    @Published var assistMode: String { didSet { save(assistMode, "assistMode") } }
    /// 行级渐变
    @Published var lineGuide: Bool { didSet { save(lineGuide, "lineGuide") } }
    /// 句读辅助
    @Published var clauseAid: Bool { didSet { save(clauseAid, "clauseAid") } }
    /// 聚焦强度 0–100（逐句聚焦淡化其余句子的程度 / 句读辅助的放大与渐变）
    @Published var assistStrength: Double { didSet { save(assistStrength, "assistStrength") } }
    /// 阅读尺压暗其余段落的程度 0.08–0.75
    @Published var rulerDim: Double { didSet { save(rulerDim, "rulerDim") } }
    /// 行级渐变的渐淡程度 0–100
    @Published var lineFade: Double { didSet { save(lineFade, "lineFade") } }
    /// 行级渐变的配色：classic / ocean / aurora / forest / dusk / ember
    @Published var lineTheme: String { didSet { save(lineTheme, "lineTheme") } }
    /// 逐句聚焦的推进方式：scroll 跟随滚动 / tap 点击和方向键
    @Published var sentenceMove: String { didSet { save(sentenceMove, "sentenceMove") } }
    /// 自动领读语速（字 / 分钟）
    @Published var pacerCPM: Double { didSet { save(pacerCPM, "pacerCPM") } }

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
    var hasTranslation = false
    /// 每次换文章 / 收起译文加一：还在路上的流式译文据此丢弃
    var trGen = 0
    var restoring = false
    static let modeKey = "reader.trMode"

    /// 页面里当前选中的文字（右键菜单用；AI 助手也据此显示「引用」）
    @Published var selection = ""

    /// 选区在网页里的位置（第一行和最后一行的矩形，已换算成视图坐标），选区旁的 AI 浮条用
    struct SelRect: Equatable { var first: CGRect; var last: CGRect }
    @Published var selectionRect: SelRect?
    /// 点过浮条上的按钮：这一段选中的文字不再弹浮条（选别的文字才会再弹）
    var barDismissed = ""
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

    func save(_ v: Any, _ key: String) {
        UserDefaults.standard.set(v, forKey: "reader." + key)
        push()
    }

    /// 恢复出厂的排版
    func resetTypography() {
        size = 19; font = "song"; customFont = ""; leading = 1.95; width = 680; pad = 28; indent = true; justify = true
    }

    static let ua = "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/17.5 Safari/605.1.15"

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
        assistMode = ud.string(forKey: "reader.assistMode") ?? "off"
        lineGuide = ud.bool(forKey: "reader.lineGuide")
        clauseAid = ud.bool(forKey: "reader.clauseAid")
        assistStrength = ud.object(forKey: "reader.assistStrength") as? Double ?? 50
        rulerDim = ud.object(forKey: "reader.rulerDim") as? Double ?? 0.45
        lineFade = ud.object(forKey: "reader.lineFade") as? Double ?? 70
        lineTheme = ud.string(forKey: "reader.lineTheme") ?? "classic"
        sentenceMove = ud.string(forKey: "reader.sentenceMove") ?? "scroll"
        pacerCPM = ud.object(forKey: "reader.pacerCPM") as? Double ?? 300
        let uc = WKUserContentController()
        let cfg = WKWebViewConfiguration()
        cfg.websiteDataStore = .default()
        cfg.userContentController = uc
        cfg.setURLSchemeHandler(ReaderFontScheme.shared, forURLScheme: ReaderFontScheme.scheme)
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
        // 用的是导入字体：先在后台把字体族名解析好（几十 MB 的文件，不能在主线程上读），再预读字体数据，打开文章不用等
        Self.warmFontFamilies { [weak self] in
            if self?.font == "custom" { self?.embedCustomFont() }
        }
    }

    /// 网页进程看不到我们登记的字体：导入的字体文件以 @font-face（data 地址）塞进当前页面。
    /// 大字体（中文字体动辄几十 MB）的体积处理：
    /// · 读盘 + 转 base64 放到后台线程，只做一次并缓存，界面不卡
    /// · 每个页面只塞一次（换文章 / 重新加载才再塞），调字号、行距、主题都不重复传
    var embedCache: (path: String, b64: String)?
    var embedLoading: String?
    /// 当前页面里已经塞进去的字体（字体族 + 文件）；页面一提交新内容就清空
    var injectedFace: String?

    // MARK: 阅读位置：每篇读到哪里，下次打开自动滚回去

    /// 当前这篇的记录用的键（打开时的地址）
    var positionKey: String?
    /// 当前这篇文章的键（手动勾选「读完」用）
    var currentArticleKey: String? { article ? positionKey : nil }
    /// 打开时读到的上次位置，页面加载完再滚过去
    var restoreRatio: Double?
    /// 还没滚回去之前不记位置（否则页面刚加载的 0 会把上次的位置盖掉）
    var posRestoring = false
    /// [滚动位置占全文的比例, 正文字数]
    static let ratioJS = "(function(){var e=document.scrollingElement||document.documentElement;var r=document.querySelector('.sy-root')||document.body;return [e.scrollTop/Math.max(1,e.scrollHeight-window.innerHeight),((r&&r.innerText)||'').length];})()"
    /// 这一篇已经滚到过结尾（读完还要再看读的时间够不够）
    var reachedEndKey: String?

    // MARK: 操作

    /// 每次从目录 / 列表点进来的那一页算「起点」：返回键只在起点之后的页面之间退，不会退回别的来源打开过的页面
    var root: WKBackForwardListItem?
    var pendingRoot = false

    func updateBack() {
        let cur = webView.backForwardList.currentItem
        canGoBack = webView.canGoBack && root != nil && cur !== root
    }

    /// `generic`：从订阅（RSS）打开的页面，对任何站点都尝试通用重排
    func open(_ u: URL, generic: Bool = false) {
        beginPosition(u.absoluteString)
        bookLink = nil
        bookNote = nil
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
        bookLink = nil
        bookNote = nil
        generic = true
        url = base
        root = nil
        pendingRoot = true
        canGoBack = false
        webView.loadHTMLString(html, baseURL: base)
    }

    /// 书架里的一章（本机文件）：`readRoot` 是整本书的目录（网页只允许读这里）；`key` 是阅读位置 / 划线 / 译文用的键；
    /// 章节里点了链接（含上一章 / 下一章）交给 `link` 处理，返回 true 表示已处理
    var bookLink: ((URL) -> Bool)?
    /// 点了别的章节文件里的脚注：按地址取出注释文字，在页面里弹出浮框（nil = 取不到，改成跳转）
    var bookNote: ((URL) async -> String?)?

    func openFile(_ u: URL, readRoot: URL, key: String, link: @escaping (URL) -> Bool) {
        beginPosition(key)
        generic = true
        bookLink = link
        url = u
        root = nil
        pendingRoot = true
        canGoBack = false
        webView.loadFileURL(u, allowingReadAccessTo: readRoot)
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

    func clearSite(_ key: String) async {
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

}
