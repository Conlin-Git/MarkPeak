import Foundation
import SQLite3

/// 只读打开数据库。一个实例的操作排队执行，取消时打断正在跑的语句
final class SQLiteReader: @unchecked Sendable {
    struct Table: Identifiable, Hashable, Sendable {
        let name: String
        let isView: Bool
        /// 建表语句，连同索引和触发器
        let sql: String
        let columns: [String]
        /// 能唯一定位一行的隐藏列名。视图和 WITHOUT ROWID 的表没有
        let rowid: String?
        var id: String { name }
    }
    enum Value: Sendable, Equatable {
        case null, integer(Int64), real(Double), text(String), blob(Int)
        var display: String {
            switch self {
            case .null: return "NULL"
            case .integer(let value): return String(value)
            case .real(let value): return "\(value)"
            case .text(let value): return value
            case .blob(let size): return "BLOB · " + Int64(size).formatted(.byteCount(style: .file))
            }
        }
    }
    struct Failure: LocalizedError { let errorDescription: String? }

    static let pageSize = 500
    /// 单元格只取前面这么多字节，几十 MB 的字段也不会占满内存
    static let cellLimit = 4_096

    private var db: OpaquePointer?
    private let queue = DispatchQueue(label: "anypeak.sqlite", qos: .userInitiated)
    private let lock = NSLock()
    private var running: Int?
    private var serial = 0
    /// 有未合并的日志时复制一份来读，原目录里不会多出文件
    private let copy: URL?
    /// 每页第一行的 rowid，翻页时从最近的一页往后数
    private var anchors: [String: [Int: Int64]] = [:]

    init(_ url: URL) throws {
        let log = URL(fileURLWithPath: url.path + "-wal")
        let pending = ((try? log.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0) > 0
        if pending {
            let folder = FileManager.default.temporaryDirectory.appendingPathComponent("AnyPeak-SQLite-" + UUID().uuidString, isDirectory: true)
            copy = folder
            do {
                try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
                try FileManager.default.copyItem(at: url, to: folder.appendingPathComponent("data"))
                try FileManager.default.copyItem(at: log, to: folder.appendingPathComponent("data-wal"))
            } catch { try? FileManager.default.removeItem(at: folder); throw error }
            guard sqlite3_open_v2(folder.appendingPathComponent("data").path, &db, SQLITE_OPEN_READWRITE | SQLITE_OPEN_NOMUTEX, nil) == SQLITE_OK else { throw failure() }
        } else {
            copy = nil
            // immutable：不加锁，也不建 -wal、-shm
            let address = "file:" + (url.path.addingPercentEncoding(withAllowedCharacters: CharacterSet(charactersIn: "?#%").inverted.intersection(.urlPathAllowed)) ?? url.path) + "?immutable=1"
            guard sqlite3_open_v2(address, &db, SQLITE_OPEN_READONLY | SQLITE_OPEN_URI | SQLITE_OPEN_NOMUTEX, nil) == SQLITE_OK else { throw failure() }
        }
        // 数据库里自带的视图和表达式不能调用有副作用的函数；临时排序放内存，不写磁盘
        for setting in ["query_only=1", "trusted_schema=0", "cell_size_check=1", "temp_store=2", "mmap_size=0"] { sqlite3_exec(db, "PRAGMA " + setting, nil, nil, nil) }
    }

    deinit {
        sqlite3_close_v2(db)
        if let copy { try? FileManager.default.removeItem(at: copy) }
    }

    private func failure() -> Failure {
        let code = sqlite3_errcode(db), message = db.flatMap { sqlite3_errmsg($0) }.map { String(cString: $0) } ?? ""
        return Failure(errorDescription: code == SQLITE_NOTADB ? "数据库已加密，或文件已损坏。" : code == SQLITE_CORRUPT ? "数据库已损坏。（\(message)）" : "无法读取：" + message)
    }

    // MARK: 排队和取消

    private func run<T: Sendable>(_ work: @escaping @Sendable () throws -> T) async throws -> T {
        let id = lock.withLock { () -> Int in serial += 1; return serial }
        let state = Cancelled()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { next in
                queue.async { [self] in
                    guard !state.value else { next.resume(throwing: CancellationError()); return }
                    lock.withLock { running = id }
                    let result = Result(catching: work)
                    lock.withLock { running = nil }
                    next.resume(with: state.value ? .failure(CancellationError()) : result)
                }
            }
        } onCancel: {
            state.value = true
            // 只打断自己，排在前面的别的语句不受影响
            lock.withLock { if running == id { sqlite3_interrupt(db) } }
        }
    }
    private final class Cancelled: @unchecked Sendable {
        private let lock = NSLock()
        private var flag = false
        var value: Bool { get { lock.withLock { flag } } set { lock.withLock { flag = newValue } } }
    }

