import AppKit
import SwiftUI

/// 窗口工具栏和格式工具栏共用：图标按钮同样大小，悬停时加底色
struct ToolButtonStyle: ButtonStyle {
    var active = false
    var size: CGFloat = 13

    func makeBody(configuration: Configuration) -> some View {
        ToolButtonBody(configuration: configuration, active: active, size: size)
    }

    private struct ToolButtonBody: View {
        let configuration: ButtonStyleConfiguration
        let active: Bool
        let size: CGFloat
        @Environment(\.isEnabled) private var isEnabled
        @State private var hovering = false

        var body: some View {
            configuration.label
                .font(.system(size: size, weight: size > 13 ? .regular : .medium))
                .frame(width: 30, height: 26)
                .foregroundStyle(active ? Color.accentColor : Color.primary.opacity(isEnabled ? 0.78 : 0.25))
                .background(
                    RoundedRectangle(cornerRadius: 6)
                        .fill(active ? Color.accentColor.opacity(0.16)
                              : configuration.isPressed ? Color.primary.opacity(0.12)
                              : hovering && isEnabled ? Color.primary.opacity(0.06) : Color.clear)
                )
                .contentShape(Rectangle())
                .cursor(.pointingHand, hovering: $hovering)
        }
    }
}

/// 各引擎工具栏下方的操作条，与 Markdown 的格式工具栏同样高度和底色
struct ViewerBar<Content: View>: View {
    @ObservedObject private var settings = ReadingSettings.shared // 换主题后重新取色
    @ViewBuilder let content: Content
    var body: some View {
        VStack(spacing: 0) {
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 2) { content }.padding(.horizontal, 12).frame(height: 40)
            }
            .frame(height: 40)
            Divider()
        }
        .background(Color(nsColor: .markpeakPaper))
    }
}

/// 操作条里的图标按钮
struct ViewerTool: View {
    let symbol: String
    let help: String
    var active = false
    var disabled = false
    let action: () -> Void

    init(_ symbol: String, _ help: String, active: Bool = false, disabled: Bool = false, action: @escaping () -> Void) {
        (self.symbol, self.help, self.active, self.disabled, self.action) = (symbol, help, active, disabled, action)
    }

    var body: some View {
        Button(action: action) { Image(systemName: symbol) }
            .buttonStyle(ToolButtonStyle(active: active))
            .disabled(disabled)
            .hint(help)
            .accessibilityLabel(help.components(separatedBy: "（").first ?? help)
    }
}

struct ViewerSeparator: View {
    var body: some View {
        Rectangle().fill(Color.primary.opacity(0.12)).frame(width: 1, height: 18).padding(.horizontal, 6)
    }
}

extension View {
    /// 可点击控件：悬停时显示手型光标（禁用时不显示）
    func pointingHandCursor() -> some View {
        modifier(HoverCursor(cursor: .pointingHand, hovering: nil, held: false))
    }

    /// 悬停时显示指定光标；held 为 true 时（如拖动中）离开区域也保持
    func cursor(_ cursor: NSCursor, hovering: Binding<Bool>? = nil, held: Bool = false) -> some View {
        modifier(HoverCursor(cursor: cursor, hovering: hovering, held: held))
    }
}

/// 用 onContinuousHover 在每次移动时设置光标：
/// 盖在 WKWebView / NSTextView 上方时，它们会按自己的区域重设光标，只在进入时设置一次会被覆盖
private struct HoverCursor: ViewModifier {
    let cursor: NSCursor
    let hovering: Binding<Bool>?
    let held: Bool
    @Environment(\.isEnabled) private var isEnabled
    @State private var inside = false

    func body(content: Content) -> some View {
        content
            .onContinuousHover { phase in
                switch phase {
                case .active:
                    if !inside { setInside(true) }
                    if isEnabled { cursor.set() }
                case .ended:
                    setInside(false)
                    if !held { NSCursor.arrow.set() }
                }
            }
            .onChange(of: isEnabled) { _, enabled in
                guard inside else { return }
                (enabled ? cursor : NSCursor.arrow).set()
            }
            .onDisappear {
                if inside { NSCursor.arrow.set() }
                setInside(false)
            }
    }

    private func setInside(_ value: Bool) {
        guard inside != value else { return }
        inside = value
        hovering?.wrappedValue = value
    }
}
