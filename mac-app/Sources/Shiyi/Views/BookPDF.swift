import AppKit
import PDFKit
import SwiftUI

/// PDFView：点一处划线时通知外面（弹批注卡片）；拖选文字的点击不触发
final class ShiyiPDFView: PDFView {
    var onHighlightClick: ((String, CGRect) -> Void)?

    override func mouseDown(with event: NSEvent) {
        var hit: (id: String, rect: CGRect)?
        let p = convert(event.locationInWindow, from: nil)
        if event.clickCount == 1, let page = page(for: p, nearest: false) {
            let pp = convert(p, to: page)
            for a in page.annotations where a.type == PDFAnnotationSubtype.highlight.rawValue || a.type == "Highlight" {
                if let id = a.userName, !id.isEmpty, a.bounds.insetBy(dx: -1, dy: -1).contains(pp) {
                    hit = (id, convert(a.bounds, from: page))
                    break
                }
            }
        }
        super.mouseDown(with: event)
        if let hit, (currentSelection?.string ?? "").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            onHighlightClick?(hit.id, hit.rect)
        }
    }
}

/// 一本 PDF 的阅读状态：划线、批注、选区浮条、扫描版的文字识别
@MainActor
final class PDFReaderModel: ObservableObject {
    struct SelRect { var first: CGRect; var last: CGRect }
    struct Edit: Equatable { var id: String; var rect: CGRect }
    enum OCRState: Equatable {
        case none
        case offer(done: Int)
        case running(Int, Int)
        case failed(String)
    }

    let store: BookStore
    let book: BookItem
    /// 划线的键：原始 PDF 的地址（识别文字之后也不变）
    let key: String
    let view = ShiyiPDFView()
    @Published var selText = ""
    @Published var selRect: SelRect?
    @Published var edit: Edit?
    @Published var ocr: OCRState = .none

    var restoring = true
    var jump = 0
    private var annos: [String: [(page: PDFPage, anno: PDFAnnotation)]] = [:]
    private var observers: [NSObjectProtocol] = []
    private var scrollHooked = false
    private var selWork: DispatchWorkItem?
    private var ocrTask: Task<Void, Never>?

