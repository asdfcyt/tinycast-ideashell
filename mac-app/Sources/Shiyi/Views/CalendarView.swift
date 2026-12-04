import AppKit
import SwiftUI

/// 日历：版式参考系统「日历」的月视图（满铺的格子线、左上农历 / 节日 / 节气、右上日期、法定节假日整条标出），
/// 内容复刻安卓端：格子里按任务画色块（颜色按清单，和安卓端同一套配色），拖到别的日子改期，底部「无日期」托盘，点某一天看当天安排。
struct CalendarView: View {
    @EnvironmentObject var model: AppModel
    @State private var dropTarget: String?
    @State private var keyMonitor: Any?
    @State private var hostWindow = WindowRef()
    @State private var trayQuery = ""
    /// 收集箱 / 逾期的筛选：来源（0 全部 / 1 仅结审 / 2 仅非结审）、标签、所属清单 / 项目、排序（0 默认 / 1 最新创建 / 2 优先级 / 3 名称）
    /// 月视图拖动框选多天：起止日；起点落在可拖拽的内容（待办 / 横条）上时 blocked，不当作框选
    @State private var selStart: String?
    @State private var selEnd: String?
    @State private var selBlocked = false
    @State private var trayScope = 0
    @State private var trayTag = ""
    @State private var trayProject = ""
    @State private var traySort = 0

    private let weekdays = ["周一", "周二", "周三", "周四", "周五", "周六", "周日"]

    private var selectedDay: String { model.calendarDay }

    private var grid: [String] { AppModel.calendarGrid(for: model.calendarMonth) }

    private var monthTitle: String {
        let cal = Day.cal
        switch model.calendarMode {
        case .year:
            return "\(cal.component(.year, from: model.calendarMonth))年"
        case .day:
            guard let d = Day.parse(model.calendarDay) else { return model.calendarDay }
            let c = cal.dateComponents([.year, .month, .day], from: d)
            return "\(c.year ?? 0)年\(c.month ?? 0)月\(c.day ?? 0)日"
        case .week:
            let w = AppModel.weekDays(of: model.calendarDay)
            guard let a = w.first.flatMap(Day.parse), let b = w.last.flatMap(Day.parse) else { return model.calendarDay }
            let ca = cal.dateComponents([.year, .month, .day], from: a), cb = cal.dateComponents([.year, .month, .day], from: b)
            let head = "\(ca.year ?? 0)年\(ca.month ?? 0)月\(ca.day ?? 0)日"
            return ca.month == cb.month ? "\(head)–\(cb.day ?? 0)日" : "\(head)–\(cb.month ?? 0)月\(cb.day ?? 0)日"
        case .month:
            let c = cal.dateComponents([.year, .month], from: model.calendarMonth)
            return "\(c.year ?? 0)年\(c.month ?? 0)月"
        }
    }

    private func inMonth(_ day: String) -> Bool {
        guard let d = Day.parse(day) else { return false }
        return Day.cal.isDate(d, equalTo: model.calendarMonth, toGranularity: .month)
    }

