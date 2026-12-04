import AppKit
import Foundation

/// 一段阅读：什么时候开始、读了多久、读的哪篇
struct ReadingEntry: Codable, Identifiable, Hashable {
    var id: String
    var startMs: Int64
    /// 实际在读的秒数（离开页面、切到别的应用、闲置、手动暂停的时间都不算）
    var seconds: Int
    var title: String
    var link: String
    /// 来源：财新周刊 / 三联周刊 / AI 日报 / 订阅源名字
    var source: String

    var minutes: Int { seconds / 60 }
    var startDate: Date { Date(timeIntervalSince1970: Double(startMs) / 1000) }
    var endDate: Date { startDate.addingTimeInterval(Double(seconds)) }
    var day: String { Day.string(startDate) }
}

/// 日历里的一张阅读卡片：断断续续读的几段（间隔不到 20 分钟）合成一块，一天只有几块，读得越久卡片越高
struct ReadingCluster: Identifiable {
    struct Article: Hashable { var title: String; var link: String; var source: String; var seconds: Int = 0 }

    let id: String
    let start: Date
    let end: Date
    /// 实际在读的秒数（不含停顿）
    let seconds: Int
    /// 这一块里读过的文章（按先后、去重）
    let articles: [Article]

    var minutes: Int { seconds / 60 }
    /// 卡片占的时间跨度（分钟）
    var spanMinutes: Int { max(Int((end.timeIntervalSince(start) / 60).rounded(.up)), 1) }
}

/// 洞察页的阅读统计
struct ReadingStats {
    struct DayRow: Identifiable { let day: String; let seconds: Int; var id: String { day } }
    struct Source: Identifiable { let name: String; let seconds: Int; var id: String { name } }
    struct Top: Identifiable { var title: String; var link: String; var source: String; var seconds: Int; var id: String { link.isEmpty ? title : link } }

    let days: Int
    let totalSeconds: Int
    let articleCount: Int
    let activeDays: Int
    let streak: Int
    let longestStreak: Int
    let daily: [DayRow]
    let sources: [Source]
    /// 每个钟点开始的阅读累计秒数
    let hours: [Int]
    let top: [Top]

    var totalMinutes: Int { totalSeconds / 60 }
}

/// 每秒一次的时钟：只有标题栏上的计时器订阅它，不让整个阅读页每秒重画
@MainActor
final class ReadingClock: ObservableObject {
    @Published fileprivate(set) var seconds = 0
}

/// 阅读计时：打开一篇文章开始计时，只在「正在读」的时候走——阅读页在前台、应用在前台、最近有操作、没手动暂停。
/// 记录存在本机（reading-log.json），日历里按天展示读了什么、读了多久。
@MainActor
final class ReadingLog: ObservableObject {
    static let shared = ReadingLog()

    enum State { case idle, reading, paused }

    /// 状态只在开始 / 暂停 / 结束时变，标题栏据此换图标
    @Published private(set) var state: State = .idle
    /// 这一篇的标题（打开时可能还不知道，页面加载完再补上）
    @Published private(set) var currentTitle = ""
    let clock = ReadingClock()

    private(set) var entries: [ReadingEntry]
    private var current: ReadingEntry?
    private var visible = false
    private var appActive = true
    private var manualPause = false
    private var idle = false
    /// 锁屏 / 休眠 / 屏保
    private var away = false
    /// 窗口被遮住 / 最小化 / 应用被隐藏
    private var covered = false
    private var timer: Timer?
    private var lastCounted: Date?
    private var sinceSave = 0
    private static let file = "reading-log.json"
    /// 超过这么久没有操作就算离开了（秒）
    private static let idleLimit = 180.0
    /// 中间停顿超过这么久，再回来算新的一段（日历上的时间条才不会把停顿也算进去）
    private static let gapLimit = 300.0
    private static let minSeconds = 10
    /// 同一篇当天累计读满这么久才算读过、才进日历（秒）
    private static let countSeconds = 90

