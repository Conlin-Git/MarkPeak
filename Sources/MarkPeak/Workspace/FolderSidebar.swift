import AppKit
import SwiftUI

/// 侧栏和快速打开的窗口间共享状态：选定的文件夹、是否显示、焦点请求
@MainActor
final class FolderBrowser: ObservableObject {
    static let shared = FolderBrowser()

    @Published var sidebarVisible: Bool { didSet { defaults.set(sidebarVisible, forKey: "folderSidebar") } }
    /// 用户选定的文件夹。没有选定时显示当前文稿所在的文件夹
    @Published private(set) var pinned: URL?
    /// 等待搜索框取得焦点。侧栏刚显示时要等它出现后再处理
    @Published private(set) var searchRequested = false
    private let defaults: UserDefaults

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        sidebarVisible = defaults.bool(forKey: "folderSidebar")
        if let path = defaults.string(forKey: "folderRoot") {
            var isFolder: ObjCBool = false
            if FileManager.default.fileExists(atPath: path, isDirectory: &isFolder), isFolder.boolValue { pinned = URL(fileURLWithPath: path, isDirectory: true) }
        }
    }

    func root(for file: URL?) -> URL? { pinned ?? file?.deletingLastPathComponent() }

    func pin(_ folder: URL?) {
        pinned = folder
        defaults.set(folder?.path, forKey: "folderRoot")
    }

    func focusSearch() {
        sidebarVisible = true
        searchRequested = true
    }

    /// 只由当前窗口的侧栏领取一次
    func takeSearchRequest(in window: NSWindow?) -> Bool {
        guard searchRequested, window?.isKeyWindow == true else { return false }
        searchRequested = false
        return true
    }

    func chooseFolder(beside window: NSWindow?) {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.prompt = "打开文件夹"
        let done: (NSApplication.ModalResponse) -> Void = { [weak self] response in
            guard let self, response == .OK, let folder = panel.url else { return }
            self.pin(folder)
            self.sidebarVisible = true
            if window == nil { self.openFirst(in: folder) }
        }
        if let window { panel.beginSheetModal(for: window, completionHandler: done) } else { NSApp.activate(); done(panel.runModal()) }
    }

    /// 没有文稿窗口时，打开文件夹里的 README 或第一篇，侧栏才有窗口可以显示
    private func openFirst(in folder: URL) {
        Task {
            let files = await Task.detached { FolderScanner.scan(folder).files }.value
            if let first = files.first(where: { $0.path.lowercased().hasPrefix("readme.") }) ?? files.first {
                Workspace.open(first.url, beside: nil)
            } else {
                let alert = NSAlert()
                alert.messageText = "这个文件夹里没有能打开的文件"
                alert.runModal()
            }
        }
    }
}

struct FolderSidebar: View {
    @ObservedObject var store: FolderStore
    @ObservedObject var browser: FolderBrowser
    let shell: ShellState
    let fileURL: URL?

    @State private var query = ""
    @AppStorage("folderCategory") private var category = FileCategory.all
    @State private var result: FolderSearch.Result?
    @State private var searching = false
    @FocusState private var searchFocused: Bool
    /// 按住 ⌘ 点选的文件，选中两个可以对比
    @State private var marked: [URL] = []

