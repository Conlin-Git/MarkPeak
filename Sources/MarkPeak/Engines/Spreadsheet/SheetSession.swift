import AppKit
import SwiftUI
import WebKit

/// 表格。CSV / TSV 改的是系统文稿里的文本；Excel 由网页在原文件里替换单元格，这里负责写盘
@MainActor
final class SheetSession: SavableSession, Suspendable {
    enum Phase: Equatable { case loading, ready, locked, unreadable }

    let kind = FileKind.spreadsheet
    let shell = ShellState()
    let fileURL: URL?
    let url: URL
    let canvas = OfficeCanvas(frame: NSRect(x: 0, y: 0, width: 800, height: 600))
    let find = OfficeFind()

    @Published private(set) var phase = Phase.loading
    @Published private(set) var sheets: [String] = []
    @Published private(set) var current = 0
    @Published private(set) var readonly = true
    /// 只读的原因，可以编辑时为空
    @Published private(set) var reason = ""
    @Published private(set) var frozen = false
    @Published private(set) var filtering = false
    @Published private(set) var selection = Selection()
    @Published private(set) var dirty = false
    /// 有未保存的修改时，文件又被其他应用改了
    @Published private(set) var conflict = false

    struct Selection: Equatable {
        var range = "", content = "", rows = 0, columns = 0, shown = -1
        var top = 0, left = 0, bottom = 0, right = 0
    }

    var capabilities: ViewerCapabilities { phase == .ready ? readonly ? [.searchable] : [.searchable, .editable] : [] }

    let isText: Bool
    /// 文本表格写回文稿的方法；没有文稿（如压缩包里的文件）时只读
    var write: ((String) -> Void)?
    /// 内容一变，正在计算的同步就作废，免得旧结果盖掉新内容
    private(set) var table: DelimitedText? { didSet { syncing?.cancel() } }
    private var page: OfficePage?
    private var state: String?
    private var typing = false
    private var palette: [String: Any] = [:]
    private var stamp: FileRevision?
    /// 文本表格上次与磁盘一致时的内容
    private var saved = ""
    private var watcher: FileWatcher?
    private var clicks: Any?
    private var work: Task<Void, Never>?
    /// 载入时崩溃过，已经重试了一次
    private var retried = false
    private var syncing: Task<Void, Never>?
    /// 上一次保存，新的保存排在它后面
    private var queue: Task<Void, Error>?
    private var writing: Task<FileRevision?, Error>?
    private var saving = false

    init(url: URL) {
        self.url = url
        fileURL = url
        isText = ["csv", "tsv"].contains(url.pathExtension.lowercased())
        canvas.onUndo = { [weak self] in self?.undo(redo: $0) }
        find.search = { [weak self] in await self?.ask("return Sheet.find(q)", ["q": $0]) }
        find.step = { [weak self] in await self?.ask("return Sheet.step(d)", ["d": $0]) }
        find.clear = { [weak self] in self?.page?.send("Sheet.clearFind()") }
    }

    deinit { if let clicks { NSEvent.removeMonitor(clicks) } }

    // MARK: 载入

    /// text：文本表格的内容，nil 时从文件读取
    func start(_ text: String?) {
        guard work == nil else { return }
        if watcher == nil { observe() }
        let url = url, isText = isText, tabs = url.pathExtension.lowercased() == "tsv"
        work = Task {
            if isText {
                let read = await Task.detached(priority: .userInitiated) {
                    (text ?? (try? EditableTextDocument(data: Data(contentsOf: url)))?.text).map { DelimitedText($0, tabs: tabs) }
                }.value
                guard !Task.isCancelled else { return }
                table = read
                guard let table else { phase = .unreadable; return }
                saved = table.text
            }
            await build()
        }
    }

    private func observe() {
        watcher = FileWatcher(url) { [weak self] in self?.fileChanged() }
        // 点窗口里的其他地方（包括关闭按钮）前，先写入正在输入的内容
        clicks = NSEvent.addLocalMonitorForEvents(matching: .leftMouseDown) { [weak self] event in
            MainActor.assumeIsolated {
                guard let self, self.typing, event.window === self.canvas.window, !self.canvas.bounds.contains(self.canvas.convert(event.locationInWindow, from: nil)) else { return }
                self.page?.send("Sheet.commit()")
            }
            return event
        }
        WebViewPool.shared.add(self)
    }

    func close() {
        work?.cancel()
        work = nil
        phase = .loading
        clicks.map(NSEvent.removeMonitor)
        clicks = nil
        watcher = nil
        page = nil
        canvas.show(nil)
    }

