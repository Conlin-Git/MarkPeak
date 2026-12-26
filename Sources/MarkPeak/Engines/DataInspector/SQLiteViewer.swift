import AppKit
import SwiftUI

@MainActor
final class SQLiteSession: ViewerSession {
    enum Mode: String, CaseIterable { case data = "数据", schema = "建表语句" }

    let kind = FileKind.structuredData
    let shell = ShellState()
    let fileURL: URL?
    let url: URL
    var capabilities: ViewerCapabilities { mode == .schema ? [.searchable, .zoomable] : [.searchable] }
    @Published private(set) var tables: [SQLiteReader.Table]?
    @Published private(set) var failure: String?
    @Published private(set) var query: SQLiteReader.Query?
    @Published var filter = "" { didSet { if filter != oldValue { refilter() } } }
    @Published private(set) var rows: [[SQLiteReader.Value]] = []
    @Published private(set) var page = 0
    /// 总行数，还没数完时为 nil
    @Published private(set) var total: Int?
    @Published private(set) var busy = false
    @Published private(set) var version = 0
    @Published private(set) var focus = 0
    @Published private(set) var exported: Int?
    @Published var mode = Mode.data
    let source = PlainTextSession(url: URL(fileURLWithPath: "/schema.sql"))
    private var reader: SQLiteReader?
    private var order: [Int64]?
    private var work: Task<Void, Never>?
    private var turning: Task<Void, Never>?
    private var counting: Task<Void, Never>?
    private var typing: Task<Void, Never>?
    private var exporting: Task<Void, Error>?

    init(url: URL) {
        (fileURL, self.url) = (url, url)
        work = Task { [weak self] in
            do {
                let reader = try await Task.detached(priority: .userInitiated) { try SQLiteReader(url) }.value
                let tables = try await reader.tables()
                guard let self, !Task.isCancelled else { return }
                (self.reader, self.tables) = (reader, tables)
                if let first = tables.first { self.open(first) }
            } catch is CancellationError {} catch { self?.failure = error.localizedDescription }
        }
    }
    deinit { [work, turning, counting, typing].forEach { $0?.cancel() }; exporting?.cancel() }

    var pages: Int { max(1, ((total ?? 0) + SQLiteReader.pageSize - 1) / SQLiteReader.pageSize) }

    func open(_ table: SQLiteReader.Table) {
        typing?.cancel()
        query = .init(table: table)
        filter = "" // 上面已换成新表，不会再触发一次筛选
        (rows, page, total) = ([], 0, nil)
        run()
    }

    func sort(_ column: Int) {
        guard var next = query else { return }
        // 升序 → 降序 → 恢复原来的顺序
        next.sort = next.sort?.column != column ? .init(column: column, ascending: true) : next.sort!.ascending ? .init(column: column, ascending: false) : nil
        query = next
        run()
    }

