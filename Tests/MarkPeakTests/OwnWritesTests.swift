import AppKit
import XCTest
@testable import MarkPeak

/// 两个文件内容相同时，也要分清哪个是自己存的、哪个是别人写的
@MainActor
final class OwnWritesTests: XCTestCase {
    private var folder: URL!
    private final class Stub: NSDocument {
        var reloads = 0
        override func revert(toContentsOf url: URL, ofType typeName: String) throws { reloads += 1 }
    }
    private var stubs: [Stub] = []

    override func setUp() async throws {
        _ = NSApplication.shared
        folder = FileManager.default.temporaryDirectory.appendingPathComponent("anypeak-own-" + UUID().uuidString).resolvingSymlinksInPath()
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    }
    override func tearDown() async throws {
        stubs.forEach(NSDocumentController.shared.removeDocument)
        stubs = []
        try? FileManager.default.removeItem(at: folder)
    }

    private func opened(_ name: String, _ text: String) throws -> (url: URL, session: MarkdownSession, stub: Stub) {
        let url = folder.appendingPathComponent(name), session = MarkdownSession(templateURL: nil), stub = Stub()
        try Data(text.utf8).write(to: url)
        session.attach(fileURL: url, markdown: text)
        (stub.fileURL, stub.fileType) = (url, "net.daringfireball.markdown")
        NSDocumentController.shared.addDocument(stub)
        stubs.append(stub)
        return (url, session, stub)
    }
    /// 和真正存盘一样：先登记，再替换文件
    private func save(_ text: String, to url: URL) throws {
        OwnWrites.note(Data(text.utf8))
        try Data(text.utf8).write(to: url, options: .atomic)
    }
    private func settle() async throws { try await Task.sleep(for: .milliseconds(500)) }
    private func activate() async throws {
        NotificationCenter.default.post(name: NSApplication.didBecomeActiveNotification, object: NSApp)
        try await settle()
    }

    /// 刚存了甲，别的程序马上把它复制成乙：乙要换成新内容
    func testCopyOverAnotherOpenFileReloads() async throws {
        let new = "新内容 \(UUID().uuidString)\n", (a, first, own) = try opened("甲.md", "旧甲\n"), (b, second, other) = try opened("乙.md", "旧乙\n")
        first.update(markdown: new)
        try save(new, to: a)
        try await settle()
        XCTAssertEqual(own.reloads, 0)
        try Data(new.utf8).write(to: b, options: .atomic)
        try await settle()
        XCTAssertEqual(other.reloads, 1)
        XCTAssertFalse(second.hasConflict)
        try await activate()
        XCTAssertEqual(own.reloads, 0)
        XCTAssertFalse(first.hasConflict)
    }

    /// 两边写了同样的内容，只存了甲：切回应用时，乙没保存的修改不能被磁盘上的旧内容盖掉
    func testUnsavedTwinIsNotReverted() async throws {
        let new = "同样的内容 \(UUID().uuidString)\n", (a, first, own) = try opened("甲.md", "旧甲\n"), (_, second, other) = try opened("乙.md", "旧乙\n")
        first.update(markdown: new)
        second.update(markdown: new)
        try save(new, to: a)
        try await settle()
        try await activate()
        XCTAssertEqual(other.reloads, 0, "没保存的修改被盖掉了")
        XCTAssertFalse(second.hasConflict)
        XCTAssertEqual(own.reloads, 0)
        XCTAssertFalse(first.hasConflict)
    }

    /// 只留指纹：按内容、按文字都认得出，差一个字就不认
    func testFingerprints() throws {
        for format in ["utf8", "bom", "utf16", "gb18030", "crlf"] {
            let text = "指纹 \(UUID().uuidString)\n第二行 é 😀\n"
            let source: Data = switch format {
            case "bom": Data([0xEF, 0xBB, 0xBF]) + Data(text.utf8)
            case "utf16": Data([0xFF, 0xFE]) + text.data(using: .utf16LittleEndian)!
            case "gb18030": text.data(using: EditableTextDocument.chinese)!
            case "crlf": Data(text.replacingOccurrences(of: "\n", with: "\r\n").utf8)
            default: Data(text.utf8)
            }
            let document = try EditableTextDocument(data: source), data = try document.encoded()
            XCTAssertEqual(data, source, format)
            XCTAssertFalse(OwnWrites.contains(data), format)
            XCTAssertFalse(OwnWrites.contains(text: text), format)
            OwnWrites.note(data, format: document.format)
            XCTAssertTrue(OwnWrites.contains(data), format)
            XCTAssertTrue(OwnWrites.contains(text: text), format)
            var changed = data
            changed[changed.count - 3] ^= 1
            XCTAssertFalse(OwnWrites.contains(changed), format)
            XCTAssertFalse(OwnWrites.contains(text: text.replacingOccurrences(of: "第二行", with: "第三行")), format)
        }
        // 空文件
        OwnWrites.note(Data())
        XCTAssertTrue(OwnWrites.contains(Data()))
        XCTAssertTrue(OwnWrites.contains(text: ""))
    }

    /// 同样的内容自己存到两个文件，存完又接着输入：两边都不提示
    func testSavingTheSameTextTwice() async throws {
        for together in [true, false] {
            let new = "存两份 \(UUID().uuidString)\n", (a, first, one) = try opened("甲\(together).md", "旧甲\n"), (b, second, two) = try opened("乙\(together).md", "旧乙\n")
            first.update(markdown: new)
            second.update(markdown: new)
            try save(new, to: a)
            if !together { try await settle() }
            try save(new, to: b)
            first.update(markdown: new + "接着写甲")
            second.update(markdown: new + "接着写乙")
            try await settle()
            try await activate()
            XCTAssertEqual([one.reloads, two.reloads], [0, 0])
            XCTAssertEqual([first.hasConflict, second.hasConflict], [false, false])
        }
    }

    /// 乙本来就是这个内容，甲存成一样的时候乙正好先检查了一次：甲仍是自己存的
    func testUnchangedTwinDoesNotTakeTheRecord() async throws {
        let new = "早就有的内容 \(UUID().uuidString)\n", (a, first, own) = try opened("甲.md", "旧甲\n"), (b, _, _) = try opened("乙.md", new)
        try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSinceNow: -60)], ofItemAtPath: b.path)
        try await settle()
        first.update(markdown: new)
        NotificationCenter.default.post(name: NSApplication.didBecomeActiveNotification, object: NSApp)
        try await Task.sleep(for: .milliseconds(100)) // 检查要等 0.15 秒，赶在它前面存盘
        try save(new, to: a)
        first.update(markdown: new + "接着写")
        try await settle()
        XCTAssertEqual(own.reloads, 0)
        XCTAssertFalse(first.hasConflict)
    }
}