    var body: some View {
        Group { content }
            // 背景铺在整个窗口（含标题栏）后面，标题栏和页面是同一个底色，不再割裂
            .background(AmbientBackground())
            .background(WinGrab { hostWindow.window = $0 })
            .searchable(text: $model.searchQuery, placement: .toolbar, prompt: "语义搜索笔记")
            .onSubmit(of: .search) { Task { await model.searchAndShow() } }
            .onChange(of: model.searchQuery) { _, new in if new.isEmpty { model.clearSearch() } }
            .onAppear {
                model.calendarEnter()
                installKeys()
            }
            .onDisappear {
                if let m = keyMonitor { NSEvent.removeMonitor(m); keyMonitor = nil }
            }
            // 过了午夜再回到拾忆：原来的「今天」已经变成昨天，重新对到今天
            .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
                if model.calendarSeenToday != Day.today() {
                    model.calendarSeenToday = Day.today()
                    model.calendarToday()
                }
            }
    }

    /// 空格：预览右侧时间河里选中的那一条（再按一次或 Esc 关闭，回车转到完整页面）。在输入框里打字时不拦截
    private func installKeys() {
        guard keyMonitor == nil else { return }
        keyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [model, hostWindow] ev in
            guard ev.keyCode == 49,
                  model.section == .calendar, model.sheetStack.isEmpty, model.calendarDraft == nil,
                  let w = hostWindow.window, ev.window === w, w.isKeyWindow, !(w.firstResponder is NSText),
                  ev.modifierFlags.intersection([.command, .option, .control]).isEmpty else { return ev }
            // 鼠标停在哪一条上就预览哪一条（不用先点选）；没停在任何一条上，才预览右侧选中的那一条
            if let h = model.calHover {
                if ev.isARepeat { return nil }
                return model.previewHovered(h) ? nil : ev
            }
            guard let page = model.calPane.page else { return ev }
            if !ev.isARepeat { QuickPreviewWindow.shared.toggle(page, model: model) }
            return nil
        }
    }

    @ViewBuilder private var content: some View {
        if !model.hasDida && !model.hasIdeashell {
            EmptyHint(icon: "key", title: "先到「设置」填写凭证")
        } else {
            // 不用 HSplitView：窗口缩小时右侧面板不肯收缩，内容就被挤出窗口。右侧面板占 1/3，夹在 280～380 之间。
            GeometryReader { geo in
                let showPanel = model.calendarMode != .year
                let panelW = showPanel ? min(max(geo.size.width / 3, 280), 380) : 0
                HStack(spacing: 0) {
                    monthPane.frame(width: max(geo.size.width - (showPanel ? panelW + 1 : 0), 0))
                    if showPanel {
                        Divider()
                        CalendarSide().frame(width: panelW)
                    }
                }
                .frame(width: geo.size.width, height: geo.size.height)
                .clipped()
            }
            .toolbar {
                // 日 / 周 / 月 / 年 放在标题栏最右边
                // 系统原生分段控件。工具栏里的分段控件按文字撑开宽度、忽略 .frame，所以在文字两边补空格，
                // 让每一段（和选中的那一块）比默认的宽一些（约 52pt）
                ToolbarItem(placement: .primaryAction) {
                    Picker("视图", selection: Binding(get: { model.calendarMode }, set: { model.setCalendarMode($0) })) {
                        ForEach(CalendarMode.allCases) { Text("\u{3000}" + $0.rawValue + "\u{3000}").tag($0) }
                    }
                    .pickerStyle(.segmented)
                    .labelsHidden()
                    .help("日 / 周 / 月 / 年")
                }
            }
            .task { await model.loadCalendar(ifStale: true) }
            .task(id: "\(model.calendarMode.rawValue)|\(Day.string(model.calendarMonth))|\(model.calendarLoadTick)|\(model.hasIdeashell)") {
                await model.loadGridDaily()
            }
            .task { await model.loadHolidays() }
            .task(id: model.hasSjz) {
                // 刚启动 / 网络刚恢复时可能读不到，空着就隔几秒再试，最多 5 次
                for i in 0..<5 {
                    await model.loadSjzCalendar(force: i > 0)
                    if !model.hasSjz || !model.sjzCalItems.isEmpty { break }
                    try? await Task.sleep(nanoseconds: 6_000_000_000)
                    if Task.isCancelled { break }
                }
            }
            .onReceive(NotificationCenter.default.publisher(for: .sjzCapturesChanged)) { _ in
                Task { await model.loadSjzCalendar(force: true) }
            }
        }
    }

    // MARK: - 月视图

    private var monthPane: some View {
        let undated = model.overview?.undated ?? []
        let overdue = model.overview?.overdue ?? []
        return VStack(spacing: 0) {
            header
                .padding(.horizontal, 16).padding(.top, 12).padding(.bottom, 8)

            if let e = model.calendarError {
                ErrorBanner(text: e) { Task { await model.loadCalendar() } }.padding(.horizontal, 16).padding(.bottom, 8)
            }

            switch model.calendarMode {
            case .month: monthGrid()
            case .week: HourGridView(days: AppModel.weekDays(of: model.calendarDay))
            case .day: HourGridView(days: [model.calendarDay])
            case .year: YearView()
            }

            if (!undated.isEmpty || !overdue.isEmpty) && model.calendarMode != .year { inboxDrawer(undated: undated, overdue: overdue) }
        }
    }

    private func monthGrid() -> some View {
        let pool = model.calTaskPool
        let byDay = Dictionary(grouping: pool) { model.taskDay($0) ?? "" }
            .mapValues { list in
                list.sorted {
                    if $0.done != $1.done { return !$0.done }
                    let a = $0.time ?? "99:99", b = $1.time ?? "99:99"
                    return a != b ? a < b : $0.priority > $1.priority
                }
            }
        let sjzByDay = model.calSjzByDay()
        _ = model.calendarDailyRev
        let mixes = model.calMixes(days: grid)
        // 有开始日、横跨几天的事项：画成连续的横条（像甘特图的条）；其余只在当天那一格里出现
        let bars = model.calBars()
        return VStack(spacing: 0) {
            weekdayRow
            Divider()

            GeometryReader { geo in
                let rowH = max(64, geo.size.height / 6)
                let colW = geo.size.width / 7
                let maxLanes = min(3, max(Int((rowH - 30) / 18) - 1, 0))
                VStack(spacing: 0) {
                    ForEach(0 ..< 6, id: \.self) { row in
                        let rowDays = (0 ..< 7).map { grid[row * 7 + $0] }
                        let layout = CalSpanLayout.make(days: rowDays, bars: bars, maxLanes: maxLanes)
                        ZStack(alignment: .topLeading) {
                            HStack(spacing: 0) {
                                ForEach(0 ..< 7, id: \.self) { col in
                                    monthCell(row: row, col: col, rowH: rowH, byDay: byDay, sjzByDay: sjzByDay, mixes: mixes, layout: layout)
                                }
                            }
                            ForEach(layout.spans) { s in CalSpanBar(span: s, colW: colW) }
                        }
                        .frame(height: rowH)
                    }
                }
                .coordinateSpace(name: "monthGrid")
                .simultaneousGesture(rangeSelect(rowH: rowH, colW: colW, maxLanes: maxLanes, bars: bars, byDay: byDay, sjzByDay: sjzByDay, mixes: mixes))
            }
        }
    }

    // MARK: 拖动框选多天 → 新建跨天待办

    private func rangeContains(_ day: String) -> Bool {
        guard let a = selStart, let b = selEnd else { return false }
        return day >= min(a, b) && day <= max(a, b)
    }

    private func rangeSelect(rowH: CGFloat, colW: CGFloat, maxLanes: Int, bars: [CalBar], byDay: [String: [DidaTask]],
                             sjzByDay: [String: [SjzCalItem]], mixes: [String: DayMix]) -> some Gesture {
        func cell(_ p: CGPoint) -> (row: Int, col: Int) {
            (min(max(Int(p.y / max(rowH, 1)), 0), 5), min(max(Int(p.x / max(colW, 1)), 0), 6))
        }
        return DragGesture(minimumDistance: 6, coordinateSpace: .named("monthGrid"))
            .onChanged { v in
                if selStart == nil, !selBlocked {
                    let (r, c) = cell(v.startLocation)
                    let rowDays = (0 ..< 7).map { grid[r * 7 + $0] }
                    let layout = CalSpanLayout.make(days: rowDays, bars: bars, maxLanes: maxLanes)
                    let day = grid[r * 7 + c]
                    // 起点在待办 / 横条上：留给它们自己的拖拽（改期），不当作框选
                    let lanes = layout.lanes(at: c)
                    let localY = v.startLocation.y - CGFloat(r) * rowH
                    let tasks = (byDay[day] ?? []).filter { !layout.spannedIds.contains($0.id) }.count
                    let groups = SjzGroup.groups((sjzByDay[day] ?? []).filter { !layout.spannedIds.contains($0.id) }).count
                    let n = (model.holidays[day] != nil ? 1 : 0) + tasks + (model.calPlainNotes(on: day).isEmpty ? 0 : 1) + groups
                    let cap = max(Int((rowH - 30 - ((mixes[day]?.isEmpty ?? true) ? 0 : 6) - CGFloat(lanes) * 18) / 18), 0)
                    let top = 24 + CGFloat(lanes) * 18
                    let blocked = (localY >= 22 && localY < top) || (localY >= top && localY < top + CGFloat(min(n, cap + 1)) * 18)
                    if blocked { selBlocked = true; return }
                    selStart = day
                }
                guard !selBlocked else { return }
                let (r, c) = cell(v.location)
                selEnd = grid[r * 7 + c]
            }
            .onEnded { _ in
                defer { selStart = nil; selEnd = nil; selBlocked = false }
                guard !selBlocked, let a = selStart, let b = selEnd, a != b else { return }
                let lo = min(a, b), hi = max(a, b)
                if hi < Day.today() { model.showNotice("不能把待办安排到过去"); return }
                let start = max(lo, Day.today())
                model.selectCalendarDay(start)
                model.startCalendarDraft(date: start, minutes: nil, endDate: hi)
            }
    }

    private func monthCell(row: Int, col: Int, rowH: CGFloat, byDay: [String: [DidaTask]], sjzByDay: [String: [SjzCalItem]],
                           mixes: [String: DayMix], layout: CalSpanLayout) -> some View {
        let day = grid[row * 7 + col]
        return DayCell(
            day: day,
            inMonth: inMonth(day),
            selected: day == selectedDay,
            weekend: col >= 5,
            height: rowH,
            tasks: (byDay[day] ?? []).filter { !layout.spannedIds.contains($0.id) },
            sjz: (sjzByDay[day] ?? []).filter { !layout.spannedIds.contains($0.id) },
            noteCount: model.calPlainNotes(on: day).count,
            holiday: model.holidays[day],
            holidayPrev: col > 0 ? model.holidays[grid[row * 7 + col - 1]] : nil,
            holidayNext: col < 6 ? model.holidays[grid[row * 7 + col + 1]] : nil,
            dropping: dropTarget == day,
            inRange: rangeContains(day),
            mix: mixes[day] ?? DayMix(),
            spanLanes: layout.lanes(at: col)
        )
        .equatable()
        .frame(height: rowH)
        .onTapGesture { model.selectCalendarDay(day) }
        .contextMenu {
            Button("在这天新建待办") {
                model.selectCalendarDay(day)
                model.startCalendarDraft(date: day, minutes: nil)
            }
            Button("转到这天的日视图") { model.selectCalendarDay(day, mode: .day) }
            Button("转到这周的周视图") { model.selectCalendarDay(day, mode: .week) }
            Divider()
            Button("转到今天") { model.calendarToday() }
        }
        .dropDestination(for: String.self) { ids, _ in
            guard let id = ids.first else { return false }
            Task { await model.moveTask(id, to: day) }
            return true
        } isTargeted: { over in
            if over { dropTarget = day } else if dropTarget == day { dropTarget = nil }
        }
    }

    /// 「回到现在」按钮的名字：随视图变（日 → 今天，周 → 本周，月 → 本月，年 → 今年）
    private var todayLabel: String {
        switch model.calendarMode {
        case .day: return "今天"
        case .week: return "本周"
        case .month: return "本月"
        case .year: return "今年"
        }
    }

    private var header: some View {
        VStack(alignment: .leading, spacing: 2) {
            HeaderRow(spacing: 10) {
                HStack(spacing: 10) {
                    Text(model.calendarMode == .week ? weekOfYearText(model.calendarDay) : monthTitle).font(.system(size: 26, weight: .bold)).lineLimit(1).minimumScaleFactor(0.6)
                    if model.calendarLoading { ProgressView().controlSize(.small) }
                }
                // 周 / 月视图：小结条在标题右边（点一下跳到洞察，范围 7 / 30 天）。标题保持原样；放不下时小结条先压缩，再整条收起
                if model.calendarMode == .week {
                    CalRangeSummaryBar(days: AppModel.weekDays(of: model.calendarDay), label: "本周", scope: 7)
                } else if model.calendarMode == .month {
                    CalRangeSummaryBar(days: grid.filter { inMonth($0) }, label: "本月", scope: 30)
                }
                HStack(spacing: 2) {
                    Button { model.stepCalendar(-1) } label: { Image(systemName: "chevron.left").frame(width: 24, height: 24) }
                    Button(todayLabel) { model.calendarToday() }
                        .lineLimit(1).fixedSize()
                        .padding(.horizontal, 6)
                    Button { model.stepCalendar(1) } label: { Image(systemName: "chevron.right").frame(width: 24, height: 24) }
                }
                .buttonStyle(.plain)
                .padding(.horizontal, 6).padding(.vertical, 3)
                .glassCapsule()
                .fixedSize()
            }
            // 日视图：标题下面一行，左边星期、右边农历（干支年 + 月日）
            if model.calendarMode == .day {
                HStack {
                    Text(fullWeekday(model.calendarDay)).font(.title3).foregroundStyle(.secondary)
                    Spacer()
                    Text(LunarCalendar.yearAndDay(model.calendarDay)).font(.title3).foregroundStyle(.secondary)
                }
            }
        }
    }

    /// 「第 49 周 / 共 53 周」：按 ISO 周历（周一起，含 1 月 4 日的那周是第 1 周），和日历的周一起始一致
    private func weekOfYearText(_ day: String) -> String {
        guard let d = Day.parse(day) else { return "" }
        var iso = Calendar(identifier: .iso8601)
        iso.timeZone = Day.cal.timeZone
        let n = iso.component(.weekOfYear, from: d)
        let y = iso.component(.yearForWeekOfYear, from: d)
        // 12 月 28 日一定在这个 ISO 年的最后一周
        let total = Day.parse("\(y)-12-28").map { iso.component(.weekOfYear, from: $0) } ?? 52
        return "第 \(n) 周 / 共 \(total) 周"
    }

    private func fullWeekday(_ day: String) -> String {
        guard let d = Day.parse(day) else { return "" }
        return "星期" + ["日", "一", "二", "三", "四", "五", "六"][max(0, Day.cal.component(.weekday, from: d) - 1)]
    }

    private var weekdayRow: some View {
        HStack(spacing: 0) {
            ForEach(Array(weekdays.enumerated()), id: \.offset) { i, w in
                Text(w)
                    .font(.system(size: 12))
                    .foregroundStyle(i >= 5 ? Color.secondary.opacity(0.7) : Color.primary)
                    .frame(maxWidth: .infinity, alignment: .trailing)
                    .padding(.trailing, 8)
            }
        }
        .padding(.vertical, 5)
    }

    // MARK: - 收集箱 / 逾期抽屉（原来的「待办」页并进了这里；也是拖拽改期的起点）

    private func inboxDrawer(undated: [DidaTask], overdue: [DidaTask]) -> some View {
        let tab: TrayTab = (model.trayTab == .overdue && !overdue.isEmpty) || undated.isEmpty ? .overdue : .inbox
        let source = tab == .inbox ? undated : overdue
        let q = trayQuery.trimmed.lowercased()
        let list = trayFiltered(source, query: q)
        let open = model.trayExpanded
        return VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 10) {
                if !undated.isEmpty { trayTab("收集箱", undated.count, on: tab == .inbox, tint: Brand.orange) { model.trayTab = .inbox } }
                if !overdue.isEmpty { trayTab("逾期", overdue.count, on: tab == .overdue, tint: .red) { model.trayTab = .overdue } }
                Spacer(minLength: 8)
                if open {
                    trayFilterMenu(source)
                    HStack(spacing: 5) {
                        Image(systemName: "magnifyingglass").font(.system(size: 11)).foregroundStyle(.tertiary)
                        TextField("筛选", text: $trayQuery).textFieldStyle(.plain).font(.callout)
                    }
                    .padding(.horizontal, 8).frame(width: 150, height: 24)
                    .background(Color.primary.opacity(0.06), in: Capsule())
                    if tab == .overdue {
                        Button("全部改到今天") { Task { await model.moveToToday(overdue) } }
                            .buttonStyle(.link).font(.callout).disabled(model.scheduling)
                    }
                } else {
                    Text("拖到日期格子里安排").font(.caption).foregroundStyle(.secondary)
                }
                Image(systemName: open ? "chevron.down" : "chevron.up")
                    .font(.system(size: 11, weight: .semibold)).foregroundStyle(.secondary).frame(width: 22, height: 22)
                    .contentShape(Rectangle())
            }
            .padding(.horizontal, 16).padding(.vertical, 8)
            .contentShape(Rectangle())
            .onTapGesture { withAnimation(.easeOut(duration: 0.18)) { model.trayExpanded.toggle() } }

            if open {
                Divider()
                if list.isEmpty {
                    Text(q.isEmpty ? "没有待办" : "没有匹配的待办").font(.callout).foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity, minHeight: 96)
                } else {
                    ScrollView {
                        LazyVStack(spacing: 0) {
                            ForEach(list) { t in
                                TaskRow(task: t, overdue: tab == .overdue, showDate: tab == .overdue)
                                    .padding(.horizontal, 16).padding(.vertical, 5)
                                    .modifier(DraggableWhenOpen(task: t))
                                    .contextMenu { TaskContextMenu(task: t) }
                                Divider().padding(.leading, 44)
                            }
                        }
                    }
                    .frame(height: min(CGFloat(list.count) * 46 + 4, 260))
                }
            } else {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 8) {
                        ForEach(list) { t in
                            HStack(spacing: 6) {
                                Circle().fill(CalendarPalette.color(t)).frame(width: 8, height: 8)
                                Text(t.cleanTitle).font(.system(size: 12, weight: .semibold)).lineLimit(1)
                            }
                            .padding(.horizontal, 12).padding(.vertical, 6)
                            .frame(maxWidth: 190)
                            .background(Color.primary.opacity(0.07), in: Capsule())
                            .calHover(.page(.task(t)))
                            .draggable(t.id)
                            .onTapGesture { model.openTask(t) }
                            .contextMenu { TaskContextMenu(task: t) }
                        }
                    }
                    .padding(.horizontal, 16)
                }
                .padding(.bottom, 10)
            }
        }
        .background(.bar)
    }

    private var trayFilterCount: Int { (trayScope != 0 ? 1 : 0) + (trayTag.isEmpty ? 0 : 1) + (trayProject.isEmpty ? 0 : 1) }

    private func trayFiltered(_ source: [DidaTask], query q: String) -> [DidaTask] {
        var list = source
        if !q.isEmpty { list = list.filter { $0.title.lowercased().contains(q) || $0.tags.contains { $0.lowercased().contains(q) } } }
        if trayScope == 1 { list = list.filter { SjzTasks.owns($0.id) } }
        if trayScope == 2 { list = list.filter { !SjzTasks.owns($0.id) } }
        if !trayTag.isEmpty { list = list.filter { $0.tags.contains(trayTag) } }
        if !trayProject.isEmpty { list = list.filter { $0.projectId == trayProject } }
        switch traySort {
        case 1: list.sort { ($0.createdAt ?? 0) > ($1.createdAt ?? 0) }
        case 2: list.sort { $0.priority > $1.priority }
        case 3: list.sort { $0.cleanTitle.localizedCompare($1.cleanTitle) == .orderedAscending }
        default: break
        }
        return list
    }

    /// 筛选菜单：来源（结审 / 非结审）、标签、所属清单 / 项目、排序
    private func trayFilterMenu(_ source: [DidaTask]) -> some View {
        let tags = Array(Set(source.flatMap(\.tags).filter { $0 != "结审" })).sorted()
        let projects = Array(Set(source.map(\.projectId))).sorted { (model.overview?.projectName($0) ?? $0) < (model.overview?.projectName($1) ?? $1) }
        return Menu {
            Picker("来源", selection: $trayScope) {
                Text("全部").tag(0)
                Text("仅结审").tag(1)
                Text("仅非结审").tag(2)
            }
            .pickerStyle(.inline)
            if !tags.isEmpty {
                Picker("标签", selection: $trayTag) {
                    Text("全部标签").tag("")
                    ForEach(tags, id: \.self) { Text("#" + $0).tag($0) }
                }
            }
            if projects.count > 1 {
                Picker("清单 / 项目", selection: $trayProject) {
                    Text("全部清单").tag("")
                    ForEach(projects, id: \.self) { Text(model.overview?.projectName($0) ?? $0).tag($0) }
                }
            }
            Picker("排序", selection: $traySort) {
                Text("默认").tag(0)
                Text("最新创建").tag(1)
                Text("优先级").tag(2)
                Text("名称").tag(3)
            }
            if trayFilterCount > 0 || traySort != 0 {
                Divider()
                Button("清除筛选") { trayScope = 0; trayTag = ""; trayProject = ""; traySort = 0 }
            }
        } label: {
            HStack(spacing: 4) {
                Image(systemName: trayFilterCount > 0 || traySort != 0 ? "line.3.horizontal.decrease.circle.fill" : "line.3.horizontal.decrease.circle")
                if trayFilterCount > 0 { Text("\(trayFilterCount)").font(.system(size: 11, weight: .bold)) }
            }
            .foregroundStyle(trayFilterCount > 0 || traySort != 0 ? Brand.orange : Color.secondary)
        }
        .menuStyle(.borderlessButton).menuIndicator(.hidden)
        .fixedSize()
        .help("按来源 / 标签 / 清单筛选，或换排序")
    }

    private func trayTab(_ title: String, _ count: Int, on: Bool, tint: Color, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 6) {
                Text(title).font(.subheadline.weight(on ? .heavy : .semibold)).foregroundStyle(on ? Color.primary : Color.secondary)
                Text("\(count)").font(.caption.weight(.bold)).foregroundStyle(on ? tint : Color.secondary)
                    .padding(.horizontal, 8).padding(.vertical, 1)
                    .background(tint.opacity(on ? 0.18 : 0.08), in: Capsule())
            }
        }
        .buttonStyle(.plain)
    }
}

