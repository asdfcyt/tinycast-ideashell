import AppKit
import SwiftUI

enum ReadingSource: String, CaseIterable {
    case caixin, lifeweek, aihot, feeds, books, today, starred
    var title: String {
        switch self {
        case .caixin: "财新周刊"
        case .aihot: "AI 日报"
        case .lifeweek: "三联周刊"
        case .feeds: "订阅"
        case .books: "书架"
        case .today: "今日信息"
        case .starred: "收藏与划线"
        }
    }
    var icon: String {
        switch self {
        case .caixin: "newspaper"
        case .aihot: "sparkles"
        case .lifeweek: "book.closed"
        case .feeds: "antenna.radiowaves.left.and.right"
        case .books: "books.vertical"
        case .today: "sun.max"
        case .starred: "star"
        }
    }
    /// 有封面可用的来源（见 MagazineIcons）
    var coverKey: String? {
        switch self {
        case .caixin: "caixin"
        case .lifeweek: "lifeweek"
        default: nil
        }
    }
}

/// 信息页的浏览位置（选中的文章、右边是不是正在读、助手条是否展开…）：
/// 放在这里而不是页面的 @State，切到别的选项卡再回来，读到哪篇、读到哪里都还在。
@MainActor
final class ReadingNav: ObservableObject {
    static let shared = ReadingNav()
    @Published var feedPick: String?
    @Published var todayPick: String?
    @Published var selected: String?
    @Published var showAI = false
    /// 右边是不是正显示内嵌浏览器（不是的话显示占位 / AIHOT 的原生内容）
    @Published var webShown = false
    @Published var aiTab: AIHotTab = .daily
    @Published var aiPick: AIHotItem?
}

/// 阅读：三个来源。
/// 财新周刊 / 三联生活周刊：左边是入口，右边是内嵌浏览器——用你自己的账号登录后读全文（财新另有重排版）；
/// AI 日报：AIHOT 的公开接口，原生渲染日报和精选，原文再到浏览器里打开。
struct ReadingView: View {
    @EnvironmentObject private var model: AppModel
    @ObservedObject private var store = WeeklyStore.shared
    @ObservedObject private var aihot = AIHotStore.shared
    @ObservedObject private var lifeweek = LifeweekStore.shared
    @ObservedObject private var feeds = FeedStore.shared
    @ObservedObject private var books = BookStore.shared
    @ObservedObject private var marks = ArticleMarks.shared
    @ObservedObject private var icons = MagazineIcons.shared
    @ObservedObject private var nav = ReadingNav.shared
    @ObservedObject private var todayStore = TodayStore.shared
    @State private var showAddFeed = false
    @ObservedObject private var reader = ReaderController.shared
    @AppStorage("reader.source") private var sourceRaw = ReadingSource.caixin.rawValue
    @State private var showTypography = false
    @State private var showAssist = false

    private var feedPick: String? { get { nav.feedPick } nonmutating set { nav.feedPick = newValue } }
    private var todayPick: String? { get { nav.todayPick } nonmutating set { nav.todayPick = newValue } }
    private var selected: String? { get { nav.selected } nonmutating set { nav.selected = newValue } }
    private var showAI: Bool { get { nav.showAI } nonmutating set { nav.showAI = newValue } }
    private var webShown: Bool { get { nav.webShown } nonmutating set { nav.webShown = newValue } }
    private var aiTab: AIHotTab { nav.aiTab }
    private var aiPick: AIHotItem? { nav.aiPick }

    private var source: ReadingSource { ReadingSource(rawValue: sourceRaw) ?? .caixin }

