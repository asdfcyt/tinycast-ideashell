import AppKit
import SwiftUI

/// 日历的四种视图（和系统日历一样：日 / 周 / 月 / 年）
enum CalendarMode: String, CaseIterable, Identifiable {
    case day = "日", week = "周", month = "月", year = "年"
    var id: String { rawValue }
}

// MARK: - 日 / 周：按小时排开的时间格

/// 日视图 = 一列，周视图 = 七列。上面是「全天」（没有具体时间的待办、节假日、笔记数），下面是 24 小时的格子，
/// 有具体时间的待办按时间点落在格子里（同一时段撞车的并排）。双击格子里的空白处（和系统日历一样），在那一天、那个时间（按 15 分钟取整）新建待办：
/// 轴上先出现一块「新建待办」，右侧面板填标题再确认。单击待办在右侧展开详情。拖动待办到别的日子的列里可以改期（保留时间点）。
struct HourGridView: View {
    @EnvironmentObject var model: AppModel
    let days: [String]

    @State private var dropTarget: String?
    /// 读回 Daily Note 后 +1，让格子重画（数据放在 model.calendarDailyCache 里）
    @State private var dailyRev = 0
    private struct DailyKey: Equatable { let days: [String]; let tick: Int; let on: Bool }
    /// 鼠标在时间轴里最后停的位置（右键「在这里新建」用）。放在引用对象里：鼠标一动就写，不触发界面刷新
    @State private var hover = HoverBox()
    private final class HoverBox { var y: CGFloat = 0 }