    var body: some View {
        VStack(spacing: 0) {
            header
            TextField("搜索文件名和正文", text: $query)
                .textFieldStyle(.roundedBorder)
                .focused($searchFocused)
                .onExitCommand { query = "" }
                .padding(.horizontal, 10)
                .padding(.bottom, 6)
            CategoryBar(category: $category)
            if !marked.isEmpty {
                HStack(spacing: 6) {
                    Text(marked.count == 2 ? "已选两个文件" : "按住 ⌘ 再选一个").font(.system(size: 11.5)).foregroundStyle(.secondary)
                    Spacer(minLength: 0)
                    if marked.count == 2 { Button("对比") { CompareWindows.open(marked[0], marked[1], beside: shell.window); marked = [] }.controlSize(.small) }
                    Button("取消") { marked = [] }.controlSize(.small)
                }.padding(.horizontal, 12).padding(.bottom, 7)
            }
            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 1) {
                        if query.trimmingCharacters(in: .whitespaces).isEmpty { tree } else { results }
                    }
                    .padding(.horizontal, 6)
                    .padding(.bottom, 10)
                }
                .onAppear { reveal(proxy) }
                .onChange(of: fileURL) { reveal(proxy) }
                .onChange(of: store.loaded) { reveal(proxy) }
            }
        }
        .task(id: SearchKey(query: query, files: store.content.files.count, category: category)) { await search() }
        .task(id: store.content.files.count) {
            // 等列表稳定后再在后台解析正文
            try? await Task.sleep(for: .seconds(1.5))
            guard !Task.isCancelled else { return }
            await TextCache.warm(store.content.files)
        }
        .onAppear(perform: focusIfRequested)
        .onChange(of: browser.searchRequested) { focusIfRequested() }
    }

    private func focusIfRequested() {
        DispatchQueue.main.async {
            if browser.takeSearchRequest(in: shell.window) { searchFocused = true }
        }
    }

    private struct SearchKey: Equatable {
        let query: String
        let files: Int
        let category: FileCategory
    }

    private var header: some View {
        HStack(spacing: 6) {
            Image(systemName: "folder").foregroundStyle(.secondary)
            Text(store.root.lastPathComponent).font(.system(size: 12.5, weight: .semibold)).lineLimit(1).truncationMode(.middle)
            Spacer(minLength: 4)
            Menu {
                Button("打开其他文件夹…") { browser.chooseFolder(beside: shell.window) }
                Button("固定这个文件夹") { browser.pin(store.root) }.disabled(browser.pinned != nil)
                Button("跟随当前文稿所在的文件夹") { browser.pin(nil) }.disabled(browser.pinned == nil)
                Divider()
                Button("在访达中显示") { NSWorkspace.shared.activateFileViewerSelecting([store.root]) }
            } label: { Image(systemName: "ellipsis.circle") }
                .menuStyle(.borderlessButton)
                .menuIndicator(.hidden)
                .fixedSize()
                .accessibilityLabel("文件夹选项")
                .hint("文件夹选项")
        }
        .help(store.root.path)
        .padding(.horizontal, 12)
        .padding(.vertical, 9)
    }

    @ViewBuilder private var tree: some View {
        let rows = store.rows(category)
        if rows.isEmpty { note(!store.loaded ? "正在读取…" : category == .all ? "没有能打开的文件" : "没有\(category.title)") }
        ForEach(rows) { row in
            let current = row.node.children == nil && isCurrent(row.node.url)
            SidebarRow(title: row.node.name,
                       symbol: row.node.children == nil ? row.node.kind.symbol : store.expanded.contains(row.node.id) ? "chevron.down" : "chevron.right",
                       depth: row.depth, current: current, marked: marked.contains(row.node.url), help: row.node.url.path) {
                if row.node.children != nil { store.toggle(row.node) } else if NSEvent.modifierFlags.contains(.command) { mark(row.node.url) } else { marked = []; open(row.node.url) }
            }
            .contextMenu {
                if row.node.children == nil { compareItems(row.node.url) }
                Button("在访达中显示") { NSWorkspace.shared.activateFileViewerSelecting([row.node.url]) }
            }
        }
        if store.content.truncated { note("文件太多，只列出前 \(FolderScanner.fileLimit.formatted()) 篇") }
    }

    private func mark(_ url: URL) {
        if let index = marked.firstIndex(of: url) { marked.remove(at: index) } else { marked = Array((marked + [url]).suffix(2)) }
    }

    @ViewBuilder private func compareItems(_ url: URL) -> some View {
        if marked.count == 2, marked.contains(url) {
            Button("对比选中的两个文件") { CompareWindows.open(marked[0], marked[1], beside: shell.window); marked = [] }
        } else if let fileURL, !isCurrent(url) {
            Button("与当前文件对比") { CompareWindows.open(fileURL, url, beside: shell.window) }
        }
    }

    @ViewBuilder private var results: some View {
        if let result {
            if result.hits.isEmpty { note(searching ? "正在搜索…" : "没有找到") }
            ForEach(result.hits) { hit in
                SidebarRow(title: hit.file.name, symbol: hit.file.kind.symbol, depth: 0, current: isCurrent(hit.file.url), help: hit.file.path) { open(hit.file.url) }
                ForEach(Array(hit.lines.enumerated()), id: \.offset) { _, line in
                    SidebarRow(title: line.label.isEmpty ? line.text : "\(line.label)  \(line.text)", symbol: nil, depth: 1, current: false,
                               help: line.label.isEmpty ? "第 \(line.number + 1) 行" : line.label) { open(hit.file.url, line: line) }
                }
            }
            if result.truncated { note("结果太多，只显示前 \(FolderSearch.totalLines) 处") }
        } else {
            note("正在搜索…")
        }
    }

    private func note(_ text: String) -> some View {
        Text(text).font(.system(size: 12)).foregroundStyle(.secondary).padding(.horizontal, 8).padding(.vertical, 6)
    }

    private func isCurrent(_ url: URL) -> Bool {
        guard let fileURL else { return false }
        return url.resolvingSymlinksInPath().standardizedFileURL == fileURL.resolvingSymlinksInPath().standardizedFileURL
    }

    private func open(_ url: URL, line: FolderSearch.Line? = nil) {
        Workspace.open(url, at: line?.target, query: query, beside: shell.window)
    }

    private func reveal(_ proxy: ScrollViewProxy) {
        guard store.loaded, let fileURL else { return }
        store.reveal(fileURL)
        let id = fileURL.resolvingSymlinksInPath().standardizedFileURL.path
        DispatchQueue.main.async { proxy.scrollTo(id) }
    }

    private func search() async {
        guard !query.trimmingCharacters(in: .whitespaces).isEmpty else { result = nil; return }
        searching = true
        try? await Task.sleep(for: .milliseconds(200))
        guard !Task.isCancelled else { return }
        let value = await FolderSearch.run(query, in: store.content.files.filter { category.contains($0.kind) })
        guard !Task.isCancelled else { return }
        result = value
        searching = false
    }
}