    /// 重新载入网页。还没完成的那次作废，免得它的结果盖掉这一次
    private func rebuild() {
        work?.cancel()
        work = Task { await build() }
    }

    private func build() async {
        do {
            let page = try await OfficePage.open("sheet.html")
            guard !Task.isCancelled else { return }
            page.onMessage = { [weak self, weak page] in
                guard let self, let page, self.page === page else { return }
                self.receive($0, $1)
            }
            page.onCrash = { [weak self, weak page] in if let self, self.page === page { self.crashed() } }
            self.page = page
            canvas.show(page.web)
            var options: [String: Any] = ["kind": isText ? "text" : "book", "editable": isText ? write != nil : FileManager.default.isWritableFile(atPath: url.path)]
            let token: String
            if let table {
                let content = await Task.detached(priority: .userInitiated) { table.packed() }.value
                token = page.files.register(.provider { _ in (content, "text/plain; charset=utf-8") })
                options["columns"] = table.columns
                options["rows"] = table.count
            } else {
                stamp = FileRevision(url)
                token = page.files.register(.file(url))
            }
            defer { page.files.unregister(token) }
            options["url"] = FileSchemeHandler.url(token).absoluteString
            page.send("Sheet.theme(p)", ["p": palette])
            let result = try await page.call("return await Sheet.load({ ...options, state: state ? JSON.parse(state) : null })", ["options": options, "state": state ?? ""]) as? [String: Any] ?? [:]
            guard !Task.isCancelled else { return }
            retried = false
            sheets = result["sheets"] as? [String] ?? []
            readonly = result["readonly"] as? Bool ?? true
            reason = readonly ? Self.reason(result, writable: options["editable"] as? Bool == true, text: isText) : ""
            phase = .ready
            if find.visible { find.run() } else if let window = canvas.window, window.firstResponder === window { window.makeFirstResponder(page.web) }
        } catch {
            // 已经关闭或重新载入，这次的失败不算
            guard !Task.isCancelled else { return }
            page = nil
            canvas.show(nil)
            phase = error.localizedDescription.lowercased().contains("password") ? .locked : .unreadable
        }
    }

    nonisolated static func reason(_ result: [String: Any], writable: Bool, text: Bool) -> String {
        let advice = "，已只读打开。需要修改请用 Excel 或 Numbers。"
        if let note = result["note"] as? String, !note.isEmpty { return note + advice }
        let found = result["reasons"] as? [String] ?? []
        if found == ["工作表保护"] { return "工作表受保护" + advice }
        if !found.isEmpty { return "包含\(found.joined(separator: "、"))，在这里修改会让它们失效" + advice }
        return text ? "" : writable ? "" : "没有写入权限，已只读打开。"
    }

    private func crashed() {
        page = nil
        canvas.show(nil)
        // 载入时崩溃的只再试一次，内容太大时会一直崩下去
        let again = phase == .ready || !retried
        retried = phase != .ready
        guard !dirty, !typing, again else { phase = .unreadable; return }
        phase = .loading
        rebuild()
    }

    private func reload() {
        // 先断开旧页面，避免正在生成的保存和迟到的编辑消息影响新文稿。
        writing?.cancel()
        page = nil
        canvas.show(nil)
        typing = false
        dirty = false
        conflict = false
        phase = .loading
        UnsavedChanges.update(self)
        rebuild()
    }

    // MARK: 网页消息

    private func receive(_ type: String, _ body: [String: Any]) {
        switch type {
        case "findChanged": find.changed(body)
        case "select":
            func number(_ key: String) -> Int { (body[key] as? NSNumber)?.intValue ?? 0 }
            let area = (body["area"] as? [NSNumber] ?? []).map(\.intValue)
            var next = Selection(range: body["range"] as? String ?? "", content: body["content"] as? String ?? "", rows: number("rows"), columns: number("columns"), shown: number("shown"))
            if area.count == 4 { (next.top, next.left, next.bottom, next.right) = (area[0], area[1], area[2], area[3]) }
            if next != selection { selection = next }
        case "state":
            state = body["state"] as? String
            if let value = body["frozen"] as? Bool, value != frozen { frozen = value }
            if let value = body["filtering"] as? Bool, value != filtering { filtering = value }
            if let value = (body["sheet"] as? NSNumber)?.intValue, value != current { current = value }
        case "edit":
            let edits = (body["edits"] as? [[Any]] ?? []).compactMap { item -> DelimitedText.Edit? in
                guard item.count == 3, let row = item[0] as? NSNumber, let column = item[1] as? NSNumber, let value = item[2] as? String else { return nil }
                return .init(row: row.intValue, column: column.intValue, value: value)
            }
            table?.set(edits)
            store()
        case "dirty":
            dirty = body["dirty"] as? Bool ?? false
            UnsavedChanges.update(self)
        case "editing":
            canvas.typing = body["on"] as? Bool ?? false
        case "typing":
            typing = body["on"] as? Bool ?? false
            if !isText { UnsavedChanges.update(self) }
        case "undo": undo(redo: false)
        case "redo": undo(redo: true)
        case "blocked": flash(reason.isEmpty ? "这个文件只能查看" : reason)
        case "flash": flash(body["text"] as? String ?? "")
        case "menu":
            let point = NSPoint(x: (body["x"] as? NSNumber)?.doubleValue ?? 0, y: (body["y"] as? NSNumber)?.doubleValue ?? 0)
            menu().popUp(positioning: nil, at: canvas.isFlipped ? point : NSPoint(x: point.x, y: canvas.bounds.height - point.y), in: canvas)
        default: break
        }
    }

