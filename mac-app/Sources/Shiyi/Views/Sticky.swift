import AppKit
import SwiftUI

/*
 * 便签：万能输入的「贴在桌面上」版本。
 * - 一张张小窗，写了自动存在本机（stickies.json），退出再打开还在原来的位置
 * - 图钉：钉住的便签浮在所有窗口上面（所有桌面可见）；不钉就是普通窗口层级
 * - 八种纸色，点标题行的圆点随时换；拖顶部移动，拖边缘改大小
 * - 内容就是一个完整的万能输入（QuickAddView 的便签形态）：自动识别 待办 / Daily Note / 笔记 / 结审，Tab 切类型，
 *   带优先级、听写、图片，⌘↩ 保存；保存后默认删掉便签
 * - Markdown 边写边预览：标题 / 粗体 / 列表 / 引用 / 代码当场上样式，点 [ ] 方框勾选，列表末尾回车自动续项
 * - 关闭 = 关闭：新建的便签有内容时先问是否保存；关掉的便签收在「已关闭的便签」里，随时能再打开。删除放在「…」里
 * - 从笔记 / 结审记录「使用便签打开」的便签带着来源：底部显示来源，能写回的（笔记、想法、线索、证据、法规）有「写回」按钮
 * 窗口都是「不激活应用」的面板：点便签不会把主窗口带到前面。
 */

// MARK: - 数据

struct StickyNote: Codable, Identifiable {
    var id = UUID()
    var text = ""
    var color = 0
    var pinned = true
    var x: Double = 0
    var y: Double = 0
    var w: Double = 300
    var h: Double = 290
    var createdAt = Date()
    /// 从哪条笔记 / 结审记录打开的（没有就是新建的便签）
    var source: StickySource?
    /// 打开时的原文：和现在的内容比，就知道有没有改过
    var original: String?
    /// 已关闭（不在桌面上，收在「已关闭的便签」里）
    var closed: Bool?
    /// 已折叠：只显示标题行和第一行文字（h 记的是展开时的高度）
    var collapsed: Bool?
    /// 这张便签（结审类）累计在前台的秒数
    var workSecs: Int?

    var rect: NSRect { NSRect(x: x, y: y, width: w, height: h) }
}

/// 便签的来源：一条笔记，或一条结审记录
struct StickySource: Codable, Equatable {
    var kind: String            // "note" | "sjz"
    var id: String
    var project = ""
    var captureKind = ""        // 结审：idea / clue / evidence / regulation
    var title = ""
    /// 能写回原处：笔记整篇、结审的想法 / 线索 / 证据 / 法规（证据 / 法规的摘录标记行和图片引用行原样留在正文里，写回不丢结构）
    var writable = false
    /// 在结审里打开的路径
    var openTo = ""

    var icon: String {
        kind == "note" ? "doc.text" : (["evidence": "doc.text.image", "regulation": "book.closed", "clue": "lightbulb", "idea": "text.bubble"][captureKind] ?? "doc")
    }
    var label: String {
        if kind == "note" { return "笔记 · " + (title.isEmpty ? "未命名" : title) }
        let k = ["evidence": "证据", "regulation": "法规", "clue": "线索", "idea": "想法"][captureKind] ?? "记录"
        return "\(k) · \(id)"
    }
}

/// 已关闭的便签：不在桌面上，但还在，菜单里可以重新打开
@MainActor
final class StickyShelf: ObservableObject {
    static let shared = StickyShelf()
    @Published var closed: [StickyNote] = []

    /// 结审证据 / 法规正文里的结构行：摘录标记 `<!-- excerpt:ID -->` 和图片引用 `![说明][img1]`
    nonisolated static func isStructureLine(_ line: String) -> Bool {
        let t = line.trimmingCharacters(in: .whitespaces)
        if t.hasPrefix("<!--"), t.hasSuffix("-->") { return true }
        return t.range(of: "^!\\[[^\\]]*\\]\\[img\\d+\\]$", options: .regularExpression) != nil
    }

    /// 第一行有内容的文字（跳过空行和结构行），去掉 Markdown 符号
    static func firstLine(_ text: String) -> String {
        let plain = ComposerImage.stripMarker(text)
        return plain.components(separatedBy: "\n").first { !$0.trimmed.isEmpty && !isStructureLine($0) }?.mdPlain ?? ""
    }

    /// 菜单里的一行：来源标签或首行文字
    static func preview(_ n: StickyNote) -> String {
        let first = firstLine(n.text).nonEmpty ?? "空白便签"
        let head = first.count > 22 ? String(first.prefix(22)) + "…" : first
        return n.source.map { "\($0.label)　\(head)" } ?? head
    }
}

enum StickyPalette {
    /// 纸色
    static let papers: [Color] = [
        Color(hex: 0xFFF1A8), Color(hex: 0xD5F2C2), Color(hex: 0xCDE6FF), Color(hex: 0xFFD4DE), Color(hex: 0xE3D8FF),
        Color(hex: 0xFFDDB3), Color(hex: 0xC4EEE6), Color(hex: 0xEDEBE4),
    ]
    static let names = ["黄", "绿", "蓝", "粉", "紫", "橙", "青", "灰"]
    static let ink = Color(hex: 0x3B3524)
    static let keepKey = "sticky.deleteAfterConvert"
}

/// 结审便签的前台计时状态。单独一个对象：每秒变一次，只有标题栏那一小块订阅它，整张便签（含输入框）不会跟着重画
@MainActor
final class StickyTimer: ObservableObject {
    /// 累计在前台的秒数
    @Published var secs: Int
    /// 此刻是不是在计时
    @Published var counting = false
    /// 是不是结审类（只有结审类才计时）
    @Published var isSjz = false
    /// 手动暂停（点标题栏的计时）
    @Published var paused = false
    /// 不满 1 秒的零头
    var carry = 0.0

