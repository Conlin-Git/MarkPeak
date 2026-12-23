import SwiftUI

/// 在后台解析文件再显示，解析不了的退回系统预览
struct ParsedFile<Value: Sendable, Content: View>: View {
    let url: URL
    let parse: @Sendable (URL) -> Value?
    @ViewBuilder let content: (Value) -> Content
    @State private var value: Value?
    @State private var failed = false

    var body: some View {
        if let value {
            content(value)
        } else if failed {
            QuickLookCanvas(url: url)
        } else {
            Color.clear.task {
                let (url, parse) = (url, parse)
                value = await Task.detached(priority: .userInitiated) { parse(url) }.value
                failed = value == nil
            }
        }
    }
}

/// 日程和名片里的一行：左边是名称，右边是可以选中复制的内容
struct CardRow: View {
    let label: String
    let value: String

    init(_ label: String, _ value: String) { (self.label, self.value) = (label, value) }

    var body: some View {
        if !value.isEmpty {
            GridRow {
                Text(label).foregroundStyle(.secondary).gridColumnAlignment(.trailing)
                Text(value).textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading)
            }
        }
    }
}

extension View {
    func card() -> some View {
        font(.system(size: 13)).padding(18)
            .background(Color.primary.opacity(0.035), in: RoundedRectangle(cornerRadius: 10))
            .overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(Color.primary.opacity(0.08)))
    }
}