    private func ask(_ script: String, _ arguments: [String: Any] = [:]) async -> [String: Any]? {
        try? await page?.call(script, arguments) as? [String: Any]
    }

    // MARK: 文本表格

    private func store() {
        guard let table else { return }
        write?(table.text)
    }

    /// 撤销、重做或文件被外部修改后，文稿内容变了：只更新不同的几行
    func sync(_ text: String) {
        syncing?.cancel() // 文稿又变了，之前的还没算完也不用了
        guard isText, let old = table, text.utf8.count != old.bytes.count || !text.utf8.elementsEqual(old.bytes) else { return }
        let tabs = url.pathExtension.lowercased() == "tsv"
        syncing = Task {
            let (next, change) = await Task.detached(priority: .userInitiated) {
                let next = DelimitedText(text, tabs: tabs)
                return (next, next.separator == old.separator ? next.difference(from: old) : (0..<old.count, 0..<next.count))
            }.value
            guard !Task.isCancelled else { return }
            table = next
            replace(change.0, with: change.1)
        }
    }

    private func replace(_ removed: Range<Int>, with inserted: Range<Int>, select: [Int]? = nil) {
        guard let table else { return }
        let rows = inserted.isEmpty ? [] : String(decoding: table.packed(inserted), as: UTF8.self).components(separatedBy: "\u{1e}")
        var change: [String: Any] = ["from": removed.lowerBound, "count": removed.count, "rows": rows, "columns": table.columns]
        change["select"] = select
        page?.send("Sheet.patch(c)", ["c": change])
    }

    enum Structure { case rowAbove, rowBelow, deleteRows, columnLeft, columnRight, deleteColumns }

    /// 增删行列只用于文本表格。Excel 里还要移动公式、合并区域等引用，不在这里做
    func restructure(_ change: Structure) {
        guard let old = table, !readonly, var next = table else { return }
        guard selection.shown < 0 else { flash("请先取消筛选"); return }
        let rows = selection.top..<selection.bottom + 1, columns = selection.left..<selection.right + 1
        var target = (selection.top, selection.left)
        switch change {
        case .rowAbove: next.insertRows(at: rows.lowerBound, count: rows.count)
        case .rowBelow: next.insertRows(at: rows.upperBound, count: rows.count); target.0 = rows.upperBound
        case .deleteRows: next.deleteRows(rows)
        case .columnLeft: next.insertColumns(at: columns.lowerBound, count: columns.count)
        case .columnRight: next.insertColumns(at: columns.upperBound, count: columns.count); target.1 = columns.upperBound
        case .deleteColumns: next.deleteColumns(columns)
        }
        table = next
        store()
        let changed = next.difference(from: old)
        replace(changed.removed, with: changed.inserted, select: [max(0, min(target.0, next.count - 1)), max(0, min(target.1, next.columns - 1))])
    }

    private func undo(redo: Bool) {
        if isText {
            guard let manager = (canvas.window?.windowController?.document as? NSDocument)?.undoManager else { return }
            if redo ? manager.canRedo : manager.canUndo { redo ? manager.redo() : manager.undo() }
        } else { page?.send(redo ? "Sheet.redo()" : "Sheet.undo()") }
    }

    // MARK: Excel 保存

    /// 写盘期间也算未保存：这时撤销，界面和正在写的内容就不一样了
    var hasUnsavedChanges: Bool { !isText && (dirty || typing || saving) }

    /// 一次只写一份。连按两次时后一次等前一次写完，还有没写进去的修改才再写
    func save() async throws {
        let previous = queue, requestedPage = page
        let task = Task {
            if let previous {
                _ = await previous.result
                guard hasUnsavedChanges else { return }
            }
            guard page === requestedPage else { throw CancellationError() }
            try await write()
        }
        queue = task
        defer { if queue == task { queue = nil } }
        try await task.value
    }

