import AppKit
import SwiftUI

/// 点一处划线弹出的批注小卡片：写批注 / 删除划线
struct HighlightEditor: View {
    @ObservedObject var reader: ReaderController
    @ObservedObject private var store = HighlightStore.shared
    let edit: ReaderController.HLEdit
    @State private var note = ""
    @FocusState private var focused: Bool

    private static let width: CGFloat = 300

    private var quote: String {
        guard let k = reader.articleKey else { return "" }
        return store.items(k).first { $0.id == edit.id }?.text ?? ""
    }

    var body: some View {
        let viewW = reader.webView.bounds.width, viewH = reader.webView.bounds.height
        let x = min(max(edit.rect.minX, 10), max(10, viewW - Self.width - 10))
        // 优先放在划线下面；下面放不下就放上面
        let below = edit.rect.maxY + 8 + 160 < viewH
        let y = below ? edit.rect.maxY + 8 : max(8, edit.rect.minY - 168)
        VStack(alignment: .leading, spacing: 10) {
            // 划的那句话
            HStack(alignment: .top, spacing: 8) {
                RoundedRectangle(cornerRadius: 1.5, style: .continuous).fill(Color.yellow).frame(width: 3)
                Text(quote).font(.system(size: 12)).foregroundStyle(.secondary).lineLimit(2).multilineTextAlignment(.leading)
            }
            .fixedSize(horizontal: false, vertical: true)

            // 批注输入：无边框，浅底，聚焦时不画蓝色描边
            TextField("写下你的想法…", text: $note, axis: .vertical)
                .textFieldStyle(.plain)
                .font(.system(size: 13.5))
                .lineLimit(2 ... 6)
                .focused($focused)
                .focusEffectDisabled()
                .onSubmit { done() }
                .padding(.horizontal, 10).padding(.vertical, 8)
                .background(Color.primary.opacity(0.06), in: RoundedRectangle(cornerRadius: 9, style: .continuous))

            HStack(spacing: 10) {
                Button { reader.removeHighlight(edit.id) } label: {
                    Image(systemName: "trash").font(.system(size: 12.5)).foregroundStyle(.secondary)
                }
                .buttonStyle(.plain).help("删除这处划线")
                Spacer()
                Text("↩ 保存").font(.system(size: 11)).foregroundStyle(.tertiary)
                Button { done() } label: {
                    Text("完成").font(.system(size: 12, weight: .semibold)).foregroundStyle(.white)
                        .padding(.horizontal, 14).padding(.vertical, 4)
                        .background(Brand.orange, in: Capsule())
                }
                .buttonStyle(.plain)
            }
        }
        .padding(14)
        .frame(width: Self.width)
        .background(Color(nsColor: .windowBackgroundColor), in: RoundedRectangle(cornerRadius: 14, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 14, style: .continuous).strokeBorder(Color.primary.opacity(0.08), lineWidth: 0.5))
        .shadow(color: .black.opacity(0.14), radius: 14, y: 5)
        .offset(x: x, y: y)
        .onAppear {
            if let k = reader.articleKey { note = store.items(k).first { $0.id == edit.id }?.note ?? "" }
            focused = true
        }
        .onDisappear { reader.setHighlightNote(edit.id, note) }
        .onExitCommand { done() }
    }

    private func done() {
        reader.setHighlightNote(edit.id, note)
        reader.hlEdit = nil
    }
}

/// 标题栏上的「划线与批注」：这篇文章划过的句子，点一下滚到那里；可复制成 Markdown 或存成便签
struct HighlightsButton: View {
    @ObservedObject var reader: ReaderController
    @ObservedObject private var store = HighlightStore.shared
    @State private var show = false

    var body: some View {
        if let key = reader.articleKey, reader.article {
            let list = store.items(key)
            Button { show.toggle() } label: {
                Image(systemName: "highlighter").foregroundStyle(list.isEmpty ? Color.primary : Brand.orange)
            }
            .help(list.isEmpty ? "划线与批注：在文章里选中文字，点「划线」或「批注」" : "这篇有 \(list.count) 处划线")
            .popover(isPresented: $show, arrowEdge: .bottom) { panel(key, list) }
        }
    }

    private func panel(_ key: String, _ list: [Highlight]) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text("划线与批注").font(.headline)
                Spacer()
                Text("\(list.count) 处").font(.caption).foregroundStyle(.secondary)
            }
            if list.isEmpty {
                Text("在文章里选中文字，点浮条上的「划线」或「批注」。划过的句子下次打开会自动标出来。")
                    .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            } else {
                ScrollView {
                    VStack(alignment: .leading, spacing: 4) {
                        ForEach(list) { h in
                            Button {
                                reader.locateHighlight(h.id)
                            } label: {
                                VStack(alignment: .leading, spacing: 3) {
                                    HStack(alignment: .top, spacing: 6) {
                                        Rectangle().fill(Color.yellow.opacity(0.8)).frame(width: 3)
                                        Text(h.text).font(.callout).lineLimit(3).multilineTextAlignment(.leading)
                                    }
                                    if !h.note.isEmpty {
                                        Label(h.note, systemImage: "square.and.pencil").font(.caption).foregroundStyle(Brand.orange).lineLimit(3)
                                    }
                                }
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .padding(.vertical, 5).padding(.horizontal, 6)
                                .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                            .contextMenu { Button("删除划线", role: .destructive) { reader.removeHighlight(h.id) } }
                        }
                    }
                }
                .frame(maxHeight: 320)
                HStack {
                    Button("复制为 Markdown") {
                        NSPasteboard.general.clearContents()
                        NSPasteboard.general.setString(store.markdown(key: key), forType: .string)
                        AppModel.current?.showNotice("已复制这篇的划线和批注")
                    }
                    Button("存成便签") { StickyController.shared.create(text: store.markdown(key: key)) }
                }
                .controlSize(.small)
            }
        }
        .padding(14)
        .frame(width: 340)
    }
}
