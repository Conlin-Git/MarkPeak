import AppKit
import PDFKit
import XCTest
@testable import MarkPeak

/// 格式识别、分类筛选、跨格式搜索和共用底座
final class WorkspaceTests: XCTestCase {
    private var folder: URL!

    override func setUpWithError() throws {
        folder = FileManager.default.temporaryDirectory.appendingPathComponent("workspace-\(UUID().uuidString)", isDirectory: true).resolvingSymlinksInPath()
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    }
    override func tearDown() { try? FileManager.default.removeItem(at: folder) }

    private func write(_ name: String, _ data: Data) throws -> URL {
        let url = folder.appendingPathComponent(name)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try data.write(to: url)
        return url
    }
    private func write(_ name: String, _ text: String) throws -> URL { try write(name, Data(text.utf8)) }

    /// 不压缩的 zip，足够拼出测试用的 docx 和 pptx
    static func zip(_ files: [(String, String)]) -> Data {
        func le(_ value: Int, _ count: Int) -> Data { Data((0..<count).map { UInt8(truncatingIfNeeded: value >> ($0 * 8)) }) }
        var body = Data(), directory = Data()
        for (name, text) in files {
            let data = Data(text.utf8), path = Data(name.utf8), offset = body.count
            let common = le(20, 2) + le(0, 2) + le(0, 2) + le(0, 4) + le(0, 4) + le(data.count, 4) + le(data.count, 4) + le(path.count, 2) + le(0, 2)
            body += le(0x0403_4b50, 4) + common + path + data
            directory += le(0x0201_4b50, 4) + le(20, 2) + common + le(0, 2) + le(0, 2) + le(0, 2) + le(0, 4) + le(offset, 4) + path
        }
        return body + directory + le(0x0605_4b50, 4) + le(0, 4) + le(files.count, 2) + le(files.count, 2) + le(directory.count, 4) + le(body.count, 4) + le(0, 2)
    }
    static func docx(_ paragraphs: [String]) -> Data {
        zip([("word/document.xml", "<w:document xmlns:w=\"w\"><w:body>" + paragraphs.map { "<w:p><w:r><w:t>\($0.prefix(3))</w:t></w:r><w:r><w:t>\($0.dropFirst(3))</w:t></w:r></w:p>" }.joined() + "</w:body></w:document>")])
    }
    static func pptx(_ slides: [String]) -> Data {
        zip(slides.enumerated().map { ("ppt/slides/slide\($0.offset + 1).xml", "<p:sld xmlns:p=\"p\" xmlns:a=\"a\"><a:p><a:r><a:t>\($0.element)</a:t></a:r></a:p></p:sld>") })
    }
    static func pdf(_ pages: [String]) -> Data {
        let data = NSMutableData()
        var box = CGRect(x: 0, y: 0, width: 400, height: 300)
        let context = CGContext(consumer: CGDataConsumer(data: data)!, mediaBox: &box, nil)!
        for page in pages {
            context.beginPDFPage(nil)
            CTFrameDraw(CTFramesetterCreateFrame(CTFramesetterCreateWithAttributedString(NSAttributedString(string: page, attributes: [.font: NSFont.systemFont(ofSize: 14)])), CFRange(), CGPath(rect: box.insetBy(dx: 20, dy: 20), transform: nil), nil), context)
            context.endPDFPage()
        }
        context.closePDF()
        return data as Data
    }