    init(secs: Int) { self.secs = secs }

    static func format(_ s: Int) -> String {
        let h = s / 3600, m = s % 3600 / 60, sec = s % 60
        return h > 0 ? String(format: "%d:%02d:%02d", h, m, sec) : String(format: "%d:%02d", m, sec)
    }
}

@MainActor
final class StickyModel: ObservableObject, Identifiable {
    let id: UUID
    let createdAt: Date
    let timer: StickyTimer
    /// 正文里图片引用行（`![说明][img1]`）对应的图片：从结审记录打开的便签，打开后到结审里取
    @Published var images: [String: NSImage] = [:]
    /// 最近一次和这张便签有互动（拿到焦点 / 输入 / 鼠标放在上面）的时间
    var lastTouch = Date()
    @Published var text: String { didSet { if oldValue != text { lastTouch = Date(); onEdit?() } } }
    @Published var color: Int { didSet { onEdit?() } }
    @Published var pinned: Bool { didSet { onEdit?(); onPinChanged?() } }
    /// 折叠：窗口缩成一条，只留第一行
    @Published var collapsed: Bool { didSet { if oldValue != collapsed { onEdit?(); onCollapseChanged?() } } }
    /// 展开时的窗口高度（折叠期间记着，展开时还原）
    var expandedH: Double
    var onEdit: (() -> Void)?
    var onPinChanged: (() -> Void)?
    var onCollapseChanged: (() -> Void)?
    let source: StickySource?
    /// 打开时的原文（带来源的便签用来判断有没有改过）
    @Published var original: String
    /// 关闭 / 删除前的确认条
    enum Confirm { case close, delete }
    @Published var confirm: Confirm?
    /// 外面（确认条）要求保存：+1 就让万能输入保存一次
    @Published var submitTick = 0

    var dirty: Bool { text != original }

    init(_ n: StickyNote) {
        source = n.source
        original = n.original ?? n.text
        id = n.id
        createdAt = n.createdAt
        text = n.text
        color = n.color
        pinned = n.pinned
        collapsed = n.collapsed ?? false
        expandedH = n.h
        timer = StickyTimer(secs: n.workSecs ?? 0)
        timer.isSjz = n.source?.kind == "sjz"
    }

    /// 万能输入识别 / 选中的类型变了：结审类才计时。从笔记打开的便签不算，从结审记录打开的一定算
    func setKind(_ k: CaptureKind) {
        let v = source.map { $0.kind == "sjz" } ?? k.isSjz
        if timer.isSjz != v { timer.isSjz = v }
    }
}

// MARK: - 窗口

private final class StickyPanel: NSPanel {
    var onKey: (() -> Void)?
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }
    override func becomeKey() {
        super.becomeKey()
        onKey?()
    }
}

/// 无边框窗口拖边缘缩放时，系统不会照 minSize 限制（实测能拖到比最窄宽度还窄），这里自己夹住：
/// 宽度不小于 minSize，高度夹在 minSize / maxSize 之间（折叠时高度固定）
extension StickyPanel: NSWindowDelegate {
    func windowWillResize(_ sender: NSWindow, to frameSize: NSSize) -> NSSize {
        NSSize(width: max(frameSize.width, sender.minSize.width),
               height: min(max(frameSize.height, sender.minSize.height), sender.maxSize.height))
    }
}

/// 顶部的拖动区：按住拖动整个窗口（SwiftUI 内容上窗口自带的「拖背景移动」不生效，自己处理）
private struct StickyDragHandle: NSViewRepresentable {
    /// 双击标题行空白处：折叠 / 展开
    var onDoubleClick: () -> Void = {}

    func makeNSView(context: Context) -> NSView {
        let v = DragView()
        v.onDoubleClick = onDoubleClick
        return v
    }
    func updateNSView(_ nsView: NSView, context: Context) { (nsView as? DragView)?.onDoubleClick = onDoubleClick }

    final class DragView: NSView {
        var onDoubleClick: (() -> Void)?
        private var mouseStart = NSPoint.zero
        private var originStart = NSPoint.zero
        override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
        override func mouseDown(with event: NSEvent) {
            if event.clickCount == 2 { onDoubleClick?(); return }
            mouseStart = NSEvent.mouseLocation
            originStart = window?.frame.origin ?? .zero
        }
        override func mouseDragged(with event: NSEvent) {
            guard let w = window else { return }
            let n = NSEvent.mouseLocation
            w.setFrameOrigin(NSPoint(x: originStart.x + n.x - mouseStart.x, y: originStart.y + n.y - mouseStart.y))
        }
    }
}

// MARK: - 控制器

/// 新建便签快捷键的注册结果（设置页显示）
@MainActor
final class StickyHotkeyState: ObservableObject {
    static let shared = StickyHotkeyState()
    @Published var registerError: String?
}

@MainActor
final class StickyController {
    static let shared = StickyController()

    private struct Entry {
        let model: StickyModel
        let panel: StickyPanel
        var tokens: [NSObjectProtocol]
    }

    private weak var model: AppModel?
    private var entries: [UUID: Entry] = [:]
    private var order: [UUID] = []
    private var saveWork: DispatchWorkItem?
    private var started = false
    /// 最后一张拿到键盘的便签：听写 / 麦克风提交只给它
    private var lastKeyID: UUID?
    func isActive(_ id: UUID) -> Bool { lastKeyID == id }

