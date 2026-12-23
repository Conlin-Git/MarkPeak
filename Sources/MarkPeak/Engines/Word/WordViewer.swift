import SwiftUI

struct WordViewer: View {
    let url: URL
    @StateObject private var session: WordSession
    @ObservedObject private var settings = ReadingSettings.shared
    @Environment(\.colorScheme) private var scheme
    @State private var width: CGFloat = 1000

    init(url: URL) {
        self.url = url
        _session = StateObject(wrappedValue: WordSession(url: url))
    }

    var body: some View {
        AssetShell(url: url, session: session) {
            switch session.phase {
            case .locked: ExternalOnly(url: url, reason: "文件有密码保护，请用 Word 或 Pages 打开。")
            case .unreadable: QuickLookCanvas(url: url)
            case .loading, .ready: document
            }
        }
        .onAppear { session.applyTheme(dark: scheme == .dark); session.start() }
        .onDisappear { session.close() }
        .onChange(of: scheme) { session.applyTheme(dark: $1 == .dark) }
        .onChange(of: settings.style) { session.applyTheme(dark: scheme == .dark) }
    }

    private var document: some View {
        VStack(spacing: 0) {
            ViewerBar {
                ViewerTool("magnifyingglass", "查找（⌘F）") { session.showFind() }
                ViewerSeparator()
                ViewerTool("minus.magnifyingglass", "缩小（⌘-）") { session.zoomOut() }
                ViewerTool("plus.magnifyingglass", "放大（⌘+）") { session.zoomIn() }
                ViewerTool("1.magnifyingglass", "实际大小（⌘0）") { session.zoomReset() }
                ViewerSeparator()
                ViewerTool("printer", "打印（⌘P）") { session.printDocument() }
            }
            .disabled(session.phase != .ready)
            HStack(spacing: 0) {
                if session.outlineVisible, !session.outline.isEmpty, width >= 640 { // 窗口窄时先保证正文
                    WordOutline(session: session)
                    Divider()
                }
                CanvasView(canvas: session.canvas)
                    .overlay { if session.phase == .loading { ProgressView().controlSize(.small) } }
                    .overlay(alignment: .topTrailing) { OfficeFindBar(find: session.find) }
            }
        }
        .background(GeometryReader { geometry in Color.clear.onChange(of: geometry.size.width, initial: true) { width = $1 } })
        .background(Color(nsColor: .markpeakPaper))
        .background {
            Button("目录") { session.toggleOutline() }.keyboardShortcut("o", modifiers: [.command, .shift])
                .disabled(session.outline.isEmpty).opacity(0).accessibilityHidden(true)
        }
    }
}

/// 目录。最浅的一级顶格，其余依次缩进
private struct WordOutline: View {
    @ObservedObject var session: WordSession

    var body: some View {
        let top = session.outline.map(\.level).min() ?? 1
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 1) {
                ForEach(session.outline) { heading in OutlineRow(heading: heading, indent: heading.level - top) { session.jump(heading) } }
            }
            .padding(8)
        }
        .frame(width: 220)
        .background(Color(nsColor: .markpeakEditorBackground))
    }
}

private struct OutlineRow: View {
    let heading: WordSession.Heading
    let indent: Int
    let action: () -> Void
    @State private var hovering = false

    var body: some View {
        Button(action: action) {
            Text(heading.title).font(.system(size: 12.5, weight: indent == 0 ? .medium : .regular)).lineLimit(2).multilineTextAlignment(.leading)
                .foregroundStyle(indent == 0 ? .primary : .secondary)
                .padding(.vertical, 4).padding(.trailing, 8).padding(.leading, 8 + CGFloat(min(indent, 5)) * 12)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(.primary.opacity(hovering ? 0.06 : 0), in: RoundedRectangle(cornerRadius: 5))
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .cursor(.pointingHand, hovering: $hovering)
    }
}