    private func write() async throws {
        guard !isText else { return }
        guard let page else {
            if hasUnsavedChanges { throw OfficePage.Failure(message: "表格页面已退出，未保存的修改无法写入。原文件没有改动。") }
            return
        }
        saving = true
        defer {
            saving = false
            UnsavedChanges.update(self)
            fileChanged() // 写盘期间没理会的外部修改
        }
        let expected = try checkConflict()
        guard let content = try await page.call("return await Sheet.save()") as? String, let data = content.data(using: .isoLatin1), !data.isEmpty else {
            throw OfficePage.Failure(message: "没有生成要保存的内容，原文件没有改动。")
        }
        // 生成内容可能要几秒，期间文件也可能被改
        guard self.page === page else { throw CancellationError() }
        _ = try checkConflict()
        let url = url
        let task = Task.detached(priority: .userInitiated) {
            try OfficeFiles.replace(url, with: data, expected: expected)
            return FileRevision(url)
        }
        writing = task
        defer { writing = nil }
        let written = try await task.value
        // 期间放弃修改、重新载入过的，由新页面自己记
        guard self.page === page else { throw CancellationError() }
        stamp = written
        try await page.call("Sheet.saved()")
    }

    private func checkConflict() throws -> FileRevision {
        if !conflict, let stamp, stamp == FileRevision(url) { return stamp }
        conflict = true
        throw OfficePage.Failure(message: "「\(url.lastPathComponent)」已被其他应用修改。请在提示条里选择保留哪一份。")
    }

    func discardChanges() { typing = false; saving = false; reload() }

    // MARK: 外部修改

    private var document: NSDocument? { canvas.window?.windowController?.document as? NSDocument }

    private func fileChanged() {
        guard phase == .ready, FileManager.default.fileExists(atPath: url.path) else { return }
        if isText { textChanged(); return }
        // 自己写盘也会触发，写完再统一检查
        guard !saving, let stamp, stamp != FileRevision(url) else { return }
        if hasUnsavedChanges { conflict = true } else if page != nil { reload() }
    }

    /// 没有未保存的修改时直接换成磁盘上的内容，否则交给用户选择
    private func textChanged() {
        let url = url
        Task {
            let read = await Task.detached { (try? Data(contentsOf: url)).flatMap { data in (try? EditableTextDocument(data: data)).map { (OwnWrites.contains(data, at: url), $0.text) } } }.value
            guard let (own, disk) = read, let mine = table?.text else { return }
            if own || disk.utf8.elementsEqual(mine.utf8) {
                saved = disk
                conflict = false
                // 内容相同但时间变了，不同步的话保存时会误报
                if !own { document?.fileModificationDate = FileRevision(url)?.date }
            } else if !disk.utf8.elementsEqual(saved.utf8) {
                if saved.utf8.elementsEqual(mine.utf8), !typing { revert() } else { conflict = true }
            }
        }
    }

    private func revert() {
        conflict = false
        guard write != nil else { table = nil; work?.cancel(); work = nil; phase = .loading; start(nil); return }
        guard let document, let type = document.fileType else { return }
        do {
            try document.revert(toContentsOf: url, ofType: type)
            textChanged()
        } catch { shell.present(error) }
    }

    func useDisk() {
        if isText { revert() } else { reload() }
        flash("已载入最新内容")
    }

    func keepMine() {
        conflict = false
        guard isText else {
            stamp = FileRevision(url)
            UnsavedChanges.saveNow(self)
            return
        }
        document?.fileModificationDate = FileRevision(url)?.date
        document?.updateChangeCount(.changeDone)
        document?.autosave(withImplicitCancellability: false) { _ in }
    }

    // MARK: 工具条

    func show(_ index: Int) { page?.send("Sheet.show(i)", ["i": index]) }
    func toggleFreeze() { page?.send("Sheet.freeze(on)", ["on": !frozen]) }
    func toggleFilter() { page?.send("Sheet.filter(on)", ["on": !filtering]) }

    func copyMarkdown(to pasteboard: NSPasteboard = .general) async {
        guard let text = try? await page?.call("return Sheet.copyMarkdown()") as? String, !text.isEmpty else { flash("选中的区域没有内容"); return }
        pasteboard.clearContents()
        pasteboard.setString(text, forType: .string)
        flash("已复制为 Markdown 表格")
    }

    private var exportName: String { url.deletingPathExtension().lastPathComponent + (sheets.count > 1 && sheets.indices.contains(current) ? "-\(sheets[current])" : "").replacingOccurrences(of: "/", with: "-") }

