import AppKit
import PDFKit
import SwiftUI
import UniformTypeIdentifiers

/// 添加书籍：选文件 / 拖进来
enum BookDrop {
    @MainActor static func pick(_ store: BookStore) {
        let p = NSOpenPanel()
        p.allowsMultipleSelection = true
        p.canChooseDirectories = false
        p.allowedContentTypes = [UTType(filenameExtension: "epub"), UTType(filenameExtension: "mobi"), UTType(filenameExtension: "azw3"), UTType(filenameExtension: "azw"), UTType(filenameExtension: "prc"), .pdf, .plainText].compactMap { $0 }
        guard p.runModal() == .OK else { return }
        let urls = p.urls
        Task { await store.importFiles(urls) }
    }

    @MainActor static func drop(_ providers: [NSItemProvider], _ store: BookStore) -> Bool {
        let fileProviders = providers.filter { $0.hasItemConformingToTypeIdentifier(UTType.fileURL.identifier) }
        guard !fileProviders.isEmpty else { return false }
        var urls: [URL] = []
        let group = DispatchGroup()
        for p in fileProviders {
            group.enter()
            _ = p.loadObject(ofClass: URL.self) { u, _ in
                DispatchQueue.main.async {
                    if let u { urls.append(u) }
                    group.leave()
                }
            }
        }
        group.notify(queue: .main) {
            let list = urls
            Task { @MainActor in await store.importFiles(list) }
        }
        return true
    }
}

/// 封面：有封面图用封面图，没有就用书名第一个字做一块纯色
struct BookCover: View {
    @ObservedObject var store: BookStore
    let book: BookItem
    var width: CGFloat = 40
    var height: CGFloat = 54

    var body: some View {
        Group {
            if let img = store.cover(book) {
                Image(nsImage: img).resizable().scaledToFill()
            } else {
                let hue = Double(book.id.utf8.reduce(0) { ($0 &* 31 &+ Int($1)) % 360 }) / 360
                ZStack {
                    Color(hue: hue, saturation: 0.35, brightness: 0.85)
                    Text(String(book.title.prefix(1)))
                        .font(.system(size: width * 0.5, weight: .bold, design: .serif))
                        .foregroundStyle(.white.opacity(0.9))
                }
            }
        }
        .frame(width: width, height: height)
        .clipShape(RoundedRectangle(cornerRadius: 5, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 5, style: .continuous).strokeBorder(Color.primary.opacity(0.1), lineWidth: 0.5))
    }
}

// MARK: 左：书架 / 目录

struct BooksSidebar: View {
    @ObservedObject var store: BookStore

    var body: some View {
        VStack(spacing: 0) {
            if let b = store.current { BookContents(store: store, book: b) } else { shelf }
        }
        .onDrop(of: [.fileURL], isTargeted: nil) { BookDrop.drop($0, store) }
    }

