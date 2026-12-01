import SwiftUI

// MARK: - 结审事项（线索 / 想法 / 取证单 / 资料清单 / 小结）在日历里的各种小部件

/// 一件结审事项的右键菜单
struct SjzCalMenu: View {
    @EnvironmentObject var model: AppModel
    let item: SjzCalItem

    var body: some View {
        Button(item.kind == .evidence || item.kind == .dataRequest || item.kind == .doc ? "在结审中打开" : "预览") { model.openCalItem(item) }
        if item.kind != .evidence && item.kind != .dataRequest {
            Button("在结审中打开") { model.openCalItemInSjz(item) }
        }
        Divider()
        Button("转到这天") { model.selectCalendarDay(item.day) }
        Text(item.subtitle)
    }
}

/// 月 / 周格子里的一条：小图标 + 标题，底色按事项类型，逾期的描红边
struct SjzCalChip: View {
    @EnvironmentObject var model: AppModel
    let item: SjzCalItem
    var fade: Double = 1

    var body: some View {
        HStack(spacing: 3) {
            Image(systemName: item.icon).font(.system(size: 8)).foregroundStyle(item.color)
            Text(item.title).font(.system(size: 11)).lineLimit(1).strikethrough(item.settled)
        }
        .foregroundStyle(item.settled ? Color.secondary : Color.primary)
        .padding(.horizontal, 5)
        .frame(maxWidth: .infinity, alignment: .leading)
        .frame(height: 16)
        .background(item.color.opacity((item.settled ? 0.10 : (item.overdue ? 0.34 : 0.20)) * fade), in: RoundedRectangle(cornerRadius: 4, style: .continuous))
        .overlay {
            if item.overdue {
                RoundedRectangle(cornerRadius: 4, style: .continuous).strokeBorder(Color.red.opacity(0.7 * fade), lineWidth: 1)
            }
        }
        .padding(.horizontal, 4)
        .opacity(fade)
        .contentShape(Rectangle())
        .onTapGesture { model.openCalItem(item) }
        .calHover(.sjz(item))
        .contextMenu { SjzCalMenu(item: item) }
        .help(item.title + "\n" + item.subtitle)
    }
}

// MARK: - 结审事项按类型归成「N 条线索」这样的一行

/// 同一天里同一类型的结审事项归成一组，在格子里显示成「3 条线索」，和「4 条日记」「1 条笔记」一个样子
struct SjzGroup: Identifiable {
    let kind: SjzCalItem.Kind
    let edited: Bool
    let items: [SjzCalItem]

    var id: String { kind.rawValue + (edited ? "-e" : "") }
    var color: Color { items.first?.color ?? .secondary }
    var icon: String { items.first?.icon ?? "circle.fill" }
    var overdue: Bool { items.contains { $0.overdue } }

    /// 量词 + 名称：「条线索」「份文书更新」
    var unit: String {
        switch kind {
        case .clue: return edited ? "条线索编辑" : "条线索"
        case .idea: return edited ? "条想法编辑" : "条想法"
        case .evidence: return "张取证单"
        case .dataRequest: return "份资料清单"
        case .summary: return "份小结"
        case .doc: return "份文书更新"
        }
    }

    var text: String { "\(items.count) \(unit)" }

    /// 图例里的名字
    var name: String {
        switch kind {
        case .clue: return edited ? "线索编辑" : "线索"
        case .idea: return edited ? "想法编辑" : "想法"
        case .evidence: return "取证单"
        case .dataRequest: return "资料清单"
        case .summary: return "小结"
        case .doc: return "文书更新"
        }
    }

    static func groups(_ items: [SjzCalItem]) -> [SjzGroup] {
        var order: [String] = []
        var by: [String: [SjzCalItem]] = [:]
        for it in items.sorted(by: { $0.rank != $1.rank ? $0.rank < $1.rank : ($0.edited ? 1 : 0) < ($1.edited ? 1 : 0) }) {
            let key = it.kind.rawValue + (it.edited && it.kind != .doc ? "-e" : "")
            if by[key] == nil { order.append(key) }
            by[key, default: []].append(it)
        }
        return order.compactMap { k in by[k].map { SjzGroup(kind: $0[0].kind, edited: $0[0].edited && $0[0].kind != .doc, items: $0) } }
    }
}

/// 格子 / 全天行里的一行：小图标 + 「3 条线索」，没有底色，样式和「1 条笔记」一致
struct SjzCountChip: View {
    @EnvironmentObject var model: AppModel
    let group: SjzGroup
    var fade: Double = 1

    var body: some View {
        HStack(spacing: 4) {
            Image(systemName: group.icon).font(.system(size: 9)).foregroundStyle(group.color)
            Text(group.text).font(.system(size: 11)).lineLimit(1)
        }
        .foregroundStyle(group.overdue ? Color.red : Color.secondary)
        .padding(.horizontal, 5)
        .frame(maxWidth: .infinity, alignment: .leading)
        .frame(height: 14)
        .padding(.horizontal, 4)
        .opacity(fade)
        .contentShape(Rectangle())
        .help(group.items.prefix(12).map { "· " + $0.title }.joined(separator: "\n"))
    }
}

// MARK: - 跨天横条（直接画在日历格子里的甘特条）