    private func choose(_ ext: String, _ write: @escaping (URL) async throws -> Void) {
        guard let window = shell.window else { return }
        let panel = NSSavePanel()
        panel.nameFieldStringValue = "\(exportName).\(ext)"
        panel.directoryURL = url.deletingLastPathComponent()
        panel.beginSheetModal(for: window) { [weak self] answer in
            guard answer == .OK, let target = panel.url, let self else { return }
            Task {
                do { try await write(target); self.flash("已导出「\(target.lastPathComponent)」") } catch { self.shell.present(error) }
            }
        }
    }
    func exportCSV() { choose("csv") { [weak self] in try await self?.writeCSV(to: $0) } }
    func exportPDF() { choose("pdf") { [weak self] in self?.shell.flash("正在生成 PDF…", keep: true); try await self?.writePDF(to: $0) } }

    func writeCSV(to target: URL) async throws {
        guard let text = try await page?.call("return Sheet.csv()") as? String else { throw OfficePage.Failure(message: "没有可以导出的内容。") }
        // 带 BOM，Excel 打开中文才不乱码
        let data = Data([0xef, 0xbb, 0xbf]) + Data(text.utf8)
        try await Task.detached { try data.write(to: target, options: .atomic) }.value
    }

    func writePDF(to target: URL) async throws {
        guard let content = (try await page?.call("return Sheet.pages()") as? [String: Any]).flatMap(SheetPDF.init) else { throw OfficePage.Failure(message: "没有可以导出的内容。") }
        let title = exportName
        try await Task.detached(priority: .userInitiated) { try content.draw(title: title).write(to: target, options: .atomic) }.value
    }

    private func menu() -> NSMenu {
        let menu = NSMenu()
        func add(_ title: String, _ action: @escaping () -> Void) {
            let item = MenuAction(title, action)
            menu.addItem(item)
        }
        func send(_ selector: Selector) { NSApp.sendAction(selector, to: page?.web, from: nil) }
        if !readonly { add("剪切") { send(#selector(NSText.cut(_:))) } }
        add("复制") { send(#selector(NSText.copy(_:))) }
        if !readonly { add("粘贴") { send(#selector(NSText.paste(_:))) } }
        add("复制为 Markdown 表格") { [weak self] in Task { await self?.copyMarkdown() } }
        guard !readonly else { return menu }
        menu.addItem(.separator())
        add("清除内容") { [weak self] in self?.page?.send("Sheet.grid.clear()") }
        guard isText else { return menu }
        menu.addItem(.separator())
        for (title, change) in Self.structures { add(title) { [weak self] in self?.restructure(change) } }
        return menu
    }
    static let structures: [(String, Structure)] = [("在上方插入行", .rowAbove), ("在下方插入行", .rowBelow), ("删除行", .deleteRows), ("在左侧插入列", .columnLeft), ("在右侧插入列", .columnRight), ("删除列", .deleteColumns)]

    // MARK: 外观

    func applyTheme(dark: Bool) {
        let colors = dark ? ReadingSettings.shared.style.theme.dark : ReadingSettings.shared.style.theme.light
        func hex(_ value: UInt32) -> String { String(format: "#%06x", value) }
        palette = ["paper": hex(colors.paper), "head": hex(colors.editor), "line": hex(colors.divider), "ink": hex(colors.text), "dim": dark ? "#9a9ba3" : "#77787d", "accent": hex(colors.accent), "dark": dark]
        page?.send("Sheet.theme(p)", ["p": palette])
    }

    // MARK: 查找

    func showFind() { find.show() }
    func reveal(_ target: OpenTarget, query: String) { find.query = query; find.show() }
    func findNext() { find.next(1) }
    func findPrevious() { find.next(-1) }

    // MARK: 后台释放

    var hostWindow: NSWindow? { canvas.window ?? shell.window }
    var canSuspend: Bool { phase == .ready && !hasUnsavedChanges && !typing && !canvas.typing }
    var isSuspended: Bool { phase == .ready && page == nil }
    func suspend() {
        page = nil
        canvas.show(nil)
    }
    func resume() {
        guard isSuspended else { return }
        phase = .loading
        rebuild()
    }
}

private final class MenuAction: NSMenuItem {
    private let run: () -> Void
    init(_ title: String, _ run: @escaping () -> Void) {
        self.run = run
        super.init(title: title, action: #selector(fire), keyEquivalent: "")
        target = self
    }
    required init(coder: NSCoder) { fatalError("init(coder:) 未使用") }
    @objc private func fire() { run() }
}