    func testKindsByExtensionAndContent() throws {
        let cases: [(String, Data, FileKind)] = [
            ("a.MD", Data(), .markdown), ("a.toml", Data(), .plainText), ("Makefile", Data("all:".utf8), .plainText), ("a.pdf", Data(), .pdf), ("a.CR3", Data(), .image), ("a.livp", Data(), .image),
            ("a.xlsx", Data(), .spreadsheet), ("a.tsv", Data(), .spreadsheet), ("a.rtf", Data(), .word), ("a.flac", Data(), .media), ("a.7z", Data(), .archive), ("a.epub", Data(), .webDocument),
            ("a.plist", Data(), .structuredData), ("a.pptx", Data(), .quickLook), ("a.mkv", Data(), .quickLook),
            // 同一扩展名的两种用途
            ("a.db", Data("SQLite format 3\0".utf8), .structuredData), ("b.db", Data("其他".utf8), .quickLook),
            ("a.key", Data("-----BEGIN PRIVATE KEY-----".utf8), .plainText), ("b.key", Data([0x50, 0x4B, 3, 4]), .quickLook),
            ("a.ts", Data("let a = 1".utf8), .plainText), ("b.ts", Data([0x47] + [UInt8](repeating: 0, count: 187) + [0x47, 0]), .quickLook),
            // 没有扩展名或不认识时看文件头
            ("noext", Data("%PDF-1.7".utf8), .pdf), ("photo", Data([0xFF, 0xD8, 0xFF, 0xE0]), .image), ("x.unknown", Data("普通文字".utf8), .plainText), ("y.unknown", Data([0, 1, 2, 3]), .quickLook), ("空", Data(), .plainText),
        ]
        for (name, data, kind) in cases { XCTAssertEqual(FileKindRouter.kind(of: try write(name, data)), kind, name) }
    }

    func testFilterKeepsOnlyMatchingFolders() throws {
        for name in ["a.md", "图/b.png", "图/c.md", "表/深/d.csv", "e.mp4", "f.unknown"] { _ = try write(name, "x") }
        let scan = FolderScanner.scan(folder)
        XCTAssertEqual(Set(scan.files.map(\.path)), ["a.md", "e.mp4", "图/b.png", "图/c.md", "表/深/d.csv"])
        XCTAssertEqual(FolderNode.filter(scan.nodes, .images).map(\.name), ["图"])
        XCTAssertEqual(FolderNode.filter(scan.nodes, .images).first?.children?.map(\.name), ["b.png"])
        XCTAssertEqual(FolderNode.filter(scan.nodes, .tables).first?.children?.first?.children?.map(\.name), ["d.csv"])
        XCTAssertEqual(FolderNode.filter(scan.nodes, .others).map(\.name), ["e.mp4"])
        XCTAssertEqual(FolderNode.filter(scan.nodes, .all), scan.nodes)
    }

    func testRegressionSearchLimitsTheFinalFile() async throws {
        for i in 0..<26 {
            _ = try write(String(format: "%03d.txt", i), String(repeating: "目标\n", count: i == 0 ? 19 : 20))
        }
        let result = await FolderSearch.run("目标", in: FolderScanner.scan(folder).files)
        XCTAssertEqual(result.hits.flatMap(\.lines).count, FolderSearch.totalLines)
        XCTAssertEqual(result.hits.last?.lines.count, 1)
        XCTAssertTrue(result.truncated)
    }

    func testBoundarySearchCacheNotReusedForReplacement() async throws {
        let before = Self.docx(["旧内容"]), after = Self.docx(["新内容"])
        XCTAssertEqual(before.count, after.count)
        let url = try write("替换.docx", before)
        let date = Date(timeIntervalSince1970: 1_700_000_000)
        try FileManager.default.setAttributes([.modificationDate: date], ofItemAtPath: url.path)
        let files = FolderScanner.scan(folder).files
        let old = await FolderSearch.run("旧内容", in: files)
        XCTAssertEqual(old.hits.count, 1)
        try after.write(to: url, options: .atomic)
        try FileManager.default.setAttributes([.modificationDate: date], ofItemAtPath: url.path)
        let updated = await FolderSearch.run("新内容", in: files)
        XCTAssertEqual(updated.hits.count, 1)
        let stale = await FolderSearch.run("旧内容", in: files)
        XCTAssertTrue(stale.hits.isEmpty)
    }

    func testBoundaryPerFileSearchLimitStillIncludesLaterFiles() async throws {
        let limit = FolderSearch.linesPerFile
        _ = try write("a.txt", String(repeating: "目标\n", count: limit + 1))
        _ = try write("b.docx", Self.docx(Array(repeating: "目标", count: limit + 1)))
        _ = try write("c.txt", String(repeating: "目标\n", count: limit))
        _ = try write("d.txt", "目标")
        let result = await FolderSearch.run("目标", in: FolderScanner.scan(folder).files)
        XCTAssertEqual(result.hits.map(\.hasMoreLines), [true, true, false, false])
        XCTAssertEqual(result.hits.map(\.lines.count), [limit, limit, limit, 1])
        XCTAssertFalse(result.truncated)
    }