    private var shelf: some View {
        VStack(spacing: 0) {
            HStack(spacing: 8) {
                Text("书架").font(.system(size: 14, weight: .bold))
                Spacer(minLength: 0)
                if store.importing { ProgressView().controlSize(.small) }
                Button { BookDrop.pick(store) } label: { Image(systemName: "plus") }
                    .buttonStyle(.plain).foregroundStyle(.secondary).help("添加书籍（EPUB / MOBI / AZW3 / PDF / TXT，也可以直接拖进来）")
            }
            .padding(.horizontal, 14).padding(.top, 14).padding(.bottom, 10)
            if store.books.isEmpty {
                VStack(spacing: 10) {
                    Image(systemName: "books.vertical").font(.system(size: 30)).foregroundStyle(.tertiary)
                    Button("添加书籍…") { BookDrop.pick(store) }.buttonStyle(.bordered).controlSize(.small)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 0) {
                        ForEach(store.shelf) { b in row(b) }
                    }
                    .padding(.horizontal, 4).padding(.bottom, 12)
                }
            }
        }
    }

    private func row(_ b: BookItem) -> some View {
        let p = store.progress(b)
        let line = [b.author, p > 0.005 ? "\(Int((p * 100).rounded()))%" : ""].filter { !$0.isEmpty }.joined(separator: " · ")
        return Button { store.open(b.id) } label: {
            HStack(spacing: 10) {
                BookCover(store: store, book: b)
                VStack(alignment: .leading, spacing: 3) {
                    Text(b.title).font(.system(size: 13.5, weight: .medium)).lineLimit(2)
                    if !line.isEmpty { Text(line).font(.caption).foregroundStyle(.secondary).lineLimit(1) }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .padding(.horizontal, 10).padding(.vertical, 7)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .contextMenu {
            Button("打开") { store.open(b.id) }
            if b.format == "pdf" {
                Button("在 Finder 中显示") { NSWorkspace.shared.activateFileViewerSelecting([store.pdfURL(b)]) }
            }
            Divider()
            Button("从书架移除", role: .destructive) { store.remove(b.id) }
        }
    }
}

/// 打开一本书之后，左边换成它的目录
private struct BookContents: View {
    @ObservedObject var store: BookStore
    let book: BookItem

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 10) {
                BookCover(store: store, book: book, width: 42, height: 56)
                VStack(alignment: .leading, spacing: 3) {
                    Text(book.title).font(.system(size: 14, weight: .bold)).lineLimit(2)
                    if !book.author.isEmpty { Text(book.author).font(.caption).foregroundStyle(.secondary).lineLimit(1) }
                }
                Spacer(minLength: 0)
                Button { store.close() } label: { Image(systemName: "books.vertical") }
                    .buttonStyle(.plain).foregroundStyle(.secondary).help("回到书架")
            }
            .padding(.horizontal, 14).padding(.top, 14).padding(.bottom, 10)
            if book.toc.isEmpty {
                Text("共 \(book.pages) 页").font(.callout).foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                let cur = store.currentTocID(book)
                ScrollViewReader { proxy in
                    ScrollView {
                        LazyVStack(alignment: .leading, spacing: 0) {
                            ForEach(book.toc) { e in row(e, on: e.id == cur).id(e.id) }
                        }
                        .padding(.horizontal, 4).padding(.bottom, 12)
                    }
                    .onAppear { scrollToCurrent(proxy) }
                    .onChange(of: store.index) { _, _ in scrollToCurrent(proxy) }
                }
            }
        }
    }

    private func scrollToCurrent(_ proxy: ScrollViewProxy) {
        guard let id = store.currentTocID(book) else { return }
        DispatchQueue.main.async { proxy.scrollTo(id, anchor: .center) }
    }

    private func row(_ e: BookTocEntry, on: Bool) -> some View {
        Button { store.openTOC(e) } label: {
            HStack(alignment: .top, spacing: 6) {
                Text(e.title).font(.system(size: 13.5, weight: e.level == 0 ? .medium : .regular)).lineLimit(2)
                    .foregroundStyle(on ? Color.primary : (e.level == 0 ? Color.primary : Color.secondary))
                    .padding(.leading, CGFloat(min(e.level, 3)) * 12)
                    .frame(maxWidth: .infinity, alignment: .leading)
                if let s = e.spine, e.frag == nil, let k = store.chapterKey(book, startingAt: s) { ReadRing(key: k).padding(.top, 3) }
                else if let p = e.page { Text("\(p + 1)").font(.caption.monospacedDigit()).foregroundStyle(.tertiary) }
            }
            .padding(.horizontal, 10).padding(.vertical, 6)
            .background(on ? Brand.orange.opacity(0.14) : Color.clear, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }
}

// MARK: 右：没在读 EPUB / TXT 时（PDF 或空书架）

struct BooksDetail: View {
    @ObservedObject var store: BookStore

    var body: some View {
        Group {
            if let b = store.current, b.format == "pdf" {
                BookPDFPane(store: store, book: b).id(b.id)
            } else {
                VStack(spacing: 10) {
                    Image(systemName: "books.vertical").font(.system(size: 38)).foregroundStyle(.tertiary)
                    Text("选一本书开始阅读").font(.callout).foregroundStyle(.secondary)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .onDrop(of: [.fileURL], isTargeted: nil) { BookDrop.drop($0, store) }
    }
}

/// PDF：PDFKit 连续滚动；记住读到第几页，目录（PDF 大纲）点一下跳过去
struct BookPDFPane: NSViewRepresentable {
    @ObservedObject var store: BookStore
    let book: BookItem

    final class Coordinator {
        var restoring = true
        var jump = 0
        var observer: NSObjectProtocol?
    }

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeNSView(context: Context) -> PDFView {
        let v = PDFView()
        v.autoScales = true
        v.displayMode = .singlePageContinuous
        v.displaysPageBreaks = true
        v.backgroundColor = .clear
        let c = context.coordinator
        c.jump = store.pdfJump
        let store = self.store
        c.observer = NotificationCenter.default.addObserver(forName: .PDFViewPageChanged, object: v, queue: .main) { [weak v, weak c] _ in
            guard let v, let c, !c.restoring, let pg = v.currentPage, let doc = v.document else { return }
            let i = doc.index(for: pg)
            MainActor.assumeIsolated { store.pageChanged(i) }
        }
        let url = store.pdfURL(book)
        let start = store.index
        DispatchQueue.global(qos: .userInitiated).async {
            let d = PDFDocument(url: url)
            DispatchQueue.main.async {
                v.document = d
                if let d, let pg = d.page(at: min(max(start, 0), max(d.pageCount - 1, 0))) { v.go(to: pg) }
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { c.restoring = false }
            }
        }
        return v
    }

    func updateNSView(_ v: PDFView, context: Context) {
        let c = context.coordinator
        guard c.jump != store.pdfJump else { return }
        c.jump = store.pdfJump
        if let pg = v.document?.page(at: store.pdfJumpPage) { v.go(to: pg) }
    }

    static func dismantleNSView(_ v: PDFView, coordinator: Coordinator) {
        if let o = coordinator.observer { NotificationCenter.default.removeObserver(o) }
    }
}