    var body: some View {
        HStack(spacing: 0) {
            VStack(spacing: 0) {
                switch source {
                case .caixin: sidebar
                case .aihot: AIHotSidebar(store: aihot, tab: $nav.aiTab, pick: $nav.aiPick)
                case .lifeweek: lifeweekSidebar
                case .feeds: FeedsSidebar(store: feeds, pick: $nav.feedPick, showAdd: $showAddFeed)
                case .books: BooksSidebar(store: books)
                case .today: TodaySidebar(store: todayStore, pick: $nav.todayPick, onDigest: { webShown = false })
                case .starred: FeedsSidebar(store: feeds, pick: $nav.feedPick, showAdd: $showAddFeed, scope: .starred)
                }
            }
            .frame(width: 292)
            Divider()
            detail
        }
        .background(AmbientBackground())
        .background { ReaderTranslateHostCompat(reader: reader) }
        .toolbar { sourceToolbar }
        .toolbar { readerToolbar }
        .task {
            // 各管各的：目录刷新慢（要联网）不拖住别的
            feeds.start()
            Task { await reader.refreshLogin() }
            if source == .lifeweek { Task { await lifeweek.loadIfNeeded() } }
            Task { await aihot.loadIfNeeded() }
            await store.loadIfNeeded()
        }
        .task { await icons.refresh() }
        .onAppear {
            ReadingLog.shared.setVisible(true)
            if source == .books, !webShown { books.resume() }
            consumePendingArticle()
        }
        .onDisappear {
            reader.savePosition()
            ReadingLog.shared.setVisible(false)
        }
        // 回到列表（不再显示文章）：这一段阅读记账
        .onChange(of: nav.webShown) { _, on in if !on { reader.savePosition(); ReadingLog.shared.finish() } }
        // 右键菜单里发起的 AI：把助手条打开
        .onChange(of: reader.aiBarTick) { _, _ in showAI = true }
        .onChange(of: model.pendingArticle) { _, _ in consumePendingArticle() }
        .onChange(of: sourceRaw) { _, _ in
            webShown = false
            selected = nil
            if source == .lifeweek { Task { await lifeweek.loadIfNeeded() } }
            if source == .books { books.resume() }
        }
        .onChange(of: aiTab) { _, _ in webShown = false }
        .onChange(of: aiPick) { _, _ in webShown = false }
        .onChange(of: feedPick) { _, id in
            webShown = false
            guard let id else { return }
            feeds.setRead(id, true, keepListed: true)
            // 点进来就直接读：带全文的用订阅里的全文，其余打开原文页并自动重排；财新 / 三联用各自的专用排版
            if let it = feeds.item(id) { openFeedItem(it, original: false) }
        }
        .onChange(of: feeds.selection) { _, _ in webShown = false }
        .onChange(of: todayPick) { _, id in
            webShown = false
            guard let id, let e = todayStore.groups.flatMap(\.entries).first(where: { $0.id == id }) else { return }
            todayStore.markRead(e)
            switch e.kind {
            case .rss:
                if let it = feeds.item(e.raw) { openFeedItem(it, original: false) }
            case .web:
                let group = todayStore.groups.first { $0.entries.contains { $0.id == id } }?.name ?? ""
                if let u = URL(string: e.raw) { openWeb(u, title: e.title, source: group) }   // 财新 / 三联 / AIHOT 各用自己的专用排版
            }
        }
        .sheet(isPresented: $showAddFeed) {
            AddFeedSheet(store: feeds) { showAddFeed = false }
        }
    }

    // MARK: 三联：期号 + 目录（官网公开的目录数据），文章在右边的内嵌浏览器里用你自己的账号登录阅读

    private var lifeweekSidebar: some View {
        VStack(spacing: 0) {
            lifeweekHeader
                .padding(.horizontal, 14).padding(.top, 14).padding(.bottom, 10)
            if let e = lifeweek.error, lifeweek.sections.isEmpty {
                VStack(spacing: 10) {
                    Text(e).font(.callout).foregroundStyle(.secondary).multilineTextAlignment(.center)
                    Button("重试") { Task { await lifeweek.reload() } }
                }
                .padding(20).frame(maxHeight: .infinity)
            } else if lifeweek.sections.isEmpty {
                ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ScrollViewReader { proxy in
                    ScrollView {
                        LazyVStack(alignment: .leading, spacing: 0) {
                            ForEach(lifeweek.sections) { sec in
                                Text(sec.name).font(.caption.weight(.bold)).foregroundStyle(Brand.orange)
                                    .padding(.horizontal, 14).padding(.top, 14).padding(.bottom, 4)
                                ForEach(sec.articles) { a in lifeweekRow(a).id("lw\(a.id)") }
                            }
                        }
                        .padding(.horizontal, 4).padding(.bottom, 12)
                    }
                    .onAppear { restoreScroll(proxy) }
                }
            }
            HStack(spacing: 6) {
                Circle().fill(reader.lifeweekLoggedIn ? Color.green : Color.secondary.opacity(0.5)).frame(width: 7, height: 7)
                Text(reader.lifeweekLoggedIn ? "已登录三联" : "未登录三联（全文需数字刊账号）").font(.caption).foregroundStyle(.secondary)
                Spacer()
                if reader.lifeweekLoggedIn {
                    Button("退出") { Task { await reader.logoutLifeweek() } }.buttonStyle(.link).font(.caption)
                } else {
                    Button("登录") { openLifeweekLogin() }.buttonStyle(.link).font(.caption)
                }
            }
            .padding(.horizontal, 14).padding(.vertical, 9)
        }
    }

