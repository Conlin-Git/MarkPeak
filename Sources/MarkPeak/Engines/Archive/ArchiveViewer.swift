import SwiftUI

struct ArchiveViewer: View {
    let url: URL
    @StateObject private var session: ArchiveSession

    init(url: URL) {
        self.url = url
        _session = StateObject(wrappedValue: ArchiveSession(url: url))
    }

    var body: some View {
        AssetShell(url: url, session: session) {
            if let failure = session.failure {
                ExternalOnly(url: url, reason: failure)
            } else if session.listing == nil {
                VStack(spacing: 10) {
                    ProgressView()
                    Text(session.scanned > 0 ? "正在读取目录，已有 \(session.scanned.formatted()) 项" : "正在读取目录…").font(.system(size: 12)).foregroundStyle(.secondary)
                }.frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                VStack(spacing: 0) {
                    bar
                    SidePanes("archiveListWidth", width: 480) { ArchiveOutline(session: session) } main: { ArchivePreview(session: session, url: url) }
                }
                .background(Color(nsColor: .markpeakPaper))
            }
        }
    }

    private var bar: some View {
        ViewerBar {
            BarSearch(prompt: "搜索文件名", text: $session.query, focus: session.searchFocus)
            ViewerSeparator()
            if let progress = session.progress {
                ProgressView(value: progress).frame(width: 120)
                Text("正在解压 \(progress.formatted(.percent.precision(.fractionLength(0))))").font(.system(size: 12).monospacedDigit()).foregroundStyle(.secondary).padding(.horizontal, 6)
                Button("取消") { session.cancelExtract() }.controlSize(.small).hint("停止解压，不留下半截文件")
            } else {
                Button("全部解压…") { session.chooseFolder(for: session.root.children) }.controlSize(.small).hint("选择文件夹，解压整个压缩包")
                Button("解压选中项…") { session.chooseFolder(for: session.selection) }.controlSize(.small).disabled(session.selection.isEmpty).hint("也可以直接把文件拖到访达").padding(.leading, 6)
            }
            Text(status).font(.system(size: 12)).foregroundStyle(.secondary).padding(.leading, 10)
            if let problem = session.listing?.problem { Text(problem).font(.system(size: 12)).foregroundStyle(.orange).padding(.leading, 8) }
        }
    }

    private var status: String {
        if let results = session.results { return results.isEmpty ? "没有找到" : "找到 \(results.count.formatted()) 项" }
        return "\(session.root.count.formatted()) 个文件"
    }
}

private struct ArchivePreview: View {
    @ObservedObject var session: ArchiveSession
    let url: URL

    var body: some View {
        switch session.preview {
        case .file(let file): ViewerContent(url: file).id(file).environment(\.isEmbeddedViewer, true)
        case .loading(let name):
            note { ProgressView().controlSize(.small); Text("正在取出「\(name)」…").foregroundStyle(.secondary) }
        case .confirm(let node):
            note {
                title(node.name)
                Text(node.size > ArchiveSession.previewLimit ? "这个文件有 \(node.size.formatted(.byteCount(style: .file)))，预览前要先取到临时缓存。" : "这个文件比压缩包标明的大，预览前要先取到临时缓存。").foregroundStyle(.secondary).multilineTextAlignment(.center)
                Button("取出并预览") { session.openLarge(node) }
            }
        case .password(let wrong): PasswordPrompt(session: session, wrong: wrong)
        case .message(let text): note { Text(text).foregroundStyle(.secondary).multilineTextAlignment(.center) }
        case .none: summary
        }
    }

    @ViewBuilder private var summary: some View {
        let nodes = session.selection
        if nodes.isEmpty {
            note {
                Image(nsImage: NSWorkspace.shared.icon(forFile: url.path)).resizable().frame(width: 64, height: 64)
                title(url.lastPathComponent)
                Text(facts).foregroundStyle(.secondary).multilineTextAlignment(.center)
                Text("点左侧的文件直接预览，不用解压").font(.system(size: 12)).foregroundStyle(.tertiary)
            }
        } else {
            note {
                Image(systemName: nodes.count > 1 ? "square.stack" : "folder").font(.system(size: 34, weight: .light)).foregroundStyle(.secondary)
                title(nodes.count > 1 ? "已选中 \(nodes.count) 项" : nodes[0].name)
                Text("\(nodes.reduce(0) { $0 + $1.count }.formatted()) 个文件，共 \(nodes.reduce(Int64(0)) { $0 + $1.size }.formatted(.byteCount(style: .file)))").foregroundStyle(.secondary)
            }
        }
    }

    private var facts: String {
        let root = session.root
        var lines = ["\(root.count.formatted()) 个文件，解压后 \(root.size.formatted(.byteCount(style: .file)))"]
        if root.size > session.archiveSize, session.archiveSize > 0 { lines.append("压缩包 \(session.archiveSize.formatted(.byteCount(style: .file)))，是原来的 \((Double(session.archiveSize) / Double(root.size)).formatted(.percent.precision(.fractionLength(0))))") }
        if session.listing?.isEncrypted == true { lines.append("内容已加密，打开时需要密码") }
        return lines.joined(separator: "\n")
    }

    private func title(_ text: String) -> some View { Text(text).font(.system(size: 15, weight: .semibold)).lineLimit(2).truncationMode(.middle).multilineTextAlignment(.center) }
    private func note(@ViewBuilder _ content: () -> some View) -> some View {
        VStack(spacing: 10, content: content).font(.system(size: 13)).padding(32).frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

private struct PasswordPrompt: View {
    @ObservedObject var session: ArchiveSession
    let wrong: Bool
    @State private var text = ""
    @State private var checking = false
    @FocusState private var focused: Bool

    var body: some View {
        VStack(spacing: 12) {
            Image(systemName: "lock").font(.system(size: 30, weight: .light)).foregroundStyle(.secondary)
            Text("这个压缩包已加密").font(.system(size: 15, weight: .semibold))
            HStack(spacing: 8) {
                SecureField("密码", text: $text).textFieldStyle(.roundedBorder).frame(width: 200).focused($focused).onSubmit(unlock)
                Button("解锁", action: unlock).disabled(text.isEmpty || checking)
            }
            Text(wrong ? "密码不正确，请重试" : "密码只在这个窗口里使用，不会保存").font(.system(size: 12)).foregroundStyle(wrong ? Color.orange : Color.secondary)
        }
        .padding(32).frame(maxWidth: .infinity, maxHeight: .infinity)
        .onAppear { focused = true }
    }

    private func unlock() {
        guard !text.isEmpty, !checking else { return }
        checking = true
        Task { await session.unlock(text); checking = false }
    }
}
