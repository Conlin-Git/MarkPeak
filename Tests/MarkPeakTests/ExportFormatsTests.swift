import AppKit
import PDFKit
import XCTest
@testable import MarkPeak

@MainActor
final class ExportFormatsTests: WebScriptTestCase {
    private var directory: URL!

    override func setUp() async throws {
        directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    }

    override func tearDown() async throws { try? FileManager.default.removeItem(at: directory) }

    private func session(_ markdown: String, mode: DocumentSession.Mode = .preview) async throws -> DocumentSession {
        _ = NSApplication.shared
        let session = DocumentSession(templateURL: Self.template)
        session.mode = mode
        session.attach(fileURL: directory.appendingPathComponent("文稿.md"), markdown: markdown)
        for _ in 0..<150 {
            if (try? await session.webView.evaluateJavaScript("document.querySelectorAll('#content > *').length > 0")) as? Bool == true { return session }
            try await Task.sleep(for: .milliseconds(20))
        }
        throw NSError(domain: "ExportFormatsTests.load", code: 1)
    }

    private func picture(_ name: String) throws {
        let context = try ExportPage.bitmap(width: 40, height: 20)
        context.setFillColor(NSColor.systemRed.cgColor)
        context.fill(CGRect(x: 0, y: 0, width: 40, height: 20))
        try ExportPage.png(XCTUnwrap(context.makeImage())).write(to: directory.appendingPathComponent(name))
    }

    private static let long = "# 总标题\n\n[跳到末尾](#第-30-节) 和[网站](https://example.com/x)\n\n"
        + (1...30).map { "## 第 \($0) 节\n\n" + String(repeating: "这一节的正文。", count: 60) }.joined(separator: "\n\n") + "\n\n### 小节\n\n公式 $x^2$"

    func testPDFHasOutlineNumbersAndLinks() async throws {
        let session = try await session(Self.long, mode: .edit)
        let url = directory.appendingPathComponent("out.pdf")
        var options = PDFOptions()
        options.paper = .a5
        try await session.writePDF(to: url, options: options)
        let pdf = try XCTUnwrap(PDFDocument(url: url))
        XCTAssertGreaterThan(pdf.pageCount, 5)
        let size = try XCTUnwrap(pdf.page(at: 0)).bounds(for: .mediaBox).size
        XCTAssertEqual(size.width, 419.5, accuracy: 1)
        XCTAssertEqual(size.height, 595.3, accuracy: 1)
        let outline = try XCTUnwrap(pdf.outlineRoot)
        XCTAssertEqual(outline.numberOfChildren, 1)
        let top = try XCTUnwrap(outline.child(at: 0))
        XCTAssertEqual(top.label, "总标题")
        XCTAssertEqual(top.numberOfChildren, 30)
        let last = try XCTUnwrap(top.child(at: 29))
        XCTAssertEqual(last.label, "第 30 节")
        XCTAssertEqual(last.child(at: 0)?.label, "小节")
        // 书签指向的页面确实有这个标题
        let page = try XCTUnwrap(last.destination?.page)
        XCTAssertTrue(page.string?.contains("第 30 节") == true)
        XCTAssertTrue(pdf.page(at: 1)?.string?.contains("2 / \(pdf.pageCount)") == true)
        var web = 0, inner = 0
        for index in 0..<pdf.pageCount {
            for note in try XCTUnwrap(pdf.page(at: index)).annotations {
                if let link = (note.action as? PDFActionURL)?.url ?? note.url {
                    XCTAssertEqual(link.absoluteString, "https://example.com/x")
                    web += 1
                } else if note.destination != nil || note.action != nil { inner += 1 }
            }
        }
        XCTAssertEqual(web, 1)
        XCTAssertEqual(inner, 1)
        // 编辑状态下也导出排好版的公式
        XCTAssertFalse(pdf.string?.contains("$x^2$") == true)
    }

    func testPDFOptionsCanBeTurnedOff() async throws {
        let session = try await session("# 标题\n\n正文")
        let url = directory.appendingPathComponent("plain.pdf")
        var options = PDFOptions()
        options.pageNumbers = false
        options.bookmarks = false
        try await session.writePDF(to: url, options: options)
        let pdf = try XCTUnwrap(PDFDocument(url: url))
        XCTAssertEqual(pdf.outlineRoot?.numberOfChildren ?? 0, 0)
        XCTAssertFalse(pdf.string?.contains("1 / 1") == true)
        XCTAssertTrue(try XCTUnwrap(pdf.page(at: 0)).annotations.isEmpty)
    }

