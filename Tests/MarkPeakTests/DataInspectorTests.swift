import SQLite3
import XCTest
@testable import MarkPeak

final class DataInspectorTests: XCTestCase {
    private var folder: URL!

    override func setUpWithError() throws {
        folder = FileManager.default.temporaryDirectory.appendingPathComponent("anypeak-data-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    }
    override func tearDown() { try? FileManager.default.removeItem(at: folder) }

    private func database(_ name: String, _ sql: String) throws -> URL {
        let url = folder.appendingPathComponent(name)
        var db: OpaquePointer?
        XCTAssertEqual(sqlite3_open(url.path, &db), SQLITE_OK)
        defer { sqlite3_close(db) }
        XCTAssertEqual(sqlite3_exec(db, sql, nil, nil, nil), SQLITE_OK, String(cString: sqlite3_errmsg(db)))
        return url
    }
    private var files: Set<String> { Set((try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? []) }

    // MARK: SQLite

    private static let sample = """
    CREATE TABLE "人 员"(id INTEGER PRIMARY KEY, 姓名 TEXT, 分数 REAL, 头像 BLOB); CREATE INDEX 索引 ON "人 员"(姓名);
    INSERT INTO "人 员" VALUES (1,'张三',90.5,x'00FF'),(2,'李,四"',NULL,NULL),(5,'100%_王五',60,zeroblob(2048));
    CREATE TABLE 无行号(a TEXT PRIMARY KEY, b) WITHOUT ROWID; INSERT INTO 无行号 VALUES ('x',1),('y',2);
    CREATE TABLE 同名(rowid TEXT, _rowid_ TEXT, v); INSERT INTO 同名 VALUES ('a','b',1);
    CREATE VIEW 视图 AS SELECT 姓名 FROM "人 员" WHERE 分数 > 50;
    """

    @MainActor func testRegressionPageNeverUsesAnotherTablesSortOrder() async throws {
        let url = try database("switch.db", """
        CREATE TABLE A(id INTEGER PRIMARY KEY);
        WITH RECURSIVE gen(x) AS (VALUES(1) UNION ALL SELECT x+1 FROM gen WHERE x<2500) INSERT INTO A SELECT x FROM gen;
        CREATE TABLE B(id INTEGER PRIMARY KEY);
        INSERT INTO B SELECT * FROM A;
        """)
        let session = SQLiteSession(url: url)
        func waitForPage(_ index: Int) async throws {
            for _ in 0..<300 {
                if !session.busy, !session.rows.isEmpty, session.page == index { return }
                try await Task.sleep(for: .milliseconds(10))
            }
            XCTFail("等待翻页超时")
        }
        try await waitForPage(0)
        session.sort(0)
        session.sort(0)
        try await waitForPage(0)
        XCTAssertEqual(session.rows.first?.first?.display, "2500")
        session.open(try XCTUnwrap(session.tables?.last))
        XCTAssertTrue(session.busy)
        session.go(to: 1)
        try await waitForPage(0)
        session.go(to: 1)
        try await waitForPage(1)
        XCTAssertEqual(session.rows.first?.first?.display, "501")
    }

    func testSQLiteStructureAndPages() async throws {
        let url = try database("甲 #1%.db", Self.sample), before = files
        let reader = try SQLiteReader(url), tables = try await reader.tables()
XCTAssertEqual(Set(tables.map(\.name)), ["同名", "人 员", "无行号", "视图"])
        XCTAssertEqual(tables.last?.name, "视图")
        let people = try XCTUnwrap(tables.first { $0.name == "人 员" })
        XCTAssertEqual(people.columns, ["id", "姓名", "分数", "头像"])
        XCTAssertTrue(people.sql.contains("CREATE INDEX 索引"))
        XCTAssertEqual(tables.first { $0.name == "同名" }?.rowid, "oid")
        XCTAssertNil(tables.first { $0.name == "无行号" }?.rowid)

        let rows = try await reader.page(.init(table: people), 0, order: nil)
        XCTAssertEqual(rows, [[.integer(1), .text("张三"), .real(90.5), .blob(2)], [.integer(2), .text("李,四\""), .null, .null], [.integer(5), .text("100%_王五"), .real(60), .blob(2048)]])
        // 筛选时 % 和 _ 按字面匹配
        let filtered = SQLiteReader.Query(table: people, filter: "%_"), order = try await reader.order(filtered)
        XCTAssertEqual(order, [5])
        let sorted = SQLiteReader.Query(table: people, sort: .init(column: 0, ascending: false)), down = try await reader.order(sorted)
        XCTAssertEqual(down, [5, 2, 1])
        for table in tables where table.rowid == nil {
            let query = SQLiteReader.Query(table: table, sort: .init(column: 0, ascending: false))
            let count = try await reader.count(query), page = try await reader.page(query, 0, order: nil)
            XCTAssertEqual(count, 2)
            XCTAssertEqual(page.count, 2)
        }
        XCTAssertEqual(files, before) // 没有 -wal、-shm、-journal
    }

    func testSQLiteReadsPendingLogWithoutTouchingFolder() async throws {
        let url = folder.appendingPathComponent("wal.db")
        var writer: OpaquePointer?
        sqlite3_open(url.path, &writer)
        sqlite3_exec(writer, "PRAGMA journal_mode=WAL; PRAGMA wal_autocheckpoint=0; CREATE TABLE t(a); INSERT INTO t VALUES (1),(2);", nil, nil, nil)
        // 另存一份只有主文件和 -wal 的，模拟应用没关或异常退出
        let other = folder.appendingPathComponent("留下的.db")
        try FileManager.default.copyItem(at: url, to: other)
        try FileManager.default.copyItem(atPath: url.path + "-wal", toPath: other.path + "-wal")
        sqlite3_close(writer)
        let before = files, size = try Data(contentsOf: URL(fileURLWithPath: other.path + "-wal")).count
        let reader = try SQLiteReader(other), tables = try await reader.tables()
        let count = try await reader.count(.init(table: try XCTUnwrap(tables.first)))
        XCTAssertEqual(count, 2)
        XCTAssertEqual(files, before)
        XCTAssertEqual(try Data(contentsOf: URL(fileURLWithPath: other.path + "-wal")).count, size)
    }

    /// 导出另开的连接读同一份副本：不再复制，先关掉哪个都不影响另一个，都关了才删
    func testExportSharesTheCopy() async throws {
        let url = folder.appendingPathComponent("wal.db"), target = folder.appendingPathComponent("out.csv")
        var writer: OpaquePointer?
        sqlite3_open(url.path, &writer)
        defer { sqlite3_close(writer) }
        sqlite3_exec(writer, "PRAGMA journal_mode=WAL; PRAGMA wal_autocheckpoint=0; CREATE TABLE t(a); INSERT INTO t VALUES (1),(2);", nil, nil, nil)
        func copies() -> Set<String> { Set(((try? FileManager.default.contentsOfDirectory(atPath: ArchiveCache.base.path)) ?? []).filter { $0.hasPrefix("\(getpid())-") }) }
        let start = copies()
        var reader: SQLiteReader? = try SQLiteReader(url)
        let query = SQLiteReader.Query(table: try await reader!.tables()[0]), one = copies()
        XCTAssertEqual(one.subtracting(start).count, 1)
        // 打开以后别处又写了一行：导出的和界面上看到的一致
        sqlite3_exec(writer, "INSERT INTO t VALUES (3)", nil, nil, nil)
        var second: SQLiteReader? = try SQLiteReader(url, sharing: reader)
        XCTAssertEqual(copies(), one)
        let page = Task { [reader] in try await reader!.page(query, 0, order: nil) }
        try await second!.export(query, to: target)
        let rows = try await page.value
        XCTAssertEqual(rows.count, 2)
        XCTAssertEqual(try String(contentsOf: target, encoding: .utf8), "a\r\n1\r\n2\r\n")
        reader = nil
        XCTAssertEqual(copies(), one)
        try await second!.export(query, to: target)
        XCTAssertEqual(try String(contentsOf: target, encoding: .utf8), "a\r\n1\r\n2\r\n")
        second = nil
        for _ in 0..<100 where copies() != start { try await Task.sleep(for: .milliseconds(20)) } // 后台队列可能晚一点放掉
        XCTAssertEqual(copies(), start)
        // 打开时没有日志、后来才有的，导出时照旧复制一份
        let plain = try database("b.db", "CREATE TABLE t(a); INSERT INTO t VALUES (1);"), early = try SQLiteReader(plain)
        XCTAssertEqual(copies(), start)
        var late: OpaquePointer?
        sqlite3_open(plain.path, &late)
        defer { sqlite3_close(late) }
        sqlite3_exec(late, "PRAGMA journal_mode=WAL; PRAGMA wal_autocheckpoint=0; INSERT INTO t VALUES (2);", nil, nil, nil)
        let fresh = try SQLiteReader(plain, sharing: early), count = try await fresh.count(query)
        XCTAssertEqual(count, 2)
        XCTAssertEqual(copies().subtracting(start).count, 1)
    }

    func testCopyFailureLeavesNothing() throws {
        let url = try database("c.db", "CREATE TABLE t(a);")
        try Data(count: 100).write(to: URL(fileURLWithPath: url.path + "-wal"))
        chmod(url.path + "-wal", 0)
        func copies() -> Int { ((try? FileManager.default.contentsOfDirectory(atPath: ArchiveCache.base.path)) ?? []).filter { $0.hasPrefix("\(getpid())-") }.count }
        let before = copies()
        XCTAssertThrowsError(try SQLiteReader(url))
        XCTAssertEqual(copies(), before)
    }

    func testMillionRows() async throws {
        let url = try database("big.db", "CREATE TABLE t(id INTEGER PRIMARY KEY, 名称 TEXT, v REAL); WITH RECURSIVE n(i) AS (SELECT 1 UNION ALL SELECT i+1 FROM n WHERE i < 1000000) INSERT INTO t SELECT i, '第' || (i * 7919 % 1000003) || '号', i * 0.5 FROM n;")
        let reader = try SQLiteReader(url), tables = try await reader.tables(), table = tables[0]
        func timed<T>(_ label: String, _ limit: Double, _ work: () async throws -> T) async rethrows -> T {
            let start = Date(), result = try await work(), spent = Date().timeIntervalSince(start)
            print("百万行 \(label) \(String(format: "%.3f", spent)) 秒")
            XCTAssertLessThan(spent, limit, label)
            return result
        }
        _ = try await timed("首页", 0.3) { try await reader.page(.init(table: table), 0, order: nil) }
        let total = try await timed("计数", 1) { try await reader.count(.init(table: table)) }
        XCTAssertEqual(total, 1_000_000)
        let last = try await timed("跳到末页", 0.5) { try await reader.page(.init(table: table), 1_999, order: nil) }
        XCTAssertEqual(last.last?.first, .integer(1_000_000))
        let near = try await timed("末页再翻一页", 0.1) { try await reader.page(.init(table: table), 1_998, order: nil) }
        XCTAssertEqual(near.first?.first, .integer(999_001))
        let query = SQLiteReader.Query(table: table, sort: .init(column: 1, ascending: true)), order = try await timed("排序", 5) { try await reader.order(query) }
        for page in [0, 1_000, 1_999] { _ = try await timed("排序后第 \(page + 1) 页", 0.1) { try await reader.page(query, page, order: order) } }
        let found = try await timed("筛选", 3) { try await reader.order(.init(table: table, filter: "第12345号")) }
        XCTAssertEqual(found?.count, 1)
        // 取消后马上能接着用
        let slow = Task { try await reader.order(query) }
        try await Task.sleep(for: .milliseconds(60))
        slow.cancel()
        _ = try? await slow.value
        _ = try await timed("取消后翻页", 0.3) { try await reader.page(.init(table: table), 3, order: nil) }
    }

    func testCSVExport() async throws {
        let url = try database("a.db", Self.sample), reader = try SQLiteReader(url), tables = try await reader.tables()
        let people = try XCTUnwrap(tables.first { $0.name == "人 员" }), target = folder.appendingPathComponent("out.csv")
        try Data("旧内容".utf8).write(to: target)
        try await reader.export(.init(table: people, sort: .init(column: 0, ascending: false)), to: target)
        let bytes = try Data(contentsOf: target), text = String(decoding: bytes.dropFirst(3), as: UTF8.self)
        XCTAssertEqual(bytes.prefix(3), Data([0xEF, 0xBB, 0xBF]))
        XCTAssertTrue(text.hasPrefix("id,姓名,分数,头像\r\n5,100%_王五,60.0,X'0000"))
        XCTAssertTrue(text.hasSuffix("2,\"李,四\"\"\",,\r\n1,张三,90.5,X'00FF'\r\n"))
    }

    func testDamagedDatabase() async throws {
        let url = folder.appendingPathComponent("bad.db")
        try (Data("SQLite format 3\0".utf8) + Data(repeating: 7, count: 4_000)).write(to: url)
        do { _ = try await SQLiteReader(url).tables(); XCTFail("应当报错") } catch { XCTAssertFalse(error.localizedDescription.isEmpty) }
    }

    // MARK: 属性列表

    func testPlistTree() throws {
        let raw: [String: Any] = ["名称": "甲", "开": true, "数": 3, "小数": 1.5, "列表": [["k.1": "v"], 2] as [Any], "数据": Data([1, 2, 255]), "时间": Date(timeIntervalSince1970: 0)]
        let url = folder.appendingPathComponent("a.plist")
        try PropertyListSerialization.data(fromPropertyList: raw, format: .binary, options: 0).write(to: url)
        let content = try PlistSession.read(url)
        XCTAssertTrue(content.binary)
        XCTAssertTrue(content.xml.contains("<key>名称</key>"))
        let table = Dictionary(uniqueKeysWithValues: content.root.children.map { ($0.key, $0) })
        XCTAssertEqual(["名称", "开", "数", "小数", "列表", "数据", "时间"].map { table[$0]!.type }, ["字符串", "布尔", "整数", "小数", "数组", "数据", "日期"])
        XCTAssertEqual(table["开"]?.value, "true")
        let found = content.root.search("V")
        XCTAssertEqual(found.map(\.path), ["列表.0.k\\.1"])
        // 复制的路径能直接交给 plutil
        let process = Process(), pipe = Pipe()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/plutil")
        process.arguments = ["-extract", found[0].path, "raw", "-o", "-", url.path]
        process.standardOutput = pipe
        try process.run()
        process.waitUntilExit()
        XCTAssertEqual(String(decoding: pipe.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self), "v\n")
        XCTAssertTrue(table["列表"]!.copied.contains("<array>"))
    }

    func testPlistKeepsOriginalXMLAndReadsArchives() throws {
        let url = folder.appendingPathComponent("b.plist"), xml = "<?xml version=\"1.0\"?><!-- 说明 --><plist version=\"1.0\"><dict><key>z</key><integer>1</integer><key>a</key><false/></dict></plist>"
        try Data(xml.utf8).write(to: url)
        XCTAssertEqual(try PlistSession.read(url).xml, xml)
        try NSKeyedArchiver.archivedData(withRootObject: ["键": "值"] as NSDictionary, requiringSecureCoding: true).write(to: url)
        XCTAssertEqual(try PlistSession.read(url).root.search("root").first?.type, "引用")
        XCTAssertEqual(try PlistSession.read(url).root.search("root").first?.value, "1")
        // 归档里的引用编号在 XML 里写成 CF$UID，复制整个字典也一样
        try NSKeyedArchiver.archivedData(withRootObject: ["列表": [1, "二", Date()], "字": NSAttributedString(string: "x", attributes: [.link: URL(string: "https://example.com")!])] as NSDictionary, requiringSecureCoding: true).write(to: url)
        let archive = try PlistSession.read(url)
        for text in [archive.xml, archive.root.copied] {
            XCTAssertTrue(text.contains("<key>CF$UID</key>"))
            XCTAssertNoThrow(try PropertyListSerialization.propertyList(from: Data(text.utf8), format: nil))
        }
    }

    // MARK: 逐行 JSON

    func testJSONValueKeepsOrderAndNumbers() throws {
        let source = #"{"z": 1.50, "a": [1, 12345678901234567890, {"中": "\u4e2d\ud83d\ude00\n"}], "n": null, "空": {}}"#
        let value = try JSONValue.parse(Data(source.utf8))
        XCTAssertEqual(value.text(), "{\"z\": 1.50, \"a\": [1, 12345678901234567890, {\"中\": \"中😀\\n\"}], \"n\": null, \"空\": {}}")
        for bad in ["{\"a\":1,}", "[1 2]", "\"x", "01", "{a:1}", "tru", "{} x", "\"\\q\"", String(repeating: "[", count: 5_000)] { XCTAssertThrowsError(try JSONValue.parse(Data(bad.utf8)), bad) }
    }

    func testJSONLinesRowsAndProblems() {
        let lines = JSONLines(data: Data("\u{FEFF}{\"a\":1,\"b\":\"x\"}\r\n\n{\"b\":2,\"c\":{\"d\":[1]}}\n坏的\n[1,2]\n{\"a\": \"结尾 Hello\"}".utf8))
        XCTAssertEqual((0..<lines.count).map(lines.line), [1, 3, 4, 5, 6])
        XCTAssertEqual(lines.columns(), ["a", "b", "c"])
        XCTAssertEqual(lines.problems().map(\.line), [4])
        XCTAssertEqual(lines.rows(containing: "hello"), [4])
        let node = JSONLineNode(1, lines)
        XCTAssertEqual(node.children.last?.children.first?.children.first?.path, "c.d[0]")
        XCTAssertTrue(JSONLineNode(2, lines).isBroken)
    }

    func testLargeJSONLines() throws {
        var text = ""
        for index in 0..<200_000 { text += "{\"id\":\(index),\"时间\":\"2026-01-01T00:00:00Z\",\"级别\":\"INFO\",\"消息\":\"请求完成，用时 \(index % 300) 毫秒\",\"标签\":[\"a\",\"b\"],\"上下文\":{\"用户\":\(index % 97),\"路径\":\"/api/v1/items/\(index)\"}}\n" }
        text += "{\"坏\n"
        let url = folder.appendingPathComponent("big.jsonl")
        try Data(text.utf8).write(to: url)
        var start = Date()
        let lines = try JSONLines(url)
        XCTAssertEqual(lines.count, 200_001)
        print("\(text.utf8.count / 1_000_000) MB 逐行 JSON 建索引", Date().timeIntervalSince(start)); start = Date()
        XCTAssertEqual(lines.problems().map(\.line), [200_001])
        print("全部校验", Date().timeIntervalSince(start)); start = Date()
        XCTAssertEqual(lines.rows(containing: "items/199999\"").count, 1)
        print("筛选", Date().timeIntervalSince(start))
    }

    @MainActor func testEditedSourceRefreshesTable() async throws {
        let session = JSONLinesSession(url: folder.appendingPathComponent("a.jsonl"), text: "{\"a\":1}")
        for _ in 0..<100 where session.lines == nil { try await Task.sleep(for: .milliseconds(20)) }
        XCTAssertEqual(session.columns, ["a"])
        session.mode = .source
        session.update("{\"a\":1}\n{\"b\":2}")
        XCTAssertEqual(session.lines?.count, 1)
        session.mode = .table
        for _ in 0..<100 where session.lines?.count != 2 { try await Task.sleep(for: .milliseconds(20)) }
        XCTAssertEqual(session.columns, ["a", "b"])
        XCTAssertEqual(session.cell(1, 1).text, "2")
    }
}