    private func refilter() {
        let text = filter.trimmingCharacters(in: .whitespaces)
        typing?.cancel()
        guard query != nil, query!.filter != text else { return }
        typing = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(250))
            guard !Task.isCancelled, let self else { return }
            self.query?.filter = text
            self.run()
        }
    }

    /// 表、筛选或排序变了：重新数行、排好顺序，回到第一页
    private func run() {
        [work, turning, counting].forEach { $0?.cancel() }
        guard let reader, let query else { return }
        // 新查询的行号尚未就绪，旧排序不能用于新表或新筛选。
        order = nil
        busy = true
        work = Task { [weak self] in
            do {
                let order = try await reader.order(query)
                let rows = try await reader.page(query, 0, order: order)
                guard !Task.isCancelled, let self else { return }
                (self.order, self.rows, self.page, self.total, self.busy) = (order, rows, 0, order?.count ?? (rows.count < SQLiteReader.pageSize ? rows.count : nil), false)
                self.version += 1
                if self.total == nil {
                    self.counting = Task { [weak self] in
                        if let total = try? await reader.count(query), !Task.isCancelled { self?.total = total }
                    }
                }
            } catch is CancellationError {} catch {
                guard let self, !Task.isCancelled else { return }
                (self.rows, self.total, self.busy) = ([], 0, false)
                self.version += 1
                self.shell.flash(error.localizedDescription)
            }
        }
    }

    func go(to target: Int) {
        guard !busy, let reader, let query, target >= 0, total == nil || target < pages, target != page else { return }
        turning?.cancel()
        let order = order
        turning = Task { [weak self] in
            do {
                let rows = try await reader.page(query, target, order: order)
                guard !Task.isCancelled, let self, !rows.isEmpty else { return }
                (self.rows, self.page) = (rows, target)
                self.version += 1
            } catch is CancellationError {} catch { if !Task.isCancelled { self?.shell.flash(error.localizedDescription) } }
        }
    }

    func showFind() { if mode == .schema { source.showFind() } else { focus += 1 } }
    func findNext() { if mode == .schema { source.findNext() } }
    func findPrevious() { if mode == .schema { source.findPrevious() } }
    func zoomIn() { source.zoomIn() }
    func zoomOut() { source.zoomOut() }
    func zoomReset() { source.zoomReset() }

    // MARK: 导出

    func exportCSV() {
        guard let query, exported == nil, let window = shell.window ?? NSApp.keyWindow else { return }
        let panel = NSSavePanel()
        panel.nameFieldStringValue = query.table.name.replacingOccurrences(of: "/", with: "-") + ".csv"
        panel.message = query.isPlain ? "导出整张表" : "按当前的筛选和排序导出"
        panel.beginSheetModal(for: window) { [weak self] answer in
            guard answer == .OK, let target = panel.url else { return }
            Task { await self?.export(to: target) }
        }
    }

    func export(to target: URL) async {
        guard let query else { return }
        exported = 0
        defer { (exported, exporting) = (nil, nil) }
        do {
            let (url, reader) = (url, reader)
            // 单独开一个连接，导出时照常翻页
            let report: @Sendable (Int) -> Void = { [weak self] done in Task { @MainActor [weak self] in if self?.exported != nil { self?.exported = done } } }
            let task = Task.detached(priority: .userInitiated) { try await SQLiteReader(url, sharing: reader).export(query, to: target, progress: report) }
            exporting = task
            try await withTaskCancellationHandler { try await task.value } onCancel: { task.cancel() }
            shell.flash("已导出「\(target.lastPathComponent)」")
        } catch is CancellationError { shell.flash("已取消导出") } catch { shell.present(error) }
    }
    func cancelExport() { exporting?.cancel() }
}

struct SQLiteViewer: View {
    let url: URL
    @StateObject private var session: SQLiteSession

    init(url: URL) {
        self.url = url
        _session = StateObject(wrappedValue: SQLiteSession(url: url))
    }

    var body: some View {
        AssetShell(url: url, session: session) {
            if let failure = session.failure { ExternalOnly(url: url, reason: failure) } else if let tables = session.tables {
                if tables.isEmpty { ContentUnavailableView("数据库里没有表", systemImage: "cylinder.split.1x2") } else {
                    SidePanes("sqliteTablesWidth", width: 200) { TableList(session: session, tables: tables) } main: { detail }
                        .background(Color(nsColor: .markpeakPaper))
                }
            } else { ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity) }
        }
    }

    private var detail: some View {
        VStack(spacing: 0) {
            ViewerBar {
                Picker("显示", selection: $session.mode) { ForEach(SQLiteSession.Mode.allCases, id: \.self) { Text($0.rawValue).tag($0) } }
                    .pickerStyle(.segmented).labelsHidden().fixedSize().hint("查看数据或建表语句")
                if session.mode == .data {
                    BarSearch(prompt: "筛选含有关键字的行", text: $session.filter, focus: session.focus).padding(.leading, 10)
                    ViewerSeparator()
                    if let done = session.exported {
                        ProgressView().controlSize(.small)
                        Text("已导出 \(done.formatted()) 行").font(.system(size: 12).monospacedDigit()).foregroundStyle(.secondary).padding(.horizontal, 6)
                        Button("取消") { session.cancelExport() }.controlSize(.small).hint("停止导出")
                    } else {
                        Button("导出 CSV…") { session.exportCSV() }.controlSize(.small).hint("按当前的筛选和排序导出全部行")
                    }
                    if session.busy { ProgressView().controlSize(.small).padding(.leading, 10) }
                }
            }
            if session.mode == .schema {
                PlainTextCanvas(text: .constant(session.query?.table.sql ?? ""), session: session.source, editable: false)
                    .overlay(alignment: .topTrailing) { TextFindBar(session: session.source, search: session.source.search, editable: false) }
            } else {
                let rows = session.rows, first = session.page * SQLiteReader.pageSize
                DataGrid(columns: session.query?.table.columns ?? [], rows: rows.count, version: session.version, number: { "\(first + $0 + 1)" },
                         cell: { row, column in
                             guard rows.indices.contains(row), rows[row].indices.contains(column) else { return .init(text: "") }
                             switch rows[row][column] {
                             case .null: return .init(text: "NULL", muted: true)
                             case .blob: return .init(text: rows[row][column].display, muted: true)
                             case let value: return .init(text: value.display)
                             }
                         }, sorted: session.query?.sort.map { ($0.column, $0.ascending) }, sort: session.sort)
                    .id(session.query?.table.name)
                PageBar(session: session).disabled(session.busy)
            }
        }
    }
}