/// 日历底部抽屉的页签
enum TrayTab: String { case inbox, overdue }

/// 没做完的任务才能拖
struct DraggableWhenOpen: ViewModifier {
    let task: DidaTask
    func body(content: Content) -> some View {
        if task.done { content } else { content.draggable(task.id) }
    }
}

// MARK: - 配色（和安卓端 `chipColor` 一致：同一个清单的任务颜色一致）

enum CalendarPalette {
    static let colors: [Color] = [
        Color(red: 0xE8 / 255, green: 0x79 / 255, blue: 0x4A / 255), Color(red: 0x3F / 255, green: 0xA3 / 255, blue: 0x7C / 255),
        Color(red: 0x5B / 255, green: 0x8D / 255, blue: 0xEF / 255), Color(red: 0x9B / 255, green: 0x7B / 255, blue: 0xE0 / 255),
        Color(red: 0xE8 / 255, green: 0x6F / 255, blue: 0x9A / 255), Color(red: 0x2F / 255, green: 0xAF / 255, blue: 0xC0 / 255),
        Color(red: 0xD9 / 255, green: 0xA5 / 255, blue: 0x2B / 255), Color(red: 0x8A / 255, green: 0x9A / 255, blue: 0x5B / 255),
    ]

    /// Java `String.hashCode()`，让颜色和安卓端一一对应
    private static func javaHash(_ s: String) -> Int32 {
        var h: Int32 = 0
        for u in s.utf16 { h = h &* 31 &+ Int32(u) }
        return h
    }

