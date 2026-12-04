import SwiftUI

/// 标题栏上的阅读计时器：打开文章自动开始，只在你正在读时走；点一下暂停 / 继续。
/// 没在读的时候显示今天已经读了多久。
struct ReadingTimerPill: View {
    @ObservedObject private var log = ReadingLog.shared

    var body: some View {
        let state = log.state
        Button { log.togglePause() } label: {
            HStack(spacing: 5) {
                Image(systemName: state == .paused ? "pause.fill" : "book.fill")
                    .font(.system(size: 11))
                    .foregroundStyle(state == .reading ? DayMix.readingColor : Color.secondary)
                if state == .idle {
                    Text(Self.todayText(log.todaySeconds)).font(.system(size: 12, weight: .medium)).foregroundStyle(.secondary)
                } else {
                    ClockText(clock: log.clock)
                }
            }
            .padding(.horizontal, 4)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(state == .idle)
        .help(helpText(state))
    }

    private func helpText(_ s: ReadingLog.State) -> String {
        let today = "今天已读 " + Self.spoken(log.todaySeconds)
        switch s {
        case .idle: return "阅读计时：打开文章自动开始，只在你正在读时计时，会记到日历里。" + today
        case .reading: return "正在计时，点一下暂停。" + today
        case .paused: return "已暂停（离开阅读页、切到别的应用、或一段时间没操作都会暂停），点一下继续。" + today
        }
    }

    private struct ClockText: View {
        @ObservedObject var clock: ReadingClock
        var body: some View {
            Text(ReadingTimerPill.clockString(clock.seconds))
                .font(.system(size: 12, weight: .medium)).monospacedDigit()
        }
    }

    static func clockString(_ s: Int) -> String {
        s >= 3600 ? String(format: "%d:%02d:%02d", s / 3600, s % 3600 / 60, s % 60) : String(format: "%02d:%02d", s / 60, s % 60)
    }

    /// 空闲时标题栏上的文字
    static func todayText(_ s: Int) -> String { s < 60 ? "阅读" : "今日 " + DayMix.focusText(s / 60) }

    static func spoken(_ s: Int) -> String { s < 60 ? "不到 1 分钟" : DayMix.focusText(s / 60) }
}

/// 日历右侧「这一天」里的阅读：什么时候读了什么、读了多久，用来鼓励自己
struct ReadingDayCard: View {
    @EnvironmentObject var model: AppModel
    let entries: [ReadingEntry]

    private static let hm: DateFormatter = {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "HH:mm"
        return f
    }()

    var body: some View {
        let total = entries.reduce(0) { $0 + $1.seconds }
        let articles = Set(entries.map { $0.link.isEmpty ? $0.id : $0.link }).count
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 6) {
                Image(systemName: "book.fill").font(.system(size: 12)).foregroundStyle(DayMix.readingColor)
                Text("读了 \(articles) 篇 · 共 \(ReadingTimerPill.spoken(total))").font(.system(size: 13, weight: .semibold))
            }
            VStack(alignment: .leading, spacing: 2) {
                ForEach(entries) { row($0) }
            }
        }
        .padding(.horizontal, 12).padding(.vertical, 10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(DayMix.readingColor.opacity(0.09), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
    }

    private func row(_ e: ReadingEntry) -> some View {
        let title = e.title.isEmpty ? (e.source.isEmpty ? "未命名文章" : e.source) : e.title
        return Button {
            if !e.link.isEmpty { model.openArticle(e.link) }
        } label: {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Text(Self.hm.string(from: e.startDate)).font(.system(size: 11)).monospacedDigit().foregroundStyle(.secondary)
                    .frame(width: 38, alignment: .leading)
                VStack(alignment: .leading, spacing: 1) {
                    Text(title).font(.system(size: 12.5)).lineLimit(2).multilineTextAlignment(.leading)
                    if !e.source.isEmpty && !e.title.isEmpty {
                        Text(e.source).font(.system(size: 10.5)).foregroundStyle(.tertiary).lineLimit(1)
                    }
                }
                Spacer(minLength: 4)
                Text(e.seconds < 60 ? "<1分" : DayMix.focusText(e.minutes)).font(.system(size: 11, weight: .medium)).monospacedDigit()
                    .foregroundStyle(.secondary)
            }
            .padding(.vertical, 3)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help(e.link.isEmpty ? title : "回到信息页打开这篇文章")
    }
}
