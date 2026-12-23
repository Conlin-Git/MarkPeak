import PDFKit
import SwiftUI

struct PDFViewer: View {
    let url: URL
    @StateObject private var session: PDFSession
    @Environment(\.isEmbeddedViewer) private var embedded

    init(url: URL) {
        self.url = url
        _session = StateObject(wrappedValue: PDFSession(url: url))
    }

    var body: some View {
        AssetShell(url: url, session: session) {
            switch session.stage {
            case .loading: Color.clear
            case .failed: ContentUnavailableView("无法读取这份 PDF", systemImage: "exclamationmark.triangle", description: Text("文件可能已损坏，可以试试用其他应用打开。"))
            case .locked: PDFLock(session: session)
            case .ready: PDFWorkbench(session: session)
            }
        }
        .background(Color(nsColor: .markpeakPaper))
        .task {
            // 视图可能再次出现，重新读取会丢掉没保存的修改
            guard session.stage == .loading else { return }
            session.isPreviewOnly = embedded
            await session.load()
        }
        .onChange(of: url) { session.fileURL = $1 }
    }
}

private struct PDFWorkbench: View {
    @ObservedObject var session: PDFSession
    @State private var adding: SignatureAdding?

    var body: some View {
        VStack(spacing: 0) {
            PDFBar(session: session, adding: $adding)
            HStack(spacing: 0) {
                if session.pane != nil {
                    PDFSidebar(session: session)
                    Rectangle().fill(Color(nsColor: .markpeakDivider)).frame(width: 1)
                }
                PDFCanvas(session: session)
                    .background(Color.primary.opacity(0.05))
                    .overlay(alignment: .topTrailing) { PDFFindBar(session: session, search: session.search) }
            }
            PDFStatus(session: session)
        }
        .sheet(item: $adding) { SignatureSheet(adding: $0, session: session) }
    }
}

private struct PDFBar: View {
    @ObservedObject var session: PDFSession
    @Binding var adding: SignatureAdding?
    @Environment(\.colorScheme) private var colorScheme
    @State private var showsSignatures = false

    var body: some View {
        ViewerBar {
            ViewerTool("sidebar.left", session.pane == nil ? "显示缩略图" : "收起侧栏", active: session.pane != nil) { session.pane = session.pane == nil ? .pages : nil }
            ViewerSeparator()
            ForEach(PDFSession.Layout.allCases, id: \.self) { layout in
                ViewerTool(layout.symbol, layout.title, active: session.layout == layout) { session.layout = layout }
            }
            if colorScheme == .dark {
                ViewerTool("circle.lefthalf.filled", session.night ? "恢复白色纸面" : "深色纸面", active: session.night) { session.night.toggle() }
            }
            if !session.isPreviewOnly { editing }
        }
    }

    @ViewBuilder private var editing: some View {
        ViewerSeparator()
        markup(.highlight, "highlighter")
        markup(.underline, "underline")
        markup(.strikeOut, "strikethrough")
        markup(.note, "text.bubble")
        ViewerSeparator()
        ViewerTool("signature", "签名与印章", active: showsSignatures, disabled: !session.canEdit) { showsSignatures.toggle() }
            .popover(isPresented: $showsSignatures, arrowEdge: .bottom) { SignaturePanel(session: session, isShown: $showsSignatures, adding: $adding) }
        ViewerSeparator()
        Menu {
            Button("保存") { UnsavedChanges.saveNow(session) }.disabled(!session.hasUnsavedChanges)
            Button("另存为…") { session.saveAs() }
            Divider()
            Button("固化签名并保存") { session.saveFlattened() }.disabled(session.stampCount == 0)
            Button("固化签名另存为…") { session.saveAs(flattens: true) }.disabled(session.stampCount == 0)
            if session.document?.isEncrypted == true {
                Divider()
                Button("移除密码另存…") { session.saveAs(removesPassword: true) }
            }
        } label: { Image(systemName: "square.and.arrow.down") }
            .menuStyle(.button).buttonStyle(ToolButtonStyle()).menuIndicator(.hidden).fixedSize()
            .disabled(!session.canEdit)
            .accessibilityLabel("保存").hint("保存与另存（⌘S）")
        if session.stampCount > 0 {
            Button("固化签名并保存") { session.saveFlattened() }
                .controlSize(.small).disabled(!session.canEdit).padding(.leading, 8)
                .hint("把签名画进页面，别人不能再移动或删除，保存后不能撤销")
        }
        if session.isBusy { ProgressView().controlSize(.small).padding(.leading, 8) }
    }