    private func each(_ sql: String, _ bindings: [Value] = [], _ row: (OpaquePointer) throws -> Bool) throws {
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK, let statement else { throw failure() }
        defer { sqlite3_finalize(statement) }
        for (index, value) in bindings.enumerated() {
            switch value {
            case .integer(let number): sqlite3_bind_int64(statement, Int32(index + 1), number)
            case .text(let text): sqlite3_bind_text(statement, Int32(index + 1), text, -1, unsafeBitCast(-1, to: sqlite3_destructor_type.self))
            default: break
            }
        }
        while true {
            switch sqlite3_step(statement) {
            case SQLITE_ROW: if try !row(statement) { return }
            case SQLITE_DONE: return
            case SQLITE_INTERRUPT: throw CancellationError()
            default: throw failure()
            }
        }
    }

    private static func value(_ statement: OpaquePointer, _ column: Int32, limit: Int = cellLimit) -> Value {
        switch sqlite3_column_type(statement, column) {
        case SQLITE_INTEGER: return .integer(sqlite3_column_int64(statement, column))
        case SQLITE_FLOAT: return .real(sqlite3_column_double(statement, column))
        case SQLITE_TEXT:
            guard let text = sqlite3_column_text(statement, column) else { return .null }
            let count = Int(sqlite3_column_bytes(statement, column))
            guard count > limit else { return .text(String(decoding: UnsafeBufferPointer(start: text, count: count), as: UTF8.self)) }
            // 截断处退到完整的字符
            var end = limit
            while end > 0, text[end] & 0xC0 == 0x80 { end -= 1 }
            return .text(String(decoding: UnsafeBufferPointer(start: text, count: end), as: UTF8.self) + "…（共 \(Int64(count).formatted(.byteCount(style: .file)))）")
        case SQLITE_BLOB: return .blob(Int(sqlite3_column_bytes(statement, column)))
        default: return .null
        }
    }

    static func quote(_ name: String) -> String { "\"" + name.replacingOccurrences(of: "\"", with: "\"\"") + "\"" }

    // MARK: 结构

    func tables() async throws -> [Table] {
        try await run { [self] in
            var found: [(name: String, view: Bool, sql: String)] = [], extras: [String: [String]] = [:]
            try each("SELECT type, name, tbl_name, sql FROM sqlite_master WHERE name NOT LIKE 'sqlite\\_%' ESCAPE '\\' ORDER BY type = 'view', name COLLATE NOCASE") { row in
                func text(_ column: Int32) -> String { sqlite3_column_text(row, column).map { String(cString: $0) } ?? "" }
                if ["table", "view"].contains(text(0)) { found.append((text(1), text(0) == "view", text(3))) } else if !text(3).isEmpty { extras[text(2), default: []].append(text(3)) }
                return true
            }
            return found.map { item in
                var columns: [String] = []
                try? each("SELECT name FROM pragma_table_xinfo(?) WHERE hidden <> 1", [.text(item.name)]) { row in
                    columns.append(sqlite3_column_text(row, 0).map { String(cString: $0) } ?? "")
                    return true
                }
                let used = Set(columns.map { $0.lowercased() })
                let rowid = item.view ? nil : ["rowid", "_rowid_", "oid"].first { !used.contains($0) }.flatMap { name in (try? each("SELECT \(name) FROM \(Self.quote(item.name)) LIMIT 0") { _ in false }) != nil ? name : nil }
                return Table(name: item.name, isView: item.view, sql: ([item.sql] + (extras[item.name] ?? [])).map { $0 + ";" }.joined(separator: "\n\n"), columns: columns, rowid: rowid)
            }
        }
    }

    // MARK: 查询

    struct Query: Equatable, Sendable {
        let table: Table
        var filter = ""
        var sort: Sort?
        struct Sort: Equatable, Sendable { var column: Int; var ascending: Bool }
        var isPlain: Bool { filter.isEmpty && sort == nil }

