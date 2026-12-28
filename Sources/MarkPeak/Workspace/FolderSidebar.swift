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

/// 有选择时让文件菜单和侧栏使用同一批文件。没有选择时保留文稿自己的 ⌘P。
struct FolderPrintCommand: FocusedValueKey {
    typealias Value = FolderPrintCommand
    let enabled: Bool
    let perform: () -> Void
}

extension FocusedValues {
    var folderPrint: FolderPrintCommand? {
        get { self[FolderPrintCommand.self] }
        set { self[FolderPrintCommand.self] = newValue }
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
    @State private var searchRevision = 0
    @FocusState private var searchFocused: Bool
    @State private var selecting = false
    @State private var selection = FolderSelection()
    @State private var drag = FolderDrag()
    @State private var printing: [URL] = []
    private var hasQuery: Bool { !query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }

    var body: some View {
        let rows = hasQuery ? [] : store.rows(category)
        let files = hasQuery ? (result?.hits.map(\.file.url) ?? []) : rows.compactMap { $0.node.children == nil ? $0.node.url : nil }
        let selected = selection.ordered(in: files)
        let command = FolderPrintCommand(enabled: printing.isEmpty && selected.contains(where: FolderPrint.supports)) { printing = selected }
        VStack(spacing: 0) {
            header
            TextField("搜索文件名和正文", text: $query)
                .textFieldStyle(.roundedBorder)
                .focused($searchFocused)
                .onExitCommand { query = "" }
                .padding(.horizontal, 10)
                .padding(.bottom, 6)
            CategoryBar(category: $category)
            ScrollViewReader { proxy in
                FolderDragList(drag: drag, selection: $selection, enabled: !files.isEmpty && printing.isEmpty,
                               rows: { dragRows(rows) }) {
                    if hasQuery { results(files) } else { tree(rows, files) }
                }
                .onAppear { reveal(proxy) }
                .onChange(of: fileURL) { reveal(proxy) }
                .onChange(of: store.loaded) { reveal(proxy) }
            }
            if !files.isEmpty || selecting || !printing.isEmpty {
                Divider()
                actions(files, selected: selected, command: command)
            }
        }
        .focusedSceneValue(\.folderPrint, selecting || !selected.isEmpty || !printing.isEmpty ? command : nil)
        .onChange(of: result) { drag.cancel() }
        .onChange(of: files) { drag.cancel(); selection.retainVisible(files) }
        .onChange(of: query) { drag.cancel(); result = nil; selection = FolderSelection() }
        .onChange(of: category) { drag.cancel(); result = nil; selection = FolderSelection() }
        .onChange(of: store.content.files) { result = nil }
        .task(id: printing) { await printFiles(printing) }
        .onReceive(store.searchableContentChanged) { if hasQuery { searchRevision &+= 1 } }
        .task(id: SearchKey(query: query, files: store.content.files, category: category, revision: searchRevision)) { await search() }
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
        let files: [FolderFile]
        let category: FileCategory
        let revision: Int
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

    private func dragRows(_ rows: [FolderStore.Row]) -> [URL?] {
        if hasQuery {
            return result?.hits.flatMap { Array(repeating: Optional($0.file.url), count: 1 + $0.lines.count) } ?? []
        }
        return rows.map { $0.node.children == nil ? $0.node.url : nil }
    }

    @ViewBuilder private func tree(_ rows: [FolderStore.Row], _ files: [URL]) -> some View {
        if rows.isEmpty { note(!store.loaded ? "正在读取…" : category == .all ? "没有能打开的文件" : "没有\(category.title)") }
        ForEach(rows) { row in
            if row.node.children == nil {
                fileRow(row.node.url, kind: row.node.kind, depth: row.depth, help: row.node.url.path, files: files)
            } else {
                SidebarRow(title: row.node.name, symbol: store.expanded.contains(row.node.id) ? "chevron.down" : "chevron.right",
                           depth: row.depth, current: false, help: row.node.url.path) { store.toggle(row.node) }
                    .contextMenu { Button("在访达中显示") { Workspace.reveal(row.node.url) } }
            }
        }
        if store.content.truncated { note("文件太多，只列出前 \(FolderScanner.fileLimit.formatted()) 篇") }
    }

    private func fileRow(_ url: URL, kind: FileKind, depth: Int, help: String, files: [URL]) -> some View {
        let display = drag.preview ?? selection
        let marked = display.contains(url)
        return SidebarRow(title: url.lastPathComponent, symbol: kind.symbol, depth: depth, current: display.marked.isEmpty && isCurrent(url),
                          marked: marked, selecting: selecting, help: help) { activate(url, in: files) }
            .contextMenu {
                if marked && selection.marked.contains(where: FolderPrint.supports) {
                    Button("打印所选文件…") { printing = selection.ordered(in: files) }.disabled(!printing.isEmpty)
                } else if FolderPrint.supports(url) {
                    Button("打印此文件…") { printing = [url] }.disabled(!printing.isEmpty)
                }
                if marked && selection.marked.count == 2 {
                    Button("对比选中的两个文件") { compare() }
                } else if let fileURL, !isCurrent(url) {
                    Button("与当前文件对比") { CompareWindows.open(fileURL, url, beside: shell.window) }
                }
                Button("在访达中显示") { Workspace.reveal(url) }
            }
    }

    private func activate(_ url: URL, in files: [URL], line: FolderSearch.Line? = nil) {
        let flags = NSEvent.modifierFlags
        if flags.contains(.shift) {
            selection.extend(to: url, in: files, current: fileURL)
        } else if selecting || flags.contains(.command) {
            selection.toggle(url)
        } else {
            selection = FolderSelection()
            open(url, line: line)
        }
    }

    private func compare() {
        let marked = selection.marked
        guard marked.count == 2 else { return }
        CompareWindows.open(marked[0], marked[1], beside: shell.window)
        cancelSelection()
    }

    private func cancelSelection() {
        selecting = false
        selection = FolderSelection()
    }

    private func actions(_ files: [URL], selected: [URL], command: FolderPrintCommand) -> some View {
        let picking = selecting || !selected.isEmpty
        let targets = picking ? selected : files
        let printable = targets.filter(FolderPrint.supports)
        let filtered = hasQuery || category != .all || store.content.truncated
        let title = picking ? "打印所选" : filtered ? "打印结果" : "打印全部"
        return VStack(spacing: 8) {
            if !printing.isEmpty {
                HStack {
                    ProgressView().controlSize(.small)
                    Text("正在准备打印…")
                    Spacer(minLength: 0)
                    Button("取消") { printing = [] }
                }
            } else {
                if picking {
                    HStack {
                        Text("已选 \(selected.count) 个").foregroundStyle(.secondary)
                        Spacer(minLength: 0)
                        if selected.count == files.count && !files.isEmpty {
                            Button("清空") { selection = FolderSelection(); selecting = true }
                        } else {
                            Button("全选") { selection.selectAll(files); selecting = true }.disabled(files.isEmpty)
                        }
                        Button("取消") { cancelSelection() }
                    }
                }
                HStack(spacing: 5) {
                    if !picking {
                        Button("多选") { selecting = true }.hint("拖动框选多个文件，⌘ 切换选择，⇧ 追加选择")
                    } else if selected.count == 2 {
                        Button("对比") { compare() }
                    }
                    Spacer(minLength: 0)
                    Button {
                        if picking { command.perform() } else { printing = printable }
                    } label: {
                        HStack(spacing: 4) {
                            Image(systemName: "printer")
                            Text(printable.isEmpty ? title : "\(title) (\(printable.count))")
                        }
                    }
                    .buttonStyle(.bordered)
                    .disabled(printable.isEmpty)
                    .hint("按列表顺序打印\(picking ? "所选" : "当前列出")的 PDF 和图片，使用已保存的版本")
                }
                if printable.count < targets.count {
                    Text("批量打印支持 PDF 和图片").font(.caption).foregroundStyle(.secondary)
                }
            }
        }
        .controlSize(.small)
        .buttonStyle(.borderless)
        .font(.system(size: 12))
        .padding(.horizontal, 10).padding(.vertical, 9)
    }

    private func printFiles(_ files: [URL]) async {
        guard !files.isEmpty else { return }
        defer { if !Task.isCancelled { printing = [] } }
        guard let window = shell.window else { return }
        do {
            let unsaved = Set(UnsavedChanges.pending.compactMap(\.fileURL))
            if files.contains(where: unsaved.contains) {
                let alert = NSAlert()
                alert.messageText = "部分文件有未保存的修改"
                alert.informativeText = "批量打印使用上次保存的版本。要包含最新修改，请先取消并保存文件。"
                alert.addButton(withTitle: "打印已保存的版本")
                alert.addButton(withTitle: "取消")
                guard await alert.beginSheetModal(for: window) == .alertFirstButtonReturn else { return }
            }
            let job = try await FolderPrint.prepare(files)
            try Task.checkCancellation()
            let count = files.count - job.skipped.count
            if !job.skipped.isEmpty {
                let alert = NSAlert()
                alert.messageText = count == 0 ? "没有可打印的文件" : "有 \(job.skipped.count) 个文件无法打印"
                alert.informativeText = job.skipped.prefix(6).joined(separator: "\n") + (job.skipped.count > 6 ? "\n…" : "")
                if count > 0 { alert.addButton(withTitle: "继续打印 \(count) 个文件") }
                alert.addButton(withTitle: count > 0 ? "取消" : "好")
                guard await alert.beginSheetModal(for: window) == .alertFirstButtonReturn, count > 0 else { return }
            }
            try Task.checkCancellation()
            let title = files.count == 1 ? files[0].lastPathComponent : "\(store.root.lastPathComponent) · \(count) 个文件 · \(job.pageCount) 页"
            try job.operation(title: title).runModal(for: window, delegate: nil, didRun: nil, contextInfo: nil)
        } catch { shell.present(error) }
    }

    @ViewBuilder private func results(_ files: [URL]) -> some View {
        if let result {
            if result.hits.isEmpty { note(searching ? "正在搜索…" : "没有找到") }
            ForEach(result.hits) { hit in
                fileRow(hit.file.url, kind: hit.file.kind, depth: 0, help: hit.file.path, files: files)
                ForEach(Array(hit.lines.enumerated()), id: \.offset) { _, line in
                    SidebarRow(title: line.label.isEmpty ? line.text : "\(line.label)  \(line.text)", symbol: nil, depth: 1, current: false,
                               marked: (drag.preview ?? selection).contains(hit.file.url),
                               help: line.label.isEmpty ? "第 \(line.number + 1) 行" : line.label) { activate(hit.file.url, in: files, line: line) }
                }
            }
            if result.hits.contains(where: \.hasMoreLines) { note("部分文件仅显示前 \(FolderSearch.linesPerFile) 条匹配，打开文件可继续查找") }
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
        guard hasQuery else { result = nil; searching = false; return }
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
            HStack(spacing: 3) {
                ForEach(FileCategory.allCases) { item in
                    Button(item.title) { category = item }
                        .buttonStyle(.plain)
                        .font(.system(size: 11, weight: category == item ? .semibold : .regular))
                        .foregroundStyle(category == item ? Color.accentColor : Color.secondary)
                        .padding(.horizontal, 5).padding(.vertical, 3)
                        .background(Capsule().fill(category == item ? Color.accentColor.opacity(0.16) : Color.primary.opacity(0.05)))
                        .contentShape(Capsule())
                        .accessibilityAddTraits(category == item ? .isSelected : [])
                }
            }.padding(.horizontal, 8)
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
    var selecting = false
    let help: String
    let action: () -> Void
    @State private var hovering = false

    var body: some View {
        Button(action: action) {
            HStack(spacing: 6) {
                if selecting {
                    Image(systemName: marked ? "checkmark.circle.fill" : "circle")
                        .foregroundStyle(marked ? Color.accentColor : Color.secondary)
                }
                if let symbol { Image(systemName: symbol).font(.system(size: 11)).foregroundStyle(.secondary).frame(width: 14) }
                Text(title).font(.system(size: symbol == nil ? 11.5 : 12.5)).foregroundStyle(symbol == nil ? .secondary : .primary)
                    .lineLimit(1).truncationMode(symbol == nil ? .tail : .middle)
                Spacer(minLength: 0)
            }
            .padding(.leading, CGFloat(depth) * 14 + (symbol == nil ? 12 : 6))
            .padding(.trailing, 6)
            .frame(height: FolderMarquee.rowHeight)
            .background(RoundedRectangle(cornerRadius: 6).fill(marked ? Color.accentColor.opacity(0.32) : current && !selecting ? Color.accentColor.opacity(0.18) : hovering ? Color.primary.opacity(0.06) : .clear))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { hovering = $0 }
        .help(help)
        .accessibilityAddTraits(marked || (current && !selecting) ? .isSelected : [])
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
