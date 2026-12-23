import SwiftUI

struct PlainTextView: View {
    @Binding var document: EditableTextDocument
    let fileURL: URL?
    var editable = true
    @StateObject private var session: PlainTextSession

    init(document: Binding<EditableTextDocument>, fileURL: URL?, editable: Bool = true, untitledExtension: String? = nil) {
        _document = document
        self.fileURL = fileURL
        self.editable = editable
        _session = StateObject(wrappedValue: PlainTextSession(url: fileURL, untitledExtension: untitledExtension))
    }

    var body: some View {
        Group {
            if let fileURL {
                AssetShell(url: fileURL, session: session) { content }
            } else {
                WorkspaceShell(fileURL: nil, shell: session.shell) { content }.viewer(session)
            }
        }
        .onChange(of: fileURL) { session.fileURL = $1 }
        .onAppear { DispatchQueue.main.async(execute: jump) }
        .onReceive(NotificationCenter.default.publisher(for: OpenTarget.arrived)) { if $0.object as? URL == fileURL.map(OpenTarget.key) { jump() } }
    }

    private func jump() {
        guard let fileURL, let found = OpenTarget.take(for: fileURL), case .line(let line) = found.target else { return }
        session.go(toLine: line + 1)
    }

    private var content: some View {
        VStack(spacing: 0) {
            ViewerBar {
                ViewerTool("arrow.turn.down.left", session.wraps ? "长行不折行" : "长行自动折行", active: session.wraps) { session.wraps.toggle() }
                if session.isJSON {
                    ViewerSeparator()
                    ViewerTool("text.alignleft", "排版 JSON", disabled: !editable) { session.rewriteJSON { try JSONText.format($0) } }
                    ViewerTool("arrow.down.right.and.arrow.up.left", "压缩成一行", disabled: !editable) { session.rewriteJSON { try JSONText.minify($0) } }
                    if let problem = session.problem {
                        Button("第 \(problem.line) 行：\(problem.message)") { session.go(toLine: problem.line) }
                            .buttonStyle(.plain).font(.system(size: 12)).foregroundStyle(.orange).padding(.leading, 8)
                    } else {
                        Text("格式正确").font(.system(size: 12)).foregroundStyle(.secondary).padding(.leading, 8)
                    }
                }
                if !editable { Text("只读").font(.system(size: 12)).foregroundStyle(.secondary).padding(.leading, 8) }
            }
            PlainTextCanvas(text: Binding(get: { document.text }, set: { document.text = $0 }), session: session, editable: editable)
                .overlay(alignment: .topTrailing) { TextFindBar(session: session, search: session.search, editable: editable) }
            HStack(spacing: 14) {
                Text("第 \(session.line) 行，第 \(session.column) 列")
                Spacer()
                if let language = session.language { Text(language) }
                Text(document.format.title)
            }
            .font(.system(size: 11).monospacedDigit()).foregroundStyle(.secondary)
            .padding(.horizontal, 14).frame(height: 22)
        }
        .background(Color(nsColor: .markpeakPaper))
    }
}

/// 查找和替换。回车查找下一个，Esc 关闭
struct TextFindBar: View {
    @ObservedObject var session: PlainTextSession
    @ObservedObject var search: TextFindState
    var editable = true
    @FocusState private var focused: Bool

    var body: some View {
        if search.visible {
            HStack(spacing: 4) {
                TextField("查找", text: $search.query).textFieldStyle(.roundedBorder).frame(width: 190).focused($focused)
                    .onSubmit { NSApp.currentEvent?.modifierFlags.contains(.shift) == true ? session.findPrevious() : session.findNext() }
                Text(search.status).font(.system(size: 11.5).monospacedDigit()).foregroundStyle(.secondary).frame(minWidth: 52)
                ViewerTool("chevron.up", "上一个（⇧⌘G）", disabled: search.ranges.isEmpty) { session.findPrevious() }
                ViewerTool("chevron.down", "下一个（⌘G）", disabled: search.ranges.isEmpty) { session.findNext() }
                ViewerTool("textformat", "区分大小写", active: search.matchCase) { search.matchCase.toggle() }
                ViewerTool("asterisk", "正则表达式", active: search.regex) { search.regex.toggle() }
                if editable {
                    TextField("替换为", text: $search.replacement).textFieldStyle(.roundedBorder).frame(width: 110)
                    Button("替换") { session.replace(all: false) }.disabled(search.ranges.isEmpty)
                    Button("全部") { session.replace(all: true) }.disabled(search.ranges.isEmpty)
                }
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
            .onChange(of: search.focus) { focused = true }
            .onChange(of: search.query) { session.find() }
            .onChange(of: search.matchCase) { session.find() }
            .onChange(of: search.regex) { session.find() }
        }
    }
}

extension EditableTextDocument.Format {
    /// 状态栏显示的编码和换行符
    var title: String {
        let name: String
        switch encoding {
        case .utf8: name = bom.isEmpty ? "UTF-8" : "UTF-8 BOM"
        case .utf16LittleEndian: name = "UTF-16 LE"
        case .utf16BigEndian: name = "UTF-16 BE"
        case .utf32LittleEndian: name = "UTF-32 LE"
        case .utf32BigEndian: name = "UTF-32 BE"
        default: name = "GB18030"
        }
        return crlf ? name + " · CRLF" : name + " · LF"
    }
}
