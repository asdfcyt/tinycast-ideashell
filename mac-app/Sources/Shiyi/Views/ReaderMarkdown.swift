import SwiftUI

/*
 * AI 回答里的 Markdown：标题 / 有序无序列表（含缩进的子项）/ 引用 / 代码块 / 表格 / 分隔线，以及行内的
 * **加粗**、*斜体*、`代码`、[文字](链接)。不引入额外依赖。
 */

// MARK: - 行内

/// 自己解析行内格式，不用系统的 Markdown：CommonMark 规定 `**「词」**` 后面紧跟汉字时不算加粗，
/// 而中文回答里这种写法非常常见（系统会把星号原样显示出来）。
enum AIInline {
    // 1 加粗  2 代码  3 链接文字  4 链接地址  5 斜体  6 出处编号 [3]
    private static let regex = try! NSRegularExpression(
        pattern: #"\*\*(?=\S)(.+?)(?<=\S)\*\*|`([^`\n]+)`|\[([^\]\n]+)\]\((https?://[^)\s]+)\)|(?<![*\w])\*(?=[^\s*])([^*\n]+?)(?<=[^\s*])\*(?![*\w])|\[(\d{1,3})\](?!\()"#)

    /// `cites`：这篇文章一共有多少段。大于 0 时，回答里的 [3] 变成可点的出处标记（点了跳回原文第 3 段）；
    /// 编号超出范围的当普通文字。
    static func render(_ s: String, cites: Int = 0, docs: Bool = false) -> AttributedString {
        let ns = s as NSString
        var out = AttributedString()
        var last = 0
        for m in regex.matches(in: s, range: NSRange(location: 0, length: ns.length)) {
            if m.range.location > last {
                out += AttributedString(ns.substring(with: NSRange(location: last, length: m.range.location - last)))
            }
            last = m.range.location + m.range.length
            func g(_ i: Int) -> String? {
                let r = m.range(at: i)
                return r.location == NSNotFound ? nil : ns.substring(with: r)
            }
            if let b = g(1) {
                out += styled(render(b, cites: cites, docs: docs), .stronglyEmphasized)
            } else if let c = g(2) {
                var a = AttributedString(c)
                a.inlinePresentationIntent = .code
                out += a
            } else if let t = g(3), let u = g(4), let url = URL(string: u) {
                var a = AttributedString(t)
                a.link = url
                out += a
            } else if let i = g(5) {
                out += styled(render(i, cites: cites, docs: docs), .emphasized)
            } else if let n = g(6) {
                if cites > 0, let k = Int(n), (1...cites).contains(k), let url = URL(string: (docs ? "shiyi-doc://" : "shiyi-cite://") + "\(k)") {
                    var a = AttributedString("[\(k)]")
                    a.link = url
                    a.font = .system(size: 10.5, weight: .semibold)
                    a.baselineOffset = 3
                    out += a
                } else {
                    out += AttributedString("[\(n)]")
                }
            }
        }
        if last < ns.length { out += AttributedString(ns.substring(from: last)) }
        return out
    }

    private static func styled(_ s: AttributedString, _ intent: InlinePresentationIntent) -> AttributedString {
        var a = s
        let runs = a.runs.map { ($0.range, $0.inlinePresentationIntent ?? []) }
        for (range, old) in runs { a[range].inlinePresentationIntent = old.union(intent) }
        return a
    }
}

// MARK: - 块

struct AIMarkdown: View {
    let text: String
    /// 文章总段数（>0 时 [n] 出处标记可点）
    var cites = 0
    /// [n] 指的是文章库里的文章（点了打开那篇文章），不是当前文章的段落
    var docs = false

    private enum Kind {
        case para, head(Int), bullet(Int), num(Int, String), quote, code, rule, table
    }

    private struct Block: Identifiable {
        let id: Int
        var kind: Kind
        var text = ""
        var rows: [[String]] = []
        /// 和上一块之间的空隙
        var gap: CGFloat = 0
    }

    private static func isList(_ k: Kind) -> Bool {
        switch k {
        case .bullet, .num: return true
        default: return false
        }
    }

    private static func gap(_ p: Kind, _ c: Kind, blank: Bool) -> CGFloat {
        if case .head = p { return 5 }
        if case .head = c { return 15 }
        if isList(p) && isList(c) { return blank ? 6 : 4 }
        if isList(p) || isList(c) { return 8 }
        if case .para = p, case .para = c { return blank ? 11 : 5 }
        return 10
    }