    static func color(_ t: DidaTask) -> Color { color(projectId: t.projectId) }

    static func color(projectId: String) -> Color {
        let h = Int(javaHash(projectId))
        return colors[((h % colors.count) + colors.count) % colors.count]
    }
}

// MARK: - 一格

private struct DayCell: View, Equatable {
    @EnvironmentObject var model: AppModel
    let day: String
    let inMonth: Bool
    let selected: Bool
    let weekend: Bool
    let height: CGFloat
    let tasks: [DidaTask]
    let sjz: [SjzCalItem]
    let noteCount: Int
    let holiday: HolidayEntry?
    let holidayPrev: HolidayEntry?
    let holidayNext: HolidayEntry?
    let dropping: Bool
    /// 正在拖动框选的范围里（月视图拖动多天新建跨天待办）
    let inRange: Bool
    /// 这一天的渲染图（底色 + 底边构成条）
    let mix: DayMix
    /// 这一格上方为跨天横条留出的行数（只算盖住这一格的条；日期行下面，每条 18pt）
    let spanLanes: Int

    /// 只有格子自己的数据变了才重新生成内容：拖窗口 / 展开侧边栏时只是格子尺寸变，不用把 42 个格子的内容全部重算
    static func == (a: DayCell, b: DayCell) -> Bool {
        a.day == b.day && a.inMonth == b.inMonth && a.selected == b.selected && a.weekend == b.weekend
            && a.height == b.height && a.noteCount == b.noteCount && a.dropping == b.dropping && a.inRange == b.inRange
            && a.holiday == b.holiday && a.holidayPrev == b.holidayPrev && a.holidayNext == b.holidayNext
            && a.tasks == b.tasks && a.sjz == b.sjz && a.spanLanes == b.spanLanes && a.mix == b.mix
    }

