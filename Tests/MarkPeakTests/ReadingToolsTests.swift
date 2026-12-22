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
        let root = try folder(["b.md": "", "a10.md": "", "a2.markdown": "", "sub/深/c.md": "", "x.txt": "", "空/y.txt": "",
                               ".hidden/z.md": "", "node_modules/p/readme.md": "", "Documents/私人.md": ""])
        let all = FolderScanner.scan(root)
        XCTAssertEqual(all.nodes.map(\.name), ["Documents", "sub", "a2.markdown", "a10.md", "b.md"])
        XCTAssertEqual(all.files.map(\.path), ["a2.markdown", "a10.md", "b.md", "Documents/私人.md", "sub/深/c.md"])
        XCTAssertFalse(all.truncated)
        // 根目录是个人目录时不进入“文稿”等受保护的文件夹
        XCTAssertFalse(FolderScanner.scan(root, home: root).files.contains { $0.path.hasPrefix("Documents") })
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
        XCTAssertEqual(result.hits.first { $0.file.name == "one.md" }?.lines, [FolderSearch.Line(number: 1, text: "包含 Needle 的一行")])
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

    func testOwnWritesAreRecognised() throws {
        let document = MarkdownDocument(text: "自己写的 \(UUID().uuidString)")
        let data = try document.encoded()
        XCTAssertFalse(OwnWrites.contains(data))
        OwnWrites.note(data)
        XCTAssertTrue(OwnWrites.contains(data))
        XCTAssertTrue(OwnWrites.contains(text: document.text))
        XCTAssertFalse(OwnWrites.contains(text: document.text + "改"))
    }
}