/// 分类胶囊。侧栏较窄时可以横向滚动
private struct CategoryBar: View {
    @Binding var category: FileCategory
    var body: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 4) {
                ForEach(FileCategory.allCases) { item in
                    Button(item.title) { category = item }
                        .buttonStyle(.plain)
                        .font(.system(size: 11, weight: category == item ? .semibold : .regular))
                        .foregroundStyle(category == item ? Color.accentColor : Color.secondary)
                        .padding(.horizontal, 8).padding(.vertical, 3)
                        .background(Capsule().fill(category == item ? Color.accentColor.opacity(0.16) : Color.primary.opacity(0.05)))
                        .contentShape(Capsule())
                        .accessibilityAddTraits(category == item ? .isSelected : [])
                }
            }.padding(.horizontal, 10)
        }
        .padding(.bottom, 7)
    }
}

private struct SidebarRow: View {
    let title: String
    let symbol: String?
    let depth: Int
    let current: Bool
    var marked = false
    let help: String
    let action: () -> Void
    @State private var hovering = false

    var body: some View {
        Button(action: action) {
            HStack(spacing: 6) {
                if let symbol { Image(systemName: symbol).font(.system(size: 11)).foregroundStyle(.secondary).frame(width: 14) }
                Text(title).font(.system(size: symbol == nil ? 11.5 : 12.5)).foregroundStyle(symbol == nil ? .secondary : .primary)
                    .lineLimit(1).truncationMode(symbol == nil ? .tail : .middle)
                Spacer(minLength: 0)
            }
            .padding(.leading, CGFloat(depth) * 14 + (symbol == nil ? 12 : 6))
            .padding(.trailing, 6)
            .padding(.vertical, 4)
            .background(RoundedRectangle(cornerRadius: 6).fill(marked ? Color.accentColor.opacity(0.32) : current ? Color.accentColor.opacity(0.18) : hovering ? Color.primary.opacity(0.06) : .clear))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { hovering = $0 }
        .help(help)
        .accessibilityAddTraits(current ? .isSelected : [])
    }
}

/// 快速打开：输入文件名的一部分，↑↓ 选择，↩ 打开，Esc 关闭
struct QuickOpen: View {
    @ObservedObject var store: FolderStore
    let shell: ShellState
    let close: () -> Void
    @State private var query = ""
    @State private var selection = 0

