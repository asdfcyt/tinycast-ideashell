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
    /// 周视图里鼠标停着的那个点（悬停信息条）
    @State private var dotHover: String?
    /// 悬停的那个点在时间格（滚动内容）里的位置和内容：气泡画在整个时间格上层，按左右空间放在点的左边或右边
    @State private var dotAnchor: DotAnchor?
    private struct DotAnchor {
        let key: String
        let x: CGFloat
        let y: CGFloat
        let entry: StripEntry
    }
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
                            // 悬停信息条会伸到旁边的列上：正在悬停的这一列整列抬到最上层，不被邻列的内容盖住
                            column(d).zIndex(dotHover?.hasPrefix(d + "#") == true ? 5 : 0)
                            if d != days.last { Divider() }
                        }
                    }
                    .frame(height: rowH * 24)
                    .overlay(alignment: .topLeading) { bubbleLayer }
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
        /// 日记：在这天 Daily Note 里的序号和笔记 id（点开详情用，和右侧时间线里的一致）
        var index = 0
        var noteId: String?
        /// 普通笔记（三角形）
        var note: NoteInfo?
        var key: String { "\(index)-\(time)" }
    }

    private func stripEntries(_ d: String) -> [StripEntry] {
        _ = dailyRev
        let day = model.calendarDailyCache[d]?.day
        let daily = (day?.entries ?? []).enumerated().filter { !$0.element.time.isEmpty }
            .map { StripEntry(time: $0.element.time, daily: $0.element, sjz: nil, index: $0.offset, noteId: day?.noteId) }
        let notes = model.calPlainNotes(on: d).compactMap { n -> StripEntry? in
            guard let c = n.clock, !c.isEmpty else { return nil }
            return StripEntry(time: c, daily: nil, sjz: nil, note: n)
        }
        return daily + notes + model.calSjzItems(on: d).filter { !$0.clock.isEmpty }.map { StripEntry(time: $0.clock, daily: nil, sjz: $0) }
    }

    private func noteTitle(_ n: NoteInfo) -> String {
        let t = n.title.trimmed
        if !t.isEmpty { return t }
        return firstLine(n.summary ?? n.text ?? "笔记")
    }

    /// 笔记：选中这天，右侧打开这条笔记
    private func openPlainNote(_ n: NoteInfo, day: String) {
        model.selectCalendarDay(day)
        model.riverSelect(.note(NoteRef(id: n.id, fallbackTitle: noteTitle(n))))
    }

    private func dailyEntries(_ d: String) -> [DailyEntry] {
        _ = dailyRev
        return (model.calendarDailyCache[d]?.day?.entries ?? []).filter { !$0.time.isEmpty }
    }

    /// 点开一条日记：选中这天，右侧展开这条日记所在的 Daily Note（和时间线里点一下一样）；双击弹出完整页面
    private func openDaily(_ e: StripEntry, day: String) {
        model.selectCalendarDay(day)
        guard let id = e.noteId else { return }
        model.riverSelect(.note(NoteRef(id: id, fallbackTitle: "Daily Note")), entry: e.key)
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
        if let d = e.daily { dailyLabel(d, entry: e, day: day) }
        else if let s = e.sjz { sjzLabel(s) }
        else if let n = e.note { noteLabel(n, entry: e, day: day) }
    }

    /// 笔记：三角形 + 时间 + 标题，点开右侧看详情，双击弹出完整页面
    private func noteLabel(_ n: NoteInfo, entry: StripEntry, day: String) -> some View {
        HStack(spacing: 5) {
            CalMark(shape: .triangle, color: Color.primary, size: 8)
            Text(entry.time).font(.system(size: 9.5)).monospacedDigit().foregroundStyle(.secondary)
            Text(noteTitle(n)).font(.system(size: 10.5)).lineLimit(1)
        }
        .padding(.horizontal, 6)
        .frame(maxWidth: .infinity, alignment: .leading).frame(height: 14)
        .background(Color.primary.opacity(0.12), in: RoundedRectangle(cornerRadius: 4, style: .continuous))
        .contentShape(Rectangle())
        .onTapGesture { openPlainNote(n, day: day) }
        .simultaneousGesture(TapGesture(count: 2).onEnded { model.openNote(n.id, title: noteTitle(n)) })
        .calHover(.page(.note(NoteRef(id: n.id, fallbackTitle: noteTitle(n)))))
        .help(noteTitle(n))
    }

    /// 结审事项：和日记一样的一行，小图标用事项自己的颜色；点开预览
    private func sjzLabel(_ s: SjzCalItem) -> some View {
        HStack(spacing: 5) {
            CalMark(shape: .diamond, color: s.color, hollow: s.edited && s.kind != .doc, size: 8)
            Text(s.clock).font(.system(size: 9.5)).monospacedDigit().foregroundStyle(.secondary)
            Text(s.title).font(.system(size: 10.5)).lineLimit(1).strikethrough(s.settled)
                .foregroundStyle(s.settled ? Color.secondary : Color.primary)
        }
        .padding(.horizontal, 6)
        .frame(maxWidth: .infinity, alignment: .leading).frame(height: 14)
        .background(s.color.opacity(0.10), in: RoundedRectangle(cornerRadius: 4, style: .continuous))
        .contentShape(Rectangle())
        .onTapGesture { model.openCalItem(s) }
        .simultaneousGesture(TapGesture(count: 2).onEnded { model.openCalItemInSjz(s) })
        .calHover(.sjz(s))
        .contextMenu { SjzCalMenu(item: s) }
        .help(s.title + "\n" + s.subtitle)
    }

    private func dailyLabel(_ e: DailyEntry, entry: StripEntry, day: String) -> some View {
        PaneSelection(pane: model.calPane, match: { p in entry.noteId.map { p.isNote($0, entry: entry.key) } ?? false }) { selected in
            HStack(spacing: 5) {
                CalMark(shape: .circle, color: Brand.orange, size: 6)
                Text(e.time).font(.system(size: 9.5)).monospacedDigit().foregroundStyle(.secondary)
                Text(firstLine(e.text)).font(.system(size: 10.5)).lineLimit(1).strikethrough(e.struck)
                    .foregroundStyle(e.struck ? Color.secondary : Color.primary)
            }
            .padding(.horizontal, 6)
            .frame(maxWidth: .infinity, alignment: .leading).frame(height: 14)
            .background(selected ? Brand.orange.opacity(0.16) : Color.primary.opacity(0.05), in: RoundedRectangle(cornerRadius: 4, style: .continuous))
            .contentShape(Rectangle())
        }
        .onTapGesture { openDaily(entry, day: day) }
        .simultaneousGesture(TapGesture(count: 2).onEnded { if let id = entry.noteId { model.openNote(id, title: "Daily Note") } })
        .modifier(CalDailyHover(noteId: entry.noteId))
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
            let e = item.0
            let color = e.sjz?.color ?? (e.note != nil ? Color.primary : Brand.orange)
            let struck = e.daily?.struck ?? (e.sjz?.settled ?? false)
            let key = day + "#" + e.key + (e.sjz?.id ?? e.note?.id ?? "")
            let hovering = dotHover == key
            // 形状和右侧时间线一致：日记 = 圆，笔记 = 三角，结审事项 = 菱形（编辑节点空心）
            CalMark(shape: e.sjz != nil ? .diamond : (e.note != nil ? .triangle : .circle), color: color.opacity(struck ? 0.35 : 1),
                    hollow: (e.sjz?.edited ?? false) && e.sjz?.kind != .doc, size: e.sjz != nil ? 10 : (e.note != nil ? 8 : 7))
                .scaleEffect(hovering ? 1.35 : 1)
                // 感应区比点大一圈；手势和悬停必须在 .position 之前加，否则它们会撑满整列
                .frame(width: 14, height: 14)
                .contentShape(Rectangle())
                .onHover { inside in
                    if inside {
                        dotHover = key
                        // 点在整个时间格里的横坐标：左边是小时标签，再往右是一列一列（列之间 1pt 分隔线）
                        let ci = CGFloat(days.firstIndex(of: day) ?? 0)
                        dotAnchor = DotAnchor(key: key, x: gutter + ci * (width + 1) + width - 8 - CGFloat(item.1) * 8, y: y, entry: e)
                    } else if dotHover == key {
                        dotHover = nil
                        dotAnchor = nil
                    }
                }
                .onTapGesture {
                    if let s = e.sjz { model.selectCalendarDay(day); model.openCalItem(s) }
                    else if let n = e.note { openPlainNote(n, day: day) }
                    else { openDaily(e, day: day) }
                }
                .position(x: width - 8 - CGFloat(item.1) * 8, y: y)
                .zIndex(hovering ? 10 : 0)
        }
    }

    private func bubbleText(_ e: StripEntry) -> String {
        if let s = e.sjz { return s.title }
        if let n = e.note { return noteTitle(n) }
        return e.daily?.text ?? ""
    }

    /// 悬停信息条：画在整个时间格的上层。左边放得下就放点的左边，放不下（最左一列）放右边，
    /// 右边也放不下（最右一列）就取空间大的一侧并贴着时间格边缘，保证完整显示；靠近顶部时往下展开，不被全天行挡住
    @ViewBuilder private var bubbleLayer: some View {
        if let a = dotAnchor, gridW > 0 {
            let w = bubbleWidth(bubbleText(a.entry)) + 24
            let gap: CGFloat = 12
            let leftRoom = a.x - gap
            let rightRoom = gridW - a.x - gap
            let onLeft = leftRoom >= w || (rightRoom < w && leftRoom >= rightRoom)
            let nearTop = a.y < 60
            let bubble = dotBubble(a.entry).fixedSize()
            // 横向：用固定宽度的容器把气泡「靠右 / 靠左」摆好，不依赖气泡自己的尺寸
            let x0 = onLeft ? max(a.x - gap - w, 0) : min(a.x + gap, max(gridW - w, 0))
            // 纵向：气泡的竖直中线（靠顶部时用顶边）对到点的高度；先对齐到左上角，再整体偏移到点的位置
            bubble
                .alignmentGuide(.top) { d in nearTop ? 0 : d.height / 2 }
                .offset(x: x0, y: nearTop ? a.y - 7 : a.y)
                .allowsHitTesting(false)
        }
    }

    /// 气泡文字区的宽度：按字数估算，短的收窄，长的最多 240
    private func bubbleWidth(_ text: String) -> CGFloat {
        min(240, max(110, CGFloat(text.count) * 12.5))
    }

    /// 悬停信息条
    @ViewBuilder private func dotBubble(_ e: StripEntry) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            if let s = e.sjz {
                HStack(spacing: 5) {
                    CalMark(shape: .diamond, color: s.color, hollow: s.edited && s.kind != .doc, size: 8)
                    Text(e.time).font(.system(size: 10.5, weight: .semibold)).monospacedDigit().foregroundStyle(.secondary)
                    Text(s.kindLabel).font(.system(size: 10)).foregroundStyle(s.color)
                }
                Text(s.title).font(.system(size: 11.5, weight: .medium)).lineLimit(3)
                    .fixedSize(horizontal: false, vertical: true).frame(width: bubbleWidth(s.title), alignment: .leading)
                Text(s.subtitle).font(.system(size: 10)).foregroundStyle(.secondary).lineLimit(1)
                    .frame(width: bubbleWidth(s.title), alignment: .leading)
            } else if let n = e.note {
                HStack(spacing: 5) {
                    CalMark(shape: .triangle, color: Color.primary, size: 8)
                    Text(e.time).font(.system(size: 10.5, weight: .semibold)).monospacedDigit().foregroundStyle(.secondary)
                    Text("笔记").font(.system(size: 10)).foregroundStyle(Color.primary)
                }
                Text(noteTitle(n)).font(.system(size: 11.5, weight: .medium)).lineLimit(3)
                    .fixedSize(horizontal: false, vertical: true).frame(width: bubbleWidth(noteTitle(n)), alignment: .leading)
            } else if let d = e.daily {
                HStack(spacing: 5) {
                    CalMark(shape: .circle, color: Brand.orange, size: 7)
                    Text(e.time).font(.system(size: 10.5, weight: .semibold)).monospacedDigit().foregroundStyle(.secondary)
                    Text("日记").font(.system(size: 10)).foregroundStyle(Brand.orange)
                }
                // 宽度先定死再让文字按这个宽度折行、撑高，长内容才不会溢出气泡
                Text(d.text).font(.system(size: 11.5)).lineLimit(6)
                    .fixedSize(horizontal: false, vertical: true).frame(width: bubbleWidth(d.text), alignment: .leading)
            }
        }
        .padding(.horizontal, 10).padding(.vertical, 7)
        .background(Color(nsColor: .windowBackgroundColor), in: RoundedRectangle(cornerRadius: 9, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 9, style: .continuous).strokeBorder(Color.primary.opacity(0.12), lineWidth: 0.5))
        .shadow(color: .black.opacity(0.18), radius: 8, y: 2)
        .allowsHitTesting(false)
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
                // 全天行只放全天待办（和节假日）；日记 / 笔记 / 结审的记录都在下面的时间格里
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
        enum Kind {
            case task(DidaTask), reading(ReadingCluster)
            var isReading: Bool { if case .reading = self { return true } else { return false } }
        }
        let kind: Kind
        let start: Int
        /// 占多少分钟的高度：待办是固定块，阅读按实际读了多久
        let minutes: Int
        let lane: Int
        var id: String {
            switch kind {
            case let .task(t): return t.id
            case let .reading(e): return "read|" + e.id
            }
        }
    }

    private func minutes(_ time: String) -> Int {
        let p = time.split(separator: ":").compactMap { Int($0) }
        return (p.first ?? 0) * 60 + (p.count > 1 ? p[1] : 0)
    }

    /// 同一时段撞车的待办 / 阅读分到不同的车道，并排显示
    private func place(_ tasks: [DidaTask], reads: [ReadingCluster]) -> (placed: [Placed], lanes: Int) {
        var items: [(kind: Placed.Kind, start: Int, minutes: Int)] = tasks.map { (Placed.Kind.task($0), minutes($0.time ?? ""), blockMinutes) }
        for e in reads {
            let c = Day.cal.dateComponents([.hour, .minute], from: e.start)
            items.append((Placed.Kind.reading(e), (c.hour ?? 0) * 60 + (c.minute ?? 0), max(e.minutes, 1)))
        }
        var ends: [Int] = []
        var out: [Placed] = []
        for it in items.sorted(by: { $0.start < $1.start }) {
            let lane = ends.firstIndex { $0 <= it.start } ?? ends.count
            if lane == ends.count { ends.append(0) }
            ends[lane] = it.start + it.minutes
            out.append(Placed(kind: it.kind, start: it.start, minutes: it.minutes, lane: lane))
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
        let layout = place(timed, reads: ReadingLog.shared.clusters(on: d))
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
                    Group {
                        switch p.kind {
                        case let .task(t): block(t)
                        case let .reading(e): ReadingBlock(cluster: e)
                        }
                    }
                    .frame(width: max(laneW - 3, 10),
                           height: max(min(p.kind.isReading ? rowH * CGFloat(p.minutes) / 60 - 2 : rowH * CGFloat(blockMinutes) / 60 - 2,
                                           rowH * 24 - CGFloat(p.start) / 60 * rowH - 2), 16),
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


// MARK: - 日历里的小标记：形状和右侧时间线的节点一致（日记 = 圆、笔记 = 三角、待办 = 方块、结审 = 菱形）

struct CalMark: View {
    enum Form { case circle, diamond, square, triangle }
    let shape: Form
    let color: Color
    var hollow = false
    var size: CGFloat = 7
    /// 空心形状的线宽：小尺寸下也要看得清
    private var line: CGFloat { max(2.2, size * 0.26) }

    var body: some View {
        Group {
            switch shape {
            case .circle:
                if hollow { Circle().strokeBorder(color, lineWidth: line) } else { Circle().fill(color) }
            case .diamond:
                // 先按菱形的边长画好再旋转：空心线条不会被缩放变细
                let side = size * 0.74
                if hollow { Rectangle().strokeBorder(color, lineWidth: line).frame(width: side, height: side).rotationEffect(.degrees(45)) }
                else { Rectangle().fill(color).frame(width: side, height: side).rotationEffect(.degrees(45)) }
            case .square:
                if hollow { RoundedRectangle(cornerRadius: 1.5).strokeBorder(color, lineWidth: line) } else { RoundedRectangle(cornerRadius: 1.5).fill(color) }
            case .triangle:
                if hollow { CalTriangle().stroke(color, style: StrokeStyle(lineWidth: line, lineJoin: .round)).padding(line / 2) } else { CalTriangle().fill(color) }
            }
        }
        .frame(width: size, height: size)
    }
}

private struct CalTriangle: Shape {
    func path(in r: CGRect) -> Path {
        var p = Path()
        p.move(to: CGPoint(x: r.midX, y: r.minY))
        p.addLine(to: CGPoint(x: r.maxX, y: r.maxY))
        p.addLine(to: CGPoint(x: r.minX, y: r.maxY))
        p.closeSubpath()
        return p
    }
}

/// 日记行：停着按空格预览当天的 Daily Note
private struct CalDailyHover: ViewModifier {
    let noteId: String?
    func body(content: Content) -> some View {
        if let id = noteId { content.calHover(.page(.note(NoteRef(id: id, fallbackTitle: "Daily Note")))) } else { content }
    }
}


/// 日历里的阅读卡片：连着读的合成一块（间隔不到 20 分钟），高度就是实际读了多久（十几分钟就是十几分钟的高度）；
/// 鼠标停一下，弹出读了哪些文章、各读了多久；点一下回到文章（读了好几篇的，右键选）
private struct ReadingBlock: View {
    @EnvironmentObject private var model: AppModel
    let cluster: ReadingCluster
    @State private var hovering = false
    @State private var showInfo = false
    @State private var pending: DispatchWorkItem?

    private func name(_ a: ReadingCluster.Article) -> String { a.title.isEmpty ? (a.source.isEmpty ? "阅读" : a.source) : a.title }

    private func clock(_ d: Date) -> String {
        let c = Day.cal.dateComponents([.hour, .minute], from: d)
        return String(format: "%02d:%02d", c.hour ?? 0, c.minute ?? 0)
    }

    private func dur(_ sec: Int) -> String { sec < 60 ? "不到1分" : DayMix.focusText(sec / 60) }

    var body: some View {
        let c = cluster
        let single = c.articles.count == 1
        GeometryReader { g in
            let h = g.size.height
            let title = single ? name(c.articles[0]) : "读了 \(c.articles.count) 篇"
            let sub = clock(c.start) + " · " + dur(c.seconds)
            // 卡片越矮，字和图标越小：矮到一行放不下两行字时，合成一行
            if h < 30 {
                let fs: CGFloat = h < 20 ? 9 : 10
                HStack(spacing: 3) {
                    if h >= 20 { Image(systemName: "book.fill").font(.system(size: fs - 1)) }
                    Text(title).font(.system(size: fs, weight: .semibold)).lineLimit(1)
                    Text(dur(c.seconds)).font(.system(size: fs)).foregroundStyle(.secondary).monospacedDigit().lineLimit(1).fixedSize()
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
            } else {
                VStack(alignment: .leading, spacing: 1) {
                    HStack(alignment: .firstTextBaseline, spacing: 3) {
                        Image(systemName: "book.fill").font(.system(size: 9))
                        Text(title).font(.system(size: 11, weight: .semibold)).lineLimit(single && h >= 48 ? 2 : 1)
                    }
                    Text(sub).font(.system(size: 10)).foregroundStyle(.secondary).monospacedDigit().lineLimit(1)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            }
        }
        .padding(.horizontal, 5).padding(.vertical, 1)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .background(DayMix.readingColor.opacity(hovering ? 0.38 : 0.26), in: RoundedRectangle(cornerRadius: 5, style: .continuous))
        .foregroundStyle(Color.primary)
        .clipped()
        .contentShape(Rectangle())
        .onTapGesture { if let l = c.articles.last?.link, !l.isEmpty { model.openArticle(l) } }
        .contextMenu {
            ForEach(Array(c.articles.enumerated()), id: \.offset) { _, a in
                Button(name(a)) { if !a.link.isEmpty { model.openArticle(a.link) } }
            }
        }
        // 停一小会儿再弹，鼠标划过不打扰；移开就收
        .onHover { inside in
            hovering = inside
            pending?.cancel()
            if inside {
                let w = DispatchWorkItem { showInfo = true }
                pending = w
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.35, execute: w)
            } else {
                showInfo = false
            }
        }
        .popover(isPresented: $showInfo, arrowEdge: .trailing) { info }
    }

    private var info: some View {
        let c = cluster
        return VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 6) {
                Image(systemName: "book.fill").foregroundStyle(DayMix.readingColor)
                Text("阅读 " + dur(c.seconds)).font(.subheadline.weight(.semibold))
                Spacer(minLength: 8)
                Text(clock(c.start) + " – " + clock(c.end)).font(.caption).foregroundStyle(.secondary).monospacedDigit()
            }
            Divider()
            ForEach(Array(c.articles.enumerated()), id: \.offset) { _, a in
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    VStack(alignment: .leading, spacing: 1) {
                        Text(name(a)).font(.callout).lineLimit(2).multilineTextAlignment(.leading)
                        if !a.source.isEmpty { Text(a.source).font(.caption2).foregroundStyle(.tertiary) }
                    }
                    Spacer(minLength: 8)
                    Text(dur(a.seconds)).font(.caption).foregroundStyle(.secondary).monospacedDigit()
                }
            }
            Text("点一下回到文章").font(.caption2).foregroundStyle(.tertiary)
        }
        .padding(12)
        .frame(width: 280, alignment: .leading)
        .allowsHitTesting(false)
    }
}