    init(store: BookStore, book: BookItem) {
        self.store = store
        self.book = book
        key = store.pdfOriginalURL(book).absoluteString
        view.autoScales = true
        view.displayMode = .singlePageContinuous
        view.displaysPageBreaks = true
        view.backgroundColor = .clear
        jump = store.pdfJump
        view.onHighlightClick = { [weak self] id, r in
            guard let self else { return }
            self.edit = Edit(id: id, rect: self.top(r))
        }
        let nc = NotificationCenter.default
        observers.append(nc.addObserver(forName: .PDFViewPageChanged, object: view, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, !self.restoring, let pg = self.view.currentPage, let doc = self.view.document else { return }
                self.store.pageChanged(doc.index(for: pg))
            }
        })
        observers.append(nc.addObserver(forName: .PDFViewSelectionChanged, object: view, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.scheduleSelection() }
        })
        observers.append(nc.addObserver(forName: .PDFViewScaleChanged, object: view, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.refreshRects() }
        })
        load(start: store.index)
        checkOCR()
    }

    func teardown() {
        for o in observers { NotificationCenter.default.removeObserver(o) }
        observers = []
        selWork?.cancel()
    }

    // MARK: 载入

    func load(start: Int) {
        let url = store.pdfURL(book)
        annos = [:]
        restoring = true
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let d = PDFDocument(url: url)
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    guard let self else { return }
                    self.view.document = d
                    if let d, let pg = d.page(at: min(max(start, 0), max(d.pageCount - 1, 0))) { self.view.go(to: pg) }
                    self.applyAll()
                    self.hookScroll()
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { self.restoring = false }
                }
            }
        }
    }

    /// 识别完文字换成新文件：回到原来读到的那一页
    private func reload() {
        var cur = store.index
        if let pg = view.currentPage, let d = view.document { cur = d.index(for: pg) }
        load(start: cur)
    }

    func jumpToPage(_ p: Int) {
        if let pg = view.document?.page(at: p) { view.go(to: pg) }
    }

    // MARK: 坐标

    /// PDFView 里的矩形 → 左上角为原点（SwiftUI 的坐标）
    func top(_ r: CGRect) -> CGRect {
        view.isFlipped ? r : CGRect(x: r.minX, y: view.bounds.height - r.maxY, width: r.width, height: r.height)
    }

    private func hookScroll() {
        guard !scrollHooked else { return }
        func find(_ v: NSView) -> NSScrollView? {
            if let s = v as? NSScrollView { return s }
            for c in v.subviews { if let s = find(c) { return s } }
            return nil
        }
        guard let sv = find(view) else { return }
        scrollHooked = true
        sv.contentView.postsBoundsChangedNotifications = true
        observers.append(NotificationCenter.default.addObserver(forName: NSView.boundsDidChangeNotification, object: sv.contentView, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.refreshRects() }
        })
    }

    // MARK: 选区

    private func scheduleSelection() {
        selWork?.cancel()
        let w = DispatchWorkItem { [weak self] in
            MainActor.assumeIsolated {
                guard let self else { return }
                // 鼠标还按着（正在拖选）就先不弹浮条
                if NSEvent.pressedMouseButtons & 1 != 0 { self.scheduleSelection(); return }
                self.refreshSelection()
            }
        }
        selWork = w
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.25, execute: w)
    }

    private func refreshSelection() {
        guard let sel = view.currentSelection, let text = sel.string?.trimmingCharacters(in: .whitespacesAndNewlines), !text.isEmpty else {
            selText = ""
            selRect = nil
            return
        }
        selText = String(text.prefix(6000))
        if edit != nil { edit = nil }
        computeSelRect(sel)
    }

    private func computeSelRect(_ sel: PDFSelection) {
        let lines = sel.selectionsByLine()
        func r(_ l: PDFSelection?) -> CGRect? {
            guard let l, let pg = l.pages.first else { return nil }
            return top(view.convert(l.bounds(for: pg), from: pg))
        }
        guard let f = r(lines.first), let l = r(lines.last) else { selRect = nil; return }
        selRect = SelRect(first: f, last: l)
    }

    /// 滚动 / 缩放之后：浮条和批注卡片跟着走
    private func refreshRects() {
        if selRect != nil, let sel = view.currentSelection { computeSelRect(sel) }
        if let e = edit, let (pg, a) = annos[e.id]?.last { edit = Edit(id: e.id, rect: top(view.convert(a.bounds, from: pg))) }
    }

    func copySelection() {
        guard !selText.isEmpty else { return }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(selText, forType: .string)
        view.clearSelection()
        selText = ""
        selRect = nil
        AppModel.current?.showNotice("已复制")
    }

    // MARK: 划线

    func addHighlight(thenNote: Bool) {
        guard let sel = view.currentSelection, let doc = view.document else { return }
        let text = (sel.string ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return }
        var rects: [[Double]] = []
        var lastRect: CGRect?
        for line in sel.selectionsByLine() {
            for pg in line.pages {
                let b = line.bounds(for: pg)
                guard b.width > 1, b.height > 1 else { continue }
                rects.append([Double(doc.index(for: pg)), b.minX, b.minY, b.width, b.height])
                lastRect = top(view.convert(b, from: pg))
            }
        }
        guard !rects.isEmpty else { return }
        let h = Highlight(id: UUID().uuidString, text: String(text.prefix(6000)), prefix: "", suffix: "", created: Date(), page: Int(rects[0][0]), rects: rects)
        HighlightStore.shared.add(key: key, title: "\(book.title) · 全文", link: key, h)
        apply(h)
        view.clearSelection()
        selText = ""
        selRect = nil
        if thenNote, let r = lastRect { edit = Edit(id: h.id, rect: r) }
    }

    private func apply(_ h: Highlight) {
        guard let doc = view.document, let rs = h.rects else { return }
        removeAnnotations(h.id)
        for r in rs where r.count == 5 {
            guard let page = doc.page(at: Int(r[0])) else { continue }
            let b = CGRect(x: r[1], y: r[2], width: r[3], height: r[4])
            let a = PDFAnnotation(bounds: b, forType: .highlight, withProperties: nil)
            a.color = NSColor.systemYellow.withAlphaComponent(0.45)
            a.quadrilateralPoints = [NSValue(point: CGPoint(x: 0, y: b.height)), NSValue(point: CGPoint(x: b.width, y: b.height)),
                                     NSValue(point: .zero), NSValue(point: CGPoint(x: b.width, y: 0))]
            a.userName = h.id
            page.addAnnotation(a)
            annos[h.id, default: []].append((page, a))
        }
    }

    private func applyAll() {
        for h in HighlightStore.shared.items(key) { apply(h) }
    }

    private func removeAnnotations(_ id: String) {
        for (pg, a) in annos[id] ?? [] {
            pg.removeAnnotation(a)
            view.annotationsChanged(on: pg)
        }
        annos[id] = nil
    }

    func removeHighlight(_ id: String) {
        removeAnnotations(id)
        HighlightStore.shared.remove(key: key, id: id)
        if edit?.id == id { edit = nil }
    }

    func setNote(_ id: String, _ note: String) {
        HighlightStore.shared.setNote(key: key, id: id, note: note)
    }

    func locate(_ h: Highlight) {
        guard let doc = view.document, let r = h.rects?.first, r.count == 5, let pg = doc.page(at: Int(r[0])) else {
            if let p = h.page { jumpToPage(p) }
            return
        }
        view.go(to: CGRect(x: r[1], y: r[2], width: r[3], height: r[4]), on: pg)
    }

    // MARK: 文字识别（扫描版 PDF）

    private func checkOCR() {
        if store.books.first(where: { $0.id == book.id })?.ocrDone == true { return }
        if UserDefaults.standard.bool(forKey: "pdfOCRSkip." + book.id) { return }
        let url = store.pdfOriginalURL(book), cache = store.pdfOCRCacheURL(book)
        Task { [weak self] in
            let (need, done) = await Task.detached(priority: .utility) { (PDFOCR.needsOCR(url), PDFOCR.doneCount(cache)) }.value
            guard let self, need else { return }
            self.ocr = .offer(done: done)
        }
    }

    func startOCR() {
        switch ocr {
        case .offer, .failed: break
        default: return
        }
        let src = store.pdfOriginalURL(book), cache = store.pdfOCRCacheURL(book), dst = store.pdfOCRURL(book), id = book.id
        ocr = .running(PDFOCR.doneCount(cache), view.document?.pageCount ?? 0)
        ocrTask = Task.detached(priority: .utility) { [weak self] in
            do {
                let finished = try PDFOCR.recognize(src, cacheURL: cache) { d, n in
                    Task { @MainActor in
                        guard let self, case .running = self.ocr else { return }
                        self.ocr = .running(d, n)
                    }
                }
                if finished {
                    try PDFOCR.buildSearchable(src: src, cacheURL: cache, dst: dst)
                    await MainActor.run { BookStore.shared.markOCRDone(id) }
                }
                await self?.ocrFinished(finished)
            } catch {
                await self?.ocrFailed(error.localizedDescription)
            }
        }
    }

    func cancelOCR() { ocrTask?.cancel() }

    func skipOCR() {
        UserDefaults.standard.set(true, forKey: "pdfOCRSkip." + book.id)
        ocr = .none
    }

    private func ocrFinished(_ done: Bool) {
        if done {
            ocr = .none
            reload()
            AppModel.current?.showNotice("文字识别完成，现在可以选字、划线、搜索了")
        } else {
            ocr = .offer(done: PDFOCR.doneCount(store.pdfOCRCacheURL(book)))
        }
    }

    private func ocrFailed(_ msg: String) { ocr = .failed(msg) }
}