    private var matches: [FolderFile] { FuzzyMatch.best(query, in: store.content.files) }

    var body: some View {
        let found = matches
        VStack(spacing: 0) {
            QuickOpenField(text: $query, placeholder: "在「\(store.root.lastPathComponent)」中快速打开") { key in
                switch key {
                case .up: selection = max(0, selection - 1)
                case .down: selection = min(max(0, found.count - 1), selection + 1)
                case .open: if found.indices.contains(selection) { open(found[selection]) }
                case .close: close()
                }
            }
            .frame(height: 24)
            .padding(12)
            Divider()
            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 1) {
                        ForEach(Array(found.enumerated()), id: \.element.id) { index, file in
                            Button { open(file) } label: {
                                HStack(spacing: 8) {
                                    Image(systemName: file.kind.symbol).font(.system(size: 11.5)).foregroundStyle(.secondary).frame(width: 16)
                                    Text(file.name).font(.system(size: 13)).lineLimit(1)
                                    Text(file.folder).font(.system(size: 11.5)).foregroundStyle(.secondary).lineLimit(1).truncationMode(.head)
                                    Spacer(minLength: 0)
                                }
                                .padding(.horizontal, 10)
                                .padding(.vertical, 6)
                                .background(RoundedRectangle(cornerRadius: 6).fill(index == selection ? Color.accentColor.opacity(0.2) : .clear))
                                .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                            .id(index)
                        }
                        if found.isEmpty {
                            Text(store.loaded ? "没有匹配的文件" : "正在读取…").font(.system(size: 12.5)).foregroundStyle(.secondary).padding(10)
                        }
                    }.padding(6)
                }
                .frame(height: 280)
                .onChange(of: selection) { proxy.scrollTo(selection) }
            }
        }
        .frame(width: 520)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 12))
        .overlay(RoundedRectangle(cornerRadius: 12).strokeBorder(Color.primary.opacity(0.12)))
        .shadow(color: .black.opacity(0.22), radius: 24, y: 10)
        .onChange(of: query) { selection = 0 }
    }

    private func open(_ file: FolderFile) {
        close()
        Workspace.open(file.url, beside: shell.window)
    }
}

private struct QuickOpenField: NSViewRepresentable {
    enum Key { case up, down, open, close }
    @Binding var text: String
    let placeholder: String
    let onKey: (Key) -> Void

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    func makeNSView(context: Context) -> NSTextField {
        let field = NSTextField()
        field.isBordered = false
        field.drawsBackground = false
        field.focusRingType = .none
        field.font = .systemFont(ofSize: 16)
        field.placeholderString = placeholder
        field.delegate = context.coordinator
        DispatchQueue.main.async { field.window?.makeFirstResponder(field) }
        return field
    }

    func updateNSView(_ field: NSTextField, context: Context) { context.coordinator.parent = self }

    final class Coordinator: NSObject, NSTextFieldDelegate {
        var parent: QuickOpenField
        init(_ parent: QuickOpenField) { self.parent = parent }

        func controlTextDidChange(_ note: Notification) {
            guard let field = note.object as? NSTextField, (field.currentEditor() as? NSTextView)?.hasMarkedText() != true else { return }
            parent.text = field.stringValue
        }

        func control(_ control: NSControl, textView: NSTextView, doCommandBy selector: Selector) -> Bool {
            switch selector {
            case #selector(NSResponder.moveUp(_:)): parent.onKey(.up)
            case #selector(NSResponder.moveDown(_:)): parent.onKey(.down)
            case #selector(NSResponder.insertNewline(_:)): parent.onKey(.open)
            case #selector(NSResponder.cancelOperation(_:)): parent.onKey(.close)
            default: return false
            }
            return true
        }
    }
}