    private init() {
        if let s = LocalStore.read(Self.file), let d = s.data(using: .utf8),
           let list = try? JSONDecoder().decode([ReadingEntry].self, from: d) {
            entries = list
        } else {
            entries = []
        }
        let nc = NotificationCenter.default
        nc.addObserver(forName: NSApplication.didBecomeActiveNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.appActive = true; self?.refreshState() }
        }
        nc.addObserver(forName: NSApplication.didResignActiveNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.appActive = false; self?.commit(); self?.refreshState() }
        }
        nc.addObserver(forName: NSApplication.willTerminateNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.finish() }
        }
        // 锁屏 / 合盖休眠 / 屏保 / 切到别的用户：人不在电脑前，计时暂停
        let ws = NSWorkspace.shared.notificationCenter
        let away: [NSNotification.Name] = [NSWorkspace.screensDidSleepNotification, NSWorkspace.willSleepNotification, NSWorkspace.sessionDidResignActiveNotification]
        let back: [NSNotification.Name] = [NSWorkspace.screensDidWakeNotification, NSWorkspace.didWakeNotification, NSWorkspace.sessionDidBecomeActiveNotification]
        for n in away { ws.addObserver(forName: n, object: nil, queue: .main) { [weak self] _ in MainActor.assumeIsolated { self?.setAway(true) } } }
        for n in back { ws.addObserver(forName: n, object: nil, queue: .main) { [weak self] _ in MainActor.assumeIsolated { self?.setAway(false) } } }
        let dc = DistributedNotificationCenter.default()
        for n in ["com.apple.screenIsLocked", "com.apple.screensaver.didstart"] {
            dc.addObserver(forName: NSNotification.Name(n), object: nil, queue: .main) { [weak self] _ in MainActor.assumeIsolated { self?.setAway(true) } }
        }
        for n in ["com.apple.screenIsUnlocked", "com.apple.screensaver.didstop"] {
            dc.addObserver(forName: NSNotification.Name(n), object: nil, queue: .main) { [weak self] _ in MainActor.assumeIsolated { self?.setAway(false) } }
        }
    }

    private func setAway(_ on: Bool) {
        away = on
        if on { commit() }
        refreshState()
    }

    // MARK: 控制

    /// 打开一篇文章。同一篇还在读就接着计，不重新开始
    func begin(title: String, link: String, source: String) {
        if let c = current, c.link == link, !link.isEmpty {
            if !title.isEmpty, c.title.isEmpty { current?.title = title; currentTitle = title }
            return
        }
        finish()
        current = ReadingEntry(id: UUID().uuidString, startMs: Int64(Date().timeIntervalSince1970 * 1000), seconds: 0,
                               title: title, link: link, source: source)
        currentTitle = title
        manualPause = false
        lastCounted = nil
        clock.seconds = 0
        sinceSave = 0
        startTimer()
        refreshState()
    }

    /// 合上文章（回到列表 / 换来源）：这一段记账
    func finish() {
        if let c = current, c.seconds >= Self.minSeconds { upsert(c) }
        current = nil
        currentTitle = ""
        clock.seconds = 0
        lastCounted = nil
        timer?.invalidate(); timer = nil
        refreshState()
    }

    /// 阅读页出现 / 消失：离开阅读页就暂停，回来接着读
    func setVisible(_ on: Bool) {
        visible = on
        if !on { commit() }
        refreshState()
    }

    func togglePause() {
        guard current != nil else { return }
        manualPause.toggle()
        if manualPause { commit() }
        refreshState()
    }

    // MARK: 查询

    /// 含正在读的这一段
    private var merged: [ReadingEntry] {
        var all = entries
        if let c = current {
            if let i = all.firstIndex(where: { $0.id == c.id }) { all[i] = c } else { all.append(c) }
        }
        return all
    }

    /// 同一天里同一篇累计读满 90 秒才算「读过」：随手点开又退出的不进日历 / 统计
    private func qualified(_ list: [ReadingEntry]) -> [ReadingEntry] {
        func key(_ e: ReadingEntry) -> String { e.day + "|" + (e.link.isEmpty ? e.title : e.link) }
        var total: [String: Int] = [:]
        for e in list { total[key(e), default: 0] += e.seconds }
        return list.filter { total[key($0), default: 0] >= Self.countSeconds }
    }

    /// 这篇文章累计读了多少秒（所有天、含正在读的这一段）：判断「读完」用
    var currentArticleSeconds: Int {
        guard let c = current else { return 0 }
        guard !c.link.isEmpty else { return c.seconds }
        return entries.filter { $0.link == c.link && $0.id != c.id }.reduce(0) { $0 + $1.seconds } + c.seconds
    }

    /// 这天的阅读段（含正在读的这一段，卡片会随阅读变高）
    func entries(on day: String) -> [ReadingEntry] {
        qualified(merged.filter { $0.day == day }).sorted { $0.startMs < $1.startMs }
    }

    /// 日历用：这天的阅读按「连着读」合成几块
    func clusters(on day: String, gapMinutes: Double = 20) -> [ReadingCluster] {
        var out: [ReadingCluster] = []
        var group: [ReadingEntry] = []
        func flush() {
            guard let first = group.first else { return }
            var order: [String] = []
            var map: [String: ReadingCluster.Article] = [:]
            for e in group {
                let k = e.link.isEmpty ? e.title : e.link
                if map[k] == nil { order.append(k); map[k] = .init(title: e.title, link: e.link, source: e.source, seconds: 0) }
                map[k]?.seconds += e.seconds
                if map[k]?.title.isEmpty == true { map[k]?.title = e.title }
            }
            let arts = order.compactMap { map[$0] }
            let end = group.map(\.endDate).max() ?? first.endDate
            out.append(ReadingCluster(id: first.id, start: first.startDate, end: end, seconds: group.reduce(0) { $0 + $1.seconds }, articles: arts))
            group = []
        }
        var groupEnd = Date.distantPast
        for e in entries(on: day) {
            if !group.isEmpty, e.startDate.timeIntervalSince(groupEnd) > gapMinutes * 60 { flush() }
            group.append(e)
            groupEnd = max(groupEnd, e.endDate)
        }
        flush()
        return out
    }

    /// 这天读了多少分钟（含正在读的这一段）
    func minutes(on day: String) -> Int {
        entries(on: day).reduce(0) { $0 + $1.seconds } / 60
    }

    /// 日历用：每天读了多少分钟（不到 1 分钟的不出现）
    func minutesByDay(_ days: Set<String>) -> [String: Int] {
        var sec: [String: Int] = [:]
        for e in qualified(merged.filter { days.contains($0.day) }) { sec[e.day, default: 0] += e.seconds }
        return sec.mapValues { $0 / 60 }.filter { $0.value > 0 }
    }

    /// 今天累计的秒数（含正在读的这一段）
    var todaySeconds: Int {
        let today = Day.today()
        var s = entries.filter { $0.day == today }.reduce(0) { $0 + $1.seconds }
        if let c = current, c.day == today, !entries.contains(where: { $0.id == c.id }) { s += c.seconds }
        return s
    }

    var isOpen: Bool { current != nil }

    /// 洞察页用：最近 days 天（到 ending 为止，默认今天）的阅读统计
    func stats(days: Int, ending: String? = nil) -> ReadingStats {
        let end = ending ?? Day.today()
        let span = max(days, 1)
        let first = Day.add(end, days: -(span - 1))
        let all = qualified(merged)
        let list = all.filter { $0.day >= first && $0.day <= end }

        var bySec: [String: Int] = [:]
        var bySource: [String: Int] = [:]
        var byArticle: [String: ReadingStats.Top] = [:]
        var hours = [Int](repeating: 0, count: 24)
        for e in list {
            bySec[e.day, default: 0] += e.seconds
            bySource[e.source.isEmpty ? "其他" : e.source, default: 0] += e.seconds
            hours[Day.cal.component(.hour, from: e.startDate)] += e.seconds
            let k = e.link.isEmpty ? e.title : e.link
            var t = byArticle[k] ?? ReadingStats.Top(title: e.title, link: e.link, source: e.source, seconds: 0)
            t.seconds += e.seconds
            if t.title.isEmpty { t.title = e.title }
            byArticle[k] = t
        }
        let daily = (0 ..< span).map { i -> ReadingStats.DayRow in
            let d = Day.add(first, days: i)
            return ReadingStats.DayRow(day: d, seconds: bySec[d] ?? 0)
        }

        // 连续阅读天数：从今天往前数（今天还没读就从昨天数起），每天至少读 1 分钟
        var streak = 0
        var longest = 0
        var run = 0
        let doneDays = Set(all.reduce(into: [String: Int]()) { $0[$1.day, default: 0] += $1.seconds }.filter { $0.value >= 60 }.keys)
        if let firstDay = doneDays.min() {
            let n = Day.diff(firstDay, Day.today())
            for i in 0 ... max(n, 0) {
                if doneDays.contains(Day.add(firstDay, days: i)) { run += 1; longest = max(longest, run) } else { run = 0 }
            }
        }
        var d = Day.today()
        if !doneDays.contains(d) { d = Day.add(d, days: -1) }
        while doneDays.contains(d) { streak += 1; d = Day.add(d, days: -1) }

        return ReadingStats(
            days: span,
            totalSeconds: list.reduce(0) { $0 + $1.seconds },
            articleCount: byArticle.count,
            activeDays: daily.filter { $0.seconds >= 60 }.count,
            streak: streak,
            longestStreak: longest,
            daily: daily,
            sources: bySource.map { ReadingStats.Source(name: $0.key, seconds: $0.value) }.sorted { $0.seconds > $1.seconds },
            hours: hours,
            top: byArticle.values.sorted { $0.seconds > $1.seconds }
        )
    }

    // MARK: 计时

    private var shouldCount: Bool { current != nil && visible && appActive && !manualPause && !idle && !away && !covered }

    private func refreshState() {
        let s: State = current == nil ? .idle : (shouldCount ? .reading : .paused)
        if s != state { state = s }
    }

    private func startTimer() {
        timer?.invalidate()
        let t = Timer(timeInterval: 1, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.tick() }
        }
        RunLoop.main.add(t, forMode: .common)
        timer = t
    }

    private func tick() {
        guard current != nil else { return }
        let before = idle
        idle = CGEventSource.secondsSinceLastEventType(.combinedSessionState, eventType: CGEventType(rawValue: ~0)!) > Self.idleLimit
        let hidden = !NSApp.occlusionState.contains(.visible)
        let hiddenChanged = hidden != covered
        covered = hidden
        if hiddenChanged && hidden { commit() }
        if hiddenChanged || idle != before { refreshState() }
        guard shouldCount else { return }
        let now = Date()
        // 停了很久再回来：上一段结账，这篇文章另起一段（时间条落在真正读的时刻）
        if let last = lastCounted, now.timeIntervalSince(last) > Self.gapLimit, let c = current {
            if c.seconds >= Self.minSeconds { upsert(c) }
            current = ReadingEntry(id: UUID().uuidString, startMs: Int64(now.timeIntervalSince1970 * 1000), seconds: 0,
                                   title: c.title, link: c.link, source: c.source)
            clock.seconds = 0
        }
        // 刚开始真正计时（打开后一直没在读，比如窗口在后台）：起点落在现在，日历上的块才对得上真实时间
        if lastCounted == nil, current?.seconds == 0 { current?.startMs = Int64(now.timeIntervalSince1970 * 1000) }
        lastCounted = now
        current?.seconds += 1
        clock.seconds = current?.seconds ?? 0
        if current?.title.isEmpty == true, let t = Self.pageTitle() {
            current?.title = t
            currentTitle = t
        }
        sinceSave += 1
        if sinceSave >= 15 { commit() }
    }

    /// 打开时没带标题的（AI 日报里的原文链接）：用页面标题补上
    private static func pageTitle() -> String? {
        guard let t = ReaderController.shared.webView.title?.trimmingCharacters(in: .whitespacesAndNewlines), !t.isEmpty,
              t != "about:blank" else { return nil }
        return t.replacingOccurrences(of: "最新财新周刊｜", with: "")
    }

    /// 把正在读的这一段先存一份（崩溃 / 强退也不丢）
    private func commit() {
        sinceSave = 0
        if let c = current, c.seconds >= Self.minSeconds { upsert(c) }
    }

    private func upsert(_ e: ReadingEntry) {
        if let i = entries.lastIndex(where: { $0.id == e.id }) {
            if entries[i] == e { return }
            entries[i] = e
        } else {
            entries.append(e)
            entries.sort { $0.startMs < $1.startMs }
        }
        if let d = try? JSONEncoder().encode(entries), let s = String(data: d, encoding: .utf8) { LocalStore.write(Self.file, s) }
    }
}