/// 把 PDFView 放进 SwiftUI；目录点一下跳页
struct PDFViewHost: NSViewRepresentable {
    @ObservedObject var store: BookStore
    let model: PDFReaderModel

    func makeNSView(context: Context) -> PDFView { model.view }

    func updateNSView(_ v: PDFView, context: Context) {
        guard model.jump != store.pdfJump else { return }
        model.jump = store.pdfJump
        model.jumpToPage(store.pdfJumpPage)
    }
}

/// PDF：PDFKit 连续滚动；记住读到第几页，目录（PDF 大纲）点一下跳过去；选中文字可划线、批注；扫描版可识别文字
struct BookPDFPane: View {
    @ObservedObject var store: BookStore
    let book: BookItem
    @StateObject private var model: PDFReaderModel

    init(store: BookStore, book: BookItem) {
        self.store = store
        self.book = book
        _model = StateObject(wrappedValue: PDFReaderModel(store: store, book: book))
    }

    var body: some View {
        GeometryReader { geo in
            ZStack(alignment: .topLeading) {
                PDFViewHost(store: store, model: model)
                if let r = model.selRect { PDFSelectionBar(model: model, rect: r, size: geo.size) }
                if let e = model.edit { PDFNoteCard(model: model, edit: e, size: geo.size).id(e.id) }
            }
        }
        .overlay(alignment: .top) { PDFOCRBanner(model: model).padding(.top, 10).padding(.horizontal, 60) }
        .overlay(alignment: .topTrailing) { PDFHighlightsButton(model: model).padding(10) }
        .animation(.smooth(duration: 0.18), value: model.selRect != nil)
        .onDisappear { model.teardown() }
    }
}