    private var isToday: Bool { day == Day.today() }
    private var info: DayInfo { DayInfo.of(day, holiday: holiday) }
    private var dayNum: Int { Int(day.suffix(2)) ?? 0 }
    private var monthNum: Int { Int(day.dropFirst(5).prefix(2)) ?? 0 }

    /// 日期文字：每月 1 号带月份（和系统日历一致）
    private var numberText: String { dayNum == 1 ? "\(monthNum)月1日" : "\(dayNum)日" }

    /// 除了日期行和横条，每格还能放几条（节假日条、任务色块、结审事项、笔记数各占一行）
    private var capacity: Int { max(Int((height - 30 - (mix.isEmpty ? 0 : 6) - CGFloat(spanLanes) * 18) / 18), 0) }

    private var fade: Double { inMonth ? 1 : 0.62 }

    private struct Item: Identifiable {
        enum Kind { case holiday, task(DidaTask), sjz(SjzGroup), notes(Int) }
        let id: String
        let kind: Kind
    }

    private var items: [Item] {
        var out: [Item] = []
        if holiday != nil { out.append(Item(id: "h", kind: .holiday)) }
        for t in tasks { out.append(Item(id: t.id, kind: .task(t))) }
        if noteCount > 0 { out.append(Item(id: "n", kind: .notes(noteCount))) }
        for g in SjzGroup.groups(sjz) { out.append(Item(id: g.id, kind: .sjz(g))) }
        return out
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            header
            listContent
            Spacer(minLength: 0)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .background(cellFill)
        .background { if !mix.isEmpty { DayMixBackground(mix: mix, fade: inMonth ? 1 : 0.4) } }
        .overlay(alignment: .bottom) {
            if !mix.isEmpty { DayMixBar(mix: mix).padding(.horizontal, 6).padding(.bottom, 3).opacity(inMonth ? 1 : 0.5) }
        }
        .help(mix.summary)
        .overlay(Rectangle().strokeBorder(Color.primary.opacity(0.09), lineWidth: 0.5).allowsHitTesting(false))
        .overlay {
            if selected {
                Rectangle().strokeBorder(Brand.orange, lineWidth: 1.5).allowsHitTesting(false)
            }
        }
        .clipped()
        .contentShape(Rectangle())
    }

    /// 日期行：固定 22pt 高，跨天横条按这个高度对位
    private var header: some View {
        // 放得下就「农历 / 节日 + 日期」，放不下只留日期（日期永远不换行，不被挤掉）
        ViewThatFits(in: .horizontal) {
            HStack(alignment: .firstTextBaseline, spacing: 4) {
                labelText
                Spacer(minLength: 0)
                numberView
            }
            if info.highlight {
                // 节日 / 节气名放不下时退回普通的农历日（和系统日历一样：「廿一10月1日」）
                HStack(alignment: .firstTextBaseline, spacing: 4) {
                    Text(LunarCalendar.dayText(LunarCalendar.of(day)))
                        .font(.system(size: 11)).foregroundStyle(Color.secondary.opacity(fade)).lineLimit(1)
                    Spacer(minLength: 0)
                    numberView
                }
            }
            HStack(alignment: .firstTextBaseline, spacing: 4) {
                Spacer(minLength: 0)
                numberView
            }
        }
        .padding(.horizontal, 6)
        .padding(.top, 4)
        .frame(height: 22, alignment: .top)
    }