    /// 启动时把上次留下的便签都摆回去
    func start(model: AppModel) {
        guard !started else { return }
        started = true
        self.model = model
        let all = load()
        StickyShelf.shared.closed = all.filter { $0.closed == true }
        for n in all where n.closed != true { open(n) }
        GlobalHotkey.sticky.onPress = { [weak self] in self?.create() }
        hotkeyObserver = NotificationCenter.default.addObserver(forName: UserDefaults.didChangeNotification, object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor in self?.applyHotkey() }
        }
        applyHotkey()
        NotificationCenter.default.addObserver(forName: NSApplication.willTerminateNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.closeSegment()
                self?.saveNow()
            }
        }
        startClock()
    }

    // MARK: 前台计时

    /*
     * 结审便签的前台计时（没特意点「专注」时，也能知道这段时间花在了哪）：
     * 一张便签同时满足下面几条才计时——
     *   · 是结审类（想法 / 证据 / 法规 / 线索，或从结审记录打开的）
     *   · 没折叠、看得见（在当前桌面）
     *   · 最近 5 分钟内跟它有过互动：拿到焦点、输入，或鼠标放在它上面（鼠标下面的窗口就是它）
     *   · 键鼠没空闲超过 2 分钟（睡眠 / 锁屏 / 走开都会停）
     *   · 没有正在进行的专注（专注已经在记，不重复）
     * 同时有好几张满足时，只有最近互动的那张计时。计的时间写进专注账本（来源 = 便签），洞察的有效时薪自动包含它。
     */
    private static let interactSecs = 300.0
    private static let idleLimit = 120.0
    private static let gapMs: Int64 = 120_000

    /// 正在记账的一段：同一张便签，中间停顿不超过 2 分钟就算同一段，账本里是一条
    private struct Segment {
        let id: UUID
        weak var model: StickyModel?
        let startMs: Int64
        var countedMs: Int64
        var lastMs: Int64
    }

    private var clockTimer: Timer?
    private var lastTick = Date()
    private var segment: Segment?
    private var ticksSinceWrite = 0

    private func startClock() {
        clockTimer?.invalidate()
        lastTick = Date()
        let t = Timer(timeInterval: 1, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.tick() }
        }
        t.tolerance = 0.2
        RunLoop.main.add(t, forMode: .common)
        clockTimer = t
    }

    private static func ms(_ d: Date) -> Int64 { Int64(d.timeIntervalSince1970 * 1000) }

    private func tick() {
        let now = Date()
        // 睡眠醒来这一下间隔很大：最多按 2.5 秒算，睡着的时间不计
        let dt = min(now.timeIntervalSince(lastTick), 2.5)
        lastTick = now
        guard let model, !entries.isEmpty else { closeStaleSegment(now); return }

        let focusing = model.focus.run.map { !$0.kind.isBreak && !$0.paused } ?? false
        let idle = SedentaryReminder.idleSeconds()
        let mouse = NSEvent.mouseLocation
        let sjzOK = model.hasSjz

        var best: UUID?
        var bestTouch = Date.distantPast
        for (id, e) in entries {
            let m = e.model, p = e.panel
            let ready = sjzOK && m.timer.isSjz && !m.timer.paused && !m.collapsed && p.isVisible && p.isOnActiveSpace
            guard ready else { setCounting(m, false); continue }
            if p.isKeyWindow || NSWindow.windowNumber(at: mouse, belowWindowWithWindowNumber: 0) == p.windowNumber { m.lastTouch = now }
            if now.timeIntervalSince(m.lastTouch) <= Self.interactSecs, m.lastTouch >= bestTouch { best = id; bestTouch = m.lastTouch }
            else { setCounting(m, false) }
        }

        guard let id = best, let e = entries[id], idle < Self.idleLimit, !focusing else {
            for oe in entries.values { setCounting(oe.model, false) }
            closeStaleSegment(now)
            return
        }
        // 只有最近互动的那张亮；其余满足条件的也熄灭
        for (oid, oe) in entries where oid != id { setCounting(oe.model, false) }
        let m = e.model
        setCounting(m, true)
        m.timer.carry += dt
        let whole = Int(m.timer.carry)
        if whole > 0 { m.timer.carry -= Double(whole); m.timer.secs += whole }

        let nowMs = Self.ms(now), dms = Int64(dt * 1000)
        if var s = segment, s.id == id, nowMs - s.lastMs <= Self.gapMs {
            s.countedMs += dms
            s.lastMs = nowMs
            segment = s
        } else {
            closeSegment()
            segment = Segment(id: id, model: m, startMs: nowMs - dms, countedMs: dms, lastMs: nowMs)
        }
        ticksSinceWrite += 1
        if ticksSinceWrite >= 30 {
            ticksSinceWrite = 0
            writeSegment()
            scheduleSave()
        }
    }

    private func setCounting(_ m: StickyModel, _ on: Bool) {
        if m.timer.counting != on { m.timer.counting = on }
    }

    /// 停顿超过 2 分钟：这一段结束
    private func closeStaleSegment(_ now: Date) {
        if let s = segment, Self.ms(now) - s.lastMs > Self.gapMs { closeSegment() }
    }

    /// 把当前这一段写进专注账本（不结束它）
    private func writeSegment() {
        guard let s = segment, let m = s.model else { return }
        FocusLedger.shared.upsertSticky(startMs: s.startMs, countedMs: s.countedMs, title: ledgerTitle(m), project: ledgerProject(m))
    }

    /// 结束当前这一段并写进账本
    private func closeSegment() {
        writeSegment()
        segment = nil
        ticksSinceWrite = 0
    }

    private func ledgerTitle(_ m: StickyModel) -> String {
        let t = m.source?.title.nonEmpty ?? StickyShelf.firstLine(m.text).nonEmpty ?? m.source?.label ?? "结审便签"
        return t.count > 40 ? String(t.prefix(40)) + "…" : t
    }

    private func ledgerProject(_ m: StickyModel) -> String {
        if let s = m.source, s.kind == "sjz" {
            let t = model?.sjzOverview?.projects.first { $0.name == s.project }?.title ?? s.project
            return t.isEmpty ? "结审" : "结审 · " + t
        }
        let t = model?.sjzTargetTitle ?? ""
        return t.isEmpty ? "结审" : "结审 · " + t
    }

    var count: Int { order.count }

    // MARK: 全局快捷键

    private var hotkeyObserver: NSObjectProtocol?
    private var appliedHotkey: HotkeyCombo?
    private var hotkeySuspended = false

    private func applyHotkey() {
        guard !hotkeySuspended else { return }
        let want = StickyHotkey.current.combo
        if want == appliedHotkey { return }
        appliedHotkey = want
        let state = StickyHotkeyState.shared
        guard let c = want else {
            GlobalHotkey.sticky.unregister()
            if state.registerError != nil { state.registerError = nil }
            return
        }
        if let why = c.problem(for: .sticky) {
            GlobalHotkey.sticky.unregister()
            state.registerError = why
            return
        }
        let ok = GlobalHotkey.sticky.register(keyCode: c.code, modifiers: c.mods)
        state.registerError = ok ? nil : "这个组合已被系统或其他 App 占用，换一个试试"
    }

    /// 设置页录制新组合时先把热键停掉
    func suspendHotkey() {
        hotkeySuspended = true
        appliedHotkey = nil
        GlobalHotkey.sticky.unregister()
    }

    func resumeHotkey() {
        hotkeySuspended = false
        applyHotkey()
    }

    /// 新建一张便签并让光标停在里面
    func create(text: String = "", source: StickySource? = nil) {
        guard model != nil else { return }
        let screen = NSScreen.screens.first { NSMouseInRect(NSEvent.mouseLocation, $0.frame, false) } ?? NSScreen.main ?? NSScreen.screens[0]
        let v = screen.visibleFrame
        var n = StickyNote(text: text, color: order.count % StickyPalette.papers.count)
        n.source = source
        n.original = text
        let step = CGFloat(order.count % 8) * 26
        n.x = Double(v.maxX - CGFloat(n.w) - 28 - step)
        n.y = Double(v.maxY - CGFloat(n.h) - 28 - step)
        open(n)
        scheduleSave()
        lastKeyID = n.id
        if let e = entries[n.id] {
            e.panel.makeKey()
            // 等 SwiftUI 把输入框排出来再抢焦点
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) { [weak self] in self?.focusEditor(e.panel) }
        }
    }

    /// 折叠后的窗口高度：只剩标题行（第一行文字显示在标题行中间）
    private static let collapsedH: CGFloat = 26
    /// 便签最窄宽度：再窄，底栏（类型 / 优先级 / 标签 / 听写 / 提交）就一行放不下了
    private static let minW: CGFloat = 240

    /// 存盘用的快照；折叠时 h 记展开时的高度
    private static func snapshot(_ id: UUID, _ m: StickyModel, _ f: NSRect) -> StickyNote {
        StickyNote(id: id, text: m.text, color: m.color, pinned: m.pinned,
                   x: f.origin.x, y: f.origin.y, w: f.width, h: m.collapsed ? m.expandedH : f.height, createdAt: m.createdAt,
                   source: m.source, original: m.original, closed: nil, collapsed: m.collapsed ? true : nil,
                   workSecs: m.timer.secs > 0 ? m.timer.secs : nil)
    }

    /// 折叠 / 展开：上边缘不动，窗口高度在「一条」和展开时的高度之间切换；折叠时不能再拉高
    private func layoutCollapse(_ p: NSPanel, _ m: StickyModel) {
        var f = p.frame
        let top = f.maxY
        if m.collapsed {
            if f.height > Self.collapsedH + 1 { m.expandedH = f.height }
            p.minSize = NSSize(width: Self.minW, height: Self.collapsedH)
            p.maxSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: Self.collapsedH)
            f.size.height = Self.collapsedH
        } else {
            p.minSize = NSSize(width: Self.minW, height: 190)
            p.maxSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)
            f.size.height = max(CGFloat(m.expandedH), 190)
        }
        f.origin.y = top - f.height
        p.setFrame(f, display: true)
        if !m.collapsed {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) { [weak self, weak p] in
                if let p { self?.focusEditor(p) }
            }
        }
    }

    /// 把窗口拆掉（不动存盘数据）：返回关掉时的内容快照
    @discardableResult
    private func teardown(_ id: UUID) -> StickyNote? {
        guard let e = entries.removeValue(forKey: id) else { return nil }
        if segment?.id == id { closeSegment() }
        let snap = Self.snapshot(id, e.model, e.panel.frame)
        e.tokens.forEach(NotificationCenter.default.removeObserver)
        e.panel.orderOut(nil)
        e.panel.contentView = nil
        order.removeAll { $0 == id }
        return snap
    }

    /// 删除：连数据一起删掉
    func delete(_ id: UUID) {
        teardown(id)
        scheduleSave()
    }

    /// 关闭：窗口收起，便签留在「已关闭的便签」里，随时能重新打开
    func close(_ id: UUID) {
        guard var snap = teardown(id) else { return }
        // 空的新便签没有留着的意义；带来源的即使没改也不留（随时可以再从原处打开）
        if snap.text.trimmed.isEmpty || (snap.source != nil && snap.text == (snap.original ?? "")) {
            scheduleSave()
            return
        }
        snap.closed = true
        let shelf = StickyShelf.shared
        shelf.closed.removeAll { $0.id == id }
        shelf.closed.insert(snap, at: 0)
        if shelf.closed.count > 30 { shelf.closed.removeLast(shelf.closed.count - 30) }
        scheduleSave()
    }

    func reopen(_ id: UUID) {
        let shelf = StickyShelf.shared
        guard var n = shelf.closed.first(where: { $0.id == id }) else { return }
        shelf.closed.removeAll { $0.id == id }
        n.closed = nil
        open(n)
        scheduleSave()
        if let e = entries[id] { e.panel.makeKey(); lastKeyID = id }
    }

    func deleteClosed(_ id: UUID) {
        StickyShelf.shared.closed.removeAll { $0.id == id }
        scheduleSave()
    }

    func clearClosed() {
        StickyShelf.shared.closed = []
        scheduleSave()
    }

    /// 所有便签浮到最前（菜单里「显示全部便签」）
    func bringAllToFront() {
        for id in order { entries[id]?.panel.orderFrontRegardless() }
    }

    // MARK: 窗口

    private func open(_ n: StickyNote) {
        guard let model else { return }
        let m = StickyModel(n)
        var rect = n.rect
        if n.collapsed == true { rect.size.height = Self.collapsedH }
        rect.size.width = max(rect.size.width, Self.minW)
        let p = StickyPanel(contentRect: Self.visible(rect), styleMask: [.borderless, .resizable, .nonactivatingPanel], backing: .buffered, defer: false)
        p.isOpaque = false
        p.backgroundColor = .clear
        // 便签纸是固定的浅色：窗口也固定浅色外观，否则深色模式下 NSTextView 的 labelColor 是白色，浅绿纸上几乎看不见
        p.appearance = NSAppearance(named: .aqua)
        p.hasShadow = true
        p.hidesOnDeactivate = false
        p.isReleasedWhenClosed = false
        p.isMovableByWindowBackground = false
        p.animationBehavior = .utilityWindow
        p.minSize = NSSize(width: Self.minW, height: 190)
        p.delegate = p
        applyLevel(p, pinned: m.pinned)
        if m.collapsed { layoutCollapse(p, m) }

        let root = StickyView(m: m, onDelete: { [weak self] in self?.delete(n.id) }, onClose: { [weak self] in self?.close(n.id) }).environmentObject(model)
        let host = FirstMouseHostingView(rootView: root)
        host.sizingOptions = []
        p.contentView = host
        loadImages(for: m, model: model)

        m.onEdit = { [weak self] in self?.scheduleSave() }
        m.onPinChanged = { [weak self, weak p, weak m] in
            guard let p, let m else { return }
            self?.applyLevel(p, pinned: m.pinned)
        }
        m.onCollapseChanged = { [weak self, weak p, weak m] in
            guard let p, let m else { return }
            self?.layoutCollapse(p, m)
        }
        p.onKey = { [weak self, weak p, weak m] in
            guard let p else { return }
            m?.lastTouch = Date()
            self?.lastKeyID = n.id
            self?.focusEditor(p)
        }
        let nc = NotificationCenter.default
        let tokens = [NSWindow.didMoveNotification, NSWindow.didResizeNotification].map { name in
            nc.addObserver(forName: name, object: p, queue: .main) { [weak self, weak p] _ in
                MainActor.assumeIsolated {
                    // 无边框窗口缩放时系统不理 minSize（实测能拖得更窄）：窄过最窄宽度就立刻撑回去，免得底栏挤成两行
                    if let p, p.frame.width < Self.minW - 0.5 {
                        var f = p.frame
                        f.size.width = Self.minW
                        p.setFrame(f, display: true)
                    }
                    self?.scheduleSave()
                }
            }
        }
        entries[n.id] = Entry(model: m, panel: p, tokens: tokens)
        order.append(n.id)
        p.orderFrontRegardless()
    }

    /// 正文里有图片引用行的结审便签：到结审里取图（重启后恢复的便签也一样），取到了就在原位置显示
    private func loadImages(for m: StickyModel, model: AppModel) {
        guard let s = m.source, s.kind == "sjz", m.text.contains("][img") else { return }
        let project = s.project, id = s.id
        if let d = SjzDetailStore.cached(project: project, id: id), !d.images.isEmpty { m.images = d.images; return }
        Task { [weak m] in
            let d = await SjzDetailStore.load(api: model.sjz, project: project, id: id)
            if let d, !d.images.isEmpty { m?.images = d.images }
        }
    }

    /// 钉住：浮在所有窗口上面、所有桌面可见；没钉：普通窗口层级
    private func applyLevel(_ p: NSPanel, pinned: Bool) {
        p.level = pinned ? .floating : .normal
        p.collectionBehavior = pinned ? [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle] : [.fullScreenAuxiliary, .ignoresCycle]
    }

    /// 上次的位置所在的屏幕已经拔掉了：挪回主屏幕里
    private static func visible(_ r: NSRect) -> NSRect {
        if NSScreen.screens.contains(where: { $0.visibleFrame.intersects(r) }) { return r }
        guard let s = NSScreen.main else { return r }
        var o = r
        o.origin = NSPoint(x: s.visibleFrame.maxX - r.width - 28, y: s.visibleFrame.maxY - r.height - 28)
        return o
    }

    /// 面板不激活应用：输入法默认还挂在原来的 App 上，要显式把输入上下文切到便签的输入框（和万能输入悬浮窗一样）
    private func focusEditor(_ p: NSPanel) {
        // 折叠着的便签输入框看不见，不要把键盘交给它
        if entries.values.contains(where: { $0.panel === p && $0.model.collapsed }) { return }
        guard let root = p.contentView, let tv = Self.firstTextView(in: root) else { return }
        if p.firstResponder !== tv { p.makeFirstResponder(tv) }
        tv.inputContext?.activate()
    }

    private static func firstTextView(in view: NSView) -> NSTextView? {
        if let tv = view as? NSTextView, tv.isEditable { return tv }
        for s in view.subviews { if let f = firstTextView(in: s) { return f } }
        return nil
    }

    // MARK: 存取

    private func load() -> [StickyNote] {
        let dec = JSONDecoder()
        dec.dateDecodingStrategy = .millisecondsSince1970
        return LocalStore.read("stickies.json")
            .flatMap { $0.data(using: .utf8) }
            .flatMap { try? dec.decode([StickyNote].self, from: $0) } ?? []
    }

    private func scheduleSave() {
        saveWork?.cancel()
        let w = DispatchWorkItem { [weak self] in self?.saveNow() }
        saveWork = w
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.6, execute: w)
    }

    private func saveNow() {
        saveWork?.cancel()
        saveWork = nil
        writeSegment()
        let notes: [StickyNote] = order.compactMap { id in
            guard let e = entries[id] else { return nil }
            return Self.snapshot(id, e.model, e.panel.frame)
        } + StickyShelf.shared.closed
        let enc = JSONEncoder()
        enc.dateEncodingStrategy = .millisecondsSince1970
        if let d = try? enc.encode(notes), let s = String(data: d, encoding: .utf8) { LocalStore.write("stickies.json", s) }
    }
}