// MARK: 选区浮条

private struct PDFSelectionBar: View {
    @ObservedObject var model: PDFReaderModel
    let rect: PDFReaderModel.SelRect
    let size: CGSize

    var body: some View {
        let w: CGFloat = 214, h: CGFloat = 34
        let above = rect.first.minY - h - 8 >= 6
        let cx = above ? rect.first.midX : rect.last.midX
        let x = min(max(cx - w / 2, 10), max(10, size.width - w - 10))
        let y = above ? rect.first.minY - h - 8 : rect.last.maxY + 8
        let visible = rect.last.maxY > 0 && rect.first.minY < size.height - 20
        HStack(spacing: 0) {
            item("highlighter", "划线", .yellow) { model.addHighlight(thenNote: false) }
            item("square.and.pencil", "批注", .yellow) { model.addHighlight(thenNote: true) }
            item("doc.on.doc", "复制", Brand.orange) { model.copySelection() }
        }
        .padding(.horizontal, 5)
        .frame(width: w, height: h)
        .background(.regularMaterial, in: Capsule())
        .overlay(Capsule().strokeBorder(Color.primary.opacity(0.1), lineWidth: 0.5))
        .shadow(color: .black.opacity(0.16), radius: 10, y: 3)
        .offset(x: x, y: y)
        .opacity(visible ? 1 : 0)
        .allowsHitTesting(visible)
        .transition(.scale(scale: 0.9, anchor: .bottom).combined(with: .opacity))
    }

    private func item(_ icon: String, _ text: String, _ tint: Color, _ action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 4) {
                Image(systemName: icon).font(.system(size: 11.5, weight: .semibold)).foregroundStyle(tint)
                Text(text).font(.system(size: 12.5, weight: .medium))
            }
            .frame(maxWidth: .infinity, minHeight: 28)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }
}

// MARK: 批注卡片

private struct PDFNoteCard: View {
    @ObservedObject var model: PDFReaderModel
    @ObservedObject private var store = HighlightStore.shared
    let edit: PDFReaderModel.Edit
    let size: CGSize
    @State private var note = ""
    @FocusState private var focused: Bool

    private static let width: CGFloat = 300

    var body: some View {
        let quote = store.items(model.key).first { $0.id == edit.id }?.text ?? ""
        let x = min(max(edit.rect.minX, 10), max(10, size.width - Self.width - 10))
        let below = edit.rect.maxY + 8 + 160 < size.height
        let y = below ? edit.rect.maxY + 8 : max(8, edit.rect.minY - 168)
        VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .top, spacing: 8) {
                RoundedRectangle(cornerRadius: 1.5, style: .continuous).fill(Color.yellow).frame(width: 3)
                Text(quote).font(.system(size: 12)).foregroundStyle(.secondary).lineLimit(2).multilineTextAlignment(.leading)
            }
            .fixedSize(horizontal: false, vertical: true)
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
                Button { model.removeHighlight(edit.id) } label: {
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
            note = store.items(model.key).first { $0.id == edit.id }?.note ?? ""
            focused = true
        }
        .onDisappear { model.setNote(edit.id, note) }
        .onExitCommand { done() }
    }

    private func done() {
        model.setNote(edit.id, note)
        model.edit = nil
    }
}

// MARK: 划线列表

private struct PDFHighlightsButton: View {
    @ObservedObject var model: PDFReaderModel
    @ObservedObject private var store = HighlightStore.shared
    @State private var show = false

    var body: some View {
        let list = store.items(model.key)
        Button { show.toggle() } label: {
            Image(systemName: "highlighter").font(.system(size: 13, weight: .medium))
                .foregroundStyle(list.isEmpty ? Color.secondary : Brand.orange)
                .frame(width: 30, height: 30)
                .background(.regularMaterial, in: Circle())
                .overlay(Circle().strokeBorder(Color.primary.opacity(0.1), lineWidth: 0.5))
        }
        .buttonStyle(.plain)
        .help(list.isEmpty ? "划线与批注：在书里选中文字，点「划线」或「批注」" : "这本有 \(list.count) 处划线")
        .popover(isPresented: $show, arrowEdge: .bottom) { panel(list) }
    }