    func testSearchReadsPDFWordAndSlides() async throws {
        _ = try write("a.pdf", Self.pdf(["第一页 普通", "第二页 有关键词 Needle 在这里"]))
        let word = try write("b.docx", Self.docx(["开头", "段落里的needle被拆成两段"]))
        _ = try write("c.pptx", Self.pptx(["封面", "其他", "NEEDLE 页"]))
        _ = try write("d.swift", "let a = 1\n// needle\n")
        _ = try write("e.zip", "needle")
        let files = FolderScanner.scan(folder).files
        let result = await FolderSearch.run("needle", in: files)
        let found = Dictionary(uniqueKeysWithValues: result.hits.map { ($0.file.name, $0.lines) })
        XCTAssertEqual(found["a.pdf"]?.first?.target, .page(1))
        XCTAssertEqual(found["a.pdf"]?.first?.label, "第 2 页")
        XCTAssertEqual(found["b.docx"]?.first?.text, "段落里的needle被拆成两段")
        XCTAssertEqual(found["c.pptx"]?.first?.target, .page(2))
        XCTAssertEqual(found["d.swift"]?.first?.target, .line(1))
        XCTAssertNil(found["e.zip"])
        // 文件改动后缓存失效
        try Self.docx(["改过的内容"]).write(to: word)
        try FileManager.default.setAttributes([.modificationDate: Date().addingTimeInterval(10)], ofItemAtPath: word.path)
        let again = await FolderSearch.run("needle", in: files)
        XCTAssertFalse(again.hits.contains { $0.file.name == "b.docx" })
    }

    func testMixedFolderOfFiveHundredFilesSearchesWithinASecond() async throws {
        let filler = String(repeating: "一些普通的正文内容，用来撑开篇幅。Some ordinary text. ", count: 60)
        for i in 0..<250 { _ = try write("笔记/\(i).md", filler + (i == 249 ? "目标词" : "")) }
        for i in 0..<100 { _ = try write("代码/\(i).swift", "// \(filler)\n") }
        let pdf = Self.pdf((0..<6).map { "第 \($0) 页 \(filler.prefix(400))" }), last = Self.pdf(["目标词"])
        for i in 0..<90 { _ = try write("资料/\(i).pdf", i == 89 ? last : pdf) }
        for i in 0..<60 { _ = try write("合同/\(i).docx", Self.docx((0..<80).map { _ in String(filler.prefix(200)) } + (i == 59 ? ["目标词"] : []))) }
        let files = FolderScanner.scan(folder).files
        XCTAssertEqual(files.count, 500)
        let clock = ContinuousClock()
        var result = FolderSearch.Result()
        let first = await clock.measure { result = await FolderSearch.run("目标词", in: files) }
        XCTAssertEqual(result.hits.count, 3)
        let second = await clock.measure { _ = await FolderSearch.run("正文", in: files) }
        print("首次 \(first) 再次 \(second)")
        XCTAssertLessThan(first, .seconds(1))
        XCTAssertLessThan(second, .seconds(1))
    }

    func testZipReaderHandlesDeflateAndDamage() throws {
        let source = try write("一.txt", String(repeating: "内容 abc ", count: 5_000)), archive = folder.appendingPathComponent("a.zip")
        let zip = Process()
        zip.executableURL = URL(fileURLWithPath: "/usr/bin/zip")
        zip.currentDirectoryURL = folder
        zip.arguments = ["-q", archive.path, source.lastPathComponent]
        try zip.run()
        zip.waitUntilExit()
        let reader = try XCTUnwrap(ZipReader(archive))
        XCTAssertEqual(reader.entries.first.flatMap(reader.read), try Data(contentsOf: source))
        let bytes = try Data(contentsOf: archive)
        for cut in [0, 10, 21, bytes.count / 2, bytes.count - 1] { XCTAssertNil(ZipReader(data: bytes.prefix(cut))?.entries.first.flatMap { ZipReader(data: bytes.prefix(cut))?.read($0) }) }
        var broken = bytes
        for i in stride(from: 40, to: broken.count, by: 7) { broken[i] ^= 0x5A }
        _ = ZipReader(data: broken)?.entries.first.map { ZipReader(data: broken)?.read($0) as Any }
    }

