import AppKit
import SwiftUI

/// 点一处划线弹出的批注小卡片：写批注 / 删除划线
struct HighlightEditor: View {
    @ObservedObject var reader: ReaderController
    @ObservedObject private var store = HighlightStore.shared
    let edit: ReaderController.HLEdit
    @State private var note = ""
    @FocusState private var focused: Bool

    private static let width: CGFloat = 300

    private var quote: String {
        guard let k = reader.articleKey else { return "" }
        return store.items(k).first { $0.id == edit.id }?.text ?? ""
    }

    var body: some View {
        let viewW = reader.webView.bounds.width, viewH = reader.webView.bounds.height
        let x = min(max(edit.rect.minX, 10), max(10, viewW - Self.width - 10))
        // 优先放在划线下面；下面放不下就放上面
        let below = edit.rect.maxY + 8 + 160 < viewH
        let y = below ? edit.rect.maxY + 8 : max(8, edit.rect.minY - 168)
        VStack(alignment: .leading, spacing: 10) {
            // 划的那句话
            HStack(alignment: .top, spacing: 8) {
                RoundedRectangle(cornerRadius: 1.5, style: .continuous).fill(Color.yellow).frame(width: 3)
                Text(quote).font(.system(size: 12)).foregroundStyle(.secondary).lineLimit(2).multilineTextAlignment(.leading)
            }
            .fixedSize(horizontal: false, vertical: true)

            // 批注输入：无边框，浅底，聚焦时不画蓝色描边
            TextField("写下你的想法…", text: $note, axis: .vertical)
                .textFieldStyle(.plain)
                .font(.system(size: 13.5))
                .lineLimit(2 ... 6)
                .focused($focused)
                .focusEffectDisabled()
                .onSubmit { done() }
                .padding(.horizontal, 10).padding(.vertical, 8)
                .background(Color.primary.opacity(0.06), in: RoundedRectangle(cornerRadius: 9, style: .continuous))

            HStack(spacing: 10) {
                Button { reader.removeHighlight(edit.id) } label: {
                    Image(systemName: "trash").font(.system(size: 12.5)).foregroundStyle(.secondary)
                }
                .buttonStyle(.plain).help("删除这处划线")
                Spacer()
                Text("↩ 保存").font(.system(size: 11)).foregroundStyle(.tertiary)
                Button { done() } label: {
                    Text("完成").font(.system(size: 12, weight: .semibold)).foregroundStyle(.white)
                        .padding(.horizontal, 14).padding(.vertical, 4)
                        .background(Brand.orange, in: Capsule())
                }
                .buttonStyle(.plain)
            }
        }
        .padding(14)
        .frame(width: Self.width)
        .background(Color(nsColor: .windowBackgroundColor), in: RoundedRectangle(cornerRadius: 14, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 14, style: .continuous).strokeBorder(Color.primary.opacity(0.08), lineWidth: 0.5))
        .shadow(color: .black.opacity(0.14), radius: 14, y: 5)
        .offset(x: x, y: y)
        .onAppear {
            if let k = reader.articleKey { note = store.items(k).first { $0.id == edit.id }?.note ?? "" }
            focused = true
        }
        .onDisappear { reader.setHighlightNote(edit.id, note) }
        .onExitCommand { done() }
    }

    private func done() {
        reader.setHighlightNote(edit.id, note)
        reader.hlEdit = nil
    }
}

/// 标题栏上的「划线与批注」：这篇文章划过的句子，点一下滚到那里；可复制成 Markdown 或存成便签
struct HighlightsButton: View {
    @ObservedObject var reader: ReaderController
    @ObservedObject private var store = HighlightStore.shared
    @State private var show = false

    var body: some View {
        if let key = reader.articleKey, reader.article {
            let list = store.items(key)
            Button { show.toggle() } label: {
                Image(systemName: "highlighter").foregroundStyle(list.isEmpty ? Color.primary : Brand.orange)
            }
            .help(list.isEmpty ? "划线与批注：在文章里选中文字，点「划线」或「批注」" : "这篇有 \(list.count) 处划线")
            .popover(isPresented: $show, arrowEdge: .bottom) { panel(key, list) }
        }
    }

