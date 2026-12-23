import AppKit
import SwiftUI
import XCTest
@testable import MarkPeak

/// 搜索提前结束、缓存上限、对比窗口和剪贴板
@MainActor
final class WorkspaceFixTests: XCTestCase {
    private var folder: URL!
    override func setUp() async throws {
        folder = FileManager.default.temporaryDirectory.appendingPathComponent("fix-\(UUID().uuidString)").resolvingSymlinksInPath()
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        _ = NSApplication.shared
    }
    override func tearDown() async throws { try? FileManager.default.removeItem(at: folder) }
    private func write(_ name: String, _ text: String) throws { try text.write(to: folder.appendingPathComponent(name), atomically: true, encoding: .utf8) }

    // MARK: 搜索

    /// 提前结束后，结果和把所有文件读完再截取完全一样
    func testStoppingEarlyKeepsTheSameResults() async throws {
        for index in 0..<400 { try write(String(format: "%03d.txt", index), index % 3 == 0 ? "没有\n" : String(repeating: "目标 \(index)\n", count: 1 + index % 7)) }
        let files = FolderScanner.scan(folder).files
        XCTAssertEqual(files.count, 400)
        var expected: [String] = [], total = 0, more = false
        for file in files {
            let count = try String(contentsOf: file.url, encoding: .utf8).components(separatedBy: "目标").count - 1
            guard count > 0 else { continue }
            if total >= FolderSearch.totalLines { more = true; break }
            total += count
            expected.append(file.name)
        }
        for _ in 0..<3 {
            let result = await FolderSearch.run("目标", in: files)
            XCTAssertEqual(result.hits.map(\.file.name), expected)
            XCTAssertEqual(result.truncated, more)
        }
        let few = await FolderSearch.run("目标 397", in: files)
        XCTAssertEqual(few.hits.map(\.file.name), ["397.txt"])
        XCTAssertFalse(few.truncated)
    }

    func testOneHugeDocumentDoesNotEmptyTheCache() throws {
        let cache = TextCache()
        try write("a.txt", "a"); try write("b.txt", "b")
        let (a, b) = (folder.appendingPathComponent("a.txt"), folder.appendingPathComponent("b.txt"))
        cache.store([.init(target: .page(0), label: "", text: "小")], for: a)
        cache.store([.init(target: .page(0), label: "", text: String(repeating: "x", count: TextCache.limit + 1))], for: b)
        XCTAssertEqual(cache.value(a)?.first?.text, "小")
        XCTAssertNil(cache.value(b))
    }

    // MARK: 对比

    private func table(_ view: NSView) -> NSTableView? { (view as? NSTableView) ?? view.subviews.lazy.compactMap(self.table).first }

    /// 只有一处差别时，再按一次也要滚回去
    func testTheOnlyDifferenceCanBeRevisited() throws {
        let left = (0..<600).map { "行 \($0)" }
        var right = left; right[400] = "改了"
        let rows = TextDiff.rows(left.joined(separator: "\n"), right.joined(separator: "\n")), start = try XCTUnwrap(CompareView.starts(rows).first)
        XCTAssertEqual(CompareView.starts(rows).count, 1)
        let host = NSHostingView(rootView: DiffTable(rows: rows, target: start, jumps: 0)), window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 800, height: 400), styleMask: [.titled], backing: .buffered, defer: true)
        window.isReleasedWhenClosed = false
        window.contentView = host
        func settle() { host.layoutSubtreeIfNeeded(); RunLoop.main.run(until: Date().addingTimeInterval(0.05)) }
        settle()
        let table = try XCTUnwrap(table(host))
        XCTAssertTrue(table.rows(in: table.visibleRect).contains(400), "打开时就要停在差别处")
        host.rootView = DiffTable(rows: rows, target: start, jumps: 1); settle()
        XCTAssertTrue(table.rows(in: table.visibleRect).contains(400))
        table.scrollRowToVisible(0); settle()
        XCTAssertFalse(table.rows(in: table.visibleRect).contains(400))
        host.rootView = DiffTable(rows: rows, target: start, jumps: 1); settle()
        XCTAssertFalse(table.rows(in: table.visibleRect).contains(400), "没有再按时不能自己滚走")
        host.rootView = DiffTable(rows: rows, target: start, jumps: 2); settle()
        XCTAssertTrue(table.rows(in: table.visibleRect).contains(400))
    }

    func testCompareRefusesFilesThatWouldFillMemory() throws {
        let big = folder.appendingPathComponent("big.log")
        FileManager.default.createFile(atPath: big.path, contents: nil)
        let file = try FileHandle(forWritingTo: big)
        try file.truncate(atOffset: UInt64(CompareSource.sizeLimit) + 1)
        try file.close()
        XCTAssertThrowsError(try CompareSource.text(big)) { XCTAssertTrue($0 is CompareSource.TooLarge) }
        try write("ok.log", "a\n")
        XCTAssertEqual(try CompareSource.text(folder.appendingPathComponent("ok.log")), "a\n")
    }

    func testInlineDifferencesAreUnchanged() {
        let (left, right) = TextDiff.inline("let value = compute(1, 甲乙)", "let total = compute(2, 甲丙)")
        XCTAssertEqual(left, [4..<9, 20..<21, 24..<25])
        XCTAssertEqual(right, [4..<9, 20..<21, 24..<25])
        XCTAssertTrue(TextDiff.inline("abc", "xyz").0.isEmpty)
    }

    // MARK: 剪贴板

    func testDataURLWithoutATypeIsJudgedByContent() {
        func kind(_ text: String) -> String? { ClipboardPreview.decodeBase64(text)?.1 }
        XCTAssertEqual(kind("data:;base64,aGVsbG8="), "txt")
        XCTAssertEqual(kind("data:;base64,iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJ"), "png")
        XCTAssertEqual(kind("data:image/png;base64,iVBORw0KGgo="), "png")
        XCTAssertEqual(kind("data:text/plain;charset=utf-8;base64,aGVsbG8="), "txt")
        XCTAssertNil(kind("hello"))
    }
}
