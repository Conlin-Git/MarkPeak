import MarkPeakStyle
import XCTest
@testable import MarkPeak

@MainActor
final class ReadingToolsTests: XCTestCase {
    private func defaults() -> UserDefaults {
        let name = "MarkPeakTests.\(UUID().uuidString)"
        let value = UserDefaults(suiteName: name)!
        addTeardownBlock { value.removePersistentDomain(forName: name) }
        return value
    }

    private func folder(_ files: [String: String]) throws -> URL {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true).resolvingSymlinksInPath()
        for (path, text) in files {
            let url = root.appendingPathComponent(path)
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data(text.utf8).write(to: url)
        }
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        return root
    }

    func testWordCount() {
        XCTAssertEqual(TextCount.words(inMarkdown: "你好，世界！Hello world 3.14 don't"), 8)
        XCTAssertEqual(TextCount.words(inMarkdown: "---\ntitle: x\n---\n# 标题\n\n[链接](https://example.com/a)\n\n- [x] 完成\n\n1. 一\n\n> [!NOTE]\n> 说明[^1]\n"), 9)
        XCTAssertEqual(TextCount.words(inMarkdown: "```swift\nlet a\n```\n<!-- 注释 -->\n<b>粗</b>"), 3)
        XCTAssertEqual(TextCount.words(inMarkdown: ""), 0)
    }

    func testStyleRoundTripAndEscaping() {
        let store = defaults()
        XCTAssertEqual(ReadingStyle(defaults: store), ReadingStyle())
        XCTAssertTrue(ReadingStyle().variables.isEmpty)
        var style = ReadingStyle()
        style.theme = .nord
        style.bodyFont = "Songti\"; } SC"
        style.fontSize = 18
        style.width = 900
        style.save(to: store)
        XCTAssertEqual(ReadingStyle(defaults: store), style)
        XCTAssertEqual(style.variables.first { $0.name == "--font-body" }?.value, "\"Songti  SC\"")
        XCTAssertTrue(style.htmlAttributes.contains("data-theme=\"nord\""))
        XCTAssertFalse(style.htmlAttributes.contains("\"Songti"))
        store.set(900, forKey: "readingFontSize")
        store.set("unknown", forKey: "readingTheme")
        XCTAssertEqual(ReadingStyle(defaults: store).fontSize, 24)
        XCTAssertEqual(ReadingStyle(defaults: store).theme, .paper)
    }

    func testReadingPositionsAreBounded() {
        let old = ReadingPositions.defaults
        ReadingPositions.defaults = defaults()
        defer { ReadingPositions.defaults = old }
        let first = URL(fileURLWithPath: "/tmp/markpeak-0.md")
        for i in 0..<305 { ReadingPositions.save(Double(i + 1), for: URL(fileURLWithPath: "/tmp/markpeak-\(i).md")) }
        XCTAssertNil(ReadingPositions.line(for: first))
        let last = URL(fileURLWithPath: "/tmp/markpeak-304.md")
        XCTAssertEqual(ReadingPositions.line(for: last), 305)
        ReadingPositions.save(-1, for: last)
        XCTAssertNil(ReadingPositions.line(for: last))
    }

    func testFolderScanSkipsNoiseAndPersonalFolders() throws {
        let root = try folder(["b.md": "", "a10.md": "", "a2.markdown": "", "sub/深/c.md": "", "x.txt": "", "空/y.unknown": "",
                               ".hidden/z.md": "", "node_modules/p/readme.md": "", "Documents/私人.md": ""])
        let all = FolderScanner.scan(root)
        XCTAssertEqual(all.nodes.map(\.name), ["Documents", "sub", "a2.markdown", "a10.md", "b.md", "x.txt"])
        XCTAssertEqual(all.files.map(\.path), ["a2.markdown", "a10.md", "b.md", "x.txt", "Documents/私人.md", "sub/深/c.md"])
        XCTAssertFalse(all.truncated)
        // 根目录是个人目录时不进入“文稿”等受保护的文件夹
        XCTAssertFalse(FolderScanner.scan(root, home: root).files.contains { $0.path.hasPrefix("Documents") })
    }

    func testFolderListIsDeliveredWhileChangesKeepComing() async throws {
        final class Log: @unchecked Sendable {
            let lock = NSLock()
            var active = 0, peak = 0, started = 0, cancelled = 0
        }
        let log = Log()
        let root = try folder(["a.md": ""])
        // 每次扫描 150 毫秒，结果里的文件名是第几次开始的扫描
        let scanner: @Sendable (URL) async -> FolderScanner.Result = { root in
            let number = log.lock.withLock { log.active += 1; log.started += 1; log.peak = max(log.peak, log.active); return log.started }
            try? await Task.sleep(for: .milliseconds(150))
            log.lock.withLock { log.active -= 1; if Task.isCancelled { log.cancelled += 1 } }
            return FolderScanner.Result(nodes: [], files: [FolderFile(url: root, path: "\(number)")])
        }
        var store: FolderStore? = FolderStore(root: root, scanner: scanner)
        for _ in 0..<30 {
            store?.refresh()
            try await Task.sleep(for: .milliseconds(50))
        }
        XCTAssertEqual(store?.loaded, true, "变动不断时也要送出结果")
        XCTAssertEqual(log.lock.withLock { log.peak }, 1, "同一时刻最多一次扫描")
        XCTAssertLessThan(log.lock.withLock { log.started }, 6, "扫描之间应当有间隔")
        // 停下来以后，最后一次变动也会反映出来
        func waitForScan(after count: Int) async throws {
            for _ in 0..<400 where log.lock.withLock({ log.started }) <= count || store?.content.files.first?.path != "\(log.lock.withLock { log.started })" {
                try await Task.sleep(for: .milliseconds(20))
            }
            XCTAssertGreaterThan(Int(store?.content.files.first?.path ?? "") ?? 0, count)
        }
        try await waitForScan(after: log.lock.withLock { log.started } - 1)
        let settled = log.lock.withLock { log.started }
        store?.refresh()
        try await waitForScan(after: settled)
        // 没有窗口使用时停止扫描
        store?.refresh()
        for _ in 0..<100 where log.lock.withLock({ log.active }) == 0 { try await Task.sleep(for: .milliseconds(10)) }
        store = nil
        for _ in 0..<100 where log.lock.withLock({ log.active }) > 0 { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertEqual(log.lock.withLock { log.cancelled }, 1)
    }

    func testCancelledScanStopsEarly() async throws {
        let root = try folder(Dictionary(uniqueKeysWithValues: (0..<300).map { ("d\($0)/a.md", "") }))
        let full = await FolderScanner.scanInBackground(root)
        XCTAssertEqual(full.files.count, 300)
        let work = Task { await FolderScanner.scanInBackground(root) }
        work.cancel()
        let partial = await work.value
        XCTAssertLessThan(partial.files.count, 300)
    }

    func testSymbolicLinksOpenTheirTarget() throws {
        let root = try folder(["AGENTS.md": "一", "sub/b.md": "二"]).resolvingSymlinksInPath()
        try FileManager.default.createSymbolicLink(atPath: root.appendingPathComponent("CLAUDE.md").path, withDestinationPath: "AGENTS.md")
        try FileManager.default.createSymbolicLink(atPath: root.appendingPathComponent("二次.md").path, withDestinationPath: "CLAUDE.md")
        let files = FolderScanner.scan(root).files
        XCTAssertEqual(Set(files.map(\.path)), ["AGENTS.md", "CLAUDE.md", "二次.md", "sub/b.md"])
        for file in files where file.name != "b.md" { XCTAssertEqual(Workspace.openable(file.url).lastPathComponent, "AGENTS.md") }
        // 普通文件的地址原样交给系统
        for file in files where !["CLAUDE.md", "二次.md"].contains(file.name) { XCTAssertEqual(Workspace.openable(file.url), file.url) }
        let missing = root.appendingPathComponent("没有.md")
        XCTAssertEqual(Workspace.openable(missing), missing)
    }

    func testFuzzyMatchPrefersFileNames() {
        let files = ["docs/readme/other.md", "README.md", "src/render-map.md", "笔记/阅读记录.md"].map { FolderFile(url: URL(fileURLWithPath: "/r/" + $0), path: $0) }
        XCTAssertEqual(FuzzyMatch.best("readme", in: files).first?.path, "README.md")
        XCTAssertEqual(FuzzyMatch.best("rm", in: files).first?.name.hasPrefix("r"), true)
        XCTAssertEqual(FuzzyMatch.best("阅记", in: files).map(\.path), ["笔记/阅读记录.md"])
        XCTAssertTrue(FuzzyMatch.best("zzz", in: files).isEmpty)
        XCTAssertEqual(FuzzyMatch.best("", in: files).count, 4)
    }

    func testFolderSearchFindsNamesAndLines() async throws {
        let root = try folder(["one.md": "第一行\r\n包含 Needle 的一行\r\n", "needle.md": "无关", "three.md": "没有"])
        let gb = CFStringConvertEncodingToNSStringEncoding(CFStringEncoding(CFStringEncodings.GB_18030_2000.rawValue))
        try XCTUnwrap("旧编码\nneedle 在这里".data(using: String.Encoding(rawValue: gb))).write(to: root.appendingPathComponent("旧.md"))
        let files = FolderScanner.scan(root).files
        let result = await FolderSearch.run(" needle ", in: files)
        XCTAssertEqual(Set(result.hits.map(\.file.name)), ["one.md", "needle.md", "旧.md"])
        XCTAssertEqual(result.hits.first { $0.file.name == "one.md" }?.lines, [FolderSearch.Line(number: 1, text: "包含 Needle 的一行", target: .line(1))])
        XCTAssertEqual(result.hits.first { $0.file.name == "旧.md" }?.lines.first?.number, 1)
        let empty = await FolderSearch.run("  ", in: files)
        XCTAssertTrue(empty.hits.isEmpty)
    }

    func testFileWatcherSeesInPlaceAndAtomicWrites() async throws {
        let root = try folder(["a.md": "一"])
        let file = root.appendingPathComponent("a.md")
        var count = 0
        let watcher = FileWatcher(file) { count += 1 }
        for (index, options) in [Data.WritingOptions(), .atomic, .atomic, Data.WritingOptions()].enumerated() {
            let before = count
            try Data("内容 \(index)".utf8).write(to: file, options: options)
            for _ in 0..<100 where count == before { try await Task.sleep(for: .milliseconds(20)) }
            XCTAssertGreaterThan(count, before, "第 \(index) 次写入")
            try await Task.sleep(for: .milliseconds(200))
        }
        withExtendedLifetime(watcher) {}
    }

    /// 只换了编码或换行符的外部改动也要重新载入，否则下次保存会改回去
    func testExternalEncodingChangesAreAdopted() async throws {
        final class Stub: NSDocument {
            var reverted: (() -> Void)?
            override func revert(toContentsOf url: URL, ofType typeName: String) throws { reverted?() }
        }
        _ = NSApplication.shared
        let text = "第一行 \(UUID().uuidString)\n第二行\n"
        let gb = String.Encoding(rawValue: CFStringConvertEncodingToNSStringEncoding(CFStringEncoding(CFStringEncodings.GB_18030_2000.rawValue)))
        let original = try XCTUnwrap(text.replacingOccurrences(of: "\n", with: "\r\n").data(using: gb))
        let root = try folder(["a.md": ""]).resolvingSymlinksInPath()
        let file = root.appendingPathComponent("a.md")
        try original.write(to: file)
        var document = try EditableTextDocument(data: original)
        let session = MarkdownSession(templateURL: nil)
        session.attach(fileURL: file, markdown: document.text)
        let stub = Stub()
        stub.fileURL = file
        stub.fileType = "net.daringfireball.markdown"
        var count = 0
        stub.reverted = {
            count += 1
            document = try! EditableTextDocument(data: Data(contentsOf: file))
            session.update(markdown: document.text)
        }
        NSDocumentController.shared.addDocument(stub)
        defer { NSDocumentController.shared.removeDocument(stub) }
        func write(_ data: Data, reloads: Int, _ label: String, line: UInt = #line) async throws {
            let before = count
            try data.write(to: file, options: .atomic)
            try await Task.sleep(for: .milliseconds(600))
            XCTAssertEqual(count - before, reloads, label, line: line)
            XCTAssertFalse(session.hasConflict, label, line: line)
        }
        try await write(original, reloads: 0, "内容没变")
        try await write(XCTUnwrap(text.data(using: gb)), reloads: 1, "换行符改成 LF")
        try await write(Data(text.utf8), reloads: 1, "编码改成 UTF-8")
        XCTAssertEqual(try document.encoded(), Data(text.utf8))
        try await write(Data(text.utf8), reloads: 0, "再写一次同样的内容")
        // 自己保存的不算，即使内容变成纯英文后编码看起来不同
        OwnWrites.note(original)
        try await write(original, reloads: 0, "自己写出的内容")
        // 有没保存的修改时照旧由用户决定
        session.update(markdown: text + "没保存的修改\n")
        try Data(text.replacingOccurrences(of: "\n", with: "\r\n").utf8).write(to: file)
        try await Task.sleep(for: .milliseconds(600))
        XCTAssertEqual(count, 2)
        XCTAssertTrue(session.hasConflict)
    }

    /// 切回应用时会再检查一次文件。磁盘上没变时，有没保存的修改也不算冲突
    func testUnsavedChangesAloneAreNotAConflict() async throws {
        final class Stub: NSDocument {
            var reloads = 0
            override func revert(toContentsOf url: URL, ofType typeName: String) throws { reloads += 1 }
        }
        _ = NSApplication.shared
        let text = "第一行 \(UUID().uuidString)\n"
        let file = try folder(["a.md": text]).resolvingSymlinksInPath().appendingPathComponent("a.md")
        let session = MarkdownSession(templateURL: nil)
        session.attach(fileURL: file, markdown: text)
        let stub = Stub()
        stub.fileURL = file
        stub.fileType = "net.daringfireball.markdown"
        NSDocumentController.shared.addDocument(stub)
        defer { NSDocumentController.shared.removeDocument(stub) }
        func check(_ conflict: Bool, _ label: String, line: UInt = #line) async throws {
            NotificationCenter.default.post(name: NSApplication.didBecomeActiveNotification, object: NSApp)
            try await Task.sleep(for: .milliseconds(500))
            XCTAssertEqual(session.hasConflict, conflict, label, line: line)
        }
        session.update(markdown: text + "没保存的修改\n")
        try await check(false, "磁盘没变")
        try Data(text.utf8).write(to: file, options: .atomic)
        try await check(false, "写入同样的内容")
        try Data((text + "别处的修改\n").utf8).write(to: file, options: .atomic)
        try await check(true, "真的被外部改过")
        try await check(true, "没有处理之前一直提示")
        try Data(text.utf8).write(to: file, options: .atomic)
        try await check(false, "外部又改回原样")
        XCTAssertEqual(stub.reloads, 0, "没保存的修改没有被磁盘内容覆盖")
        // 刚存过盘又马上被外部改回旧内容，是真的外部改动，照旧重新载入
        let saved = EditableTextDocument(text: text + "刚存盘 \(UUID().uuidString)\n")
        session.update(markdown: saved.text)
        OwnWrites.note(try saved.encoded())
        try await check(false, "存盘后被改回旧内容")
        XCTAssertEqual(stub.reloads, 1)
    }

    func testOwnWritesAreRecognised() throws {
        let document = EditableTextDocument(text: "自己写的 \(UUID().uuidString)")
        let data = try document.encoded()
        XCTAssertFalse(OwnWrites.contains(data))
        OwnWrites.note(data)
        XCTAssertTrue(OwnWrites.contains(data))
        XCTAssertTrue(OwnWrites.contains(text: document.text))
        XCTAssertFalse(OwnWrites.contains(text: document.text + "改"))
    }
}