    @ViewBuilder private var listContent: some View {
        let all = items
        // 放不下时：最后一行里「内容 + N」并排（不再单独占一行，免得空间只够一行时一条内容都看不到）
        let shown = all.count <= capacity ? all : Array(all.prefix(max(capacity, 0)))
        let hidden = all.count - shown.count
        if spanLanes > 0 { Color.clear.frame(height: CGFloat(spanLanes) * 18 - 2) }
        ForEach(shown) { item in
            let isLast = item.id == shown.last?.id
            HStack(spacing: 2) {
                switch item.kind {
                case .holiday: holidayBar
                case let .task(t): chip(t)
                case let .sjz(g): SjzCountChip(group: g, fade: fade)
                case let .notes(n): notesChip(n)
                }
                if isLast, hidden > 0 { moreLabel(hidden).padding(.trailing, 8) }
            }
        }
        if shown.isEmpty, hidden > 0 { moreLabel(hidden).padding(.horizontal, 6) }
    }

    private func moreLabel(_ n: Int) -> some View {
        Text("+\(n)")
            .font(.system(size: 10, weight: .heavy))
            .foregroundStyle(Color.primary.opacity(0.6 * fade))
            .fixedSize()
    }

    private var labelText: some View {
        Text(info.label)
            .font(.system(size: 11))
            .foregroundStyle((info.highlight ? Brand.orangeDeep : Color.secondary).opacity(fade))
            .lineLimit(1)
    }

    private var numberView: some View {
        Text(numberText)
            .font(.system(size: 13, weight: .medium))
            .foregroundStyle(numberColor)
            .lineLimit(1)
            .padding(.horizontal, isToday ? 6 : 0)
            .padding(.vertical, isToday ? 1 : 0)
            .background(isToday ? Color.red : .clear, in: Capsule())
    }

    private var numberColor: Color {
        if isToday { return .white }
        if weekend { return Color.primary.opacity(0.55 * fade) }
        return Color.primary.opacity(fade)
    }

    /// 底色：拖动落点 > 选中 > 周末（有渲染图时周末不再另外铺灰）
    private var cellFill: Color {
        if dropping { return Brand.orange.opacity(0.28) }
        if inRange { return Brand.orange.opacity(0.22) }
        if selected { return Brand.orange.opacity(0.10) }
        if weekend { return Color.primary.opacity(inMonth ? 0.045 : 0.025) }
        return Color.clear
    }

    // 节假日整条标出：同一个假期连续的几天连成一条，只在起点（或每行第一格）写名字
    private var holidayBar: some View {
        let h = holiday!
        let startsHere = holidayPrev != h
        let endsHere = holidayNext != h
        let tone = Color(red: 0.12, green: 0.55, blue: 0.86)
        let label = h.name + (h.off ? "（休）" : "（班）")
        return HStack(spacing: 4) {
            if startsHere {
                Image(systemName: "star.circle.fill").font(.system(size: 11)).foregroundStyle(tone)
                Text(label).font(.system(size: 11)).foregroundStyle(tone.opacity(0.95)).lineLimit(1)
            }
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 3)
        .frame(height: 16)
        .background(
            tone.opacity(0.20 * fade),
            in: UnevenRoundedRectangle(topLeadingRadius: startsHere ? 8 : 0, bottomLeadingRadius: startsHere ? 8 : 0,
                                       bottomTrailingRadius: endsHere ? 8 : 0, topTrailingRadius: endsHere ? 8 : 0)
        )
        .padding(.leading, startsHere ? 4 : 0)
        .padding(.trailing, endsHere ? 4 : 0)
    }

    private func chip(_ t: DidaTask) -> some View {
        Text(t.cleanTitle)
            .font(.system(size: 11))
            .lineLimit(1)
            .strikethrough(t.done)
            .foregroundStyle(t.done ? Color.secondary : Color.primary)
            .padding(.horizontal, 5)
            .frame(maxWidth: .infinity, alignment: .leading)
            .frame(height: 16)
            .background(CalendarPalette.color(t).opacity((t.done ? 0.12 : 0.26) * fade), in: RoundedRectangle(cornerRadius: 4, style: .continuous))
            .padding(.horizontal, 4)
            .opacity(fade)
            .modifier(DraggableWhenOpen(task: t))
            .onTapGesture { model.openTask(t) }
            .calHover(.page(.task(t)))
            .contextMenu { TaskContextMenu(task: t) }
    }

    private func notesChip(_ n: Int) -> some View {
        HStack(spacing: 4) {
            Image(systemName: "triangle.fill").font(.system(size: 7)).foregroundStyle(Color.primary)
            Text("\(n) 条笔记").font(.system(size: 11))
        }
        .foregroundStyle(.secondary)
        .padding(.horizontal, 5)
        .frame(maxWidth: .infinity, alignment: .leading)
        .frame(height: 14)
        .padding(.horizontal, 4)
        .opacity(fade)
    }
}

// MARK: - 右侧面板：新建草稿 > 选中那一天的时间河（有搜索结果时显示搜索结果）

private struct CalendarSide: View {
    @EnvironmentObject var model: AppModel

    var body: some View {
        if model.calendarDraft != nil {
            CalendarDraftPanel()
        } else {
            CalendarDayPanel()
        }
    }
}

/// 拿到所在的窗口（空格预览只在日历所在的主窗口里响应）
final class WindowRef { weak var window: NSWindow? }

/// 选中那一天的时间河：日记、笔记、待办按时间排在一条线上。单击选中，空格预览，双击弹出完整页面
private struct CalendarDayPanel: View {
    @EnvironmentObject var model: AppModel
    /// 读回新的 Daily Note 后 +1，让面板重画（数据本身放在 model.calendarDailyCache 里，切页面不丢）
    @State private var dailyRev = 0

    private var day: String { model.calendarDay }

    private struct LoadKey: Equatable { let day: String; let tick: Int; let on: Bool }

    var body: some View {
        Group {
            if model.searchResults != nil { searchPanel } else { dayPanel }
        }
        .task(id: LoadKey(day: day, tick: model.calendarLoadTick, on: model.hasIdeashell)) { await loadDaily() }
    }

    private func loadDaily() async {
        let d = day
        guard model.hasIdeashell else {
            model.calendarDailyCache[d] = nil
            dailyRev += 1
            return
        }
        // 缓存里有、日历没有新读过、而且刚读过：不再请求；否则也是先用缓存画着，后台悄悄校对
        if let c = model.calendarDailyCache[d], c.tick == model.calendarLoadTick, Date().timeIntervalSince(c.at) < 30 { return }
        let tick = model.calendarLoadTick
        // 读失败就留着旧的，不清空
        guard let r = try? await model.daily.days(from: d, to: d) else { return }
        let fresh = r[d]
        let changed = model.calendarDailyCache[d]?.day != fresh
        model.calendarDailyCache[d] = (fresh, tick, Date())
        if changed, d == day { dailyRev += 1 }
    }

