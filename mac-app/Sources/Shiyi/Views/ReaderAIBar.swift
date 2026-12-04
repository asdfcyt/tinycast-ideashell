import AppKit
import SwiftUI

// MARK: - AI 悬浮条（底部一条玻璃胶囊；对话在它上面展开成卡片，流式输出）

private struct AIHeightKey: PreferenceKey {
    static var defaultValue: CGFloat = 0
    static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) { value = max(value, nextValue()) }
}

struct ReaderAIBar: View {
    @ObservedObject var reader: ReaderController
    @ObservedObject private var chat: ReaderChat
    @ObservedObject private var history = ReaderChatHistory.shared
    /// 展开 / 收起：收起时是正文右下角的一颗悬浮圆钮，展开时向左长成输入胶囊
    @Binding var open: Bool
    @State private var question = ""
    /// 用户收起了对话卡片（对话还在，再问一句或点工具栏就展开）
    @State private var collapsed = false
    /// 下一个问题要带上的引用（文章里选中的文字）。点进输入框会让页面里的选区消失，所以引用要自己留着
    @State private var quote = ""
    /// 已经问过 / 手动去掉的那段引用，不再重复带上
    @State private var dismissed = ""
    @State private var showHistory = false
    /// 问文章库（跨文章问答）：问题交给收藏的文章去找，而不是只问当前这篇
    @State private var libMode = false
    @State private var hostWindow: NSWindow?
    @State private var escMonitor: Any?
    @State private var contentH: CGFloat = 0
    @FocusState private var focused: Bool

    init(reader: ReaderController, open: Binding<Bool>) {
        self.reader = reader
        _chat = ObservedObject(wrappedValue: reader.chat)
        _open = open
    }

    /// 容器（正文）的宽度，用来算胶囊展开后的宽度
    @State private var avail: CGFloat = 800
    /// 胶囊展开后的宽度：最宽 660，窄窗口时留出左右边距
    private var expandedWidth: CGFloat { max(360, min(660, avail - 42)) }

    private var hasCard: Bool { open && !collapsed && (!chat.turns.isEmpty || chat.error != nil) }

    /// 展开 / 收起的动画：缓入缓出、几乎不回弹，像抽屉一样顺滑
    private static let openAnim = Animation.smooth(duration: 0.42)

    var body: some View {
        VStack(alignment: .trailing, spacing: 8) {
            if hasCard {
                card.transition(.asymmetric(
                    insertion: .scale(scale: 0.96, anchor: .bottomTrailing).combined(with: .opacity).animation(.smooth(duration: 0.35).delay(0.08)),
                    removal: .scale(scale: 0.97, anchor: .bottomTrailing).combined(with: .opacity).animation(.smooth(duration: 0.2))))
            }
            if open && !quote.isEmpty { quoteChip.transition(.opacity) }
            capsule
        }
        .frame(maxWidth: 660, alignment: .trailing)
        .padding(.leading, 20).padding(.trailing, 22).padding(.bottom, 20)
        // 整体贴在正文右下角：窗口再宽，圆钮也始终在最右边，展开时只向左长
        .frame(maxWidth: .infinity, alignment: .trailing)
        .background {
            GeometryReader { g in
                Color.clear
                    .onAppear { avail = g.size.width }
                    .onChange(of: g.size.width) { _, w in avail = w }
            }
        }
        .animation(.smooth(duration: 0.3), value: hasCard)
        .animation(.easeOut(duration: 0.15), value: quote.isEmpty)
        .animation(Self.openAnim, value: open)
        .onAppear {
            if open { focusSoon() }
            adoptSelection(reader.selection)
        }
        .onChange(of: open) { _, o in
            if o { focusSoon() } else { focused = false }
        }
        .onChange(of: reader.selection) { _, s in adoptSelection(s) }
        .onChange(of: reader.url) { _, _ in
            quote = ""
            dismissed = ""
        }
        .onChange(of: chat.turns.count) { _, _ in collapsed = false }
        .onChange(of: chat.error) { _, e in if e != nil { collapsed = false } }
        .onChange(of: reader.aiBarTick) { _, _ in
            collapsed = false
            dismissed = ""
            adoptSelection(reader.selection)
            if open { focusSoon() }
        }
        // 键盘：⌘J 展开 / 收起助手，Esc 收起（对话还在），⌘↩ 发送（发送按钮上）
        .background {
            ZStack {
                Button("") { open.toggle() }.keyboardShortcut("j", modifiers: .command)
                AIWindowGrab { w in if hostWindow !== w { hostWindow = w } }
            }
            .frame(width: 0, height: 0).opacity(0).allowsHitTesting(false).accessibilityHidden(true)
        }
        // Esc：先关对话卡片，再按一次收起输入条。用本地键盘监听，不管光标在网页里还是在输入框里都有效
        .onAppear { installEscMonitor() }
        .onDisappear { removeEscMonitor() }
    }

