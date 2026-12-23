import SwiftUI

final class JSONNode: DataNode {
    private let name: String, location: String, item: JSONValue
    private lazy var items: [DataNode] = Self.children(of: item, path: location)
    init(_ item: JSONValue, name: String, path: String) { (self.item, self.name, location) = (item, name, path) }

    override var key: String { name }
    override var type: String { item.type }
    override var path: String { location }
    override var value: String { Self.summary(item) }
    override var copied: String { item.plain() }
    override var isContainer: Bool { switch item { case .object(let items): return !items.isEmpty; case .array(let items): return !items.isEmpty; default: return false } }
    override var children: [DataNode] { items }

    static func summary(_ item: JSONValue) -> String {
        switch item {
        case .object, .array: return item.text(limit: 300)
        default: return item.plain()
        }
    }
    /// 键名是普通标识符时写成 a.b，其余写成 a["b c"]
    static func children(of item: JSONValue, path: String) -> [DataNode] {
        switch item {
        case .object(let items):
            return items.map { key, value in
                let simple = key.range(of: #"^[\p{L}_$][\p{L}\p{N}_$]*$"#, options: .regularExpression) != nil
                return JSONNode(value, name: key, path: simple ? (path.isEmpty ? key : path + "." + key) : path + "[" + JSONValue.string(key).text() + "]")
            }
        case .array(let items): return items.enumerated().map { JSONNode($1, name: "\($0)", path: path + "[\($0)]") }
        default: return []
        }
    }
}

/// 一整行。只记行号，解析结果用过才留下
final class JSONLineNode: DataNode {
    private let row: Int, lines: JSONLines
    private lazy var parsed = lines.value(row)
    private lazy var items: [DataNode] = (try? parsed.get()).map { JSONNode.children(of: $0, path: "") } ?? []
    init(_ row: Int, _ lines: JSONLines) { (self.row, self.lines) = (row, lines) }

    override var key: String { "\(lines.line(row))" }
    override var type: String { (try? parsed.get())?.type ?? "有误" }
    override var path: String { "" }
    override var value: String {
        switch parsed {
        case .success(let item): return JSONNode.summary(item)
        case .failure(let problem): return problem.message + "  " + lines.raw(row, limit: 300)
        }
    }
    override var copied: String { lines.raw(row) }
    override var isContainer: Bool { switch parsed { case .success(.object(let items)): return !items.isEmpty; case .success(.array(let items)): return !items.isEmpty; default: return false } }
    override var children: [DataNode] { items }
    override var isBroken: Bool { if case .failure = parsed { return true }; return false }
}

@MainActor
final class JSONLinesSession: ViewerSession {
    enum Mode: String { case tree = "树", table = "表格", source = "源码" }

    let kind = FileKind.structuredData
    let shell = ShellState()
    let fileURL: URL?
    let editable: Bool
    var capabilities: ViewerCapabilities {
        var value: ViewerCapabilities = editable ? [.editable, .searchable] : [.searchable]
        if mode == .source { value.insert(.zoomable) }
        return value
    }
    @Published var mode = Mode.tree { didSet { if mode != oldValue { switched() } } }
    @Published private(set) var lines: JSONLines?
    @Published private(set) var columns: [String] = []
    @Published private(set) var problems: [JSONLines.Problem] = []
    @Published private(set) var failure: String?
    @Published var query = "" { didSet { if query != oldValue { search() } } }
    /// 筛选后剩下的行
    @Published private(set) var rows: [Int]?
    @Published private(set) var version = 0
    @Published private(set) var focus = 0
    @Published private(set) var problem = -1
    let source: PlainTextSession
    weak var outline: NSOutlineView?
    weak var table: NSTableView?
    private var text: String?
    private var stale = false
    private var loading: Task<Void, Never>?
    private var searching: Task<Void, Never>?
    /// 表格滚动时不重复解析同一行
    private var parsed: [Int: [String: JSONValue]] = [:]

    init(url: URL, text: String?) {
        (fileURL, self.text, editable, source) = (url, text, text != nil, PlainTextSession(url: URL(fileURLWithPath: "/a.jsonc"))) // 只为着色，逐行的 JSON 不做整体校验
        load()
    }
    deinit { loading?.cancel(); searching?.cancel() }

    private func load() {
        stale = false
        loading?.cancel()
        let url = fileURL!, text = text
        loading = Task { [weak self] in
            do {
                let (lines, columns) = try await Task.detached(priority: .userInitiated) { () -> (JSONLines, [String]) in
                    let lines = try text.map { JSONLines(data: Data($0.utf8)) } ?? JSONLines(url)
                    return (lines, lines.columns())
                }.value
                guard !Task.isCancelled, let self else { return }
                (self.lines, self.columns, self.parsed, self.problems, self.problem, self.rows) = (lines, columns, [:], [], -1, nil)
                self.version += 1
                if !self.query.isEmpty { self.search() }
                let problems = await Task.detached(priority: .utility) { lines.problems() }.value
                if !Task.isCancelled { self.problems = problems }
            } catch { self?.failure = error.localizedDescription }
        }
    }

    func update(_ value: String) {
        guard editable, text != value else { return }
        text = value
        if mode == .source { stale = true } else { load() }
    }
    private func switched() { if mode != .source, stale { load() } }