    /// 时间格（可滚动区域）实际的内容宽度：顶上的日期行 / 全天行用同样的宽度，列才对得齐（滚动条会占掉一部分宽度）
    @State private var gridW: CGFloat = 0
    private struct GridWidthKey: PreferenceKey {
        static let defaultValue: CGFloat = 0
        static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) { value = max(value, nextValue()) }
    }

    private let rowH: CGFloat = 52
    private let gutter: CGFloat = 46
    /// 待办没有时长，画成 45 分钟高的色块
    private let blockMinutes = 45

    var body: some View {
        VStack(spacing: 0) {
            if days.count > 1 {
                dayHeaders.frame(width: gridW > 0 ? gridW : nil).frame(maxWidth: .infinity, alignment: .leading)
                Divider()
            }
            // 全天行里的分隔线（Divider）会抢高度：按内容的高度固定，别让它把时间格挤到下面去
            allDayRow.fixedSize(horizontal: false, vertical: true)
                .frame(width: gridW > 0 ? gridW : nil).frame(maxWidth: .infinity, alignment: .leading)
            Divider()
            ScrollViewReader { proxy in
                ScrollView {
                    HStack(alignment: .top, spacing: 0) {
                        hourLabels.frame(width: gutter)
                        ForEach(days, id: \.self) { d in
                            column(d)
                            if d != days.last { Divider() }
                        }
                    }
                    .frame(height: rowH * 24)
                    .background(GeometryReader { g in Color.clear.preference(key: GridWidthKey.self, value: g.size.width) })
                    // 底部留一点空：最后一个小时的块不会贴着下面的收集箱
                    .padding(.bottom, 28)
                }
                .onPreferenceChange(GridWidthKey.self) { gridW = $0 }
                .onAppear { proxy.scrollTo(startHour, anchor: .top) }
                .onChange(of: days) { _, _ in proxy.scrollTo(startHour, anchor: .top) }
            }
        }
        .task(id: DailyKey(days: days, tick: model.calendarLoadTick, on: model.hasIdeashell)) { await loadDaily() }
    }

    // MARK: Daily Note（带时间的记录按时间落在时间格上）

    /// 时间格右侧 / 圆点里的一条：Daily Note 的记录，或有具体时间的结审事项
    private struct StripEntry {
        let time: String
        let daily: DailyEntry?
        let sjz: SjzCalItem?
    }

    private func stripEntries(_ d: String) -> [StripEntry] {
        dailyEntries(d).map { StripEntry(time: $0.time, daily: $0, sjz: nil) }
            + model.calSjzItems(on: d).filter { !$0.clock.isEmpty }.map { StripEntry(time: $0.clock, daily: nil, sjz: $0) }
    }

    private func dailyEntries(_ d: String) -> [DailyEntry] {
        _ = dailyRev
        return (model.calendarDailyCache[d]?.day?.entries ?? []).filter { !$0.time.isEmpty }
    }

    private func loadDaily() async {
        guard model.hasIdeashell, let from = days.first, let to = days.last else { return }
        let tick = model.calendarLoadTick
        let fresh = days.allSatisfy { d in
            if let c = model.calendarDailyCache[d], c.tick == tick, Date().timeIntervalSince(c.at) < 30 { return true }
            return false
        }
        if fresh { dailyRev += 1; return }
        guard let r = try? await model.daily.days(from: from, to: to) else { return }
        var changed = false
        for d in days {
            let f = r[d]
            if model.calendarDailyCache[d]?.day != f { changed = true }
            model.calendarDailyCache[d] = (f, tick, Date())
        }
        if changed { dailyRev += 1 }
    }

    private func firstLine(_ s: String) -> String {
        s.split(separator: "\n", omittingEmptySubsequences: true).first.map(String.init) ?? s
    }

    /// 日视图右侧的 Daily Note 列：每条按时间落点；撞在一起的先放到第二列并排，两列都占着才往下顺延，不重叠
    private func dailyLabels(_ entries: [StripEntry]) -> [(entry: StripEntry, y: CGFloat, col: Int)] {
        var out: [(entry: StripEntry, y: CGFloat, col: Int)] = []
        var bottoms: [CGFloat] = [-100, -100]
        let pitch: CGFloat = 15
        for e in entries.sorted(by: { minutes($0.time) < minutes($1.time) }) {
            let want = CGFloat(minutes(e.time)) / 60 * rowH
            if let c = bottoms.firstIndex(where: { $0 <= want }) {
                out.append((entry: e, y: want, col: c)); bottoms[c] = want + pitch
            } else {
                let c = bottoms[0] <= bottoms[1] ? 0 : 1
                let y = bottoms[c]
                out.append((entry: e, y: y, col: c)); bottoms[c] = y + pitch
            }
        }
        return out
    }

    @ViewBuilder private func stripLabel(_ e: StripEntry, day: String) -> some View {
        if let d = e.daily { dailyLabel(d, day: day) } else if let s = e.sjz { sjzLabel(s) }
    }

    /// 结审事项：和日记一样的一行，小图标用事项自己的颜色；点开预览
    private func sjzLabel(_ s: SjzCalItem) -> some View {
        HStack(spacing: 5) {
            Image(systemName: s.icon).font(.system(size: 9)).foregroundStyle(s.color).frame(width: 8)
            Text(s.clock).font(.system(size: 9.5)).monospacedDigit().foregroundStyle(.secondary)
            Text(s.title).font(.system(size: 10.5)).lineLimit(1).strikethrough(s.settled)
                .foregroundStyle(s.settled ? Color.secondary : Color.primary)
        }
        .padding(.horizontal, 6)
        .frame(maxWidth: .infinity, alignment: .leading).frame(height: 14)
        .background(s.color.opacity(0.10), in: RoundedRectangle(cornerRadius: 4, style: .continuous))
        .contentShape(Rectangle())
        .onTapGesture { model.openCalItem(s) }
        .calHover(.sjz(s))
        .contextMenu { SjzCalMenu(item: s) }
        .help(s.title + "\n" + s.subtitle)
    }

    private func dailyLabel(_ e: DailyEntry, day: String) -> some View {
        HStack(spacing: 5) {
            Circle().fill(Brand.orange).frame(width: 6, height: 6)
            Text(e.time).font(.system(size: 9.5)).monospacedDigit().foregroundStyle(.secondary)
            Text(firstLine(e.text)).font(.system(size: 10.5)).lineLimit(1).strikethrough(e.struck)
                .foregroundStyle(e.struck ? Color.secondary : Color.primary)
        }
        .padding(.horizontal, 6)
        .frame(maxWidth: .infinity, alignment: .leading).frame(height: 14)
        .background(Color.primary.opacity(0.05), in: RoundedRectangle(cornerRadius: 4, style: .continuous))
        .contentShape(Rectangle())
        .onTapGesture { model.selectCalendarDay(day) }
        .help(e.text)
    }

    /// 周视图：列右边缘的小圆点，同一时段撞车的往左错开；悬停看内容，点一下选中这一天
    private func dailyDots(_ entries: [StripEntry], day: String, width: CGFloat) -> some View {
        var laneList: [(StripEntry, Int)] = []
        var recent: [(y: CGFloat, lane: Int)] = []
        for e in entries.sorted(by: { minutes($0.time) < minutes($1.time) }) {
            let y = CGFloat(minutes(e.time)) / 60 * rowH
            let used = Set(recent.filter { y - $0.y < 9 }.map(\.lane))
            var lane = 0
            while used.contains(lane) { lane += 1 }
            recent.append((y, lane))
            laneList.append((e, lane))
        }
        let lanes = laneList
        return ForEach(Array(lanes.enumerated()), id: \.offset) { _, item in
            let y = CGFloat(minutes(item.0.time)) / 60 * rowH
            let dotColor = item.0.sjz?.color ?? Brand.orange
            let struck = item.0.daily?.struck ?? (item.0.sjz?.settled ?? false)
            let tip = item.0.daily.map { "\(item.0.time)  \(firstLine($0.text))" } ?? "\(item.0.time)  \(item.0.sjz?.title ?? "")（\(item.0.sjz?.kindLabel ?? "")）"
            Circle().fill(dotColor.opacity(struck ? 0.35 : 1)).frame(width: 7, height: 7)
                .overlay(Circle().strokeBorder(Color(nsColor: .windowBackgroundColor).opacity(0.8), lineWidth: 1))
                .position(x: width - 8 - CGFloat(item.1) * 8, y: y)
                .help(tip)
                .onTapGesture { model.selectCalendarDay(day) }
        }
    }

    private var startHour: Int {
        if days.contains(Day.today()) { return max(Date().hourOfDay - 2, 0) }
        return 7
    }

    // MARK: 头部

    private var dayHeaders: some View {
        HStack(spacing: 0) {
            Color.clear.frame(width: gutter, height: 1)
            ForEach(days, id: \.self) { d in
                let isToday = d == Day.today()
                let selected = d == model.calendarDay
                let info = DayInfo.of(d, holiday: model.holidays[d])
                VStack(spacing: 2) {
                    // 日期圆圈 + 星期在同一行，农历 / 节日在下面
                    HStack(spacing: 6) {
                        Text("\(Int(d.suffix(2)) ?? 0)")
                            .font(.system(size: 16, weight: .semibold))
                            .foregroundStyle(isToday ? Color.white : Color.primary)
                            .frame(minWidth: 28, minHeight: 28)
                            .background(isToday ? Color.red : (selected ? Brand.orange.opacity(0.18) : .clear), in: Circle())
                        Text(weekdayName(d)).font(.system(size: 14)).foregroundStyle(.secondary)
                    }
                    Text(info.label).font(.system(size: 10))
                        .foregroundStyle(info.highlight ? Brand.orangeDeep : Color.secondary)
                        .lineLimit(1)
                }
                .frame(maxWidth: .infinity)
                .padding(.vertical, 6)
                .contentShape(Rectangle())
                .onTapGesture { model.selectCalendarDay(d) }
                .contextMenu {
                    Button("转到这天的日视图") { model.selectCalendarDay(d, mode: .day) }
                    Button("在这天新建全天待办") {
                        model.selectCalendarDay(d)
                        model.startCalendarDraft(date: d, minutes: nil)
                    }
                }
                // 和下面时间格里列与列之间的分隔线同宽，列才对得齐
                if d != days.last { Color.clear.frame(width: 1, height: 1) }
            }
        }
    }

    private func weekdayName(_ d: String) -> String {
        guard let date = Day.parse(d) else { return "" }
        return "周" + ["日", "一", "二", "三", "四", "五", "六"][max(0, Day.cal.component(.weekday, from: date) - 1)]
    }

    private var allDayRow: some View {
        // 周 / 日视图：有开始日、跨好几天的事项画成横条（日视图只有一列，横条占满整列并写出起止日期）。还没量出宽度时先不画，当普通色块显示
        let colW = (gridW - gutter - CGFloat(days.count - 1)) / CGFloat(max(days.count, 1))
        let layout = gridW > 0 && colW > 20
            ? CalSpanLayout.make(days: days, bars: model.calBars(), maxLanes: 3) : CalSpanLayout()
        return HStack(alignment: .top, spacing: 0) {
            Text("全天").font(.system(size: 10)).foregroundStyle(.secondary)
                .frame(maxWidth: .infinity, alignment: .trailing).padding(.trailing, 6).padding(.top, 6)
                .frame(width: gutter)
            ForEach(Array(days.enumerated()), id: \.element) { ci, d in
                let allDay = model.calendarTasks(on: d).filter { $0.time == nil && !layout.spannedIds.contains($0.id) }
                let notes = model.calPlainNotes(on: d).count
                // 有具体时间的结审事项（线索 / 想法 / 小结…）落在下面的时间格里；这里只放没有时间的，归成「N 份…」
                let sjzGroups = SjzGroup.groups(model.calSjzItems(on: d).filter { $0.clock.isEmpty && !layout.spannedIds.contains($0.id) })
                let holiday = model.holidays[d]
                VStack(alignment: .leading, spacing: 1) {
                    // 只给盖住这一列的横条留位置，没有条经过的列不留空
                    if layout.lanes(at: ci) > 0 { Color.clear.frame(height: CGFloat(layout.lanes(at: ci)) * 18 - 2) }
                    if let h = holiday {
                        let tone = Color(red: 0.12, green: 0.55, blue: 0.86)
                        Text(h.name + (h.off ? "（休）" : "（班）"))
                            .font(.system(size: 11)).foregroundStyle(tone).lineLimit(1)
                            .padding(.horizontal, 5).frame(maxWidth: .infinity, alignment: .leading).frame(height: 16)
                            .background(tone.opacity(0.18), in: RoundedRectangle(cornerRadius: 4))
                    }
                    ForEach(allDay.prefix(4)) { t in chip(t) }
                    let hiddenCount = allDay.count - min(allDay.count, 4)
                    if hiddenCount > 0 {
                        Text("+\(hiddenCount)").font(.system(size: 10, weight: .heavy)).foregroundStyle(Brand.orangeDeep)
                    }
                    let dn = dailyEntries(d).count
                    if dn > 0, days.count > 1 {
                        HStack(spacing: 4) {
                            Circle().fill(Brand.orange).frame(width: 6, height: 6)
                            Text("\(dn) 条日记").font(.system(size: 11))
                        }
                        .foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity, alignment: .leading).frame(height: 14)
                        .padding(.horizontal, 5)
                    }
                    if notes > 0 {
                        HStack(spacing: 4) {
                            Image(systemName: "triangle.fill").font(.system(size: 7))
                            Text("\(notes) 条笔记").font(.system(size: 11))
                        }
                        .foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity, alignment: .leading).frame(height: 14)
                        .padding(.horizontal, 5)
                    }
                    ForEach(sjzGroups) { g in SjzCountChip(group: g).padding(.horizontal, -4) }
                }
                .padding(.horizontal, 2).padding(.vertical, 4)
                .frame(maxWidth: .infinity, minHeight: 30, alignment: .topLeading)
                .background(d == model.calendarDay && days.count > 1 ? Brand.orange.opacity(0.06) : .clear)
                if d != days.last { Divider() }
            }
        }
        .overlay(alignment: .topLeading) {
            ZStack(alignment: .topLeading) {
                ForEach(layout.spans) { sp in CalSpanBar(span: sp, colW: colW, gap: 1, x0: gutter, y0: 4, showRange: days.count == 1) }
            }
        }
    }

    private func chip(_ t: DidaTask) -> some View {
        Text(t.cleanTitle)
            .font(.system(size: 11)).lineLimit(1).strikethrough(t.done)
            .foregroundStyle(t.done ? Color.secondary : Color.primary)
            .padding(.horizontal, 5)
            .frame(maxWidth: .infinity, alignment: .leading).frame(height: 16)
            .background(CalendarPalette.color(t).opacity(t.done ? 0.12 : 0.26), in: RoundedRectangle(cornerRadius: 4, style: .continuous))
            .modifier(DraggableWhenOpen(task: t))
            .onTapGesture { model.openTask(t) }
            .calHover(.page(.task(t)))
            .contextMenu { TaskContextMenu(task: t) }
    }

    // MARK: 小时格

    private var hourLabels: some View {
        VStack(spacing: 0) {
            ForEach(0 ..< 24, id: \.self) { h in
                Text(h == 0 ? "" : String(format: "%02d:00", h))
                    .font(.system(size: 10)).foregroundStyle(.secondary).monospacedDigit()
                    .frame(maxWidth: .infinity, alignment: .trailing)
                    .padding(.trailing, 6)
                    .frame(height: rowH, alignment: .top)
                    .offset(y: -6)
                    .id(h)
            }
        }
    }

    private struct Placed: Identifiable {
        let task: DidaTask
        let start: Int
        let lane: Int
        var id: String { task.id }
    }

    private func minutes(_ time: String) -> Int {
        let p = time.split(separator: ":").compactMap { Int($0) }
        return (p.first ?? 0) * 60 + (p.count > 1 ? p[1] : 0)
    }

    /// 同一时段撞车的待办分到不同的车道，并排显示
    private func place(_ tasks: [DidaTask]) -> (placed: [Placed], lanes: Int) {
        var ends: [Int] = []
        var out: [Placed] = []
        for t in tasks.sorted(by: { minutes($0.time ?? "") < minutes($1.time ?? "") }) {
            let s = minutes(t.time ?? "")
            let lane = ends.firstIndex { $0 <= s } ?? ends.count
            if lane == ends.count { ends.append(0) }
            ends[lane] = s + blockMinutes
            out.append(Placed(task: t, start: s, lane: lane))
        }
        return (out, max(ends.count, 1))
    }

    /// 专注条的宽度（每列最左边）
    private static let railW: CGFloat = 5

    /// 每列最左边的竖向专注条：这一天实际专注（红）/ 结审工作（靛蓝）的时段，按真实起止时间落在时间格上；停着看是哪件事
    private func focusItems(_ d: String) -> [FocusLedgerEntry] {
        FocusLedger.shared.items.filter { $0.day == d && $0.minutes > 0 }
    }

    private func focusRail(_ d: String) -> some View {
        let items = focusItems(d)
        return ZStack(alignment: .topLeading) {
            ForEach(Array(items.enumerated()), id: \.offset) { _, e in
                let c = Day.cal.dateComponents([.hour, .minute], from: e.startDate)
                let startMin = (c.hour ?? 0) * 60 + (c.minute ?? 0)
                let h = max(CGFloat(e.minutes) / 60 * rowH, 3)
                RoundedRectangle(cornerRadius: 2)
                    .fill(e.isSticky ? DayMix.sjzWorkColor : DayMix.focusColor)
                    .frame(width: 4, height: h)
                    .offset(x: 0.5, y: CGFloat(startMin) / 60 * rowH)
                    .help("\(String(format: "%02d:%02d", c.hour ?? 0, c.minute ?? 0)) · \(e.isSticky ? "结审工作" : "专注") \(DayMix.focusText(e.minutes))" + (e.title.isEmpty ? "" : "\n" + e.title))
            }
        }
        .frame(width: Self.railW, height: rowH * 24, alignment: .topLeading)
    }

    private func column(_ d: String) -> some View {
        let timed = model.calendarTasks(on: d).filter { $0.time != nil }
        let layout = place(timed)
        let selected = d == model.calendarDay && days.count > 1
        let entries = stripEntries(d)
        let labels = days.count == 1 ? dailyLabels(entries) : []
        let cols = (labels.map(\.col).max() ?? 0) + 1
        return GeometryReader { geo in
            // 日视图：右边留一列放 Daily Note，待办在左边并排；记录太密时分成两列
            let strip: CGFloat = days.count == 1 && !entries.isEmpty
                ? (cols > 1 ? min(max(geo.size.width * 0.58, 300), 460) : min(max(geo.size.width * 0.38, 150), 280)) : 0
            // 专注条不占位置：待办块正常摆放，专注条画在最上面，穿过待办块
            let rail: CGFloat = 0
            let laneW = (geo.size.width - strip - rail) / CGFloat(layout.lanes)
            ZStack(alignment: .topLeading) {
                Rectangle().fill(dropTarget == d ? Brand.orange.opacity(0.2) : (selected ? Brand.orange.opacity(0.06) : .clear))
                // 接收点击的底层：双击新建待办，单击选中这一天（点空白处也会收起右侧的详情）
                Color.clear
                    .contentShape(Rectangle())
                    .gesture(SpatialTapGesture(count: 2).onEnded { v in
                        model.selectCalendarDay(d)
                        let mins = min(max(Int(v.location.y / rowH * 4), 0), 95) * 15
                        model.startCalendarDraft(date: d, minutes: mins)
                    })
                    .simultaneousGesture(TapGesture().onEnded {
                        model.selectCalendarDay(d)
                        model.calPane.clear()
                    })
                    .onContinuousHover { phase in
                        if case let .active(p) = phase { hover.y = p.y }
                    }
                    .contextMenu {
                        Button("在这里新建待办") {
                            model.selectCalendarDay(d)
                            model.startCalendarDraft(date: d, minutes: min(max(Int(hover.y / rowH * 4), 0), 95) * 15)
                        }
                        Button("新建全天待办") {
                            model.selectCalendarDay(d)
                            model.startCalendarDraft(date: d, minutes: nil)
                        }
                        Divider()
                        if days.count > 1 { Button("转到这一天的日视图") { model.selectCalendarDay(d, mode: .day) } }
                        Button("转到今天") { model.calendarToday() }
                    }
                ForEach(0 ..< 24, id: \.self) { h in
                    Rectangle().fill(Color.primary.opacity(0.09)).frame(height: 0.5).offset(y: CGFloat(h) * rowH).allowsHitTesting(false)
                }
                if d == Day.today() {
                    let c = Day.cal.dateComponents([.hour, .minute], from: Date())
                    let y = (CGFloat(c.hour ?? 0) + CGFloat(c.minute ?? 0) / 60) * rowH
                    HStack(spacing: 0) {
                        Circle().fill(Color.red).frame(width: 7, height: 7)
                        Rectangle().fill(Color.red).frame(height: 1)
                    }
                    .offset(x: -3, y: y - 3.5)
                    .allowsHitTesting(false)
                }
                ForEach(layout.placed) { p in
                    block(p.task)
                        .frame(width: max(laneW - 3, 10),
                               height: max(min(rowH * CGFloat(blockMinutes) / 60 - 2, rowH * 24 - CGFloat(p.start) / 60 * rowH - 2), 16),
                               alignment: .topLeading)
                        .offset(x: rail + CGFloat(p.lane) * laneW + 1, y: CGFloat(p.start) / 60 * rowH + 1)
                }
                focusRail(d)
                if strip > 0 {
                    Rectangle().fill(Color.primary.opacity(0.08)).frame(width: 0.5, height: rowH * 24)
                        .offset(x: geo.size.width - strip).allowsHitTesting(false)
                    let labelW = (strip - 8 - CGFloat(cols - 1) * 4) / CGFloat(cols)
                    ForEach(Array(labels.enumerated()), id: \.offset) { _, item in
                        stripLabel(item.entry, day: d)
                            .frame(width: labelW)
                            .offset(x: geo.size.width - strip + 4 + CGFloat(item.col) * (labelW + 4), y: item.y)
                    }
                } else if days.count > 1, !entries.isEmpty {
                    dailyDots(entries, day: d, width: geo.size.width)
                }
                // 双击出来的新建草稿（跟随右侧面板里改的时间）
                if let dr = model.calendarDraft, dr.date == d, let t = dr.time {
                    draftBlock(dr, time: t)
                        .frame(width: max(geo.size.width - 4, 10), height: rowH * CGFloat(blockMinutes) / 60 - 2, alignment: .topLeading)
                        .offset(x: 2, y: CGFloat(minutes(t)) / 60 * rowH + 1)
                        .allowsHitTesting(false)
                }
            }
            .dropDestination(for: String.self) { ids, _ in
                guard let id = ids.first else { return false }
                Task { await model.moveTask(id, to: d) }
                return true
            } isTargeted: { over in
                if over { dropTarget = d } else if dropTarget == d { dropTarget = nil }
            }
        }
        .frame(maxWidth: .infinity)
        .frame(height: rowH * 24)
    }

    /// 新建中的待办：橙色实心块，标题还没写时显示「新建待办」
    private func draftBlock(_ dr: CalendarDraft, time: String) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            Text(dr.title.trimmed.isEmpty ? "新建待办" : dr.title).font(.system(size: 11, weight: .semibold)).lineLimit(2)
            Text(time).font(.system(size: 10)).monospacedDigit().opacity(0.85)
        }
        .foregroundStyle(.white)
        .padding(.horizontal, 6).padding(.vertical, 2)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .background(Brand.orange, in: RoundedRectangle(cornerRadius: 5, style: .continuous))
        .shadow(color: Brand.orange.opacity(0.4), radius: 4, y: 1)
    }

    private func block(_ t: DidaTask) -> some View {
        let color = CalendarPalette.color(t)
        return VStack(alignment: .leading, spacing: 0) {
            Text(t.cleanTitle).font(.system(size: 11, weight: .semibold)).lineLimit(2).strikethrough(t.done)
            Text(t.time ?? "").font(.system(size: 10)).foregroundStyle(.secondary).monospacedDigit()
        }
        .padding(.horizontal, 5).padding(.vertical, 2)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .background(color.opacity(t.done ? 0.14 : 0.28), in: RoundedRectangle(cornerRadius: 5, style: .continuous))
        .foregroundStyle(t.done ? Color.secondary : Color.primary)
        .overlay {
            // 在右侧展开了详情的那一块描一圈边
            PaneSelection(pane: model.calPane, match: { $0.isTask(t.id) }) { on in
                RoundedRectangle(cornerRadius: 5, style: .continuous).strokeBorder(color, lineWidth: on ? 2 : 0)
            }
            .allowsHitTesting(false)
        }
        .modifier(DraggableWhenOpen(task: t))
        .onTapGesture { model.openTask(t) }
        .calHover(.page(.task(t)))
        .contextMenu { TaskContextMenu(task: t) }
    }
}