    func testLongImageIsSplitBetweenBlocks() async throws {
        XCTAssertEqual(ExportPage.slices(height: 100, breaks: [], limit: 200), [0...100])
        XCTAssertEqual(ExportPage.slices(height: 500, breaks: [90, 180, 260, 450], limit: 200), [0...180, 180...260, 260...450, 450...500])
        let session = try await session(Self.long)
        let url = directory.appendingPathComponent("图.png")
        try await session.writeImages(to: url)
        let single = FileManager.default.fileExists(atPath: url.path)
        let first = single ? url : directory.appendingPathComponent("图-1.png")
        let image = try XCTUnwrap(NSBitmapImageRep(data: Data(contentsOf: first)))
        XCTAssertEqual(image.pixelsWide, 1290)
        XCTAssertLessThanOrEqual(image.pixelsHigh, 30_000)
        XCTAssertGreaterThan(image.pixelsHigh, 3_000)
        // 每一段都截到了内容，没有空白
        for part in 0..<8 {
            let y = image.pixelsHigh * part / 8
            var colors: Set<String> = []
            for dy in stride(from: 0, to: min(600, image.pixelsHigh - y), by: 3) {
                for x in stride(from: 90, to: 1200, by: 7) { if let c = image.colorAt(x: x, y: y + dy) { colors.insert(String(format: "%.1f", c.brightnessComponent)) } }
            }
            XCTAssertGreaterThan(colors.count, 2, "第 \(part) 段是空白")
        }
    }

    func testSplitImagesNeverOverwriteExistingFiles() async throws {
        let session = try await session(ResumeLayoutTests.resume + "\n" + (1...30).map { "\n### 项目 \($0)\n\n- 一\n- 二\n- 三\n" }.joined())
        let url = directory.appendingPathComponent("图.v1.png")
        func names() throws -> [String] { try FileManager.default.contentsOfDirectory(atPath: directory.path).sorted() }
        try await session.writeImages(to: url)
        let first = try names()
        XCTAssertGreaterThan(first.count, 1)
        XCTAssertEqual(first, (1...first.count).map { "图.v1-\($0).png" })
        // 只剩最后一张也算已有文件
        let kept = directory.appendingPathComponent("图.v1-\(first.count).png")
        for name in first.dropLast() { try FileManager.default.removeItem(at: directory.appendingPathComponent(name)) }
        try Data("原来的内容".utf8).write(to: kept)
        try await session.writeImages(to: url)
        XCTAssertEqual(try Data(contentsOf: kept), Data("原来的内容".utf8))
        XCTAssertEqual(try names(), (["图.v1-\(first.count).png"] + (1...first.count).map { "图.v1 2-\($0).png" }).sorted())
        try await session.writeImages(to: url)
        XCTAssertEqual(try names().filter { $0.hasPrefix("图.v1 3-") }.count, first.count)
    }

    func testWordDocumentIsWellFormed() async throws {
        try picture("图.png")
        let session = try await session("""
            # 标题 <b>&</b>

            正文 **粗** *斜* `code` ~~删~~ ==亮== [网站](https://example.com/?a=1&b=2) 公式 $x^2$ [回到标题](#标题-)[^1]

            1. 一
               - 子项
            2. 二

            另起一段

            5. 从五开始

            - [x] 完成

            > 引用

            > [!NOTE]
            > 提示

            ```swift
            let a = "<x>"
              缩进
            ```

            | 左 | 右 |
            |:--|--:|
            | 1 | **2** |

            ![图](图.png)

            ```mermaid
            graph TD
            A-->B
            ```

            [^1]: 脚注
            """)
        let url = directory.appendingPathComponent("out.docx")
        try await session.writeWord(to: url)
        let unpacked = directory.appendingPathComponent("docx")
        let unzip = Process()
        unzip.executableURL = URL(fileURLWithPath: "/usr/bin/ditto")
        unzip.arguments = ["-x", "-k", url.path, unpacked.path]
        try unzip.run()
        unzip.waitUntilExit()
        XCTAssertEqual(unzip.terminationStatus, 0)
        for part in ["[Content_Types].xml", "_rels/.rels", "docProps/core.xml", "word/document.xml", "word/styles.xml", "word/numbering.xml", "word/_rels/document.xml.rels"] {
            XCTAssertNoThrow(try XMLDocument(contentsOf: unpacked.appendingPathComponent(part)), part)
        }
        let xml = try String(contentsOf: unpacked.appendingPathComponent("word/document.xml"), encoding: .utf8)
        for part in ["Heading1", "<w:b/>", "<w:i/>", "<w:strike/>", "CodeText", "CodeBlock", "<w:tbl>", "w:val=\"right\"", "EEF4FC", "Quote", "☑", "FBE7A1", "w:anchor=\"mp1\"", "superscript", "  缩进"] {
            XCTAssertTrue(xml.contains(part), part)
        }
        // 图片原图、图表和公式截图
        let media = try FileManager.default.contentsOfDirectory(atPath: unpacked.appendingPathComponent("word/media").path)
        XCTAssertEqual(media.count, 3)
        XCTAssertEqual(xml.components(separatedBy: "<w:drawing>").count - 1, 3)
        let numbering = try String(contentsOf: unpacked.appendingPathComponent("word/numbering.xml"), encoding: .utf8)
        XCTAssertTrue(numbering.contains("w:startOverride w:val=\"5\""))
        // 系统自带的 Word 读取器能读出全文
        let text = try NSAttributedString(url: url, options: [.documentType: NSAttributedString.DocumentType.officeOpenXML], documentAttributes: nil).string
        for part in ["标题", "从五开始", "let a = \"<x>\"", "脚注"] { XCTAssertTrue(text.contains(part), part) }
    }

    func testZipChecksum() {
        XCTAssertEqual(ZipWriter.checksum(Data("123456789".utf8)), 0xCBF4_3926)
    }
}