    var count: Int { rows?.count ?? lines?.count ?? 0 }
    func row(_ index: Int) -> Int { rows?[index] ?? index }
    func cell(_ index: Int, _ column: Int) -> DataGrid.Cell {
        guard let lines, index < count, columns.indices.contains(column) else { return .init(text: "") }
        let row = row(index)
        if parsed.count > 2_000 { parsed = [:] }
        let fields = parsed[row] ?? {
            var fields: [String: JSONValue] = [:]
            if case .success(.object(let items)) = lines.value(row) { items.forEach { fields[$0.key] = $0.value } }
            parsed[row] = fields
            return fields
        }()
        if fields.isEmpty, column == 0 {
            // 不是对象的行没有列可对应，原样放在第一格
            if case .failure = lines.value(row) { return .init(text: lines.raw(row, limit: 300), broken: true) }
            return .init(text: lines.raw(row, limit: 300))
        }
        guard let value = fields[columns[column]] else { return .init(text: "") }
        if case .null = value { return .init(text: "null", muted: true) }
        return .init(text: value.plain(limit: 2_000))
    }

    // MARK: 查找和坏行

    func showFind() { if mode == .source { source.showFind() } else { focus += 1 } }
    func findNext() { if mode == .source { source.findNext() } }
    func findPrevious() { if mode == .source { source.findPrevious() } }
    func zoomIn() { source.zoomIn() }
    func zoomOut() { source.zoomOut() }
    func zoomReset() { source.zoomReset() }

    private func search() {
        searching?.cancel()
        let text = query.trimmingCharacters(in: .whitespaces)
        guard !text.isEmpty, let lines else { rows = nil; version += 1; return }
        searching = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(200))
            guard !Task.isCancelled else { return }
            let found = await Task.detached(priority: .userInitiated) { lines.rows(containing: text) }.value
            guard !Task.isCancelled, let self else { return }
            self.rows = found
            self.version += 1
        }
    }

    /// 依次跳到有误的行
    func nextProblem() {
        guard !problems.isEmpty else { return }
        query = ""
        problem = (problem + 1) % problems.count
        let item = problems[problem]
        shell.flash("第 \(item.line) 行：\(item.message)")
        if mode == .source { source.go(toLine: item.line); return }
        DispatchQueue.main.async { [self] in
            if mode == .table, let table { Self.show(item.row, in: table) }
            if mode == .tree, let outline, let node = outline.dataSource?.outlineView?(outline, child: item.row, ofItem: nil) { Self.show(outline.row(forItem: node), in: outline) }
        }
    }
    private static func show(_ row: Int, in table: NSTableView) {
        guard row >= 0, row < table.numberOfRows else { return }
        table.selectRowIndexes([row], byExtendingSelection: false)
        table.scrollRowToVisible(row)
    }
}

struct JSONLinesViewer: View {
    let url: URL
    var document: Binding<EditableTextDocument>?
    @StateObject private var session: JSONLinesSession

    init(url: URL, document: Binding<EditableTextDocument>?) {
        (self.url, self.document) = (url, document)
        _session = StateObject(wrappedValue: JSONLinesSession(url: url, text: document?.wrappedValue.text))
    }

    var body: some View {
        AssetShell(url: url, session: session) {
            if let failure = session.failure { ExternalOnly(url: url, reason: failure) } else {
                VStack(spacing: 0) {
                    bar
                    content
                }
                .background(Color(nsColor: .markpeakPaper))
            }
        }
        .onChange(of: document?.wrappedValue.sourceVersion) { if let document { session.update(document.wrappedValue.text) } }
    }

    private var bar: some View {
        ViewerBar {
            Picker("显示", selection: $session.mode) {
                ForEach([JSONLinesSession.Mode.tree, .table] + (session.editable ? [.source] : []), id: \.self) { Text($0.rawValue).tag($0) }
            }.pickerStyle(.segmented).labelsHidden().fixedSize().hint("树可以逐层展开，表格按键对齐")
            if session.mode != .source { BarSearch(prompt: "筛选含有关键字的行", text: $session.query, focus: session.focus).padding(.leading, 10) }
            Text(status).font(.system(size: 12).monospacedDigit()).foregroundStyle(.secondary).padding(.leading, 10)
            if let first = session.problems.first {
                Button(session.problems.count == 1 ? "第 \(first.line) 行有误" : "\(session.problems.count.formatted()) 行有误，从第 \(first.line) 行开始") { session.nextProblem() }
                    .buttonStyle(.plain).font(.system(size: 12)).foregroundStyle(.orange).pointingHandCursor().hint("依次跳到有误的行").padding(.leading, 10)
            }
        }
    }

    @ViewBuilder private var content: some View {
        if session.mode == .source, let document {
            PlainTextCanvas(text: Binding(get: { document.wrappedValue.text }, set: { document.wrappedValue.text = $0 }), session: session.source)
                .overlay(alignment: .topTrailing) { TextFindBar(session: session.source, search: session.source.search) }
        } else if let lines = session.lines {
            if session.mode == .table {
                DataGrid(columns: session.columns.isEmpty ? ["内容"] : session.columns, rows: session.count, version: session.version,
                         number: { $0 < session.count ? "\(lines.line(session.row($0)))" : "" },
                         cell: { session.columns.isEmpty ? .init(text: $0 < session.count ? lines.raw(session.row($0), limit: 2_000) : "") : session.cell($0, $1) }, ready: { session.table = $0 })
            } else {
                DataOutline(count: session.count, version: session.version, keyTitle: "行号与键", node: { JSONLineNode(session.row($0), lines) }, ready: { session.outline = $0 })
            }
        } else { ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity) }
    }

    private var status: String {
        guard let lines = session.lines else { return "正在读取…" }
        return session.rows.map { $0.isEmpty ? "没有找到" : "\($0.count.formatted()) / \(lines.count.formatted()) 行" } ?? "\(lines.count.formatted()) 行"
    }
}