    private var lifeweekHeader: some View {
        HStack(spacing: 10) {
            AsyncImage(url: lifeweek.current?.cover) { img in
                img.resizable().scaledToFill()
            } placeholder: {
                Color.primary.opacity(0.06)
            }
            .frame(width: 42, height: 56)
            .clipShape(RoundedRectangle(cornerRadius: 5, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: 5, style: .continuous).strokeBorder(Color.primary.opacity(0.1), lineWidth: 0.5))

            VStack(alignment: .leading, spacing: 3) {
                Menu {
                    ForEach(lifeweek.issues) { i in
                        Button {
                            Task { await lifeweek.select(i) }
                        } label: {
                            Text((i.id == lifeweek.current?.id ? "✓ " : "") + i.label + "　" + i.name)
                        }
                    }
                } label: {
                    HStack(spacing: 3) {
                        Text(lifeweek.current.map { "\($0.label)　\($0.name)" } ?? "三联生活周刊").font(.system(size: 14, weight: .bold))
                        Image(systemName: "chevron.up.chevron.down").font(.system(size: 8, weight: .bold)).foregroundStyle(.secondary)
                    }
                }
                .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize()
                Text(lifeweek.current.map { "总第 \($0.total) 期 · \($0.date)" } ?? "").font(.caption).foregroundStyle(.secondary).lineLimit(1)
            }
            Spacer(minLength: 0)
            Button { Task { await lifeweek.reload() } } label: {
                if lifeweek.loading { ProgressView().controlSize(.small) } else { Image(systemName: "arrow.clockwise") }
            }
            .buttonStyle(.plain).foregroundStyle(.secondary).help("刷新目录").disabled(lifeweek.loading)
        }
    }

