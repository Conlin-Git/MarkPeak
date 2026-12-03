import AppKit
import SwiftUI
import WebKit

struct ContentView: View {
    @Binding var document: MarkdownDocument
    let fileURL: URL?

    @StateObject private var session = DocumentSession()
    @AppStorage("splitFraction") private var splitFraction = 0.5
    @Environment(\.colorScheme) private var colorScheme
    @State private var didAppear = false

    var body: some View {
        GeometryReader { geo in
            let width = geo.size.width
            let editorWidth: CGFloat = switch session.mode {
            case .preview: 0
            case .edit: width
            case .split: (width * splitFraction).rounded()
            }
            HStack(spacing: 0) {
                EditorView(text: $document.text, session: session)
                    .frame(width: editorWidth)
                    .opacity(editorWidth > 0 ? 1 : 0)
                    .allowsHitTesting(editorWidth > 0)
                if session.mode == .split {
                    SplitDivider(fraction: $splitFraction, totalWidth: width)
                }
                PreviewView(session: session)
                    .frame(width: max(0, width - editorWidth - (session.mode == .split ? 1 : 0)))
                    .opacity(session.mode == .edit ? 0 : 1)
                    .allowsHitTesting(session.mode != .edit)
            }
        }
        .background(Color(nsColor: .markpeakPaper))
        .overlay(alignment: .bottom) { toastView }
        .toolbar { toolbarContent }
        .focusedSceneObject(session)
        .onAppear {
            guard !didAppear else { return }
            didAppear = true
            if document.text.isEmpty { session.mode = .edit }
            session.attach(fileURL: fileURL, markdown: document.text)
        }
        .onChange(of: document.text) { _, newValue in session.update(markdown: newValue) }
        .onChange(of: fileURL) { _, newValue in session.fileURL = newValue }
    }

    @ToolbarContentBuilder
    private var toolbarContent: some ToolbarContent {
        ToolbarItem(placement: .principal) {
            Picker("模式", selection: $session.mode) {
                ForEach(DocumentSession.Mode.allCases) { mode in
                    Text(mode.title).tag(mode)
                }
            }
            .pickerStyle(.segmented)
            .frame(width: 180)
            .help("预览 ⌘1 · 分栏 ⌘2 · 编辑 ⌘3")
        }
        ToolbarItemGroup(placement: .primaryAction) {
            Button {
                AppearanceMode.set(colorScheme == .dark ? .light : .dark)
            } label: {
                Label("切换外观", systemImage: colorScheme == .dark ? "sun.max" : "moon")
            }
            .help(colorScheme == .dark ? "切换为浅色" : "切换为深色")

            Button {
                session.copyRich()
            } label: {
                Label("复制为富文本", systemImage: "doc.on.doc")
            }
            .help("复制为富文本（⇧⌘C）：有选中内容时只复制选中部分")

            Menu {
                Button("导出 PDF…") { session.exportPDF() }
                Button("导出 HTML…") { session.exportHTML() }
                Divider()
                Button("打印…") { session.printDocument() }
            } label: {
                Label("导出", systemImage: "square.and.arrow.up")
            }
            .accessibilityLabel("导出")
            .help("导出 PDF / HTML")
        }
    }

    @ViewBuilder
    private var toastView: some View {
        if let toast = session.toast {
            Text(toast)
                .font(.system(size: 12.5, weight: .medium))
                .padding(.horizontal, 16)
                .padding(.vertical, 9)
                .background(.regularMaterial, in: Capsule())
                .overlay(Capsule().strokeBorder(Color.primary.opacity(0.08)))
                .shadow(color: .black.opacity(0.12), radius: 12, y: 4)
                .padding(.bottom, 22)
                .transition(.move(edge: .bottom).combined(with: .opacity))
        }
    }
}

/// 分栏拖动条
private struct SplitDivider: View {
    @Binding var fraction: Double
    let totalWidth: CGFloat
    @State private var hovering = false
    @State private var dragStart: Double?

    var body: some View {
        Rectangle()
            .fill(Color(nsColor: .markpeakDivider))
            .frame(width: 1)
            .overlay(
                Color.clear
                    .frame(width: 9)
                    .contentShape(Rectangle())
                    .onHover { inside in
                        guard inside != hovering else { return }
                        hovering = inside
                        if inside { NSCursor.resizeLeftRight.push() } else { NSCursor.pop() }
                    }
                    .gesture(
                        DragGesture(minimumDistance: 0, coordinateSpace: .global)
                            .onChanged { value in
                                guard totalWidth > 0 else { return }
                                if dragStart == nil { dragStart = fraction }
                                let next = ((dragStart ?? fraction) * totalWidth + value.translation.width) / totalWidth
                                fraction = min(0.78, max(0.22, next))
                            }
                            .onEnded { _ in dragStart = nil }
                    )
            )
            .onDisappear { if hovering { NSCursor.pop() } }
    }
}

struct PreviewView: NSViewRepresentable {
    @ObservedObject var session: DocumentSession

    func makeNSView(context: Context) -> NSView {
        let container = NSView()
        container.wantsLayer = true
        let webView = session.webView
        webView.removeFromSuperview()
        webView.translatesAutoresizingMaskIntoConstraints = true
        webView.autoresizingMask = [.width, .height]
        webView.frame = container.bounds
        container.addSubview(webView)
        return container
    }

    func updateNSView(_ nsView: NSView, context: Context) {}
}