    private func panel(_ key: String, _ list: [Highlight]) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text("划线与批注").font(.headline)
                Spacer()
                Text("\(list.count) 处").font(.caption).foregroundStyle(.secondary)
            }
            if list.isEmpty {
                Text("在文章里选中文字，点浮条上的「划线」或「批注」。划过的句子下次打开会自动标出来。")
                    .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            } else {
                ScrollView {
                    VStack(alignment: .leading, spacing: 4) {
                        ForEach(list) { h in
                            Button {
                                reader.locateHighlight(h.id)
                            } label: {
                                VStack(alignment: .leading, spacing: 3) {
                                    HStack(alignment: .top, spacing: 6) {
                                        Rectangle().fill(Color.yellow.opacity(0.8)).frame(width: 3)
                                        Text(h.text).font(.callout).lineLimit(3).multilineTextAlignment(.leading)
                                    }
                                    if !h.note.isEmpty {
                                        Label(h.note, systemImage: "square.and.pencil").font(.caption).foregroundStyle(Brand.orange).lineLimit(3)
                                    }
                                }
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .padding(.vertical, 5).padding(.horizontal, 6)
                                .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                            .contextMenu { Button("删除划线", role: .destructive) { reader.removeHighlight(h.id) } }
                        }
                    }
                }
                .frame(maxHeight: 320)
                HStack {
                    Button("复制为 Markdown") {
                        NSPasteboard.general.clearContents()
                        NSPasteboard.general.setString(store.markdown(key: key), forType: .string)
                        AppModel.current?.showNotice("已复制这篇的划线和批注")
                    }
                    Button("存成便签") { StickyController.shared.create(text: store.markdown(key: key)) }
                }
                .controlSize(.small)
            }
        }
        .padding(14)
        .frame(width: 340)
    }
}


/// 收藏页的「划线」分页：所有文章的划线和批注，按最近划线的文章排；点一篇回到原文（划线会自动标出来）
struct HighlightsList: View {
    @EnvironmentObject private var model: AppModel
    @ObservedObject private var store = HighlightStore.shared
    @ObservedObject private var books = BookStore.shared
    @State private var query = ""
    @State private var collapsed: Set<String> = []

    private struct Row: Identifiable {
        let key: String
        let article: HighlightedArticle
        let latest: Date
        /// 书架里的书（章节页面）的书 ID；普通文章为 nil
        let bookID: String?
        var id: String { key }
    }

    /// 一本书的划线：按章分行
    private struct BookGroup: Identifiable {
        let id: String
        let title: String
        let rows: [Row]
        let latest: Date
        var count: Int { rows.reduce(0) { $0 + $1.article.items.count } }
    }

    /// 章节页面的地址形如 …/Shiyi/Books/<书ID>/x/…
    private static func bookID(of link: String) -> String? {
        guard let u = URL(string: link), u.isFileURL else { return nil }
        let parts = u.pathComponents
        guard let i = parts.lastIndex(of: "Books"), i + 1 < parts.count else { return nil }
        return parts[i + 1]
    }

    private var rows: [Row] {
        let q = query.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return store.articles.compactMap { key, a -> Row? in
            guard !a.items.isEmpty else { return nil }
            if !q.isEmpty {
                let hit = a.title.lowercased().contains(q) || a.items.contains { $0.text.lowercased().contains(q) || $0.note.lowercased().contains(q) }
                if !hit { return nil }
            }
            return Row(key: key, article: a, latest: a.items.map(\.created).max() ?? .distantPast, bookID: Self.bookID(of: a.link))
        }
        .sorted { $0.latest > $1.latest }
    }

    private func groups(_ rows: [Row]) -> [BookGroup] {
        var order: [String] = []
        var by: [String: [Row]] = [:]
        for r in rows { guard let b = r.bookID else { continue }; if by[b] == nil { order.append(b) }; by[b, default: []].append(r) }
        return order.map { b in
            let rs = by[b] ?? []
            let name = books.books.first { $0.id == b }?.title
                ?? rs.first.map { $0.article.title.components(separatedBy: " · ").first ?? $0.article.title } ?? "书"
            // 一本书里的章按书中的顺序排（章节页面在书脊里的位置），不按划线时间
            return BookGroup(id: b, title: name, rows: rs.sorted { chapterOrder($0, b) < chapterOrder($1, b) }, latest: rs.map(\.latest).max() ?? .distantPast)
        }
    }

    private func chapterOrder(_ r: Row, _ bookID: String) -> Int {
        guard let b = books.books.first(where: { $0.id == bookID }), let u = URL(string: r.article.link) else { return Int.max }
        var rel = u.path.components(separatedBy: "/x/").last ?? ""
        if rel.hasSuffix(".sy.html") { rel.removeLast(8) }
        let key = rel.precomposedStringWithCanonicalMapping
        return b.spine.firstIndex { $0.precomposedStringWithCanonicalMapping == key } ?? Int.max
    }