    private func panel(_ list: [Highlight]) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text("划线与批注").font(.headline)
                Spacer()
                Text("\(list.count) 处").font(.caption).foregroundStyle(.secondary)
            }
            if list.isEmpty {
                Text("在书里选中文字，点浮条上的「划线」或「批注」。划过的句子下次打开会自动标出来。")
                    .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            } else {
                ScrollView {
                    VStack(alignment: .leading, spacing: 4) {
                        ForEach(list) { h in
                            Button { model.locate(h); show = false } label: {
                                VStack(alignment: .leading, spacing: 3) {
                                    HStack(alignment: .top, spacing: 6) {
                                        Rectangle().fill(Color.yellow.opacity(0.8)).frame(width: 3)
                                        Text(h.text).font(.callout).lineLimit(3).multilineTextAlignment(.leading)
                                    }
                                    HStack(spacing: 6) {
                                        if let p = h.page { Text("第 \(p + 1) 页").font(.caption).foregroundStyle(.tertiary) }
                                        if !h.note.isEmpty {
                                            Label(h.note, systemImage: "square.and.pencil").font(.caption).foregroundStyle(Brand.orange).lineLimit(3)
                                        }
                                    }
                                }
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .padding(.vertical, 5).padding(.horizontal, 6)
                                .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                            .contextMenu { Button("删除划线", role: .destructive) { model.removeHighlight(h.id) } }
                        }
                    }
                }
                .frame(maxHeight: 320)
                HStack {
                    Button("复制为 Markdown") {
                        NSPasteboard.general.clearContents()
                        NSPasteboard.general.setString(store.markdown(key: model.key), forType: .string)
                        AppModel.current?.showNotice("已复制这本书的划线和批注")
                    }
                    Button("存成便签") { StickyController.shared.create(text: store.markdown(key: model.key)) }
                }
                .controlSize(.small)
            }
        }
        .padding(14)
        .frame(width: 340)
    }
}

// MARK: 文字识别提示

private struct PDFOCRBanner: View {
    @ObservedObject var model: PDFReaderModel

    var body: some View {
        Group {
            switch model.ocr {
            case .none:
                EmptyView()
            case let .offer(done):
                card {
                    Image(systemName: "text.viewfinder").font(.system(size: 18)).foregroundStyle(Brand.orange)
                    VStack(alignment: .leading, spacing: 2) {
                        Text("这本 PDF 是扫描版，没有文字层").font(.system(size: 13, weight: .semibold))
                        Text(done > 0 ? "已经识别了 \(done) 页，可以接着识别。识别后才能选字、划线和搜索。" : "识别文字后才能选字、划线和搜索。在本机完成，大约 1～3 秒一页。")
                            .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                    }
                    Spacer(minLength: 8)
                    Button("不再提示") { model.skipOCR() }.buttonStyle(.plain).font(.caption).foregroundStyle(.secondary)
                    Button { model.startOCR() } label: {
                        Text(done > 0 ? "继续识别" : "识别文字").font(.system(size: 12, weight: .semibold)).foregroundStyle(.white)
                            .padding(.horizontal, 12).padding(.vertical, 5).background(Brand.orange, in: Capsule())
                    }
                    .buttonStyle(.plain)
                }
            case let .running(d, n):
                card {
                    ProgressView().controlSize(.small)
                    VStack(alignment: .leading, spacing: 4) {
                        Text("正在识别文字  \(d) / \(n) 页").font(.system(size: 13, weight: .semibold))
                        ProgressView(value: Double(d), total: Double(max(n, 1)))
                        Text("可以继续看书；识别完会自动换成可选字的版本。").font(.caption).foregroundStyle(.secondary)
                    }
                    Button("取消") { model.cancelOCR() }.buttonStyle(.plain).font(.caption).foregroundStyle(.secondary)
                }
            case let .failed(msg):
                card {
                    Image(systemName: "exclamationmark.triangle").foregroundStyle(.orange)
                    Text("识别失败：\(msg)").font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                    Spacer(minLength: 8)
                    Button("重试") { model.startOCR() }.buttonStyle(.bordered).controlSize(.small)
                }
            }
        }
        .frame(maxWidth: 560)
        .animation(.smooth(duration: 0.2), value: model.ocr)
    }

    private func card<C: View>(@ViewBuilder _ content: () -> C) -> some View {
        HStack(spacing: 10) { content() }
            .padding(.horizontal, 14).padding(.vertical, 10)
            .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: 14, style: .continuous).strokeBorder(Color.primary.opacity(0.1), lineWidth: 0.5))
            .shadow(color: .black.opacity(0.12), radius: 10, y: 3)
    }
}
