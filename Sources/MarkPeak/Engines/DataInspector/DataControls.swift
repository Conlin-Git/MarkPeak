import AppKit
import SwiftUI

/// 操作条里的搜索框。⌘F 时获得焦点，Esc 清空
struct BarSearch: View {
    let prompt: String
    @Binding var text: String
    let focus: Int
    @FocusState private var focused: Bool

    var body: some View {
        TextField(prompt, text: $text).textFieldStyle(.roundedBorder).controlSize(.small).frame(width: 200).focused($focused)
            .onExitCommand { text = "" }
            .onChange(of: focus) { focused = true }
    }
}

/// 左右两栏，中间可拖动，宽度按 key 记住。窗口变窄时先压缩左栏
struct SidePanes<Side: View, Main: View>: View {
    @AppStorage private var width: Double
    @ViewBuilder let side: Side
    @ViewBuilder let main: Main
    @State private var start: Double?

    init(_ key: String, width: Double, @ViewBuilder side: () -> Side, @ViewBuilder main: () -> Main) {
        _width = AppStorage(wrappedValue: width, key)
        (self.side, self.main) = (side(), main())
    }

    var body: some View {
        GeometryReader { geometry in
            let limit = max(160, geometry.size.width - 260)
            HStack(spacing: 0) {
                side.frame(width: min(limit, max(160, width)))
                Rectangle().fill(Color(nsColor: .markpeakDivider)).frame(width: 1).padding(.horizontal, 2)
                    .contentShape(Rectangle())
                    .cursor(.resizeLeftRight, held: start != nil)
                    .gesture(DragGesture(minimumDistance: 0, coordinateSpace: .global)
                        .onChanged { value in
                            if start == nil { start = min(limit, width) }
                            width = min(limit, max(160, (start ?? width) + value.translation.width))
                        }
                        .onEnded { _ in start = nil })
                main.frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
    }
}

/// 关窗口时记下阅读位置、删掉临时文件
@MainActor
final class CloseWatch {
    nonisolated(unsafe) private var token: NSObjectProtocol?

    init(_ window: @escaping () -> NSWindow?, _ action: @escaping () -> Void) {
        token = NotificationCenter.default.addObserver(forName: NSWindow.willCloseNotification, object: nil, queue: .main) { note in
            let closed = (note.object as? NSWindow).map(ObjectIdentifier.init)
            MainActor.assumeIsolated { if let current = window(), ObjectIdentifier(current) == closed { action() } }
        }
    }
    deinit { if let token { NotificationCenter.default.removeObserver(token) } }
}

/// 表格和树里的一格文字，垂直居中
final class TextCell: NSTableCellView {
    let label = NSTextField(labelWithString: "")

    init(_ id: NSUserInterfaceItemIdentifier, font: NSFont, alignment: NSTextAlignment = .left) {
        super.init(frame: .zero)
        identifier = id
        (label.font, label.alignment, label.lineBreakMode) = (font, alignment, .byTruncatingTail)
        label.translatesAutoresizingMaskIntoConstraints = false
        addSubview(label)
        NSLayoutConstraint.activate([label.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 2), label.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -2), label.centerYAnchor.constraint(equalTo: centerYAnchor)])
        textField = label
    }
    required init?(coder: NSCoder) { fatalError("init(coder:) 未使用") }
}
