import SwiftUI

// MARK: - 渲染图：一天里各类内容的构成
//
// 月 / 年视图的格子底色按这一天「有什么」调出来：待办（橙）、笔记（蓝灰）、线索（黄）、想法（青）、
// 取证单（紫）、资料清单（蓝）、小结 / 日报（绿）、文书（粉）、专注时长（红）。
// 内容越多颜色越浓（封顶很浅，只做底色）；格子底边再画一条细的构成条，各色占多宽就是占多少比例。

struct DayMix: Equatable {
    struct Part: Equatable, Identifiable {
        let key: String
        /// 图例里的名字
        let name: String
        let color: Color
        /// 占比用的权重：一件事记 1；专注每 30 分钟记 1（最多 6）
        let weight: Double
        let text: String
        /// 色块里写的数字：数量；专注写时长
        let short: String
        var id: String { key }
    }

    var parts: [Part] = []
    /// 热力档位 0...4（0 = 没有内容；按这批日子的四分位划分），决定底色浓淡
    var tier = 0

    var isEmpty: Bool { parts.isEmpty }
    var total: Double { parts.reduce(0) { $0 + $1.weight } }
    /// 底色浓度：最闲的有内容的一天约 0.04，最忙的一天约 0.30；差别拉开，一眼看出哪天更活跃
    var intensity: Double { [0, 0.06, 0.14, 0.23, 0.34][min(max(tier, 0), 4)] }
    var summary: String { parts.map(\.text).joined(separator: " · ") }

    static let dailyColor = Brand.orange
    static let taskColor = Color(red: 0.30, green: 0.34, blue: 0.40)
    /// 笔记：和右侧时间线里的黑色三角一致（深色模式下自动变白）
    static let noteColor = Color.primary.opacity(0.85)
    static let sjzWorkColor = Color(red: 0.40, green: 0.42, blue: 0.86)
    static let focusColor = Color(red: 0.90, green: 0.36, blue: 0.36)
    /// 阅读：纸张的暖棕色
    static let readingColor = Color(red: 0.66, green: 0.47, blue: 0.28)

    /// 图例：一天里可能有的全部类型（不管这个月有没有）
    static var legend: [(name: String, color: Color)] {
        [("日记", dailyColor), ("待办", taskColor), ("笔记", noteColor)]
            + [SjzCalItem.Kind.clue, .idea, .evidence, .dataRequest, .summary, .doc].map { k in
                (SjzCalItem(id: "", kind: k, project: "", projectTitle: "", title: "", day: "").kindLabel
                    .replacingOccurrences(of: "疑点", with: "").replacingOccurrences(of: "工作", with: "").replacingOccurrences(of: "更新", with: ""),
                 SjzCalItem.color(for: k))
            }
            + [("专注", focusColor), ("阅读", readingColor)]
    }

    static func make(daily: Int = 0, tasks: Int, notes: Int, sjz: [SjzCalItem], focusMin: Int, stickyMin: Int = 0, readMin: Int = 0) -> DayMix {
        var m = DayMix()
        if daily > 0 { m.parts.append(Part(key: "daily", name: "日记", color: dailyColor, weight: Double(daily), text: "\(daily) 日记", short: "\(daily)")) }
        if tasks > 0 { m.parts.append(Part(key: "task", name: "待办", color: taskColor, weight: Double(tasks), text: "\(tasks) 待办", short: "\(tasks)")) }
        if notes > 0 { m.parts.append(Part(key: "note", name: "笔记", color: noteColor, weight: Double(notes), text: "\(notes) 笔记", short: "\(notes)")) }
        for g in SjzGroup.groups(sjz) {
            m.parts.append(Part(key: g.id, name: g.name, color: g.color, weight: Double(g.items.count), text: g.text, short: "\(g.items.count)"))
        }
        if focusMin > 0 {
            m.parts.append(Part(key: "focus", name: "专注", color: focusColor, weight: min(Double(focusMin) / 30, 6),
                                text: "专注 " + focusText(focusMin), short: focusText(focusMin)))
        }
        if stickyMin > 0 {
            m.parts.append(Part(key: "sjzwork", name: "结审工作", color: sjzWorkColor, weight: min(Double(stickyMin) / 30, 6),
                                text: "结审工作 " + focusText(stickyMin), short: focusText(stickyMin)))
        }
        if readMin > 0 {
            m.parts.append(Part(key: "reading", name: "阅读", color: readingColor, weight: min(Double(readMin) / 30, 6),
                                text: "阅读 " + focusText(readMin), short: focusText(readMin)))
        }
        return m
    }

    /// 超过一小时用小数：255 分钟 → 4.3h，省地方；不到一小时写分钟
    static func focusText(_ min: Int) -> String {
        guard min >= 60 else { return "\(min)分" }
        let h = (Double(min) / 60 * 10).rounded() / 10
        return (h == h.rounded() ? "\(Int(h))" : String(format: "%.1f", h)) + "h"
    }
}

extension AppModel {
    /// 某一天的专注分钟（番茄 / 自由专注）和结审便签在前台的分钟（结审工作时间）
    func focusMinutes(on day: String) -> (focus: Int, sticky: Int) {
        var f = 0, s = 0
        for e in FocusLedger.shared.items where e.day == day { if e.isSticky { s += e.minutes } else { f += e.minutes } }
        return (f, s)
    }

    /// 这天的笔记（不含 Daily Note 本身：Daily Note 的内容已经拆成「日记」条目）
    func calPlainNotes(on d: String) -> [NoteInfo] {
        let known = calendarDailyCache[d]?.day?.noteId ?? daily.cachedDays()[d]?.noteId
        return (calendarNotes[d] ?? []).filter { n in
            if let known, n.id == known { return false }
            if n.tags.contains(where: { $0.lowercased().replacingOccurrences(of: "#", with: "") == "daily-note" }) { return false }
            let t = n.title.trimmed
            return !(t == d || t.lowercased() == "daily note")
        }
    }