    private var bucket: DayBucket {
        _ = dailyRev
        let daily = model.calendarDailyCache[day]?.day
        let entries = daily?.entries ?? []
        let dailyId = entries.isEmpty ? nil : daily?.noteId
        let notes = model.calPlainNotes(on: day)
            .filter { $0.id != dailyId }
            .sorted { ($0.createdAt ?? "") > ($1.createdAt ?? "") }
        return DayBucket(date: day, notes: notes, todos: model.calendarTasks(on: day), daily: entries, dailyNoteId: dailyId)
    }

    private var panelTitle: String {
        guard let d = Day.parse(day) else { return day }
        let c = Day.cal.dateComponents([.month, .day, .weekday], from: d)
        let w = ["日", "一", "二", "三", "四", "五", "六"][max(0, (c.weekday ?? 1) - 1)]
        return "\(c.month ?? 0)月\(c.day ?? 0)日 周\(w)"
    }

    private var dayPanel: some View {
        let b = bucket
        let info = DayInfo.of(day, holiday: model.holidays[day])
        let sjzItems = model.calSjzItems(on: day)
        let fm = model.focusMinutes(on: day)
        // 面板底部的构成条：这一天都有哪些内容（日记 / 待办 / 笔记 / 结审各类 / 专注 / 结审工作时间）
        let mixParts = DayMix.make(daily: b.daily.count, tasks: b.todos.count, notes: b.notes.count, sjz: sjzItems,
                                   focusMin: fm.focus, stickyMin: fm.sticky,
                                   readMin: ReadingLog.shared.minutes(on: day)).parts
        // 这天正好处在某条横条的中间（开始日 ≤ 这天 < 结束日）：结束那天另有一条，中间这几天在这里列出「进行中」
        let ongoing = model.calBars().filter { $0.start <= day && $0.end > day }
        let empty = b.notes.isEmpty && b.todos.isEmpty && b.daily.isEmpty && sjzItems.isEmpty && ongoing.isEmpty
        let reads = ReadingLog.shared.entries(on: day)
        return VStack(spacing: 0) {
        ScrollView {
            VStack(alignment: .leading, spacing: 12) {
                HStack(alignment: .top) {
                    HStack(alignment: .firstTextBaseline, spacing: 8) {
                        Text(panelTitle + (day == Day.today() ? " · 今天" : "")).font(.title2.bold())
                        Text(info.detail()).font(.callout).foregroundStyle(.secondary).lineLimit(1)
                    }
                    Spacer(minLength: 4)
                    Menu {
                        Button("复制这天为日报") { Task { await copyReport([day], label: Day.label(day)) } }
                        Button("复制本周为周报") { Task { await copyReport(AppModel.weekDays(of: day), label: "本周") } }
                            .disabled(model.calendarMode == .day)
                        Divider()
                        Button("刷新") { Task { await model.loadCalendar(); await model.loadSjzCalendar(force: true) } }
                    } label: {
                        Image(systemName: "ellipsis.circle").font(.system(size: 15)).foregroundStyle(.secondary)
                    }
                    .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize()
                    .help("复制日报 / 周报、刷新")
                }
                if !model.hasDida && !model.hasIdeashell {
                    Text("填写凭证后显示").foregroundStyle(.tertiary)
                } else if empty && reads.isEmpty {
                    Text(model.calendarLoading ? "加载中…" : "这天没有记录").foregroundStyle(.secondary).padding(.top, 4)
                } else {
                    // 这天读了什么、读了多久：放在最上面当鼓励
                    if !reads.isEmpty { ReadingDayCard(entries: reads) }
                    // 结审事项、进行中的跨天事项和日记 / 笔记 / 待办排在同一条时间线上
                    if !empty { DayRiverList(day: b, sjz: sjzItems, ongoing: ongoing) }
                }
            }
            .padding(.horizontal, 16).padding(.vertical, 16)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        if !mixParts.isEmpty {
            DayMixStrip(parts: mixParts)
        }
        }
    }

    /// 语义搜索结果：替换当天的时间河
    private var searchPanel: some View {
        let results = model.searchResults ?? []
        return ScrollView {
            VStack(alignment: .leading, spacing: 8) {
                HStack {
                    Text("搜索「\(model.searchQuery)」· \(results.count) 条").font(.callout.weight(.semibold)).lineLimit(1)
                    if model.searching { ProgressView().controlSize(.small) }
                    Spacer()
                    Button("退出搜索") { model.clearSearch() }.buttonStyle(.link)
                }
                if results.isEmpty { Text("没有找到相关笔记").foregroundStyle(.secondary).padding(.top, 4) }
                ForEach(results) { n in
                    PaneSelection(pane: model.calPane, match: { $0.isNote(n.id) }) { selected in
                        NoteRow(note: n, showDay: true)
                            .padding(.horizontal, 10).padding(.vertical, 4)
                            .background(selected ? Brand.orange.opacity(0.14) : Color.clear, in: RoundedRectangle(cornerRadius: 8))
                            .contentShape(Rectangle())
                            .onTapGesture { model.riverSelect(.note(NoteRef(id: n.id, fallbackTitle: n.title))) }
                            .simultaneousGesture(TapGesture(count: 2).onEnded { model.openNote(n.id, title: n.title) })
                    }
                }
            }
            .padding(16)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    /// 复制成可直接贴进日报 / 周报的 Markdown（范围内日历已经读过的待办、笔记，加上这几天的 Daily Note）
    private func copyReport(_ days: [String], label: String) async {
        guard let from = days.first, let to = days.last else { return }
        let dailyMap = (try? await model.daily.days(from: from, to: to)) ?? [:]
        let tasks = days.flatMap { model.calendarTasks(on: $0) }
        let notes = days.flatMap { model.calendarNotes[$0] ?? [] }
        let data = TimelineData.build(from: from, to: to, notes: notes, tasks: tasks, truncated: false, todoNote: nil, daily: dailyMap)
        model.copy(data.report(label: label))
        model.showNotice("已复制，可直接贴进日报 / 周报")
    }
}

/// 双击时间轴后右侧的新建表单（参考系统日历的「新建日程」面板）：标题、日期时间、优先级，确认才真正写入滴答
private struct CalendarDraftPanel: View {
    @EnvironmentObject var model: AppModel
    @FocusState private var titleFocused: Bool
    @State private var saving = false

    private var draft: CalendarDraft { model.calendarDraft ?? CalendarDraft(date: Day.today(), time: nil) }

    private func binding<T>(_ kp: WritableKeyPath<CalendarDraft, T>) -> Binding<T> {
        Binding(get: { draft[keyPath: kp] }, set: { v in model.calendarDraft?[keyPath: kp] = v })
    }

    private var dateBinding: Binding<Date> {
        Binding(get: { Day.parse(draft.date) ?? Date() }, set: { v in
            let d = Day.string(v)
            model.calendarDraft?.date = d
            if let e = model.calendarDraft?.endDate, e <= d { model.calendarDraft?.endDate = Day.add(d, days: 1) }
        })
    }

    private var endDateBinding: Binding<Date> {
        Binding(get: { Day.parse(draft.endDate ?? draft.date) ?? Date() }, set: { model.calendarDraft?.endDate = Day.string($0) })
    }

    private var timeBinding: Binding<Date> {
        Binding(get: {
            let p = (draft.time ?? "09:00").split(separator: ":").compactMap { Int($0) }
            return Day.cal.date(bySettingHour: p.first ?? 9, minute: p.count > 1 ? p[1] : 0, second: 0, of: Date()) ?? Date()
        }, set: { d in
            let c = Day.cal.dateComponents([.hour, .minute], from: d)
            model.calendarDraft?.time = String(format: "%02d:%02d", c.hour ?? 0, c.minute ?? 0)
        })
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 12) {
                HStack {
                    Text("新建待办").font(.callout.weight(.semibold)).foregroundStyle(.secondary)
                    Spacer()
                    Button { model.cancelCalendarDraft() } label: { Image(systemName: "xmark") }
                        .buttonStyle(.borderless).help("取消（Esc）")
                }

                // 标题：左边一条橙色竖线，和轴上的色块呼应
                HStack(spacing: 10) {
                    RoundedRectangle(cornerRadius: 2).fill(Brand.orange).frame(width: 4)
                    TextField("待办标题", text: binding(\.title), axis: .vertical)
                        .textFieldStyle(.plain).font(.title3.weight(.semibold))
                        .lineLimit(1 ... 3)
                        .focused($titleFocused)
                        .onSubmit { commit() }
                }
                .padding(.horizontal, 12).padding(.vertical, 10)
                .fixedSize(horizontal: false, vertical: true)
                .glassCard(radius: 12)

                VStack(alignment: .leading, spacing: 10) {
                    HStack {
                        Image(systemName: "calendar").foregroundStyle(.secondary).frame(width: 20)
                        DatePicker("", selection: dateBinding, in: (Day.parse(Day.today()) ?? Date())..., displayedComponents: .date)
                            .labelsHidden()
                        if draft.endDate != nil {
                            Image(systemName: "arrow.right").font(.caption).foregroundStyle(.secondary)
                            DatePicker("", selection: endDateBinding, in: (Day.parse(draft.date) ?? Date())..., displayedComponents: .date)
                                .labelsHidden()
                        }
                        Spacer(minLength: 0)
                    }
                    HStack {
                        Image(systemName: "arrow.left.and.right").foregroundStyle(.secondary).frame(width: 20)
                        Toggle("跨天", isOn: Binding(
                            get: { draft.endDate != nil },
                            set: { model.calendarDraft?.endDate = $0 ? Day.add(draft.date, days: 1) : nil }
                        ))
                        .toggleStyle(.switch).controlSize(.small)
                        Spacer(minLength: 0)
                    }
                    HStack {
                        Image(systemName: "clock").foregroundStyle(.secondary).frame(width: 20)
                        Toggle("具体时间", isOn: Binding(
                            get: { draft.time != nil },
                            set: { model.calendarDraft?.time = $0 ? "09:00" : nil }
                        ))
                        .toggleStyle(.switch).controlSize(.small)
                        Spacer(minLength: 0)
                        if draft.time != nil {
                            DatePicker("", selection: timeBinding, displayedComponents: .hourAndMinute).labelsHidden()
                        }
                    }
                    HStack {
                        Image(systemName: "flag").foregroundStyle(.secondary).frame(width: 20)
                        Picker("", selection: binding(\.priority)) {
                            Text("无").tag(0)
                            Text("低").tag(1)
                            Text("中").tag(3)
                            Text("高").tag(5)
                        }
                        .pickerStyle(.segmented).labelsHidden()
                    }
                }
                .padding(12)
                .glassCard(radius: 12)

                HStack(spacing: 10) {
                    Spacer()
                    Button("取消") { model.cancelCalendarDraft() }
                        .keyboardShortcut(.cancelAction)
                    Button { commit() } label: {
                        if saving { ProgressView().controlSize(.small) } else { Text("添加") }
                    }
                    .buttonStyle(.borderedProminent).tint(Brand.orange)
                    .disabled(saving || draft.title.trimmed.isEmpty)
                }
                Text("在时间轴上双击空白处新建，或在月视图里拖动框选多天；标题填好后回车即可添加").font(.caption).foregroundStyle(.tertiary)
            }
            .padding(16)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .onAppear { titleFocused = true }
    }

    private func commit() {
        guard !saving else { return }
        saving = true
        Task {
            _ = await model.commitCalendarDraft()
            saving = false
        }
    }
}


/// 标题行：[标题] [小结条（可选）] ……… [翻页按钮]。标题和翻页按钮保持原大小；小结条用剩下的空间（最小能缩到只剩「本周小结」），再放不下就整条收起
private struct HeaderRow: Layout {
    var spacing: CGFloat = 10

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let h = subviews.map { $0.sizeThatFits(.unspecified).height }.max() ?? 0
        return CGSize(width: proposal.width ?? 600, height: h)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        guard let title = subviews.first, let nav = subviews.last else { return }
        let nSize = nav.sizeThatFits(.unspecified)
        let tIdeal = title.sizeThatFits(.unspecified)
        let room = bounds.width - nSize.width - spacing
        // 标题放不下整行时才缩（字号）
        let tW = min(tIdeal.width, max(room, 0))
        title.place(at: CGPoint(x: bounds.minX, y: bounds.midY), anchor: .leading, proposal: ProposedViewSize(width: tW, height: tIdeal.height))
        nav.place(at: CGPoint(x: bounds.maxX, y: bounds.midY), anchor: .trailing, proposal: ProposedViewSize(nSize))
        if subviews.count == 3 {
            let bar = subviews[1]
            let avail = room - tW - spacing
            let minW = bar.sizeThatFits(.zero).width
            if avail >= minW {
                let w = min(bar.sizeThatFits(.unspecified).width, avail)
                bar.place(at: CGPoint(x: bounds.minX + tW + spacing, y: bounds.midY), anchor: .leading,
                          proposal: ProposedViewSize(width: w, height: nil))
            } else {
                bar.place(at: CGPoint(x: bounds.maxX + 3000, y: bounds.midY), anchor: .leading, proposal: ProposedViewSize(width: minW, height: nil))
            }
        }
    }
}
