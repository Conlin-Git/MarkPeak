import SwiftUI
import WebKit

struct WebDocViewer: View {
    let url: URL
    var document: Binding<EditableTextDocument>?
    @StateObject private var session: WebDocSession
    @ObservedObject private var settings = ReadingSettings.shared
    @Environment(\.isEmbeddedViewer) private var embedded

    init(url: URL, document: Binding<EditableTextDocument>? = nil) {
        (self.url, self.document) = (url, document)
        _session = StateObject(wrappedValue: WebDocSession(url: url, text: document?.wrappedValue.text))
    }

    var body: some View {
        AssetShell(url: url, session: session) {
            if let failure = session.failure {
                ExternalOnly(url: url, reason: failure)
            } else {
                VStack(spacing: 0) {
                    bar
                    if session.format == .epub, session.outlineVisible, let book = session.book {
                        SidePanes("bookOutlineWidth", width: 230) { BookOutline(session: session, book: book) } main: { page }
                    } else { page }
                }
                .background(Color(nsColor: .markpeakPaper))
            }
        }
        .onChange(of: document?.wrappedValue.sourceVersion) { if let document { session.update(document.wrappedValue.text) } }
    }

    private var page: some View {
        ZStack {
            PageHost(session: session)
                .overlay { if session.webView == nil { ProgressView() } }
                .overlay(alignment: .topTrailing) { PageFindBar(session: session, find: session.find) }
                .opacity(session.mode == .page ? 1 : 0)
                .allowsHitTesting(session.mode == .page)
                .accessibilityHidden(session.mode != .page)
            if session.mode == .source { SourcePane(session: session, text: text) }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private var text: Binding<String> {
        if let document { return Binding(get: { document.wrappedValue.text }, set: { document.wrappedValue.text = $0 }) }
        return .constant(session.diskText ?? "")
    }

    @ViewBuilder private var bar: some View {
        switch session.format {
        case .html:
            ViewerBar {
                Picker("显示", selection: $session.mode) { ForEach(WebDocSession.Mode.allCases, id: \.self) { Text($0.rawValue).tag($0) } }
                    .pickerStyle(.segmented).labelsHidden().fixedSize().disabled(!session.editable && session.diskText == nil).hint("查看网页或编辑源码")
                if session.mode == .page { caption("离线显示，不加载网络内容，不运行脚本") } else if session.editable { ViewerSeparator(); wraps } else { caption("只读") }
            }
        case .saved:
            ViewerBar {
                if let host = session.page?.address(session.page?.main ?? "").flatMap(URL.init(string:))?.host(), host != "saved.local" { Text("存自 \(host)").font(.system(size: 12)) }
                caption("离线显示，不加载网络内容，不运行脚本")
            }
        case .epub: ViewerBar { bookBar }
        }
    }

    private var wraps: some View {
        ViewerTool("arrow.turn.down.left", session.source.wraps ? "长行不折行" : "长行自动折行", active: session.source.wraps) { session.source.wraps.toggle(); session.objectWillChange.send() }
    }

    @ViewBuilder private var bookBar: some View {
        if let book = session.book {
            if embedded { ViewerTool("list.bullet.indent", "目录", active: session.outlineVisible) { session.toggleOutline() } }
            ViewerTool("chevron.left", "上一章（←）", disabled: session.chapter == 0) { session.turn(-1) }
            ViewerTool("chevron.right", "下一章（→）", disabled: session.chapter >= book.chapters.count - 1) { session.turn(1) }
            Text(book.title(of: session.chapter)).font(.system(size: 12.5, weight: .medium)).lineLimit(1).padding(.leading, 8)
            caption("\(session.chapter + 1) / \(book.chapters.count)")
            ViewerSeparator()
            ViewerTool("textformat.size.smaller", "缩小字号（⌘-）", disabled: session.zoom <= 0.6) { session.zoomOut() }
            ViewerTool("textformat.size.larger", "放大字号（⌘+）", disabled: session.zoom >= 3) { session.zoomIn() }
        }
    }

    private func caption(_ text: String) -> some View { Text(text).font(.system(size: 12).monospacedDigit()).foregroundStyle(.secondary).lineLimit(1).padding(.leading, 8) }
}

/// 网页视图由会话持有，释放和重建时在这里换上
private struct PageHost: NSViewRepresentable {
    @ObservedObject var session: WebDocSession

    func makeNSView(context: Context) -> NSView {
        let view = NSView()
        session.host = view
        return view
    }
    func updateNSView(_ view: NSView, context: Context) {
        guard view.subviews.first !== session.webView else { return }
        view.subviews.forEach { $0.removeFromSuperview() }
        guard let page = session.webView else { return }
        page.frame = view.bounds
        page.autoresizingMask = [.width, .height]
        view.addSubview(page)
    }
}

private struct SourcePane: View {
    @ObservedObject var session: WebDocSession
    @Binding var text: String

    var body: some View {
        PlainTextCanvas(text: $text, session: session.source, editable: session.editable)
            .overlay(alignment: .topTrailing) { TextFindBar(session: session.source, search: session.source.search, editable: session.editable) }
            .background(Color(nsColor: .markpeakPaper))
    }
}

private struct BookOutline: View {
    @ObservedObject var session: WebDocSession
    let book: EpubBook

    var body: some View {
        let current = book.contents.last { $0.chapter == session.chapter && $0.fragment.isEmpty } ?? book.contents.first { $0.chapter == session.chapter }
        ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 1) {
                    if !book.title.isEmpty {
                        VStack(alignment: .leading, spacing: 3) {
                            Text(book.title).font(.system(size: 13, weight: .semibold))
                            if !book.author.isEmpty { Text(book.author).font(.system(size: 11.5)).foregroundStyle(.secondary) }
                        }.padding(.horizontal, 8).padding(.bottom, 8)
                    }
                    ForEach(book.contents) { entry in OutlineRow(entry: entry, current: entry == current) { entry.chapter.map { session.open(chapter: $0, fragment: entry.fragment) } }.id(entry.id) }
                }.padding(.horizontal, 8).padding(.vertical, 12)
            }
            .onAppear { proxy.scrollTo(current?.id, anchor: .center) }
        }
        .background(Color(nsColor: .markpeakEditorBackground))
    }
}