/// 一条横条在某一周（或某几天）里的位置：列号从 0 开始，泳道从上到下
struct CalSpan: Identifiable {
    let bar: CalBar
    let lane: Int
    let colStart: Int
    let colEnd: Int
    /// 左 / 右边接着上一周 / 下一周（不画圆角）
    let contLeft: Bool
    let contRight: Bool
    var id: String { bar.id + "@\(colStart)" }
}

struct CalSpanLayout {
    var spans: [CalSpan] = []
    var lanes = 0
    /// 这一行里已经画成横条的事项：格子里不再重复显示成色块
    var spannedIds: Set<String> = []

    /// 第 col 列要给横条留出多少行：只算盖住这一列的条（最下面那条的泳道 + 1），没有条经过的列不留空
    func lanes(at col: Int) -> Int {
        (spans.filter { $0.colStart <= col && $0.colEnd >= col }.map { $0.lane + 1 }.max()) ?? 0
    }

    /// 把横条排进泳道（最多 maxLanes 条；放不下的退回成结束日那一格里的色块）
    static func make(days: [String], bars: [CalBar], maxLanes: Int) -> CalSpanLayout {
        guard let first = days.first, let last = days.last, maxLanes > 0, !bars.isEmpty else { return CalSpanLayout() }
        let cands = bars.filter { $0.start <= last && $0.end >= first }.sorted {
            $0.start != $1.start ? $0.start < $1.start : $0.end > $1.end
        }
        var out = CalSpanLayout()
        var laneEnd: [Int] = []
        for b in cands {
            let cs = Day.diff(first, max(b.start, first)), ce = Day.diff(first, min(b.end, last))
            var lane = laneEnd.firstIndex { $0 < cs }
            if lane == nil, laneEnd.count < maxLanes {
                laneEnd.append(-1)
                lane = laneEnd.count - 1
            }
            guard let l = lane else { continue }
            laneEnd[l] = ce
            out.spans.append(CalSpan(bar: b, lane: l, colStart: cs, colEnd: ce, contLeft: b.start < first, contRight: b.end > last))
            out.spannedIds.insert(b.id)
        }
        out.lanes = laneEnd.count
        return out
    }
}

/// 一条横条。`colW` 是一列的宽度，`gap` 是列与列之间的间隔，`x0` / `y0` 是第一列、第一条泳道的左上角
struct CalSpanBar: View {
    @EnvironmentObject var model: AppModel
    let span: CalSpan
    let colW: CGFloat
    var gap: CGFloat = 0
    var x0: CGFloat = 0
    var y0: CGFloat = 24
    /// 日视图只有一列、条很宽：在标题后面写出起止日期
    var showRange = false

    var body: some View {
        let b = span.bar
        let tone = b.overdue ? Color.red : b.color
        let lead: CGFloat = span.contLeft ? 0 : 4, trail: CGFloat = span.contRight ? 0 : 4
        let n = CGFloat(span.colEnd - span.colStart + 1)
        let w = max(colW * n + gap * (n - 1) - lead - trail, 10)
        let r: CGFloat = 4
        HStack(spacing: 3) {
            if let icon = b.icon { Image(systemName: icon).font(.system(size: 8)).foregroundStyle(b.color) }
            Text((span.contLeft ? "‹ " : "") + b.title + (span.contRight ? " ›" : ""))
                .font(.system(size: 11)).lineLimit(1).strikethrough(b.done)
                .foregroundStyle(b.done ? Color.secondary : Color.primary)
            if showRange {
                Spacer(minLength: 4)
                Text("\(b.start.dropFirst(5)) → \(b.end.dropFirst(5))")
                    .font(.system(size: 10)).monospacedDigit().foregroundStyle(.secondary).lineLimit(1)
            }
        }
        .padding(.horizontal, 5)
        .frame(width: w, height: 16, alignment: .leading)
        .background(tone.opacity(b.done ? 0.12 : 0.28), in: UnevenRoundedRectangle(
            topLeadingRadius: span.contLeft ? 0 : r, bottomLeadingRadius: span.contLeft ? 0 : r,
            bottomTrailingRadius: span.contRight ? 0 : r, topTrailingRadius: span.contRight ? 0 : r))
        .overlay(alignment: .leading) {
            if !span.contLeft { Rectangle().fill(tone).frame(width: 3, height: 16).clipShape(RoundedRectangle(cornerRadius: 1.5)) }
        }
        .contentShape(Rectangle())
        .modifier(BarDrag(task: b.task))
        .onTapGesture {
            if let t = b.task { model.openTask(t) } else if let it = b.item { model.openCalItem(it) }
        }
        .modifier(BarHover(bar: b))
        .contextMenu {
            if let t = b.task { TaskContextMenu(task: t) } else if let it = b.item { SjzCalMenu(item: it) }
        }
        .help("\(b.title)\n\(b.start) → \(b.end)")
        .offset(x: x0 + (colW + gap) * CGFloat(span.colStart) + lead, y: y0 + CGFloat(span.lane) * 18)
    }
}

/// 横条也支持「鼠标停着按空格预览」
private struct BarHover: ViewModifier {
    let bar: CalBar
    func body(content: Content) -> some View {
        if let t = bar.task { content.calHover(.page(.task(t))) }
        else if let it = bar.item { content.calHover(.sjz(it)) }
        else { content }
    }
}

/// 结审任务的横条可以拖到别的日子改期（和格子里的色块一样）
private struct BarDrag: ViewModifier {
    let task: DidaTask?
    func body(content: Content) -> some View {
        if let task { content.modifier(DraggableWhenOpen(task: task)) } else { content }
    }
}