private struct TableList: View {
    @ObservedObject var session: SQLiteSession
    let tables: [SQLiteReader.Table]

    var body: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 1) {
                section("表", tables.filter { !$0.isView })
                section("视图", tables.filter(\.isView))
            }.padding(.horizontal, 8).padding(.vertical, 10)
        }
        .background(Color(nsColor: .markpeakEditorBackground))
    }

    @ViewBuilder private func section(_ title: String, _ items: [SQLiteReader.Table]) -> some View {
        if !items.isEmpty {
            Text("\(title) \(items.count)").font(.system(size: 11, weight: .medium)).foregroundStyle(.secondary).padding(.horizontal, 8).padding(.vertical, 5)
            ForEach(items) { table in TableRow(table: table, current: session.query?.table == table) { session.open(table) } }
        }
    }
}

private struct TableRow: View {
    let table: SQLiteReader.Table
    let current: Bool
    let action: () -> Void
    @State private var hovering = false

    var body: some View {
        Button(action: action) {
            HStack(spacing: 6) {
                Image(systemName: table.isView ? "eye" : "tablecells").font(.system(size: 11)).foregroundStyle(.secondary).frame(width: 16)
                Text(table.name).font(.system(size: 12.5)).lineLimit(1).truncationMode(.middle)
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 6).padding(.vertical, 4)
            .background(RoundedRectangle(cornerRadius: 6).fill(current ? Color.accentColor.opacity(0.18) : hovering ? Color.primary.opacity(0.06) : .clear))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain).onHover { hovering = $0 }.help(table.name)
        .accessibilityAddTraits(current ? .isSelected : [])
    }
}

private struct PageBar: View {
    @ObservedObject var session: SQLiteSession
    @State private var text = "1"

    var body: some View {
        HStack(spacing: 6) {
            Text(range).font(.system(size: 11.5).monospacedDigit()).foregroundStyle(.secondary)
            Spacer()
            ViewerTool("chevron.left", "上一页", disabled: session.page == 0) { session.go(to: session.page - 1) }
            TextField("页", text: $text).textFieldStyle(.roundedBorder).controlSize(.small).multilineTextAlignment(.center).frame(width: 58)
                .onSubmit { if let page = Int(text.filter(\.isNumber)), page > 0 { session.go(to: min(page, session.total == nil ? page : session.pages) - 1) }; text = "\(session.page + 1)" }
                .hint("输入页码，回车跳转")
            Text(session.total == nil ? "/ …" : "/ \(session.pages.formatted()) 页").font(.system(size: 11.5).monospacedDigit()).foregroundStyle(.secondary)
            ViewerTool("chevron.right", "下一页", disabled: session.total != nil && session.page >= session.pages - 1) { session.go(to: session.page + 1) }
        }
        .padding(.horizontal, 14).frame(height: 32)
        .overlay(alignment: .top) { Divider() }
        .onChange(of: session.page, initial: true) { text = "\($1 + 1)" }
    }

    private var range: String {
        if session.rows.isEmpty { return session.busy ? "" : session.filter.isEmpty ? "没有数据" : "没有找到" }
        let first = session.page * SQLiteReader.pageSize
        return "第 \((first + 1).formatted())–\((first + session.rows.count).formatted()) 行" + (session.total.map { "，共 \($0.formatted()) 行" } ?? "")
    }
}