private struct OutlineRow: View {
    let entry: EpubBook.Entry
    let current: Bool
    let action: () -> Void
    @State private var hovering = false

    var body: some View {
        Button(action: action) {
            Text(entry.title).font(.system(size: 12.5, weight: entry.chapter == nil ? .semibold : .regular)).lineLimit(2).multilineTextAlignment(.leading)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.leading, CGFloat(entry.depth) * 14 + 8).padding(.trailing, 6).padding(.vertical, 5)
                .background(RoundedRectangle(cornerRadius: 6).fill(current ? Color.accentColor.opacity(0.18) : hovering ? Color.primary.opacity(0.06) : .clear))
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain).disabled(entry.chapter == nil).onHover { hovering = $0 }
        .accessibilityAddTraits(current ? .isSelected : [])
    }
}

private struct PageFindBar: View {
    let session: WebDocSession
    @ObservedObject var find: PageFindState
    @FocusState private var focused: Bool

    var body: some View {
        if find.visible {
            HStack(spacing: 4) {
                TextField("查找", text: $find.query).textFieldStyle(.roundedBorder).frame(width: 190).focused($focused)
                    .onSubmit { NSApp.currentEvent?.modifierFlags.contains(.shift) == true ? session.findPrevious() : session.findNext() }
                Text(find.status).font(.system(size: 11.5).monospacedDigit()).foregroundStyle(.secondary).frame(minWidth: 52)
                ViewerTool("chevron.up", "上一个（⇧⌘G）", disabled: find.count == 0 && find.chapters.isEmpty) { session.findPrevious() }
                ViewerTool("chevron.down", "下一个（⌘G）", disabled: find.count == 0 && find.chapters.isEmpty) { session.findNext() }
                ViewerTool("xmark", "关闭查找（Esc）") { session.hideFind() }
            }
            .controlSize(.small)
            .padding(.horizontal, 10).padding(.vertical, 5)
            .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 10))
            .overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(Color.primary.opacity(0.1)))
            .shadow(color: .black.opacity(0.12), radius: 10, y: 3)
            .padding(10)
            .onExitCommand { session.hideFind() }
            .onAppear { focused = true }
            .onChange(of: find.focus) { focused = true }
        }
    }
}