    private func markup(_ kind: PDFMarkup, _ symbol: String) -> some View {
        ViewerTool(symbol, kind.title, active: session.tool == kind, disabled: !session.canEdit) { session.toggle(kind) }
    }
}

private struct PDFFindBar: View {
    let session: PDFSession
    @ObservedObject var search: PDFSearch
    @FocusState private var focused: Bool

    var body: some View {
        if search.visible {
            HStack(spacing: 4) {
                TextField("查找", text: $search.query).textFieldStyle(.roundedBorder).frame(width: 190).focused($focused)
                    .onSubmit { NSApp.currentEvent?.modifierFlags.contains(.shift) == true ? session.findPrevious() : session.findNext() }
                Text(search.status).font(.system(size: 11.5).monospacedDigit()).foregroundStyle(.secondary).frame(minWidth: 52)
                ViewerTool("chevron.up", "上一个（⇧⌘G）", disabled: search.matches.isEmpty) { session.findPrevious() }
                ViewerTool("chevron.down", "下一个（⌘G）", disabled: search.matches.isEmpty) { session.findNext() }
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
        }
    }
}

private struct PDFStatus: View {
    @ObservedObject var session: PDFSession
    @State private var asksPassword = false

    var body: some View {
        HStack(spacing: 14) {
            Text("第 \(session.pageIndex + 1) / \(session.document?.pageCount ?? 0) 页")
            if session.isRestricted, !session.isPreviewOnly {
                Button("只读：文件限制了修改") { asksPassword = true }
                    .buttonStyle(.plain).foregroundStyle(.orange).pointingHandCursor()
                    .hint("输入权限密码后可以修改")
                    .popover(isPresented: $asksPassword) {
                        PDFPassword(prompt: "权限密码", action: "解除限制") { password in
                            guard session.unlockEditing(password) else { return false }
                            asksPassword = false
                            return true
                        }
                        .padding(14)
                    }
            } else if session.document?.isEncrypted == true { Text("已加密") }
            Spacer()
            Menu("\(Int((session.scale * 100).rounded()))%") {
                Button("适合宽度") { session.canvas?.zoomToFit(width: true) }
                Button("适合整页") { session.canvas?.zoomToFit(width: false) }
                Divider()
                ForEach([50, 75, 100, 125, 150, 200, 300], id: \.self) { value in Button("\(value)%") { session.canvas?.zoom(to: CGFloat(value) / 100) } }
            }
            .menuStyle(.button).buttonStyle(.plain).menuIndicator(.hidden).fixedSize().pointingHandCursor().hint("缩放（⌘+ / ⌘-）")
        }
        .font(.system(size: 11).monospacedDigit()).foregroundStyle(.secondary)
        .padding(.horizontal, 14).frame(height: 22)
    }
}

/// 加密文件的解锁页
private struct PDFLock: View {
    let session: PDFSession

    var body: some View {
        VStack(spacing: 14) {
            Image(systemName: "lock.doc").font(.system(size: 44, weight: .light)).foregroundStyle(.secondary)
            Text("这份 PDF 需要密码").font(.system(size: 15, weight: .semibold))
            PDFPassword(prompt: "密码", action: "打开", check: session.unlock)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

private struct PDFPassword: View {
    let prompt: String
    let action: String
    let check: (String) -> Bool
    @State private var text = ""
    @State private var wrong = false
    @FocusState private var focused: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                SecureField(prompt, text: $text).textFieldStyle(.roundedBorder).frame(width: 200).focused($focused).onSubmit(submit)
                Button(action, action: submit).disabled(text.isEmpty)
            }
            Text(wrong ? "密码不正确" : " ").font(.system(size: 11.5)).foregroundStyle(.red)
        }
        .onAppear { focused = true }
        .onChange(of: text) { wrong = false }
    }

    private func submit() {
        guard !text.isEmpty else { return }
        wrong = !check(text)
    }
}