// MARK: - 年视图：十二个月的小日历

struct YearView: View {
    @EnvironmentObject var model: AppModel

    private var year: Int { Day.cal.component(.year, from: model.calendarMonth) }

    var body: some View {
        // 整年按同一把尺子算活跃程度，月与月之间的浓淡才能比
        let allDays = (1 ... 12).flatMap { m -> [String] in
            let first = Day.cal.date(from: DateComponents(year: year, month: m, day: 1)) ?? Date()
            return AppModel.calendarGrid(for: first).filter { Int($0.dropFirst(5).prefix(2)) == m }
        }
        let mixes = model.calMixes(days: allDays)
        return ScrollView {
            LazyVGrid(columns: [GridItem(.adaptive(minimum: 210), spacing: 18, alignment: .top)], spacing: 22) {
                ForEach(1 ... 12, id: \.self) { m in
                    MiniMonth(year: year, month: m, mixes: mixes)
                }
            }
            .padding(20)
        }
    }
}

private struct MiniMonth: View {
    @EnvironmentObject var model: AppModel
    let year: Int
    let month: Int
    let mixes: [String: DayMix]

    private var first: Date { Day.cal.date(from: DateComponents(year: year, month: month, day: 1)) ?? Date() }
    private var days: [String] { AppModel.calendarGrid(for: first) }
    private var isCurrentMonth: Bool {
        let c = Day.cal.dateComponents([.year, .month], from: Date())
        return c.year == year && c.month == month
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Button {
                model.selectCalendarDay(Day.string(first), mode: .month)
            } label: {
                Text("\(month)月").font(.system(size: 17, weight: .bold)).foregroundStyle(isCurrentMonth ? Color.red : Color.primary)
            }
            .buttonStyle(.plain)

            HStack(spacing: 0) {
                ForEach(["一", "二", "三", "四", "五", "六", "日"], id: \.self) { w in
                    Text(w).font(.system(size: 10)).foregroundStyle(.secondary).frame(maxWidth: .infinity)
                }
            }
            let cells = days
            // 6 周里最后一周整行都不在本月时不画，省一行高度
            let rows = (0 ..< 6).filter { r in (0 ..< 7).contains { inMonth(cells[r * 7 + $0]) } }
            ForEach(rows, id: \.self) { r in
                HStack(spacing: 0) {
                    ForEach(0 ..< 7, id: \.self) { c in
                        cell(cells[r * 7 + c], weekend: c >= 5, mix: mixes[cells[r * 7 + c]] ?? DayMix())
                    }
                }
            }
        }
    }

    private func inMonth(_ d: String) -> Bool { Int(d.dropFirst(5).prefix(2)) == month }

    @ViewBuilder private func cell(_ d: String, weekend: Bool, mix: DayMix) -> some View {
        if inMonth(d) {
            let isToday = d == Day.today()
            let selected = d == model.calendarDay
            let h = model.holidays[d]
            let color: Color = isToday ? .white : (h?.off == true ? Color.red : (weekend ? Color.primary.opacity(0.55) : Color.primary))
            Text("\(Int(d.suffix(2)) ?? 0)")
                .font(.system(size: 12, weight: isToday ? .bold : .regular)).monospacedDigit()
                .foregroundStyle(color)
                .frame(maxWidth: .infinity, minHeight: 24)
                .background(alignment: .top) {
                    if isToday { Circle().fill(Color.red).frame(width: 22, height: 22) }
                    else if selected { Circle().stroke(Brand.orange, lineWidth: 1.5).frame(width: 22, height: 22) }
                }
                .background {
                    // 热力底色 + 底边构成条：和月视图一样
                    if !mix.isEmpty {
                        ZStack(alignment: .bottom) {
                            DayMixBackground(mix: mix)
                            DayMixBar(mix: mix, height: 2).padding(.horizontal, 4).padding(.bottom, 2)
                        }
                        .clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous)).padding(1)
                    }
                }
                .contentShape(Rectangle())
                .onTapGesture { model.selectCalendarDay(d, mode: .day) }
                .help(DayInfo.of(d, holiday: h).detail() + (mix.isEmpty ? "" : "\n" + mix.summary))
        } else {
            Color.clear.frame(maxWidth: .infinity, minHeight: 24)
        }
    }
}