    /// 这些天各自的渲染图数据（待办 / 笔记 / 结审事项 / 专注时长）
    func calMixes(days: [String]) -> [String: DayMix] {
        let want = Set(days)
        var taskN: [String: Int] = [:]
        for t in calTaskPool { if let d = taskDay(t), want.contains(d) { taskN[d, default: 0] += 1 } }
        let sjz = calSjzByDay()
        var focus: [String: Int] = [:], sticky: [String: Int] = [:]
        for e in FocusLedger.shared.items {
            let d = e.day
            guard want.contains(d) else { continue }
            if e.isSticky { sticky[d, default: 0] += e.minutes } else { focus[d, default: 0] += e.minutes }
        }
        let reading = ReadingLog.shared.minutesByDay(want)
        let cached = daily.cachedDays()
        var out: [String: DayMix] = [:]
        for d in days {
            // 日记：这天 Daily Note 里拆出的条数；Daily Note 本身不再算一条笔记
            let dd = calendarDailyCache[d]?.day ?? cached[d]
            let dailyN = dd?.entries.count ?? 0
            let notes = calPlainNotes(on: d).count
            let m = DayMix.make(daily: dailyN, tasks: taskN[d] ?? 0, notes: notes, sjz: sjz[d] ?? [],
                                focusMin: focus[d] ?? 0, stickyMin: sticky[d] ?? 0, readMin: reading[d] ?? 0)
            if !m.isEmpty { out[d] = m }
        }
        // 热力档位：把有内容的日子按活跃度（构成权重合计）的四分位分成 4 档
        let sorted = out.values.map(\.total).sorted()
        func quantile(_ q: Double) -> Double { sorted.isEmpty ? 0 : sorted[min(Int(Double(sorted.count - 1) * q), sorted.count - 1)] }
        let cuts = [quantile(0.25), quantile(0.5), quantile(0.75)]
        for (d, m) in out {
            var m2 = m
            m2.tier = 1 + cuts.filter { m.total > $0 }.count
            out[d] = m2
        }
        return out
    }
}

/// 格子底色：按活跃度分 4 档的单色热力（空白 → 浅 → 深），档位按这批日子的四分位划分，档与档之间差别明显
struct DayMixBackground: View {
    let mix: DayMix
    var fade: Double = 1

    var body: some View {
        Brand.orange.opacity(mix.intensity * fade).allowsHitTesting(false)
    }
}

/// 格子底边的构成条：各色按权重占宽度
struct DayMixBar: View {
    let mix: DayMix
    var height: CGFloat = 3

    var body: some View {
        GeometryReader { g in
            let total = max(mix.total, 0.001)
            HStack(spacing: 1) {
                ForEach(mix.parts) { p in
                    Capsule().fill(p.color.opacity(0.85))
                        .frame(width: max(g.size.width * p.weight / total - 1, 2))
                }
            }
        }
        .frame(height: height)
        .allowsHitTesting(false)
    }
}

/// 简单的自动换行布局（右侧面板底部的构成条用）
struct WrapLayout: Layout {
    var spacing: CGFloat = 10
    var lineSpacing: CGFloat = 6

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let w = proposal.width ?? .infinity
        var x: CGFloat = 0, y: CGFloat = 0, rowH: CGFloat = 0, maxX: CGFloat = 0
        for v in subviews {
            let s = v.sizeThatFits(.unspecified)
            if x > 0, x + s.width > w { x = 0; y += rowH + lineSpacing; rowH = 0 }
            x += s.width + spacing; rowH = max(rowH, s.height); maxX = max(maxX, x - spacing)
        }
        return CGSize(width: proposal.width ?? maxX, height: y + rowH)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        var x = bounds.minX, y = bounds.minY, rowH: CGFloat = 0
        for v in subviews {
            let s = v.sizeThatFits(.unspecified)
            if x > bounds.minX, x + s.width > bounds.maxX { x = bounds.minX; y += rowH + lineSpacing; rowH = 0 }
            v.place(at: CGPoint(x: x, y: y), proposal: ProposedViewSize(s))
            x += s.width + spacing; rowH = max(rowH, s.height)
        }
    }
}

/// 右侧「这一天」面板底部：这一天都有哪些内容——色条 + 名称 + 数字（专注 / 结审工作是时长）
struct DayMixStrip: View {
    let parts: [DayMix.Part]

    /// 名字多于两个字时缩成两个字（「线索编辑」→「编辑」），一行放得下更多；完整名字放在悬停提示里
    private func shortName(_ n: String) -> String {
        if n.count <= 2 { return n }
        if n.hasSuffix("编辑") { return "编辑" }
        return String(n.prefix(2))
    }

    private func item(_ p: DayMix.Part, compact: Bool) -> some View {
        HStack(spacing: compact ? 3 : 4) {
            Capsule().fill(p.color.opacity(0.9)).frame(width: 3, height: 11)
            Text(compact ? shortName(p.name) : p.name).font(.system(size: 11)).foregroundStyle(.secondary)
            Text(p.short).font(.system(size: 11, weight: .bold)).monospacedDigit()
        }
        .fixedSize()
        .help(p.name + " " + p.short)
    }

    var body: some View {
        // 能一行放下就一行；放不下换成简称，行距收紧
        ViewThatFits(in: .horizontal) {
            HStack(spacing: 10) { ForEach(parts) { item($0, compact: false) } }
            WrapLayout(spacing: 8, lineSpacing: 3) { ForEach(parts) { item($0, compact: true) } }
        }
        .padding(.horizontal, 16).padding(.vertical, 6)
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}