    private var blocks: [Block] {
        var out: [Block] = []
        let lines = text.components(separatedBy: "\n")
        var i = 0
        var blank = false
        func push(_ kind: Kind, _ text: String = "", rows: [[String]] = []) {
            var b = Block(id: out.count, kind: kind, text: text, rows: rows)
            if let p = out.last { b.gap = Self.gap(p.kind, kind, blank: blank) }
            out.append(b)
            blank = false
        }
        while i < lines.count {
            let raw = lines[i]
            let t = raw.trimmingCharacters(in: .whitespaces)
            if t.isEmpty { blank = true; i += 1; continue }
            // 代码块（流式时没写完的也先当代码显示）
            if t.hasPrefix("```") {
                var code: [String] = []
                i += 1
                while i < lines.count, !lines[i].trimmingCharacters(in: .whitespaces).hasPrefix("```") {
                    code.append(lines[i])
                    i += 1
                }
                i += 1
                push(.code, code.joined(separator: "\n"))
                continue
            }
            // 表格：连续以 | 开头的行，跳过 |---|---| 那一行
            if t.hasPrefix("|") {
                var rows: [[String]] = []
                while i < lines.count {
                    let l = lines[i].trimmingCharacters(in: .whitespaces)
                    guard l.hasPrefix("|") else { break }
                    var cells = l.split(separator: "|", omittingEmptySubsequences: false).map { $0.trimmingCharacters(in: .whitespaces) }
                    if cells.first == "" { cells.removeFirst() }
                    if cells.last == "" { cells.removeLast() }
                    i += 1
                    if !cells.isEmpty, cells.allSatisfy({ $0.range(of: "^:?-{2,}:?$", options: .regularExpression) != nil }) { continue }
                    if !cells.isEmpty { rows.append(cells) }
                }
                if !rows.isEmpty { push(.table, rows: rows) }
                continue
            }
            if t.range(of: "^(-{3,}|\\*{3,}|_{3,})$", options: .regularExpression) != nil {
                push(.rule)
                i += 1
                continue
            }
            if let r = t.range(of: "^#{1,6}\\s+", options: .regularExpression) {
                push(.head(t.prefix(while: { $0 == "#" }).count), String(t[r.upperBound...]))
                i += 1
                continue
            }
            let indent = raw.prefix(while: { $0 == " " || $0 == "\t" }).reduce(0) { $0 + ($1 == "\t" ? 2 : 1) }
            let level = min(indent / 2, 2)
            if let p = ["- ", "* ", "• ", "· "].first(where: { t.hasPrefix($0) }) {
                push(.bullet(level), String(t.dropFirst(p.count)))
            } else if let r = t.range(of: "^[0-9]+([.)）]\\s+|、\\s*)", options: .regularExpression) {
                // 「3.5 亿」这种小数不算列表：数字后面的点必须跟空格
                push(.num(level, String(t[r]).trimmingCharacters(in: .whitespaces)), String(t[r.upperBound...]))
            } else if t.hasPrefix(">") {
                push(.quote, String(t.dropFirst()).trimmingCharacters(in: .whitespaces))
            } else {
                push(.para, t)
            }
            i += 1
        }
        return out
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            ForEach(blocks) { b in
                view(b).padding(.top, b.gap)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .textSelection(.enabled)
    }

    @ViewBuilder private func view(_ b: Block) -> some View {
        switch b.kind {
        case .para:
            Text(AIInline.render(b.text, cites: cites, docs: docs)).font(.system(size: 14)).lineSpacing(5)
        case let .head(level):
            Text(AIInline.render(b.text, cites: cites, docs: docs))
                .font(.system(size: level == 1 ? 16.5 : level == 2 ? 15.5 : 14.5, weight: level <= 2 ? .bold : .semibold))
                .lineSpacing(3)
        case let .bullet(level):
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Text(level == 0 ? "•" : "◦").font(.system(size: 14, weight: .bold)).foregroundStyle(Brand.orange).frame(width: 10)
                Text(AIInline.render(b.text, cites: cites, docs: docs)).font(.system(size: 14)).lineSpacing(5)
            }
            .padding(.leading, CGFloat(level) * 18)
        case let .num(level, label):
            HStack(alignment: .firstTextBaseline, spacing: 6) {
                Text(label).font(.system(size: 13.5, weight: .semibold).monospacedDigit()).foregroundStyle(Brand.orange)
                    .frame(minWidth: 18, alignment: .trailing)
                Text(AIInline.render(b.text, cites: cites, docs: docs)).font(.system(size: 14)).lineSpacing(5)
            }
            .padding(.leading, CGFloat(level) * 18)
        case .quote:
            Text(AIInline.render(b.text, cites: cites, docs: docs)).font(.system(size: 13.5)).foregroundStyle(.secondary).lineSpacing(5)
                .padding(.leading, 10)
                .overlay(alignment: .leading) { Capsule().fill(Brand.orange.opacity(0.5)).frame(width: 2.5) }
        case .code:
            ScrollView(.horizontal, showsIndicators: false) {
                Text(b.text).font(.system(size: 12.5, design: .monospaced)).lineSpacing(3).padding(10)
            }
            .background(Color.primary.opacity(0.06), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
        case .rule:
            Divider().padding(.vertical, 2)
        case .table:
            ScrollView(.horizontal, showsIndicators: false) {
                Grid(alignment: .leading, horizontalSpacing: 18, verticalSpacing: 6) {
                    ForEach(Array(b.rows.enumerated()), id: \.offset) { ri, row in
                        GridRow {
                            ForEach(Array(row.enumerated()), id: \.offset) { _, cell in
                                Text(AIInline.render(cell, cites: cites, docs: docs)).font(.system(size: 13, weight: ri == 0 ? .semibold : .regular))
                            }
                        }
                        if ri == 0 { Divider().gridCellUnsizedAxes(.horizontal) }
                    }
                }
                .padding(.vertical, 4)
            }
        }
    }
}
