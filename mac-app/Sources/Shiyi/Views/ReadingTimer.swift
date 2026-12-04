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
            .lineLimit(1).fixedSize()
            .padding(.horizontal, 4)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .fixedSize()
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

/// 目录里的阅读标记：读到一半显示进度环，读完（滚到结尾且读够时间）显示打勾；没读过的不显示
struct ReadRing: View {
    @ObservedObject private var positions = ReaderPositions.shared
    let key: String

    var body: some View {
        if positions.isDone(key) {
            Image(systemName: "checkmark.circle.fill")
                .font(.system(size: 13)).foregroundStyle(Color.green)
                .frame(width: 13, height: 13)
                .help("已读完")
        } else if let r = positions.ratio(for: key) {
            ZStack {
                Circle().stroke(Color.primary.opacity(0.14), lineWidth: 2)
                Circle().trim(from: 0, to: CGFloat(r))
                    .stroke(Brand.orange, style: StrokeStyle(lineWidth: 2, lineCap: .round))
                    .rotationEffect(.degrees(-90))
            }
            .frame(width: 13, height: 13)
            .help("读到 \(Int((r * 100).rounded()))%")
        }
    }
}

/// 阅读页标题栏上的「读完」勾选：自动判定读完之外，也可以手动勾选 / 取消
struct ReadDoneButton: View {
    @ObservedObject private var positions = ReaderPositions.shared
    @ObservedObject var reader: ReaderController

    var body: some View {
        if let key = reader.currentArticleKey {
            let done = positions.isDone(key)
            Button { positions.toggleDone(key) } label: {
                Image(systemName: done ? "checkmark.circle.fill" : "checkmark.circle")
                    .foregroundStyle(done ? Color.green : Color.primary)
            }
            .help(done ? "已读完，点一下取消" : "标为读完（读完的文章在目录里显示打勾）")
        }
    }
}