/// 每篇文章读到哪里（滚动位置占全文的比例）：下次再打开同一篇，自动滚回去
@MainActor
final class ReaderPositions: ObservableObject {
    static let shared = ReaderPositions()

    private struct Store: Codable {
        var order: [String] = []
        var map: [String: Double] = [:]
        /// 读完的文章（按读完的先后）
        var doneList: [String]?
    }

    private var store = Store()
    private var doneSet = Set<String>()
    private static let file = "reader-positions.json"
    private static let cap = 300

    private init() {
        if let s = LocalStore.read(Self.file), let d = s.data(using: .utf8), let st = try? JSONDecoder().decode(Store.self, from: d) { store = st }
        doneSet = Set(store.doneList ?? [])
    }

    func isDone(_ key: String) -> Bool { doneSet.contains(key) }

    /// 读完的标准：滚到过结尾，并且累计读的时间不少于按字数估出的最短时间（快速扫过去不算读完）
    static func needSeconds(chars: Int) -> Int {
        guard chars > 0 else { return 60 }
        return min(max(chars / 20, 25), 480)
    }

    func markDone(_ key: String) {
        guard doneSet.insert(key).inserted else { return }
        objectWillChange.send()
        var list = store.doneList ?? []
        list.append(key)
        if list.count > 1500 { for k in list.prefix(list.count - 1500) { doneSet.remove(k) }; list = Array(list.suffix(1500)) }
        store.doneList = list
        save()
    }

    func toggleDone(_ key: String) {
        if isDone(key) { clearDone(key) } else { markDone(key) }
    }

    func clearDone(_ key: String) {
        guard doneSet.remove(key) != nil else { return }
        objectWillChange.send()
        store.doneList?.removeAll { $0 == key }
        save()
    }

    private func save() {
        if let d = try? JSONEncoder().encode(store), let s = String(data: d, encoding: .utf8) { LocalStore.write(Self.file, s) }
    }

    func ratio(for key: String) -> Double? { store.map[key] }

    /// 记下位置；还在最开头或已经读到底就当没读，清掉
    func set(_ ratio: Double, for key: String) {
        if ratio < 0.02 || ratio > 0.97 {
            guard store.map[key] != nil else { return }
            objectWillChange.send()
            store.map[key] = nil
            store.order.removeAll { $0 == key }
        } else {
            if let old = store.map[key], abs(old - ratio) < 0.005 { return }
            objectWillChange.send()
            if store.map[key] == nil { store.order.append(key) }
            store.map[key] = ratio
            while store.order.count > Self.cap { store.map[store.order.removeFirst()] = nil }
        }
        save()
    }
}