/// 标题栏里的前台计时：结审类便签才显示。亮 = 正在计时，灰 = 暂停（超过 5 分钟没互动 / 键鼠空闲 / 专注中 / 手动暂停）；点一下手动暂停 / 继续
private struct StickyTimerBadge: View {
    @ObservedObject var timer: StickyTimer
    let ink: Color
    let compact: Bool

    var body: some View {
        if timer.isSjz || timer.secs > 0 {
            Button { timer.paused.toggle() } label: {
                HStack(spacing: 3) {
                    if !compact {
                        Image(systemName: timer.paused ? "pause.fill" : "timer").font(.system(size: 9.5, weight: .semibold))
                    }
                    Text(StickyTimer.format(timer.secs))
                        .font(.system(size: 11, weight: .medium, design: .rounded).monospacedDigit())
                        .lineLimit(1).fixedSize()
                }
                .foregroundStyle(ink.opacity(timer.counting ? 0.8 : 0.32))
                .padding(.horizontal, 4).frame(height: 22).contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help(timer.paused ? "已手动暂停，点一下继续计时" : (timer.counting ? "结审便签计时中（累计 \(StickyTimer.format(timer.secs))）：点一下暂停" : "暂停中：在便签上操作、或把鼠标放上来就继续（5 分钟没互动、键鼠空闲 2 分钟、专注进行中会自动停）。点一下可手动暂停"))
        }
    }
}

// MARK: - 内容

private struct StickyView: View {
    @ObservedObject var m: StickyModel
    let onDelete: () -> Void
    let onClose: () -> Void