    private func installEscMonitor() {
        guard escMonitor == nil else { return }
        escMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { e in
            guard e.keyCode == 53, e.modifierFlags.intersection(.deviceIndependentFlagsMask).isEmpty,
                  open, !showHistory, let w = e.window, w === hostWindow, !(w.firstResponder is NSText && (w.firstResponder as? NSTextView)?.hasMarkedText() == true)
            else { return e }
            if hasCard { collapsed = true } else { open = false }
            return nil
        }
    }

    private func removeEscMonitor() {
        if let m = escMonitor { NSEvent.removeMonitor(m) }
        escMonitor = nil
    }

    /// 等展开动画走得差不多再把光标放进输入框，免得动画中途输入框抢焦点卡一下
    private func focusSoon() {
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { if open { focused = true } }
    }

    /// 文章里选中了文字：成为下一问的引用。选区变空：人在输入框里就保留（点进输入框页面选区会消失），在页面里点了别处才算取消
    private func adoptSelection(_ raw: String) {
        let s = raw.trimmed
        if s.isEmpty {
            if !focused { quote = "" }
        } else if s != dismissed {
            quote = s
        }
    }

    // MARK: 对话卡片

    private var card: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 6) {
                Image(systemName: "sparkles").font(.system(size: 11, weight: .semibold)).foregroundStyle(Brand.orange)
                Text("AI 阅读助手").font(.system(size: 11.5, weight: .semibold)).foregroundStyle(.secondary)
                Spacer()
                HStack(spacing: 2) {
                    if !chat.turns.isEmpty {
                        Menu {
                            Button("导出这次对话为 Markdown…") { if let r = chat.snapshot() { ReaderChatHistory.export([r], name: r.title) } }
                            Button("复制为 Markdown") { if let r = chat.snapshot() { ReaderChatHistory.copyMarkdown([r]) } }
                        } label: { AIHeaderIcon(name: "square.and.arrow.up") }
                            .menuStyle(.button).buttonStyle(.plain).menuIndicator(.hidden).fixedSize().help("导出这次对话")
                        Button { chat.clear(); collapsed = false } label: { AIHeaderIcon(name: "square.and.pencil") }
                            .buttonStyle(.plain).help("开始新对话（现在这次留在历史对话里）")
                    }
                    Button { collapsed = true } label: { AIHeaderIcon(name: "xmark", size: 10.5) }
                        .buttonStyle(.plain).help("收起（对话还在）· Esc")
                }
            }
            ScrollViewReader { proxy in
                ScrollView {
                    VStack(alignment: .leading, spacing: 16) {
                        ForEach(chat.turns) { t in turnView(t).id(t.id) }
                        if let e = chat.error {
                            Text(e).font(.callout).foregroundStyle(.red).fixedSize(horizontal: false, vertical: true)
                        }
                        Color.clear.frame(height: 1).id("end")
                    }
                    .background(GeometryReader { Color.clear.preference(key: AIHeightKey.self, value: $0.size.height) })
                }
                .frame(height: min(max(contentH, 20), 360))
                .onPreferenceChange(AIHeightKey.self) { contentH = $0 }
                .onChange(of: chat.turns) { _, _ in if chat.busy { proxy.scrollTo("end", anchor: .bottom) } }
                .onAppear { DispatchQueue.main.async { proxy.scrollTo("end", anchor: .bottom) } }
            }
        }
        .padding(.horizontal, 16).padding(.vertical, 12)
        .frame(maxWidth: .infinity)
        // 回答里的出处标记 [n]：点一下回到原文第 n 段并高亮
        .environment(\.openURL, OpenURLAction { url in
            let pre = "shiyi-cite://"
            if url.absoluteString.hasPrefix(pre), let n = Int(url.absoluteString.dropFirst(pre.count)) {
                reader.locateParagraph(n)
                return .handled
            }
            return .systemAction
        })
        .background { glass(RoundedRectangle(cornerRadius: 18, style: .continuous)) }
        .overlay(RoundedRectangle(cornerRadius: 18, style: .continuous).strokeBorder(Color.primary.opacity(0.08), lineWidth: 0.5))
        .shadow(color: .black.opacity(0.08), radius: 12, y: 3)
    }

    @ViewBuilder private func turnView(_ t: ReaderChat.Turn) -> some View {
        let isLast = t.id == chat.turns.last?.id
        switch t.role {
        case .user:
            HStack(spacing: 0) {
                Spacer(minLength: 48)
                VStack(alignment: .trailing, spacing: 5) {
                    if !t.quote.isEmpty {
                        Text(t.quote.replacingOccurrences(of: "\n", with: " ")).font(.system(size: 11.5)).foregroundStyle(.secondary)
                            .lineLimit(2).multilineTextAlignment(.leading)
                            .padding(.leading, 8)
                            .overlay(alignment: .leading) { Capsule().fill(Brand.orange.opacity(0.6)).frame(width: 2) }
                    }
                    Text(t.text).font(.system(size: 14)).textSelection(.enabled)
                        .padding(.horizontal, 11).padding(.vertical, 6)
                        .background(Brand.orange.opacity(0.14), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                }
            }
        case .assistant:
            VStack(alignment: .leading, spacing: 8) {
                if t.text.isEmpty {
                    HStack(spacing: 8) {
                        ProgressView().controlSize(.small)
                        Text(chat.status).font(.callout).foregroundStyle(.secondary)
                    }
                } else {
                    if t.lib == true, let docs = t.docs {
                        Label("文章库", systemImage: "books.vertical").font(.system(size: 11, weight: .semibold)).foregroundStyle(.tertiary)
                        AIMarkdown(text: t.text, cites: docs.count, docs: true).tint(Brand.orange)
                            // [n] 指向文章库里的第 n 篇：点一下打开那篇文章
                            .environment(\.openURL, OpenURLAction { url in
                                let pre = "shiyi-doc://"
                                if url.absoluteString.hasPrefix(pre), let n = Int(url.absoluteString.dropFirst(pre.count)), (1...max(1, docs.count)).contains(n), n <= docs.count {
                                    AppModel.current?.pendingArticle = docs[n - 1].url
                                    return .handled
                                }
                                return .discarded
                            })
                    } else {
                        AIMarkdown(text: t.text, cites: chat.citeCount).tint(Brand.orange)
                    }
                }
                if !(chat.busy && isLast), !t.text.isEmpty {
                    HStack(spacing: 14) {
                        // 摘要那条：对话里只写「已生成」，复制 / 摘录的是摘要本身
                        if t.summary && reader.hasSummary { Button("回到摘要") { reader.scrollToTop() } }
                        Button("复制") { copy(t.summary && !t.prompt.isEmpty ? t.prompt : t.text) }
                        Button("摘到便签") { clip(answer: t.summary && !t.prompt.isEmpty ? t.prompt : t.text, for: t) }
                        if isLast { Button("重新生成") { chat.regenerate() } }
                        Spacer()
                    }
                    .buttonStyle(.link).font(.caption)
                    if isLast, !t.follow.isEmpty {
                        // 并排放，放不下再换行
                        FlowLayout(spacing: 6) {
                            ForEach(t.follow, id: \.self) { f in
                                Button { ask(.ask(f)) } label: {
                                    Label(f, systemImage: "arrow.turn.down.right").font(.system(size: 12))
                                        .foregroundStyle(.secondary).lineLimit(1)
                                        .padding(.horizontal, 10).padding(.vertical, 4)
                                        .background(Color.primary.opacity(0.06), in: Capsule())
                                }
                                .buttonStyle(.plain)
                            }
                        }
                    }
                }
            }
        }
    }

    /// 亮一些的玻璃底：磨砂材质上再叠一层跟随系统外观的底色，不被页面颜色染灰
    private func glass<S: Shape>(_ shape: S) -> some View {
        ZStack {
            shape.fill(.ultraThinMaterial)
            shape.fill(Color(nsColor: .textBackgroundColor).opacity(0.82))
        }
    }

    // MARK: 引用 + 输入胶囊

    private var quoteChip: some View {
        HStack(spacing: 0) {
            HStack(spacing: 6) {
                Image(systemName: "text.quote").font(.system(size: 11, weight: .semibold)).foregroundStyle(Brand.orange)
                Text(quote.replacingOccurrences(of: "\n", with: " ")).font(.system(size: 12)).foregroundStyle(.secondary)
                    .lineLimit(1).truncationMode(.middle).frame(maxWidth: 360, alignment: .leading)
                Button { dismissed = quote; quote = "" } label: { Image(systemName: "xmark.circle.fill").font(.system(size: 12)) }
                    .buttonStyle(.plain).foregroundStyle(.tertiary).help("不带这段文字")
            }
            .padding(.horizontal, 10).padding(.vertical, 5)
            .background { glass(Capsule()) }
            .overlay(Capsule().strokeBorder(Color.primary.opacity(0.08), lineWidth: 0.5))
            .shadow(color: .black.opacity(0.06), radius: 8, y: 2)
            Spacer(minLength: 0)
        }
        .padding(.leading, 6)
    }

    /// 收起时是 44pt 的圆钮（正文右下角），展开时同一块玻璃向左长宽成输入胶囊：
    /// 星星图标始终贴着左端跟着走，输入框等内容等玻璃长到差不多了再淡入，收起时则先淡出。
    private var capsule: some View {
        // 内容永远按「展开后的宽度」排好版，展开 / 收起只改变胶囊的外框宽度（右端固定、左端向左长），
        // 内容靠右贴着，被胶囊边缘一点点「揭开」，同时带一点横向位移淡入，所以文字不会被挤压、变形或跳动。
        ZStack(alignment: .trailing) {
            inputRow
                .padding(.leading, 44).padding(.trailing, 14)
                .frame(width: expandedWidth, height: 44, alignment: .trailing)
                .offset(x: open ? 0 : 28)
                .opacity(open ? 1 : 0)
                .allowsHitTesting(open)
                .animation(open ? .smooth(duration: 0.34).delay(0.06) : .easeIn(duration: 0.12), value: open)
        }
        .frame(width: open ? expandedWidth : 44, height: 44, alignment: .trailing)
        // 星星按钮永远贴着胶囊左端，跟着边缘一起往左走
        .overlay(alignment: .leading) {
            Button { open.toggle() } label: {
                Image(systemName: "sparkles").font(.system(size: 15, weight: .semibold)).foregroundStyle(Brand.orange)
                    .symbolEffect(.pulse, isActive: chat.busy)
                    .frame(width: 44, height: 44)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help(open ? "收起 AI 助手（⌘J / Esc）" : "AI 阅读助手：摘要、白话、解释选中、提问（⌘J）")
        }
        .background { glass(Capsule()) }
        .clipShape(Capsule())
        .overlay(Capsule().strokeBorder(Color.primary.opacity(0.08), lineWidth: 0.5))
        .shadow(color: .black.opacity(open ? 0.10 : 0.16), radius: open ? 14 : 12, y: 4)
        // 收起后，有对话的话在圆钮角上留一个小点，提醒这篇文章聊过
        .overlay(alignment: .topTrailing) {
            if !open && !chat.turns.isEmpty {
                Circle().fill(Brand.orange).frame(width: 9, height: 9)
                    .overlay(Circle().strokeBorder(Color(nsColor: .textBackgroundColor), lineWidth: 1.5))
                    .offset(x: -2, y: 2)
                    .transition(.scale.combined(with: .opacity))
            }
        }
    }

    private var inputRow: some View {
        HStack(spacing: 10) {
            TextField(libMode ? "问我收藏的文章，如：我读过哪篇讲过 XX？" : (chat.turns.isEmpty ? "问问这篇文章…" : "继续追问…"), text: $question)
                .textFieldStyle(.plain).font(.system(size: 14)).focused($focused)
                .onSubmit { send() }
            HStack(spacing: 2) {
                // 摘要：只留图标（解释 / 白话 / 翻译 / 追问在选中文字后的浮条里）
                Button { ask(.summary) } label: { AIHeaderIcon(name: "text.alignleft", size: 14, box: 28, active: reader.hasSummary) }
                    .buttonStyle(.plain).disabled(chat.busy || libMode)
                    .help(reader.hasSummary ? "重新摘要：把要点放在文章最上面" : "摘要：把要点放在文章最上面")
                Button { libMode.toggle(); focused = true } label: {
                    AIHeaderIcon(name: libMode ? "books.vertical.fill" : "books.vertical", size: 14, box: 28, active: libMode)
                }
                .buttonStyle(.plain)
                .help(libMode ? "正在问文章库（点一下回到只问这篇）" : "问我的文章库：加过星标和聊过的文章")
                if !history.records.isEmpty {
                    Button { showHistory.toggle() } label: { AIHeaderIcon(name: "clock.arrow.circlepath", size: 14, box: 28, active: showHistory) }
                        .buttonStyle(.plain).help("历史对话")
                        .popover(isPresented: $showHistory, arrowEdge: .top) {
                            ReaderChatHistoryList(currentID: chat.currentID) { r in
                                showHistory = false
                                reader.openConversation(r)
                            }
                        }
                }
            }
            if chat.busy {
                Button { chat.stop() } label: { Image(systemName: "stop.circle.fill").font(.system(size: 21)) }
                    .buttonStyle(.plain).foregroundStyle(.secondary).help("停止")
            } else {
                Button { send() } label: { Image(systemName: "arrow.up.circle.fill").font(.system(size: 22)) }
                    .buttonStyle(.plain).foregroundStyle(question.trimmed.isEmpty ? Color.secondary.opacity(0.35) : Brand.orange)
                    .disabled(question.trimmed.isEmpty)
                    .keyboardShortcut(.return, modifiers: .command)
                    .help("发送（回车或 ⌘↩）")
            }
        }
    }

    // MARK: 动作

    private func send() {
        let q = question.trimmed
        if q.isEmpty {
            // 什么都没写就回车：还没聊过就直接摘要（Kimi 的做法）
            if chat.turns.isEmpty && !chat.busy && !libMode { ask(.summary) }
            return
        }
        guard !chat.busy else { return }
        question = ""
        ask(libMode ? .library(q) : .ask(q))
    }

    private func ask(_ a: ReaderChat.Action) {
        var q = ""
        switch a {
        case .summary, .library: break
        default: q = quote
        }
        collapsed = false
        chat.start(a, quote: q)
        // 这段引用用掉了：引用条收起来，页面里同一段选区不再重复带上
        if !q.isEmpty {
            dismissed = q
            quote = ""
        }
    }

    /// 复制 / 摘录时去掉 [3] 这样的出处标记（离开了这篇文章它们就没意义了）
    private func noCites(_ s: String) -> String {
        s.replacingOccurrences(of: #"\s?\[\d{1,3}\](?!\()"#, with: "", options: .regularExpression)
    }

    private func copy(_ raw: String) {
        let text = noCites(raw)
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
        AppModel.current?.showNotice("已复制")
    }

    /// 摘到便签：用户的问题 + AI 的回答，一问一答；追问时只摘这一问一答
    private func clip(answer: String, for turn: ReaderChat.Turn) {
        var question = ""
        if let i = chat.turns.firstIndex(where: { $0.id == turn.id }), i > 0, chat.turns[i - 1].role == .user {
            let u = chat.turns[i - 1]
            question = u.text.trimmingCharacters(in: .whitespacesAndNewlines)
            // 选中文字后提的问：把引用的原文也带上
            if !u.quote.isEmpty {
                let q = u.quote.replacingOccurrences(of: "\n", with: " ").trimmingCharacters(in: .whitespacesAndNewlines)
                question = "「\(q)」\n" + question
            }
        }
        let a = noCites(answer).trimmingCharacters(in: .whitespacesAndNewlines)
        var t = question.isEmpty ? a : "问：\(question)\n\n答：\(a)"
        if let u = reader.url { t += "\n\n[\(reader.pageTitle.isEmpty ? (u.host ?? "原文") : reader.pageTitle)](\(u.absoluteString))" }
        StickyController.shared.create(text: t)
    }
}

/// 对话卡片标题栏右边的小图标：统一大小、统一颜色，悬停时浮一块底
private struct AIHeaderIcon: View {
    let name: String
    var size: CGFloat = 12
    var box: CGFloat = 26
    /// 处于开启状态（橙色）
    var active = false
    @State private var hover = false

    var body: some View {
        Image(systemName: name).font(.system(size: size, weight: .medium))
            .foregroundStyle(active ? Brand.orange : (hover ? Color.primary : Color.secondary))
            .frame(width: box, height: box)
            .background(hover ? Color.primary.opacity(0.08) : Color.clear, in: RoundedRectangle(cornerRadius: 7, style: .continuous))
            .contentShape(Rectangle())
            .onHover { hover = $0 }
            .animation(.easeOut(duration: 0.12), value: hover)
    }
}

/// 取到这个视图所在的窗口（Esc 只在这个窗口里生效）
private struct AIWindowGrab: NSViewRepresentable {
    let onWindow: (NSWindow?) -> Void
    func makeNSView(context: Context) -> NSView {
        let v = NSView()
        DispatchQueue.main.async { onWindow(v.window) }
        return v
    }
    func updateNSView(_ v: NSView, context: Context) {
        DispatchQueue.main.async { onWindow(v.window) }
    }
}

// MARK: - 历史对话列表

private struct ReaderChatHistoryList: View {
    @ObservedObject private var history = ReaderChatHistory.shared
    let currentID: String
    let pick: (ReaderChatRecord) -> Void
    @State private var hover: String?
    @State private var query = ""
    /// 按文章归档：同一篇文章的多次对话收在一起
    @AppStorage("readerChatGroupByArticle") private var grouped = false

    private static let relative: RelativeDateTimeFormatter = {
        let f = RelativeDateTimeFormatter()
        f.locale = Locale(identifier: "zh_CN")
        f.unitsStyle = .short
        return f
    }()

    private var q: String { query.trimmed }
    private var filtered: [ReaderChatRecord] { q.isEmpty ? history.records : history.records.filter { $0.matches(q) } }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 8) {
                Text("历史对话").font(.system(size: 12.5, weight: .semibold))
                Text("\(history.records.count)").font(.system(size: 11.5)).foregroundStyle(.tertiary)
                Spacer()
                Button { grouped.toggle() } label: {
                    Image(systemName: grouped ? "folder.fill" : "folder").font(.system(size: 12))
                        .foregroundStyle(grouped ? Brand.orange : Color.secondary)
                }
                .buttonStyle(.plain).help(grouped ? "按时间排列" : "按文章归档")
                Menu {
                    Button("导出全部为 Markdown…") { ReaderChatHistory.export(history.records, name: "拾忆 AI 阅读对话") }
                    Button("复制全部为 Markdown") { ReaderChatHistory.copyMarkdown(history.records) }
                    if !q.isEmpty, !filtered.isEmpty {
                        Divider()
                        Button("导出搜索结果（\(filtered.count)）…") { ReaderChatHistory.export(filtered, name: "AI 阅读对话 · \(q)") }
                    }
                } label: {
                    Image(systemName: "square.and.arrow.up").font(.system(size: 12))
                }
                .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize().help("导出")
            }
            .padding(.horizontal, 14).padding(.top, 10).padding(.bottom, 8)
            HStack(spacing: 6) {
                Image(systemName: "magnifyingglass").font(.system(size: 11)).foregroundStyle(.tertiary)
                TextField("搜索标题、问题、回答", text: $query).textFieldStyle(.plain).font(.system(size: 12.5))
                if !query.isEmpty {
                    Button { query = "" } label: { Image(systemName: "xmark.circle.fill").font(.system(size: 11)) }
                        .buttonStyle(.plain).foregroundStyle(.tertiary)
                }
            }
            .padding(.horizontal, 9).padding(.vertical, 6)
            .background(Color.primary.opacity(0.06), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
            .padding(.horizontal, 12).padding(.bottom, 8)
            Divider()
            let list = filtered
            if list.isEmpty {
                Text(history.records.isEmpty ? "还没有对话" : "没有找到「\(q)」")
                    .font(.callout).foregroundStyle(.tertiary)
                    .frame(maxWidth: .infinity).padding(.vertical, 24)
            } else {
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 2) { content(list) }
                        .padding(6)
                }
                .frame(maxHeight: 380)
            }
        }
        .frame(width: 350)
    }

    @ViewBuilder private func content(_ list: [ReaderChatRecord]) -> some View {
        let pins = list.filter { $0.pinned == true }
        let rest = list.filter { $0.pinned != true }
        if !pins.isEmpty {
            sectionLabel("置顶", icon: "pin.fill")
            ForEach(pins) { r in row(r, showTitle: true) }
        }
        if grouped {
            // 按文章归档：文章按最近一次对话排序，里面的对话新的在前
            let urls = rest.reduce(into: [String]()) { if !$0.contains($1.url) { $0.append($1.url) } }
            ForEach(urls, id: \.self) { u in
                let g = rest.filter { $0.url == u }
                if let first = g.first {
                    HStack(spacing: 6) {
                        Image(systemName: "doc.text").font(.system(size: 10.5)).foregroundStyle(Brand.orange)
                        Text(first.title).font(.system(size: 12, weight: .semibold)).lineLimit(1)
                        Text("\(g.count)").font(.system(size: 11)).foregroundStyle(.tertiary)
                        Spacer(minLength: 0)
                    }
                    .padding(.horizontal, 10).padding(.top, 10).padding(.bottom, 3)
                    .contextMenu {
                        Button("导出这篇文章的对话…") { ReaderChatHistory.export(g, name: first.title) }
                        Button("复制为 Markdown") { ReaderChatHistory.copyMarkdown(g) }
                    }
                    ForEach(g) { r in row(r, showTitle: false) }
                }
            }
        } else {
            if !pins.isEmpty, !rest.isEmpty { sectionLabel("最近", icon: "clock") }
            ForEach(rest) { r in row(r, showTitle: true) }
        }
    }

    private func sectionLabel(_ text: String, icon: String) -> some View {
        Label(text, systemImage: icon).font(.system(size: 11, weight: .semibold)).foregroundStyle(.tertiary)
            .padding(.horizontal, 10).padding(.top, 8).padding(.bottom, 2)
    }

    private func row(_ r: ReaderChatRecord, showTitle: Bool) -> some View {
        let asks = r.turns.filter { $0.role == .user }.count
        let on = r.id == currentID
        let hit = q.isEmpty ? nil : r.snippet(q)
        return Button { pick(r) } label: {
            VStack(alignment: .leading, spacing: 3) {
                if showTitle { Text(r.title).font(.system(size: 13, weight: .medium)).lineLimit(1) }
                Text(r.firstQuestion).font(.system(size: showTitle ? 12 : 13, weight: showTitle ? .regular : .medium))
                    .foregroundStyle(showTitle ? .secondary : .primary).lineLimit(1)
                if let hit { Text(hit).font(.system(size: 11.5)).foregroundStyle(Brand.orange).lineLimit(1) }
                Text(Self.relative.localizedString(for: r.updated, relativeTo: Date()) + " · \(asks) 问")
                    .font(.system(size: 11)).foregroundStyle(.tertiary)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 10).padding(.vertical, 7)
            .padding(.leading, showTitle ? 0 : 12)
            .background(on ? Brand.orange.opacity(0.13) : (hover == r.id ? Color.primary.opacity(0.06) : Color.clear),
                        in: RoundedRectangle(cornerRadius: 8, style: .continuous))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .overlay(alignment: .trailing) {
            if hover == r.id {
                HStack(spacing: 10) {
                    Button { history.togglePin(r.id) } label: { Image(systemName: r.pinned == true ? "pin.slash" : "pin").font(.system(size: 11)) }
                        .help(r.pinned == true ? "取消置顶" : "置顶")
                    Button { history.remove(r.id) } label: { Image(systemName: "trash").font(.system(size: 11)) }
                        .help("删除这次对话")
                }
                .buttonStyle(.plain).foregroundStyle(.secondary)
                .padding(.horizontal, 8).padding(.vertical, 4)
                .background(.regularMaterial, in: Capsule())
                .padding(.trailing, 8)
            } else if r.pinned == true {
                Image(systemName: "pin.fill").font(.system(size: 9)).foregroundStyle(Brand.orange).padding(.trailing, 10)
            }
        }
        .onHover { hover = $0 ? r.id : (hover == r.id ? nil : hover) }
        .contextMenu {
            Button(r.pinned == true ? "取消置顶" : "置顶") { history.togglePin(r.id) }
            Button("导出 Markdown…") { ReaderChatHistory.export([r], name: r.title) }
            Button("复制为 Markdown") { ReaderChatHistory.copyMarkdown([r]) }
            Divider()
            Button("删除", role: .destructive) { history.remove(r.id) }
        }
    }
}