    private func lifeweekRow(_ a: LWArticle) -> some View {
        let on = selected == "lw\(a.id)"
        let done = marks.isRead(a.url)
        return Button {
            selected = "lw\(a.id)"
            openWeb(a.url, title: a.title, source: "三联周刊")
        } label: {
            HStack(alignment: .top, spacing: 6) {
                Text(a.title).font(.system(size: 13.5, weight: .medium)).lineLimit(2)
                    .foregroundStyle(done && !on ? Color.secondary : Color.primary)
                    .frame(maxWidth: .infinity, alignment: .leading)
                ReadRing(key: a.url.absoluteString).padding(.top, 3)
            }
                .padding(.horizontal, 10).padding(.vertical, 7)
                .background(on ? Brand.orange.opacity(0.14) : Color.clear, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .contextMenu { ArticleMenu(title: a.title, link: a.url.absoluteString, summary: sectionName(of: a)) }
    }

    private func sectionName(of a: LWArticle) -> String {
        lifeweek.sections.first { $0.articles.contains(a) }?.name ?? ""
    }

    private func openLifeweekLogin() {
        // 官网的登录在页面右上角「登录/注册」；手机版登录是另一套会话，读不了官网文章，所以走官网首页
        openWeb(URL(string: "https://www.lifeweek.com.cn/")!, track: false)
        AppModel.current?.showNotice("在页面右上角点「登录/注册」，登录后再点左边目录里的文章")
    }

    private func openFeedItem(_ it: FeedItem, original: Bool) {
        guard let u = URL(string: it.link) else { return }
        if !original, it.full == true, let doc = feeds.document(for: it) {
            reader.openHTML(doc, base: u)
        } else {
            reader.open(u, generic: true)
        }
        webShown = true
        ReadingLog.shared.begin(title: it.title, link: it.link, source: feeds.source(it.feed)?.title ?? "订阅")
    }

    /// 从「稍后读」待办跳回来：切到文章所在的来源、选中它在列表里的位置，再用平时的排版打开
    private func consumePendingArticle() {
        guard let link = model.pendingArticle, let u = URL(string: link) else { return }
        model.pendingArticle = nil
        Task { @MainActor in
            // 书架里的章节（阅读记录、AI 对话历史带回来的是章节页面的本机地址）
            if u.isFileURL {
                if sourceRaw != ReadingSource.books.rawValue {
                    sourceRaw = ReadingSource.books.rawValue
                    try? await Task.sleep(nanoseconds: 250_000_000)
                }
                books.openLink(u)
                return
            }
            let host = u.host ?? ""
            let feedItem = feeds.items.first { $0.link == link }
            let target: ReadingSource
            if feedItem != nil { target = .feeds }
            else if host.hasSuffix("caixin.com") { target = .caixin }
            else if host.hasSuffix("lifeweek.com.cn") { target = .lifeweek }
            else if host.hasSuffix("aihot.news") { target = .aihot }
            else { target = .feeds }
            if sourceRaw != target.rawValue {
                sourceRaw = target.rawValue
                try? await Task.sleep(nanoseconds: 250_000_000)   // 等换来源时的重置做完，再打开文章
            }
            switch target {
            case .caixin:
                if let a = store.sections.flatMap(\.articles).first(where: { $0.id == link }) { open(a) } else { openWeb(u) }
            case .lifeweek:
                if let a = lifeweek.sections.flatMap(\.articles).first(where: { $0.url == u }) { selected = "lw\(a.id)" }
                openWeb(u)
            case .aihot:
                openWeb(u)
            default:
                if let it = feedItem {
                    feeds.selection = .feed(it.feed)
                    try? await Task.sleep(nanoseconds: 120_000_000)
                    if feedPick == it.id { feeds.setRead(it.id, true, keepListed: true); openFeedItem(it, original: false) }
                    else { feedPick = it.id }   // 选中后由 onChange 打开
                } else {
                    reader.open(u, generic: true)
                    webShown = true
                    ReadingLog.shared.begin(title: "", link: link, source: "")
                }
            }
        }
    }

    /// `track`：是不是算「阅读」（登录页之类不算，不计时）
    /// 切到别的选项卡再回来：目录滚回上次读到的那篇
    private func restoreScroll(_ proxy: ScrollViewProxy) {
        guard let id = selected else { return }
        DispatchQueue.main.async { proxy.scrollTo(id, anchor: .center) }
    }

    private func openWeb(_ u: URL, title: String = "", source: String = "", track: Bool = true) {
        marks.markRead(u.absoluteString)
        reader.open(u)
        webShown = true
        if track { ReadingLog.shared.begin(title: title, link: u.absoluteString, source: source.isEmpty ? self.source.title : source) }
    }

    // MARK: 左：期号 + 目录

    private var sidebar: some View {
        VStack(spacing: 0) {
            issueHeader
                .padding(.horizontal, 14).padding(.top, 14).padding(.bottom, 10)
            if let e = store.error, store.sections.isEmpty {
                VStack(spacing: 10) {
                    Text(e).font(.callout).foregroundStyle(.secondary).multilineTextAlignment(.center)
                    Button("重试") { Task { await store.reload() } }
                }
                .padding(20).frame(maxHeight: .infinity)
            } else if store.sections.isEmpty {
                ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ScrollViewReader { proxy in
                    ScrollView {
                        LazyVStack(alignment: .leading, spacing: 0) {
                            ForEach(store.sections) { s in
                                Text(s.name).font(.caption.weight(.bold)).foregroundStyle(Brand.orange)
                                    .padding(.horizontal, 14).padding(.top, 14).padding(.bottom, 4)
                                ForEach(s.articles) { a in row(a).id(a.id) }
                            }
                        }
                        .padding(.horizontal, 4).padding(.bottom, 12)
                    }
                    .onAppear { restoreScroll(proxy) }
                }
            }
            account.padding(.horizontal, 14).padding(.vertical, 9)
        }
    }

    private var issueHeader: some View {
        HStack(spacing: 10) {
            AsyncImage(url: store.current?.cover) { img in
                img.resizable().scaledToFill()
            } placeholder: {
                Color.primary.opacity(0.06)
            }
            .frame(width: 42, height: 56)
            .clipShape(RoundedRectangle(cornerRadius: 5, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: 5, style: .continuous).strokeBorder(Color.primary.opacity(0.1), lineWidth: 0.5))

            VStack(alignment: .leading, spacing: 3) {
                Menu {
                    ForEach(store.issues.prefix(40)) { i in
                        Button {
                            Task { await store.select(i) }
                        } label: {
                            Text((i.no == store.current?.no ? "✓ " : "") + i.label + "　" + i.title)
                        }
                    }
                } label: {
                    HStack(spacing: 3) {
                        Text(store.current?.label ?? "财新周刊").font(.system(size: 14, weight: .bold))
                        Image(systemName: "chevron.up.chevron.down").font(.system(size: 8, weight: .bold)).foregroundStyle(.secondary)
                    }
                }
                .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize()
                Text(store.current?.title ?? "").font(.caption).foregroundStyle(.secondary).lineLimit(2)
            }
            Spacer(minLength: 0)
            Button { Task { await store.reload() } } label: {
                if store.loading { ProgressView().controlSize(.small) } else { Image(systemName: "arrow.clockwise") }
            }
            .buttonStyle(.plain).foregroundStyle(.secondary).help("刷新目录").disabled(store.loading)
        }
    }

    private func row(_ a: WeeklyArticle) -> some View {
        let on = selected == a.id
        let done = store.isRead(a)
        return Button { open(a) } label: {
            HStack(alignment: .top, spacing: 6) {
                VStack(alignment: .leading, spacing: 3) {
                    Text(a.title).font(.system(size: 13.5, weight: .medium))
                        .foregroundStyle(done && !on ? Color.secondary : Color.primary).lineLimit(2)
                    if !a.summary.isEmpty {
                        Text(a.summary).font(.caption).foregroundStyle(.tertiary).lineLimit(2)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                ReadRing(key: a.url.absoluteString).padding(.top, 3)
            }
            .padding(.horizontal, 10).padding(.vertical, 7)
            .background(on ? Brand.orange.opacity(0.14) : Color.clear, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .contextMenu { ArticleMenu(title: a.title, link: a.id, summary: a.summary) }
    }

    private var account: some View {
        HStack(spacing: 6) {
            Circle().fill(reader.loggedIn ? Color.green : Color.secondary.opacity(0.5)).frame(width: 7, height: 7)
            Text(reader.loggedIn ? "已登录财新" : "未登录财新").font(.caption).foregroundStyle(.secondary)
            Spacer()
            if reader.loggedIn {
                Button("退出") { Task { await reader.logout() } }.buttonStyle(.link).font(.caption)
            } else {
                Button("登录") { reader.openLogin(back: URL(string: "https://weekly.caixin.com/")) }.buttonStyle(.link).font(.caption)
            }
        }
    }

    private func open(_ a: WeeklyArticle) {
        selected = a.id
        store.markRead(a)
        reader.open(a.url)
        webShown = true
        ReadingLog.shared.begin(title: a.title, link: a.id, source: "财新周刊")
    }

    // MARK: 右：阅读

    @ViewBuilder private var detail: some View {
        if source == .books && !webShown {
            BooksDetail(store: books)
        } else if source == .aihot && !webShown {
            AIHotDetail(store: aihot, tab: aiTab, pick: aiPick, open: { openWeb($0, source: "AI 日报") })
        } else if source == .today && !webShown {
            TodayDigestView(store: todayStore) { todayPick = $0 }
        } else if (source == .feeds || source == .starred) && !webShown {
            FeedDetail(store: feeds, itemID: feedPick, open: { openFeedItem($0, original: $1) })
        } else if !webShown {
            VStack(spacing: 10) {
                Image(systemName: "newspaper").font(.system(size: 38)).foregroundStyle(.tertiary)
                Text("选一篇文章开始阅读").font(.callout).foregroundStyle(.secondary)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
            VStack(spacing: 0) {
                if source != .aihot && source != .feeds && source != .starred && reader.article && reader.locked { lockedBanner }
                ReaderWebView(controller: reader)
                    // 选中文字后，选区旁边的 AI 小浮条（解释 / 白话 / 翻译 / 追问）
                    .overlay(alignment: .topLeading) {
                        if reader.article, let r = reader.selectionRect {
                            ReaderSelectionBar(reader: reader, rect: r)
                                .transition(.scale(scale: 0.9, anchor: .bottom).combined(with: .opacity))
                        }
                    }
                    .animation(.smooth(duration: 0.18), value: reader.selectionRect != nil)
                    // 点一处划线：批注小卡片
                    .overlay(alignment: .topLeading) {
                        if reader.article, let e = reader.hlEdit {
                            HighlightEditor(reader: reader, edit: e).id(e.id)
                        }
                    }
                    // AI 助手：正文右下角的悬浮圆钮，点开后向左展开成输入胶囊
                    .overlay(alignment: .bottomTrailing) {
                        if reader.article {
                            ReaderAIBar(reader: reader, open: $nav.showAI)
                                .transition(.opacity)
                        }
                    }
            }
        }
    }

    private static let smallBooksIcon: NSImage? = {
        let cfg = NSImage.SymbolConfiguration(pointSize: 10, weight: .regular)
        let img = NSImage(systemSymbolName: ReadingSource.books.icon, accessibilityDescription: nil)?.withSymbolConfiguration(cfg)
        img?.isTemplate = true
        return img
    }()

    /// 来源切换：图标放在标题栏最前面（加号旁边）
    @ToolbarContentBuilder private var sourceToolbar: some ToolbarContent {
        ToolbarItem(placement: .navigation) {
            Picker("来源", selection: $sourceRaw) {
                ForEach(ReadingSource.allCases.filter { $0 != .today && $0 != .starred }, id: \.rawValue) { s in
                    // 杂志用最新一期的封面当图标
                    if let k = s.coverKey, let img = icons.images[k] {
                        Image(nsImage: img).help(s.title).tag(s.rawValue)
                    } else if s == .books, let img = Self.smallBooksIcon {
                        // 书架的图标本身画得比别的大，缩小一点和其他图标看起来一样大
                        Image(nsImage: img).help(s.title).tag(s.rawValue)
                    } else {
                        Label(s.title, systemImage: s.icon).labelStyle(.iconOnly).tag(s.rawValue)
                    }
                }
            }
            .labelsHidden()
            .pickerStyle(.palette)
        }
    }

    /// 放进窗口标题栏（刷新按钮左边），不再占一条工具行
    @ToolbarContentBuilder private var readerToolbar: some ToolbarContent {
        ToolbarItemGroup(placement: .primaryAction) {
            if webShown {
                if source == .books, books.openID != nil {
                    Button { books.step(-1) } label: { Image(systemName: "chevron.left.circle") }
                        .help("上一章（⌘[）").keyboardShortcut("[", modifiers: .command)
                    Button { books.step(1) } label: { Image(systemName: "chevron.right.circle") }
                        .help("下一章（⌘]）").keyboardShortcut("]", modifiers: .command)
                }
                // 唯一的返回键：先退回网页上一页；没有上一页了，AI 日报就回到日报 / 精选列表
                if reader.canGoBack {
                    toolButton("chevron.left", "返回") { reader.goBack() }
                } else if source == .aihot || source == .feeds || source == .starred {
                    toolButton("chevron.left", source == .aihot ? "回到日报 / 精选" : "回到文章摘要") { webShown = false }
                }
                if reader.loading { ProgressView().controlSize(.small) }
                if reader.article {
                    toolButton("textformat.size.smaller", "字号减小") { reader.size = max(reader.size - 1, 14) }
                    toolButton("textformat.size.larger", "字号增大") { reader.size = min(reader.size + 1, 30) }
                    Button { showTypography.toggle() } label: { Image(systemName: "textformat") }
                        .help("排版：字体、行距、栏宽、段首缩进")
                        .popover(isPresented: $showTypography, arrowEdge: .bottom) { typographyPanel }
                    Button { showAssist.toggle() } label: {
                        Image(systemName: "eye").foregroundStyle(reader.assistOn ? Brand.orange : Color.primary)
                    }
                    .help("阅读辅助：逐句聚焦、段落阅读尺、自动领读、行级渐变、句读辅助")
                    .popover(isPresented: $showAssist, arrowEdge: .bottom) { assistPanel }
                    Menu {
                        Button { reader.setTranslate(.both, engine: .ai) } label: { Text((reader.translateMode == .both ? "✓ " : "") + "AI 翻译（双语对照）") }
                        Button { reader.setTranslate(.only, engine: .ai) } label: { Text((reader.translateMode == .only ? "✓ " : "") + "AI 翻译（只看译文）") }
                        Divider()
                        Button { reader.setTranslate(.both, engine: .local) } label: { Text("本机翻译") }
                        if reader.translateMode != .off {
                            Divider()
                            Button("重新翻译") { reader.retranslate() }
                            Button("恢复原文") { reader.setTranslate(.off) }
                        }
                    } label: {
                        if reader.translating { ProgressView().controlSize(.small) }
                        else { Image(systemName: "translate").foregroundStyle(reader.translateMode == .off ? Color.primary : Brand.orange) }
                    }
                    .help("翻译：AI 翻译成中文，译文跟在原文下面，翻过的自动保留")
                    Menu {
                        Picker("外观", selection: $reader.theme) {
                            Text("纸张").tag("paper")
                            Text("白色").tag("white")
                            Text("深色").tag("dark")
                        }
                        .pickerStyle(.inline)
                    } label: {
                        Image(systemName: "circle.lefthalf.filled")
                    }
                    .help("阅读外观")
                }
                ReadDoneButton(reader: reader)
                if source != .books { toolButton("safari", "在浏览器中打开") { reader.openInBrowser() } }
            }
        }
        // 阅读计时器：在刷新按钮左边
        ToolbarItem(placement: .primaryAction) { ReadingTimerPill() }
    }

    private func toolButton(_ icon: String, _ help: String, action: @escaping () -> Void) -> some View {
        Button(action: action) { Image(systemName: icon) }.help(help)
    }

    /// 排版面板：字体 / 字号 / 行距 / 栏宽 / 段首缩进 / 两端对齐
    private var typographyPanel: some View {
        VStack(alignment: .leading, spacing: 14) {
            Picker("字体", selection: $reader.font) {
                Text("宋体").tag("song")
                Text("黑体").tag("hei")
                Text("楷体").tag("kai")
                Text("自定义").tag("custom")
            }
            .pickerStyle(.segmented).labelsHidden()
            if reader.font == "custom" { customFontRow }
            slider("字号", value: $reader.size, range: 14 ... 30, step: 1, text: "\(Int(reader.size))")
            slider("行距", value: $reader.leading, range: 1.5 ... 2.5, step: 0.05, text: String(format: "%.2f", reader.leading))
            slider("栏宽", value: $reader.width, range: 520 ... 1200, step: 20, text: "\(Int(reader.width))")
            slider("边距", value: $reader.pad, range: 0 ... 200, step: 4, text: "\(Int(reader.pad))")
            Toggle("段首空两格", isOn: $reader.indent)
            Toggle("两端对齐", isOn: $reader.justify)
            HStack {
                Text("中英文自动加间距、标点避头尾已开启").font(.caption).foregroundStyle(.tertiary)
                Spacer(minLength: 8)
                Button("恢复默认") { reader.resetTypography() }.buttonStyle(.link).font(.caption)
            }
        }
        .padding(16).frame(width: 290)
    }

    /// 阅读辅助面板
    private var assistPanel: some View {
        let focusSent = reader.assistMode == "sentence" || reader.assistMode == "pacer"
        return VStack(alignment: .leading, spacing: 12) {
            Text("阅读辅助").font(.headline)
            VStack(alignment: .leading, spacing: 6) {
                Text("聚焦方式").font(.caption).foregroundStyle(.secondary)
                Picker("", selection: $reader.assistMode) {
                    Text("关闭").tag("off")
                    Text("逐句").tag("sentence")
                    Text("阅读尺").tag("ruler")
                    Text("领读").tag("pacer")
                }
                .pickerStyle(.segmented).labelsHidden()
                Text(Self.assistHint(reader.assistMode)).font(.caption).foregroundStyle(.tertiary).fixedSize(horizontal: false, vertical: true)
            }
            if reader.assistMode == "sentence" {
                Picker("推进", selection: $reader.sentenceMove) {
                    Text("跟随滚动").tag("scroll")
                    Text("方向键 / 点击").tag("tap")
                }
                .pickerStyle(.segmented)
                slider("强度", value: $reader.assistStrength, range: 0 ... 100, step: 5, text: "\(Int(reader.assistStrength))")
            }
            if reader.assistMode == "ruler" {
                slider("压暗", value: $reader.rulerDim, range: 0.08 ... 0.75, step: 0.01, text: "\(Int(reader.rulerDim * 100))%")
            }
            if reader.assistMode == "pacer" {
                slider("语速", value: $reader.pacerCPM, range: 120 ... 3000, step: 20, text: "\(Int(reader.pacerCPM))")
                Text("字 / 分钟。底部播放条上也能调；空格 暂停 / 继续，← → 换句，↑ ↓ 调速。")
                    .font(.caption).foregroundStyle(.tertiary).fixedSize(horizontal: false, vertical: true)
            }
            Divider()
            Toggle("行级渐变", isOn: $reader.lineGuide).disabled(focusSent)
            if reader.lineGuide && !focusSent {
                HStack(spacing: 10) {
                    Text("配色").font(.callout).frame(width: 34, alignment: .leading)
                    Picker("", selection: $reader.lineTheme) {
                        Text("经典（蓝红）").tag("classic")
                        Text("海洋").tag("ocean")
                        Text("极光").tag("aurora")
                        Text("森林").tag("forest")
                        Text("暮色").tag("dusk")
                        Text("余烬").tag("ember")
                    }
                    .labelsHidden()
                }
                slider("渐淡", value: $reader.lineFade, range: 0 ... 100, step: 5, text: "\(Int(reader.lineFade))")
            }
            Toggle("句读辅助", isOn: $reader.clauseAid).disabled(focusSent)
            if reader.clauseAid && !focusSent && reader.assistMode != "sentence" {
                slider("强度", value: $reader.assistStrength, range: 0 ... 100, step: 5, text: "\(Int(reader.assistStrength))")
            }
            if focusSent {
                Text("逐句聚焦和自动领读开着时，行级渐变与句读辅助暂不生效。").font(.caption).foregroundStyle(.tertiary).fixedSize(horizontal: false, vertical: true)
            } else {
                Text("行级渐变：每行文字从行首到行尾渐变，相邻行方向相反；句读辅助：按标点分句，句首字放大、整句由深到浅。")
                    .font(.caption).foregroundStyle(.tertiary).fixedSize(horizontal: false, vertical: true)
            }
        }
        .padding(16).frame(width: 300)
    }

    private static func assistHint(_ mode: String) -> String {
        switch mode {
        case "sentence": return "当前句高亮，其余句子淡下去。点一句就从这句开始。"
        case "ruler": return "只亮当前这一段，其余压暗。↑ ↓ 换段，点段落选中，滚动时自动跟随。"
        case "pacer": return "一道光按语速逐字滑过当前句，读完自动换句并滚动。"
        default: return "选一种方式，帮视线定位、保持节奏。"
        }
    }

    /// 自定义字体：从已导入的和系统里装的字体里选，或者导入一个字体文件
    private var customFontRow: some View {
        let imported = ReaderController.importedFamilies()
        return Menu {
            Button("导入字体文件…") { reader.importFontFile() }
            if !imported.isEmpty {
                Divider()
                ForEach(imported, id: \.self) { f in
                    Button { reader.customFont = f } label: { Text((reader.customFont == f ? "✓ " : "") + f) }
                }
            }
            Divider()
            ForEach(NSFontManager.shared.availableFontFamilies.filter { !imported.contains($0) && !$0.hasPrefix(".") }, id: \.self) { f in
                Button { reader.customFont = f } label: { Text((reader.customFont == f ? "✓ " : "") + f) }
            }
        } label: {
            HStack(spacing: 6) {
                Image(systemName: "textformat")
                Text(reader.customFont.isEmpty ? "选择字体" : reader.customFont).lineLimit(1)
                Spacer(minLength: 4)
                Image(systemName: "chevron.up.chevron.down").font(.system(size: 8, weight: .bold)).foregroundStyle(.secondary)
            }
            .padding(.horizontal, 10).padding(.vertical, 5)
            .frame(maxWidth: .infinity)
            .background(Color.primary.opacity(0.06), in: RoundedRectangle(cornerRadius: 7, style: .continuous))
        }
        .menuStyle(.button).buttonStyle(.plain).menuIndicator(.hidden)
        .help("选一个系统里已安装的字体，或导入字体文件（ttf / otf / ttc）")
    }

    private func slider(_ title: String, value: Binding<Double>, range: ClosedRange<Double>, step: Double, text: String) -> some View {
        HStack(spacing: 10) {
            Text(title).font(.callout).frame(width: 34, alignment: .leading)
            Slider(value: value, in: range, step: step)
            Text(text).font(.caption.monospacedDigit()).foregroundStyle(.secondary).frame(width: 34, alignment: .trailing)
        }
    }

    private var isLifeweekPage: Bool { reader.url?.host?.hasSuffix("lifeweek.com.cn") == true }

    private var lockedBanner: some View {
        HStack(spacing: 8) {
            Image(systemName: "lock.fill").foregroundStyle(Brand.orange)
            Text(isLifeweekPage
                 ? (reader.lifeweekLoggedIn ? "只显示了预览：这个账号没有《三联生活周刊》数字刊权限，或登录已过期" : "只显示了预览：登录有《三联生活周刊》数字刊权限的账号后可读全文")
                 : (reader.loggedIn ? "只显示了预览：这个账号没有《财新周刊》阅读权限，或登录已过期" : "只显示了预览：登录有《财新周刊》权限的账号后可读全文"))
                .font(.callout).foregroundStyle(.secondary)
            Spacer(minLength: 6)
            Button(isLifeweekPage ? (reader.lifeweekLoggedIn ? "重新登录" : "登录") : (reader.loggedIn ? "重新登录" : "登录")) {
                if isLifeweekPage { openLifeweekLogin() } else { reader.openLogin() }
            }
                .buttonStyle(.bordered).controlSize(.small)
        }
        .padding(.horizontal, 14).padding(.vertical, 7)
        .background(Brand.orange.opacity(0.08))
    }
}