    func testSchemeHandlerStaysInsideTheFolder() throws {
        _ = try write("站点/a.txt", "x")
        _ = try write("秘密.txt", "y")
        let site = folder.appendingPathComponent("站点")
        try FileManager.default.createSymbolicLink(at: site.appendingPathComponent("链接.txt"), withDestinationURL: folder.appendingPathComponent("秘密.txt"))
        XCTAssertNotNil(FileSchemeHandler.resolve("a.txt", in: site))
        for path in ["../秘密.txt", "/../秘密.txt", "a/../../秘密.txt", "链接.txt"] { XCTAssertNil(FileSchemeHandler.resolve(path, in: site), path) }
    }

    @MainActor func testOfflineRulesReallyCompile() async {
        await OfflineWebView.prepare()
        XCTAssertTrue(OfflineWebView.isBlocking)
    }

    func testJSONToolsKeepNumbersAndOrder() throws {
        let text = "{\"b\":1,\"a\":[1.50,{}, []],\"n\":12345678901234567890,\"s\":\"a\\\"{,:\\u4e2d\"}"
        let formatted = try JSONText.format(text)
        XCTAssertEqual(formatted, "{\n  \"b\": 1,\n  \"a\": [\n    1.50,\n    {},\n    []\n  ],\n  \"n\": 12345678901234567890,\n  \"s\": \"a\\\"{,:\\u4e2d\"\n}")
        XCTAssertEqual(try JSONText.minify(formatted), text.replacingOccurrences(of: ", []", with: ",[]"))
        for (bad, line) in [("{\n\"a\":1,\n}", 3), ("[1,2", 1), ("{\"a\" 1}", 1), ("[01]", 1), ("\"未闭合", 1), ("[1] x", 1), ("", 1), ("{'a':1}", 1), ("[\n1,\n\ntru]", 4)] { XCTAssertEqual(JSONText.check(bad)?.line, line, bad) }
        for good in ["[]", " {\"a\":[-0.1e+5,true,null]} ", "1", "\"\\n\""] { XCTAssertNil(JSONText.check(good), good) }
    }

    func testTextSearchAndReplace() {
        XCTAssertEqual(TextSearch.matches("a.c", in: "abc a.c", matchCase: true, regex: false)?.map(\.location), [4])
        XCTAssertEqual(TextSearch.matches("^第(.)", in: "第一\n第二", matchCase: true, regex: true)?.count, 2)
        XCTAssertNil(TextSearch.matches("(", in: "x", matchCase: true, regex: true))
        XCTAssertEqual(TextSearch.replaceAll("(\\d+)", with: "<$1>", in: "a1b22", matchCase: true, regex: true)?.text, "a<1>b<22>")
        XCTAssertEqual(TextSearch.replaceAll("a", with: "$1\\", in: "aA", matchCase: false, regex: false)?.text, "$1\\$1\\")
    }

    func testLargeTextIndexFindsLines() throws {
        let url = try write("a.log", (0..<20_000).map { "行 \($0) INFO \($0 % 10 == 0 ? "Error" : "ok")" }.joined(separator: "\n"))
        let index = LineIndex(url)
        XCTAssertEqual(index.count, 20_000)
        XCTAssertEqual(index.line(12_345), "行 12345 INFO ok")
        XCTAssertEqual(index.lines(containing: "error").count, 2_000)
        XCTAssertEqual(index.lines(containing: "行 19999 "), [19_999])
        let chinese = try write("b.log", XCTUnwrap("第一行\n第二行 目标\n".data(using: EditableTextDocument.chinese)))
        XCTAssertEqual(LineIndex(chinese).lines(containing: "目标"), [1])
        XCTAssertEqual(LineIndex(chinese).line(1), "第二行 目标")
    }
}