    @EnvironmentObject private var model: AppModel
    @State private var hovering = false
    @State private var swatches = false
    @State private var keys = false
    @State private var busy = false

    private var paper: Color { StickyPalette.papers[m.color % StickyPalette.papers.count] }
    private var ink: Color { StickyPalette.ink }
    private var empty: Bool { m.text.trimmed.isEmpty }

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: 12, style: .continuous)
        VStack(spacing: 0) {
            header
            if swatches && !m.collapsed { swatchRow }
            // 内容就是万能输入（便签形态）：自动识别、Tab 切类型、优先级、听写、图片、⌘↩ 保存。
            // 从笔记 / 结审记录打开的便签有来源：底部改成来源条，不再显示「保存到哪里」的识别
            QuickAddView(
                compact: true,
                onSubmitted: { msg in saved(msg) },
                note: QuickAddNote(text: $m.text, isActive: { [id = m.id] in StickyController.shared.isActive(id) },
                                   bound: m.source != nil, submitTick: m.submitTick,
                                   onKind: { [weak sticky = m] k in sticky?.setKind(k) }, images: m.images)
            )
            // 折叠时输入区高度压成 0 但仍留在视图里：展开后输入状态（类型、优先级等）都还在
            .frame(height: m.collapsed ? 0 : nil)
            .clipped()
            .opacity(m.collapsed ? 0 : 1)
            .allowsHitTesting(!m.collapsed)
            if let s = m.source, !m.collapsed { sourceBar(s) }
        }
        .background(paper)
        .overlay(alignment: .top) { if keys && !m.collapsed { keysCard.padding(.top, 26).transition(.opacity.combined(with: .offset(y: -4))) } }
        .overlay(alignment: .bottom) { if let c = m.confirm { confirmBar(c) } }
        .clipShape(shape)
        .overlay(shape.strokeBorder(Color.black.opacity(0.1), lineWidth: 0.5))
        .environment(\.colorScheme, .light)
        .tint(ink)
        .onHover { hovering = $0 }
        .animation(.easeOut(duration: 0.12), value: hovering)
        .animation(.easeOut(duration: 0.12), value: m.confirm)
        .animation(.easeOut(duration: 0.14), value: keys)
    }

    // 标题行：和纸一个颜色，没有底色块；图标很淡，鼠标移上来才清楚。空白处可以拖动
    private var header: some View {
        HStack(spacing: 0) {
            tool(m.pinned ? "pin.fill" : "pin", m.pinned ? "已钉住：浮在所有窗口上面，点一下取消" : "钉住：浮在所有窗口上面", on: m.pinned) { m.pinned.toggle() }
            StickyTimerBadge(timer: m.timer, ink: ink, compact: m.collapsed)
            if m.collapsed {
                // 折叠时第一行文字就放在标题行中间；不接收点击，按住可以拖动窗口，双击展开
                Text(firstLine.isEmpty ? "空白便签" : firstLine)
                    .font(.system(size: 12.5, weight: .medium))
                    .foregroundStyle(ink.opacity(firstLine.isEmpty ? 0.35 : 0.85))
                    .lineLimit(1).truncationMode(.tail)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 4)
                    .allowsHitTesting(false)
            } else {
                Spacer(minLength: 4)
            }
            Button { swatches.toggle() } label: {
                Circle().strokeBorder(ink.opacity(hovering || swatches ? 0.55 : 0.3), lineWidth: 1.2)
                    .background(Circle().fill(ink.opacity(0.1)))
                    .frame(width: 11, height: 11)
                    .frame(width: 24, height: 22).contentShape(Rectangle())
            }
            .buttonStyle(.plain).help("换颜色")
            if !m.collapsed {
                tool("keyboard", "Markdown 快捷键", on: keys) { keys.toggle(); if keys { swatches = false } }
            }
            Menu {
                Button("复制全文") {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(ComposerImage.stripMarker(m.text), forType: .string)
                }
                .disabled(empty)
                Divider()
                Button("删除便签…", role: .destructive) {
                    if empty { onDelete() } else { askConfirm(.delete) }
                }
            } label: {
                Image(systemName: "ellipsis")
                    .font(.system(size: 11.5, weight: .semibold))
                    .foregroundStyle(ink.opacity(hovering ? 0.6 : 0.3))
                    .frame(width: 24, height: 22).contentShape(Rectangle())
            }
            .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize()
            tool(m.collapsed ? "chevron.down" : "chevron.up", m.collapsed ? "展开（双击标题行也可以）" : "折叠：只留第一行（双击标题行也可以）") { toggleCollapse() }
            tool("xmark", "关闭", action: requestClose)
        }
        .padding(.horizontal, 6)
        .frame(height: 24)
        .background(StickyDragHandle(onDoubleClick: { toggleCollapse() }))
    }

    private func toggleCollapse() {
        swatches = false
        keys = false
        m.collapsed.toggle()
    }

    /// 折叠时显示的第一行
    private var firstLine: String {
        let l = StickyShelf.firstLine(m.text)
        if !l.isEmpty { return l }
        return empty ? "" : "图片"
    }

    /// 颜色：点一个就换，行收起
    private var swatchRow: some View {
        HStack(spacing: 8) {
            ForEach(0 ..< StickyPalette.papers.count, id: \.self) { i in
                Button {
                    m.color = i
                    swatches = false
                } label: {
                    Circle().fill(StickyPalette.papers[i])
                        .overlay(Circle().strokeBorder(ink.opacity(m.color == i ? 0.75 : 0.22), lineWidth: m.color == i ? 1.6 : 0.8))
                        .frame(width: 16, height: 16)
                        .padding(2).contentShape(Circle())
                }
                .buttonStyle(.plain).help(StickyPalette.names[i])
            }
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 10).padding(.bottom, 4)
        .transition(.opacity)
    }

    /// Markdown 快捷键速查：盖在正文上面，按键画成键帽，点「完成」或键盘图标收起
    private var keysCard: some View {
        let groups: [(String, [(String, String)])] = [
            ("格式", [("粗体", "⌘B"), ("斜体", "⌘I"), ("删除线", "⇧⌘X"), ("行内代码", "⌘E"), ("链接", "⌘K")]),
            ("段落", [("标题 1 / 2 / 3", "⌥⌘1 2 3"), ("无序列表", "⇧⌘L"), ("待办清单", "⇧⌘T"), ("有序列表", "⇧⌘O"), ("引用", "⇧⌘U")]),
            ("其他", [("保存便签", "⌘↩")]),
        ]
        return VStack(spacing: 0) {
            ScrollView(showsIndicators: false) {
                VStack(alignment: .leading, spacing: 10) {
                    ForEach(groups, id: \.0) { g in
                        VStack(alignment: .leading, spacing: 3) {
                            Text(g.0).font(.system(size: 10.5, weight: .semibold)).foregroundStyle(ink.opacity(0.4))
                            ForEach(g.1, id: \.0) { row in
                                HStack(spacing: 6) {
                                    Text(row.0).font(.system(size: 12)).foregroundStyle(ink.opacity(0.85))
                                    Spacer(minLength: 6)
                                    keycaps(row.1)
                                }
                                .frame(height: 21)
                            }
                        }
                    }
                }
                .padding(.horizontal, 12).padding(.top, 8).padding(.bottom, 6)
            }
            Divider().opacity(0.5)
            Button { keys = false } label: {
                Text("完成").font(.system(size: 11.5, weight: .medium)).foregroundStyle(ink.opacity(0.65))
                    .frame(maxWidth: .infinity).frame(height: 26).contentShape(Rectangle())
            }
            .buttonStyle(.plain)
        }
        .background(paper)
        .overlay(alignment: .top) { Divider().opacity(0.4) }
    }

    /// 一组键帽：修饰键各一个小方块，其余字符另算一个
    private func keycaps(_ s: String) -> some View {
        let mods = Set("⌘⇧⌥⌃")
        var caps: [String] = []
        var rest = ""
        for ch in s {
            if mods.contains(ch) { caps.append(String(ch)) }
            else if ch == " " { if !rest.isEmpty { caps.append(rest); rest = "" } }
            else { rest.append(ch) }
        }
        if !rest.isEmpty { caps.append(rest) }
        return HStack(spacing: 3) {
            ForEach(Array(caps.enumerated()), id: \.offset) { _, c in
                Text(c).font(.system(size: 11, weight: .medium, design: .rounded)).foregroundStyle(ink.opacity(0.75))
                    .frame(minWidth: 18, minHeight: 18).padding(.horizontal, c.count > 1 ? 3 : 0)
                    .background(Color.black.opacity(0.06), in: RoundedRectangle(cornerRadius: 4.5, style: .continuous))
                    .overlay(RoundedRectangle(cornerRadius: 4.5, style: .continuous).strokeBorder(Color.black.opacity(0.1), lineWidth: 0.5))
            }
        }
    }

    private func tool(_ icon: String, _ help: String, on: Bool = false, tint: Color? = nil, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: icon)
                .font(.system(size: 11.5, weight: .semibold))
                .foregroundStyle(tint ?? ink.opacity(on ? (hovering ? 0.8 : 0.55) : (hovering ? 0.6 : 0.3)))
                .frame(width: 24, height: 22).contentShape(Rectangle())
        }
        .buttonStyle(.plain).help(help)
    }

    // MARK: 来源条 / 确认条

    private func sourceBar(_ s: StickySource) -> some View {
        HStack(spacing: 8) {
            Button { openSource(s) } label: {
                HStack(spacing: 5) {
                    Image(systemName: s.icon).font(.system(size: 10.5, weight: .semibold))
                    Text(s.label).font(.system(size: 11.5, weight: .medium)).lineLimit(1).truncationMode(.tail)
                    Image(systemName: "arrow.up.forward").font(.system(size: 8, weight: .bold)).opacity(0.5)
                }
                .padding(.horizontal, 9).padding(.vertical, 4)
                .background(Color.primary.opacity(0.08), in: Capsule())
                .foregroundStyle(Color.primary.opacity(0.7))
                .contentShape(Capsule())
            }
            .buttonStyle(.plain).help("打开原文")
            Spacer(minLength: 4)
            if s.writable {
                Button { Task { await writeBack(s) } } label: {
                    HStack(spacing: 5) {
                        if busy { ProgressView().controlSize(.mini) }
                        Text("写回").font(.callout.weight(.semibold))
                    }
                    .foregroundStyle(m.dirty && !busy ? Color.white : Color.primary.opacity(0.35))
                    .padding(.horizontal, 12).padding(.vertical, 5)
                    .background(m.dirty && !busy ? Color.primary.opacity(0.78) : Color.primary.opacity(0.08), in: Capsule())
                }
                .buttonStyle(.plain).disabled(!m.dirty || busy)
                .keyboardShortcut(.return, modifiers: .command)
                .help("把修改写回原处（⌘↩）")
            }
        }
        .padding(.horizontal, 12).padding(.top, 4).padding(.bottom, 10)
    }

    private func confirmBar(_ c: StickyModel.Confirm) -> some View {
        let s = m.source
        let writeBackClose = c == .close && s?.writable == true
        return VStack(alignment: .leading, spacing: 8) {
            Text(c == .delete ? "删除这张便签？" : (writeBackClose ? "有修改还没写回，写回再关闭？" : "这张便签还没保存，保存吗？"))
                .font(.system(size: 12.5, weight: .semibold))
            HStack(spacing: 8) {
                switch c {
                case .delete:
                    pill("删除", strong: true) { onDelete() }
                case .close where writeBackClose:
                    pill("写回并关闭", strong: true) {
                        Task { if await writeBack(s!) { onClose() } }
                    }
                    pill("放弃修改") { m.text = m.original; onClose() }
                default:
                    // 保存：走万能输入的自动识别；保存成功后便签自己关掉
                    pill("保存", strong: true) { m.confirm = nil; m.submitTick += 1 }
                    pill("不保存") { onClose() }
                }
                pill("取消") { m.confirm = nil }
            }
        }
        .padding(.horizontal, 12).padding(.vertical, 10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(paper)
        .overlay(alignment: .top) { Rectangle().fill(ink.opacity(0.12)).frame(height: 0.5) }
        .transition(.move(edge: .bottom).combined(with: .opacity))
    }

    private func pill(_ title: String, strong: Bool = false, _ action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(title).font(.system(size: 12, weight: .semibold))
                .foregroundStyle(strong ? Color.white : Color.primary.opacity(0.7))
                .padding(.horizontal, 11).padding(.vertical, 4)
                .background(strong ? Color.primary.opacity(0.78) : Color.primary.opacity(0.08), in: Capsule())
        }
        .buttonStyle(.plain)
    }

    // MARK: 动作

    /// 关闭：新建的有内容 → 问保存；带来源的改过且能写回 → 问写回；其余直接关
    private func requestClose() {
        if empty { onClose(); return }
        if let s = m.source {
            if s.writable, m.dirty { askConfirm(.close) } else { onClose() }
        } else {
            askConfirm(.close)
        }
    }

    /// 确认条在窗口底部：折叠着的话先展开，不然看不到
    private func askConfirm(_ c: StickyModel.Confirm) {
        if m.collapsed { m.collapsed = false }
        m.confirm = c
    }

    private func openSource(_ s: StickySource) {
        if s.kind == "note" { model.openNote(s.id, title: s.title); MainWindow.show() }
        else { model.openSjzApp(project: s.project, to: s.openTo.isEmpty ? "/" : s.openTo) }
    }

    /// 写回原处：笔记整篇覆盖；结审的想法 / 线索改正文
    @discardableResult
    private func writeBack(_ s: StickySource) async -> Bool {
        guard !busy else { return false }
        busy = true
        defer { busy = false }
        let text = ComposerImage.stripMarker(m.text)
        do {
            if s.kind == "note" {
                try await model.ideashell.updateNoteBody(s.id, body: text)
                RecentLog.shared.note(s.id, title: s.title, snippet: String(text.replacingOccurrences(of: "\n", with: " ").trimmed.prefix(120)), edited: true)
                model.noteCache[s.id] = nil
                model.invalidateHistory()
                await model.loadTimeline(silent: true)
            } else {
                _ = try await model.sjz.updateCapture(project: s.project, id: s.id, fields: ["content": text])
                SjzDetailStore.forget(project: s.project, id: s.id)
                await model.refreshSjzOverview(force: true)
            }
            m.original = m.text
            QuickAddPanelController.shared.showResult("已写回原处", ok: true)
            return true
        } catch {
            QuickAddPanelController.shared.showResult("写回失败：" + error.localizedDescription, ok: false)
            return false
        }
    }

    /// 万能输入保存成功：底部弹结果（带撤销），并把这张便签关掉
    private func saved(_ msg: String) {
        QuickAddPanelController.shared.showResult(msg, ok: true, undoIds: CaptureOutbox.shared.takeSubmitted())
        onDelete()
    }
}
