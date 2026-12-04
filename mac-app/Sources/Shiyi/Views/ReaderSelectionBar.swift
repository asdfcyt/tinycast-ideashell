import SwiftUI

/// 选中文字后，在选区旁边弹出的 AI 小浮条：解释 / 白话 / 翻译 / 追问（Sider、Monica 的划词交互）。
/// 在文章里拖选文字，松开鼠标就出现；点一下按钮就问，不用再右键。
struct ReaderSelectionBar: View {
    @ObservedObject var reader: ReaderController
    let rect: ReaderController.SelRect

    private static let size = CGSize(width: 366, height: 34)

    var body: some View {
        let w = Self.size.width, h = Self.size.height
        let viewW = reader.webView.bounds.width, viewH = reader.webView.bounds.height
        // 优先放在选区上方；上面放不下（选区在窗口最上面）就放在最后一行下面
        let above = rect.first.minY - h - 8 >= 6
        let cx = above ? rect.first.midX : rect.last.midX
        let x = min(max(cx - w / 2, 10), max(10, viewW - w - 10))
        let y = above ? rect.first.minY - h - 8 : rect.last.maxY + 8
        // 选区滚出窗口了就不显示
        let visible = rect.last.maxY > 0 && rect.first.minY < viewH - 20
        HStack(spacing: 0) {
            hlItem("highlighter", "划线", note: false)
            hlItem("square.and.pencil", "批注", note: true)
            item("lightbulb", "解释") { reader.askAI(.explain, quote: reader.selection) }
            item("text.bubble", "白话") { reader.askAI(.plain, quote: reader.selection) }
            item("character.bubble", "翻译") { reader.askAI(.translate, quote: reader.selection) }
            item("ellipsis.bubble", "追问") { reader.askAI(.ask(""), quote: reader.selection) }
        }
        .padding(.horizontal, 5)
        .frame(width: w, height: h)
        .background(.regularMaterial, in: Capsule())
        .overlay(Capsule().strokeBorder(Color.primary.opacity(0.1), lineWidth: 0.5))
        .shadow(color: .black.opacity(0.16), radius: 10, y: 3)
        .offset(x: x, y: y)
        .opacity(visible ? 1 : 0)
        .allowsHitTesting(visible)
    }

    /// 划线 / 批注：把选中的文字标黄存下来（批注接着弹出输入框）
    private func hlItem(_ icon: String, _ text: String, note: Bool) -> some View {
        Button {
            if reader.selection.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { return }
            Task { await reader.addHighlight(thenNote: note) }
        } label: {
            HStack(spacing: 4) {
                Image(systemName: icon).font(.system(size: 11.5, weight: .semibold)).foregroundStyle(Color.yellow)
                Text(text).font(.system(size: 12.5, weight: .medium))
            }
            .frame(maxWidth: .infinity, minHeight: 28)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    private func item(_ icon: String, _ text: String, _ action: @escaping () -> Void) -> some View {
        Button {
            let q = reader.selection
            if q.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { return }
            action()
            reader.dismissSelectionBar()
        } label: {
            HStack(spacing: 4) {
                Image(systemName: icon).font(.system(size: 11.5, weight: .semibold)).foregroundStyle(Brand.orange)
                Text(text).font(.system(size: 12.5, weight: .medium))
            }
            .frame(maxWidth: .infinity, minHeight: 28)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }
}
