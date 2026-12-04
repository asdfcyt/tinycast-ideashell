import SwiftUI

// MARK: - 本周 / 本月小结条
//
// 周视图、月视图顶部的一条：这段时间里待办完成了多少、写了多少日记 / 笔记、结审记了多少、专注多久、哪天最忙。
// 点一下跳到「洞察」，统计范围自动设成 7 天（本周）/ 30 天（本月）。

struct CalRangeSummary {
    var todoTotal = 0
    var todoDone = 0
    var daily = 0
    var notes = 0
    var sjz = 0
    var focusMin = 0
    var stickyMin = 0
    var readMin = 0
    var busiest: String?

    var isEmpty: Bool { todoTotal + daily + notes + sjz + focusMin + stickyMin + readMin == 0 }
}

extension AppModel {
    func calRangeSummary(days: [String]) -> CalRangeSummary {
        let want = Set(days)
        var s = CalRangeSummary()
        for t in calTaskPool {
            guard let d = taskDay(t), want.contains(d) else { continue }
            s.todoTotal += 1
            if t.done { s.todoDone += 1 }
        }
        let cached = daily.cachedDays()
        let sjz = calSjzByDay()
        for d in days {
            s.daily += (calendarDailyCache[d]?.day ?? cached[d])?.entries.count ?? 0
            s.notes += calPlainNotes(on: d).count
            s.sjz += sjz[d]?.count ?? 0
        }
        for e in FocusLedger.shared.items where want.contains(e.day) {
            if e.isSticky { s.stickyMin += e.minutes } else { s.focusMin += e.minutes }
        }
        s.readMin = ReadingLog.shared.minutesByDay(want).values.reduce(0, +)
        let mixes = calMixes(days: days)
        s.busiest = mixes.filter { $0.value.total > 0 }.max { $0.value.total < $1.value.total }?.key
        return s
    }
}

/// 一行放不下时，从后往前丢掉放不下的项（前面的优先留着）；丢掉的挪到看不见的地方
private struct FitRow: Layout {
    var spacing: CGFloat = 10

    private func fitCount(_ subviews: Subviews, width: CGFloat) -> Int {
        var x: CGFloat = 0, n = 0
        for v in subviews {
            let w = v.sizeThatFits(.unspecified).width
            let next = x + (n > 0 ? spacing : 0) + w
            if n > 0, next > width { break }
            x = next; n += 1
        }
        return n
    }

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let n = fitCount(subviews, width: proposal.width ?? .infinity)
        var w: CGFloat = 0, h: CGFloat = 0
        for (i, v) in subviews.enumerated() where i < n {
            let s = v.sizeThatFits(.unspecified)
            w += s.width + (i > 0 ? spacing : 0); h = max(h, s.height)
        }
        return CGSize(width: w, height: h)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        let n = fitCount(subviews, width: bounds.width)
        var x = bounds.minX
        for (i, v) in subviews.enumerated() {
            let s = v.sizeThatFits(.unspecified)
            if i < n {
                v.place(at: CGPoint(x: x, y: bounds.midY), anchor: .leading, proposal: ProposedViewSize(s))
                x += s.width + spacing
            } else {
                v.place(at: CGPoint(x: bounds.maxX + 2000, y: bounds.midY), anchor: .leading, proposal: ProposedViewSize(s))
            }
        }
    }
}

struct CalRangeSummaryBar: View {
    @EnvironmentObject var model: AppModel
    let days: [String]
    /// 「本周」/「本月」
    let label: String
    /// 点开洞察时的统计范围（天）
    let scope: Int

    private struct Item: Identifiable {
        let id: String
        let name: String
        /// 窄的时候用的短名字
        let short: String
        let value: String
        let color: Color
    }

    private func items(_ s: CalRangeSummary) -> [Item] {
        var out: [Item] = []
        if s.todoDone > 0 { out.append(Item(id: "done", name: "完成", short: "完成", value: "\(s.todoDone)", color: DayMix.taskColor)) }
        if s.daily > 0 { out.append(Item(id: "daily", name: "日记", short: "日记", value: "\(s.daily)", color: DayMix.dailyColor)) }
        if s.focusMin > 0 { out.append(Item(id: "focus", name: "专注", short: "专注", value: DayMix.focusText(s.focusMin), color: DayMix.focusColor)) }
        if s.stickyMin > 0 { out.append(Item(id: "work", name: "结审工作", short: "工作", value: DayMix.focusText(s.stickyMin), color: DayMix.sjzWorkColor)) }
        if s.readMin > 0 { out.append(Item(id: "read", name: "阅读", short: "阅读", value: DayMix.focusText(s.readMin), color: DayMix.readingColor)) }
        if s.sjz > 0 { out.append(Item(id: "sjz", name: "结审", short: "结审", value: "\(s.sjz)", color: Color.teal)) }
        if s.notes > 0 { out.append(Item(id: "notes", name: "笔记", short: "笔记", value: "\(s.notes)", color: DayMix.noteColor)) }
        if let b = s.busiest { out.append(Item(id: "busy", name: "最忙", short: "最忙", value: busyText(b), color: Brand.orange)) }
        return out
    }

    var body: some View {
        let s = model.calRangeSummary(days: days)
        let list = items(s)
        let title = Text(label + "小结").font(.system(size: 12, weight: .bold)).lineLimit(1).fixedSize()
        Button {
            UserDefaults.standard.set(scope, forKey: "insights.scope")
            model.section = .insights
        } label: {
            HStack(spacing: 8) {
                Image(systemName: "chart.bar.doc.horizontal").font(.system(size: 12)).foregroundStyle(Brand.orange)
                if s.isEmpty {
                    HStack(spacing: 8) {
                        title
                        Text("还没有记录").font(.system(size: 12)).foregroundStyle(.secondary).lineLimit(1).fixedSize()
                    }
                } else {
                    // 自适应：宽的时候舒展；窗口小了先把间距和名字压紧；再窄就从后面的项开始收，最窄只剩「本周小结」
                    ViewThatFits(in: .horizontal) {
                        HStack(spacing: 10) { title; ForEach(list) { chip($0, compact: false) } }
                        HStack(spacing: 6) { title; ForEach(list) { chip($0, compact: true) } }
                        FitRow(spacing: 6) { title; ForEach(list) { chip($0, compact: true) } }
                    }
                    .clipped()
                }
                Image(systemName: "chevron.right").font(.system(size: 9, weight: .semibold)).foregroundStyle(.tertiary)
            }
            .padding(.horizontal, 10).padding(.vertical, 6)
            .background(Color.primary.opacity(0.05), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .layoutPriority(1)
        .help("点一下查看洞察（范围 \(scope) 天）")
    }

    private func chip(_ it: Item, compact: Bool) -> some View {
        HStack(spacing: compact ? 3 : 4) {
            Capsule().fill(it.color.opacity(0.9)).frame(width: 3, height: 11)
            Text(compact ? it.short : it.name).font(.system(size: compact ? 10.5 : 11)).foregroundStyle(.secondary)
            Text(it.value).font(.system(size: compact ? 10.5 : 11, weight: .bold)).monospacedDigit()
        }
        .lineLimit(1)
        .fixedSize()
    }

    private func busyText(_ day: String) -> String {
        guard let d = Day.parse(day) else { return day }
        let c = Day.cal.dateComponents([.month, .day, .weekday], from: d)
        let w = ["日", "一", "二", "三", "四", "五", "六"][max(0, (c.weekday ?? 1) - 1)]
        return "\(c.month ?? 0)/\(c.day ?? 0) 周\(w)"
    }
}