    var body: some View {
        let list = rows
        VStack(spacing: 0) {
            HStack(spacing: 6) {
                Image(systemName: "magnifyingglass").font(.system(size: 11)).foregroundStyle(.tertiary)
                TextField("搜索划线、批注、标题", text: $query).textFieldStyle(.plain).font(.system(size: 12.5))
                if !query.isEmpty {
                    Button { query = "" } label: { Image(systemName: "xmark.circle.fill").font(.system(size: 11)) }
                        .buttonStyle(.plain).foregroundStyle(.tertiary)
                }
            }
            .padding(.horizontal, 10).padding(.vertical, 6)
            .background(Color.primary.opacity(0.06), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
            .padding(.horizontal, 12).padding(.bottom, 6)

            if list.isEmpty {
                VStack(spacing: 8) {
                    Image(systemName: "highlighter").font(.system(size: 28)).foregroundStyle(.tertiary)
                    Text(query.isEmpty ? "还没有划线" : "没有匹配的划线").font(.callout).foregroundStyle(.secondary)
                    if query.isEmpty {
                        Text("读文章时选中文字，点浮条上的「划线」或「批注」，就会收在这里。")
                            .font(.caption).foregroundStyle(.tertiary).multilineTextAlignment(.center).padding(.horizontal, 24)
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                let articles = list.filter { $0.bookID == nil }
                let bookGroups = groups(list).sorted { $0.latest > $1.latest }
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 2) {
                        if !bookGroups.isEmpty && !articles.isEmpty { sectionLabel("文章", articles.count) }
                        ForEach(articles.prefix(200)) { row($0) }
                        if !bookGroups.isEmpty {
                            if !articles.isEmpty { sectionLabel("书籍", bookGroups.count) }
                            ForEach(bookGroups) { bookSection($0) }
                        }
                    }
                    .padding(.horizontal, 4).padding(.bottom, 8)
                }
            }
        }
    }

    private func sectionLabel(_ text: String, _ n: Int) -> some View {
        HStack(spacing: 6) {
            Text(text).font(.caption.weight(.bold)).foregroundStyle(Brand.orange)
            Text("\(n)").font(.caption).foregroundStyle(.tertiary)
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 10).padding(.top, 12).padding(.bottom, 2)
    }

    /// 一本书：书名 + 总划线数，下面按章列出
    private func bookSection(_ g: BookGroup) -> some View {
        let open = !collapsed.contains(g.id) || !query.isEmpty
        return VStack(alignment: .leading, spacing: 0) {
            Button {
                if collapsed.contains(g.id) { collapsed.remove(g.id) } else { collapsed.insert(g.id) }
            } label: {
                HStack(spacing: 8) {
                    if let b = books.books.first(where: { $0.id == g.id }) { BookCover(store: books, book: b, width: 24, height: 32) }
                    else { Image(systemName: "book.closed").foregroundStyle(.secondary).frame(width: 24, height: 32) }
                    VStack(alignment: .leading, spacing: 2) {
                        Text(g.title).font(.system(size: 13.5, weight: .semibold)).lineLimit(2).multilineTextAlignment(.leading)
                        Text("\(g.rows.count) 章 · 共 \(g.count) 处 · " + FeedFormat.relative(g.latest)).font(.caption).foregroundStyle(.tertiary)
                    }
                    Spacer(minLength: 0)
                    Image(systemName: "chevron.right").font(.system(size: 9, weight: .bold)).foregroundStyle(.tertiary)
                        .rotationEffect(.degrees(open ? 90 : 0))
                }
                .padding(.horizontal, 10).padding(.vertical, 8)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .contextMenu {
                Button("复制整本书的划线为 Markdown") {
                    let text = g.rows.map { store.markdown(key: $0.key) }.joined(separator: "\n\n---\n\n")
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(text, forType: .string)
                    AppModel.current?.showNotice("已复制这本书的划线和批注")
                }
            }
            if open {
                ForEach(g.rows) { row($0, inBook: g.title) }
            }
        }
    }

    private func row(_ r: Row, inBook book: String? = nil) -> some View {
        let a = r.article
        var title = a.title.isEmpty ? (URL(string: a.link)?.host ?? "原文") : a.title
        // 书里的章：标题只留章名（去掉前面的书名）
        if let book, title.hasPrefix(book + " · ") { title = String(title.dropFirst(book.count + 3)) }
        else if book != nil, let r = title.range(of: " · ") { title = String(title[r.upperBound...]) }
        return Button { model.openArticle(a.link) } label: {
            VStack(alignment: .leading, spacing: 6) {
                Text(title).font(.system(size: 13.5, weight: .semibold)).lineLimit(2).multilineTextAlignment(.leading)
                ForEach(a.items.prefix(2)) { h in
                    HStack(alignment: .top, spacing: 7) {
                        RoundedRectangle(cornerRadius: 1.5, style: .continuous).fill(Color.yellow).frame(width: 3)
                        VStack(alignment: .leading, spacing: 2) {
                            Text(h.text).font(.system(size: 12)).foregroundStyle(.secondary).lineLimit(2).multilineTextAlignment(.leading)
                            if !h.note.isEmpty {
                                Text(h.note).font(.system(size: 12)).foregroundStyle(Brand.orange).lineLimit(2).multilineTextAlignment(.leading)
                            }
                        }
                    }
                    .fixedSize(horizontal: false, vertical: true)
                }
                Text("共 \(a.items.count) 处 · " + FeedFormat.relative(r.latest)).font(.caption).foregroundStyle(.tertiary)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.leading, book == nil ? 10 : 24).padding(.trailing, 10).padding(.vertical, 8)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .contextMenu {
            Button("复制为 Markdown") {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(store.markdown(key: r.key), forType: .string)
                AppModel.current?.showNotice("已复制这篇的划线和批注")
            }
            Button("存成便签") { StickyController.shared.create(text: store.markdown(key: r.key)) }
            if let u = URL(string: a.link), !u.isFileURL { Button("在浏览器中打开") { NSWorkspace.shared.open(u) } }
        }
    }
}