        /// WHERE 和 ORDER BY 部分
        fileprivate var clause: (sql: String, bindings: [Value]) {
            var sql = "", bindings: [Value] = []
            if !filter.isEmpty {
                let pattern = "%" + filter.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "%", with: "\\%").replacingOccurrences(of: "_", with: "\\_") + "%"
                bindings = [.text(pattern)]
                sql += " WHERE " + (table.columns.isEmpty ? "0" : table.columns.map { let name = SQLiteReader.quote($0); return "(typeof(\(name)) <> 'blob' AND \(name) LIKE ?1 ESCAPE '\\')" }.joined(separator: " OR "))
            }
            if let sort, table.columns.indices.contains(sort.column) { sql += " ORDER BY " + SQLiteReader.quote(table.columns[sort.column]) + (sort.ascending ? "" : " DESC") }
            return (sql, bindings)
        }
    }

    func count(_ query: Query) async throws -> Int {
        try await run { [self] in
            var total = 0
            let clause = Query(table: query.table, filter: query.filter).clause
            try each("SELECT count(*) FROM \(Self.quote(query.table.name))\(clause.sql)", clause.bindings) { total = Int(sqlite3_column_int64($0, 0)); return false }
            return total
        }
    }

    /// 排序或筛选后的行号。先取一次，之后每页按行号直接定位，百万行翻到哪页都一样快
    func order(_ query: Query) async throws -> [Int64]? {
        guard let rowid = query.table.rowid, !query.isPlain else { return nil }
        return try await run { [self] in
            var ids: [Int64] = []
            let clause = query.clause
            try each("SELECT \(rowid) FROM \(Self.quote(query.table.name))\(clause.sql)", clause.bindings) { ids.append(sqlite3_column_int64($0, 0)); return true }
            return ids
        }
    }

    func page(_ query: Query, _ page: Int, order: [Int64]?) async throws -> [[Value]] {
        try await run { [self] in
            let table = query.table, name = Self.quote(table.name), size = Self.pageSize
            let fields = table.columns.isEmpty ? "*" : table.columns.map(Self.quote).joined(separator: ", ")
            var rows: [[Value]] = []
            func take(_ row: OpaquePointer, from first: Int32) { rows.append((first..<sqlite3_column_count(row)).map { Self.value(row, $0) }) }
            if let order, let rowid = table.rowid {
                var statement: OpaquePointer?
                guard sqlite3_prepare_v2(db, "SELECT \(fields) FROM \(name) WHERE \(rowid) = ?", -1, &statement, nil) == SQLITE_OK, let statement else { throw failure() }
                defer { sqlite3_finalize(statement) }
                for id in order.dropFirst(page * size).prefix(size) {
                    sqlite3_reset(statement)
                    sqlite3_bind_int64(statement, 1, id)
                    if sqlite3_step(statement) == SQLITE_ROW { take(statement, from: 0) }
                }
            } else if query.isPlain, let rowid = table.rowid {
                let near = anchors[table.name]?.filter { $0.key <= page }.max { $0.key < $1.key }
                try each("SELECT \(rowid), \(fields) FROM \(name)\(near == nil ? "" : " WHERE \(rowid) >= ?1") ORDER BY \(rowid) LIMIT \(size) OFFSET \((page - (near?.key ?? 0)) * size)", near.map { [.integer($0.value)] } ?? []) { row in
                    if rows.isEmpty { anchors[table.name, default: [:]][page] = sqlite3_column_int64(row, 0) }
                    take(row, from: 1)
                    return true
                }
            } else {
                let clause = query.clause
                try each("SELECT \(fields) FROM \(name)\(clause.sql) LIMIT \(size) OFFSET \(page * size)", clause.bindings) { take($0, from: 0); return true }
            }
            return rows
        }
    }

    // MARK: 导出

    /// 按当前的筛选和排序写成 CSV。边查边写，写完再替换目标文件
    func export(_ query: Query, to target: URL, progress: @escaping @Sendable (Int) -> Void = { _ in }) async throws {
        try await run { [self] in
            let manager = FileManager.default
            let folder = try manager.url(for: .itemReplacementDirectory, in: .userDomainMask, appropriateFor: target, create: true)
            defer { try? manager.removeItem(at: folder) }
            let file = folder.appendingPathComponent("export.csv")
            manager.createFile(atPath: file.path, contents: nil)
            let handle = try FileHandle(forWritingTo: file)
            var buffer = Data([0xEF, 0xBB, 0xBF]), done = 0 // 带 BOM，Excel 才会按 UTF-8 打开中文
            buffer.append(contentsOf: query.table.columns.map(Self.csv).joined(separator: ",").utf8)
            buffer.append(contentsOf: [13, 10])
            let clause = query.clause, fields = query.table.columns.isEmpty ? "*" : query.table.columns.map(Self.quote).joined(separator: ", ")
            do {
                try each("SELECT \(fields) FROM \(Self.quote(query.table.name))\(clause.sql)", clause.bindings) { row in
                    for column in 0..<sqlite3_column_count(row) {
                        if column > 0 { buffer.append(44) }
                        switch Self.value(row, column, limit: .max) {
                        case .null: break
                        case .text(let text): buffer.append(contentsOf: Self.csv(text).utf8)
                        case .blob(let size):
                            // 二进制内容写成 SQL 的十六进制形式，不丢数据
                            buffer.append(contentsOf: "X'".utf8)
                            if size > 0, let bytes = sqlite3_column_blob(row, column) { for byte in UnsafeRawBufferPointer(start: bytes, count: size) { buffer.append(contentsOf: Self.hex[Int(byte)]) } }
                            buffer.append(39)
                        case let value: buffer.append(contentsOf: value.display.utf8)
                        }
                    }
                    buffer.append(contentsOf: [13, 10])
                    done += 1
                    if buffer.count > 1 << 20 { try handle.write(contentsOf: buffer); buffer.removeAll(keepingCapacity: true) }
                    if done % 20_000 == 0 { progress(done) }
                    return true
                }
                try handle.write(contentsOf: buffer)
                try handle.close()
            } catch { try? handle.close(); throw error }
            if manager.fileExists(atPath: target.path) { _ = try manager.replaceItemAt(target, withItemAt: file) } else { try manager.moveItem(at: file, to: target) }
        }
    }
    private static let hex = (0..<256).map { Array(String(format: "%02X", $0).utf8) }
    static func csv(_ text: String) -> String {
        text.utf8.contains { $0 == 34 || $0 == 44 || $0 == 10 || $0 == 13 } || text.first == " " || text.last == " " ? "\"" + text.replacingOccurrences(of: "\"", with: "\"\"") + "\"" : text
    }
}
