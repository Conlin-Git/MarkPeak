import AppKit
import WebKit
import XCTest
@testable import MarkPeak

@MainActor
final class WordTests: XCTestCase {
    private var folder: URL!

    override func setUp() async throws {
        OfficePage.folder = WebScriptTestCase.template.deletingLastPathComponent().appendingPathComponent("office")
        folder = FileManager.default.temporaryDirectory.appendingPathComponent("word-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    }
    override func tearDown() async throws { try? FileManager.default.removeItem(at: folder) }

    private func wait(_ limit: Double = 10, _ check: () async throws -> Bool) async throws {
        let end = Date().addingTimeInterval(limit)
        while Date() < end { if try await check() { return }; try await Task.sleep(for: .milliseconds(20)) }
        XCTFail("等待超时")
    }
    private func open(_ url: URL) async throws -> WordSession {
        let session = WordSession(url: url)
        session.start()
        try await wait { session.phase != .loading }
        return session
    }
    private func run(_ session: WordSession, _ script: String) async throws -> Any? { try await XCTUnwrap(session.canvas.web).callAsyncJavaScript(script, arguments: [:], in: nil, contentWorld: .page) }

    // MARK: 素材

    private static let png = Data(base64Encoded: "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mP8z8BQDwAEhQGAhKmMIQAAAABJRU5ErkJggg==")!

    private func text(_ value: String, _ style: String = "") -> String { "<w:r><w:rPr>\(style)</w:rPr><w:t xml:space=\"preserve\">\(value)</w:t></w:r>" }
    private func paragraph(_ runs: String, _ style: String = "") -> String { "<w:p><w:pPr>\(style)</w:pPr>\(runs)</w:p>" }
    private func item(_ level: Int, _ list: Int, _ value: String) -> String { paragraph(text(value), "<w:numPr><w:ilvl w:val=\"\(level)\"/><w:numId w:val=\"\(list)\"/></w:numPr>") }
    private var picture: String { "<w:r><w:drawing><wp:inline><wp:extent cx=\"95250\" cy=\"95250\"/><wp:docPr id=\"1\" name=\"图\" descr=\"示意图\"/><a:graphic><a:graphicData uri=\"http://schemas.openxmlformats.org/drawingml/2006/picture\"><pic:pic><pic:nvPicPr><pic:cNvPr id=\"0\" name=\"\"/><pic:cNvPicPr/></pic:nvPicPr><pic:blipFill><a:blip r:embed=\"rImage\"/></pic:blipFill><pic:spPr/></pic:pic></a:graphicData></a:graphic></wp:inline></w:drawing></w:r>" }

    private func document(_ name: String, _ body: String, size: (String, String) = ("11906", "16838"), margin: String = "1440") async throws -> URL {
        let space = "xmlns:w=\"http://schemas.openxmlformats.org/wordprocessingml/2006/main\" xmlns:r=\"http://schemas.openxmlformats.org/officeDocument/2006/relationships\" xmlns:wp=\"http://schemas.openxmlformats.org/drawingml/2006/wordprocessingDrawing\" xmlns:a=\"http://schemas.openxmlformats.org/drawingml/2006/main\" xmlns:pic=\"http://schemas.openxmlformats.org/drawingml/2006/picture\""
        let relation = "http://schemas.openxmlformats.org/officeDocument/2006/relationships", word = "application/vnd.openxmlformats-officedocument.wordprocessingml."
        func level(_ index: Int, _ format: String) -> String { "<w:lvl w:ilvl=\"\(index)\"><w:start w:val=\"1\"/><w:numFmt w:val=\"\(format)\"/><w:lvlText w:val=\"%\(index + 1).\"/></w:lvl>" }
        let files = [
            "[Content_Types].xml": "<Types xmlns=\"http://schemas.openxmlformats.org/package/2006/content-types\"><Default Extension=\"rels\" ContentType=\"application/vnd.openxmlformats-package.relationships+xml\"/><Default Extension=\"png\" ContentType=\"image/png\"/><Default Extension=\"html\" ContentType=\"text/html\"/><Override PartName=\"/word/document.xml\" ContentType=\"\(word)document.main+xml\"/><Override PartName=\"/word/styles.xml\" ContentType=\"\(word)styles+xml\"/><Override PartName=\"/word/numbering.xml\" ContentType=\"\(word)numbering+xml\"/></Types>",
            "_rels/.rels": "<Relationships xmlns=\"http://schemas.openxmlformats.org/package/2006/relationships\"><Relationship Id=\"rId1\" Type=\"\(relation)/officeDocument\" Target=\"word/document.xml\"/></Relationships>",
            "word/document.xml": "<w:document \(space)><w:body>\(body)<w:sectPr><w:pgSz w:w=\"\(size.0)\" w:h=\"\(size.1)\"/><w:pgMar w:top=\"\(margin)\" w:right=\"\(margin)\" w:bottom=\"\(margin)\" w:left=\"\(margin)\" w:header=\"700\" w:footer=\"700\"/></w:sectPr></w:body></w:document>",
            "word/_rels/document.xml.rels": "<Relationships xmlns=\"http://schemas.openxmlformats.org/package/2006/relationships\"><Relationship Id=\"rStyles\" Type=\"\(relation)/styles\" Target=\"styles.xml\"/><Relationship Id=\"rNumbers\" Type=\"\(relation)/numbering\" Target=\"numbering.xml\"/><Relationship Id=\"rImage\" Type=\"\(relation)/image\" Target=\"media/image1.png\"/><Relationship Id=\"rLink\" Type=\"\(relation)/hyperlink\" Target=\"https://example.com/a(1)\" TargetMode=\"External\"/><Relationship Id=\"rBad\" Type=\"\(relation)/hyperlink\" Target=\"javascript:window.hacked=1\" TargetMode=\"External\"/><Relationship Id=\"rAlt\" Type=\"\(relation)/aFChunk\" Target=\"alt.html\"/></Relationships>",
            "word/styles.xml": "<w:styles \(space)><w:style w:type=\"paragraph\" w:default=\"1\" w:styleId=\"a\"><w:name w:val=\"Normal\"/></w:style><w:style w:type=\"paragraph\" w:styleId=\"1\"><w:name w:val=\"heading 1\"/><w:basedOn w:val=\"a\"/></w:style><w:style w:type=\"paragraph\" w:styleId=\"2\"><w:name w:val=\"heading 2\"/><w:basedOn w:val=\"a\"/></w:style><w:style w:type=\"paragraph\" w:styleId=\"x\"><w:name w:val=\"自定义章节\"/><w:pPr><w:outlineLvl w:val=\"2\"/></w:pPr></w:style></w:styles>",
            "word/numbering.xml": "<w:numbering \(space)><w:abstractNum w:abstractNumId=\"0\">\(level(0, "bullet"))\(level(1, "bullet"))</w:abstractNum><w:abstractNum w:abstractNumId=\"1\">\(level(0, "decimal"))\(level(1, "decimal"))</w:abstractNum><w:num w:numId=\"1\"><w:abstractNumId w:val=\"0\"/></w:num><w:num w:numId=\"2\"><w:abstractNumId w:val=\"1\"/></w:num></w:numbering>",
            "word/alt.html": "<script>top.hacked = 1</script>",
        ]
        let page = try await OfficePage.open("sheet.html")
        let made = try await page.call("const zip = new JSZip(); for (const [k, v] of Object.entries(files)) zip.file(k, v); zip.file('word/media/image1.png', image, { binary: true }); return await zip.generateAsync({ type: 'binarystring' })",
                                       ["files": files, "image": String(data: Self.png, encoding: .isoLatin1)!]) as? String
        let url = folder.appendingPathComponent(name)
        try XCTUnwrap(made?.data(using: .isoLatin1)).write(to: url)
        return url
    }

    private func sample(_ name: String = "报告 (终稿).docx") async throws -> URL {
        let mono = "<w:rFonts w:ascii=\"Menlo\" w:hAnsi=\"Menlo\"/>"
        let cell = { (content: String, properties: String) in "<w:tc><w:tcPr>\(properties)</w:tcPr>\(content)</w:tc>" }
        return try await document(name, [
            paragraph(text("一、概述"), "<w:pStyle w:val=\"1\"/>"),
            paragraph(text("有") + text("粗体", "<w:b/>") + text("、") + text("斜体", "<w:i/>") + text("和") + text("“带标点”", "<w:b/>") + text("后面。a*b 与 $5。") + "<w:hyperlink r:id=\"rLink\">\(text("链接"))</w:hyperlink><w:hyperlink r:id=\"rBad\">\(text("坏链接"))</w:hyperlink>"),
            paragraph(text("列表"), "<w:pStyle w:val=\"2\"/>"),
            item(0, 1, "甲"), item(1, 1, "甲一"), item(0, 1, "乙"), item(0, 2, "一"), item(1, 2, "一之一"), item(0, 2, "二"),
            paragraph(text("小节"), "<w:pStyle w:val=\"x\"/>"),
            paragraph(picture), paragraph(text("再来一次") + picture),
            "<w:tbl><w:tr>\(cell(paragraph(text("名称")), ""))\(cell(paragraph(text("a|b")), ""))</w:tr><w:tr>\(cell(paragraph(text("跨行")), "<w:vMerge w:val=\"restart\"/>"))\(cell(paragraph(text("上")) + paragraph(text("下")), ""))</w:tr><w:tr>\(cell(paragraph(""), "<w:vMerge/>"))\(cell(paragraph(text("末")), ""))</w:tr></w:tbl>",
            paragraph(text("用 ") + text("let x = 1", mono) + text(" 声明")), paragraph(text("if a {", mono)), paragraph(text("    b()", mono)), paragraph(text("}", mono)),
            "<w:altChunk r:id=\"rAlt\"/>", paragraph(text("# 井号")), paragraph(text("1. 数字")),
        ].joined())
    }

    // MARK: 测试

    func testDocxShowsOutlineAndDropsScripts() async throws {
        var opened: [String] = []
        let original = OfficePage.openLink
        OfficePage.openLink = { opened.append($0.absoluteString) }
        defer { OfficePage.openLink = original }
        let session = try await open(try await sample())
        XCTAssertEqual(session.phase, .ready)
        XCTAssertEqual(session.outline.map { "\($0.level)\($0.title)" }, ["1一、概述", "2列表", "3小节"])
        XCTAssertTrue(session.capabilities.isSuperset(of: [.searchable, .zoomable, .printable, .hasOutline, .convertToMD]))
        let state = try await run(session, "const links = [...document.querySelectorAll('#document a')]; links.forEach((a) => a.dispatchEvent(new MouseEvent('click', { bubbles: true, cancelable: true }))); return [window.hacked === undefined, document.querySelectorAll('iframe').length === 0, links[0].getAttribute('href') === 'https://example.com/a(1)', !links[1].hasAttribute('href'), document.images[0].naturalWidth === 1]") as? [Bool]
        XCTAssertEqual(state, [true, true, true, true, true])
        try await wait { !opened.isEmpty }
        XCTAssertEqual(opened, ["https://example.com/a(1)"])
        XCTAssertEqual(session.canvas.web?.url?.lastPathComponent, "word.html", "页面本身不跳走")
        let found = try await run(session, "return [Word.find('“带标点”后面').count, Word.find('甲一乙').count, Word.find('A*B').count]") as? [Int]
        XCTAssertEqual(found, [1, 0, 1], "跨样式能找到，不跨段落，不分大小写")
    }

    func testConvertsToMarkdownWithImages() async throws {
        let session = try await open(try await sample())
        let target = folder.appendingPathComponent("报告 (终稿).md")
        let count = try await session.writeMarkdown(to: target)
        XCTAssertEqual(count, 1, "同一张图只存一份")
        XCTAssertEqual(try String(contentsOf: target, encoding: .utf8), """
        # 一、概述

        有**粗体**、*斜体*和<strong>“带标点”</strong>后面。a\\*b 与 \\$5。[链接](https://example.com/a%281%29)坏链接

        ## 列表

        - 甲
          - 甲一
        - 乙

        1. 一
           1. 一之一
        2. 二

        小节

        ![示意图](assets/报告%20%28终稿%29-1.png)

        再来一次![示意图](assets/报告%20%28终稿%29-1.png)

        | 名称 | a\\|b |
        | --- | --- |
        | 跨行 | 上<br>下 |
        |  | 末 |

        用 `let x = 1` 声明

        ```
        if a {
            b()
        }
        ```

        \\# 井号

        1\\. 数字

        """)
        XCTAssertEqual(try Data(contentsOf: folder.appendingPathComponent("assets/报告 (终稿)-1.png")), Self.png)
        // 再转一次：不覆盖已有的文稿和图片
        let second = OfficeFiles.unused("报告 (终稿)", "md", in: folder)
        XCTAssertEqual(second.lastPathComponent, "报告 (终稿) 2.md")
        try await session.writeMarkdown(to: second)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: folder.appendingPathComponent("assets").path).sorted(), ["报告 (终稿) 2-1.png", "报告 (终稿)-1.png"])
        do { try await session.writeMarkdown(to: target); XCTFail("不应该覆盖") } catch {}
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: folder.appendingPathComponent("assets").path).count, 2, "失败时不留下图片")
    }

    /// 文件名里的特殊字符要写成地址里的转义，链接才指得到图片
    func testImageLinksForSpecialNames() async throws {
        let session = try await open(try await sample())
        for name in ["中文 名", "a#b", "问?号", "50%", "100%25", "[草稿]", "a&amp;b", "a%23b", "反\\斜", "a+b=c", "引'\"号"] {
            let target = folder.appendingPathComponent(name + ".md")
            try await session.writeMarkdown(to: target)
            let markdown = try String(contentsOf: target, encoding: .utf8)
            let found = try XCTUnwrap(markdown.firstMatch(of: #/!\[示意图\]\((.+?)\)/#)?.1, name)
            XCTAssertEqual(String(found).removingPercentEncoding, "assets/\(name)-1.png")
            // 按网址规则解析，得到的正是那个文件
            let resolved = try XCTUnwrap(URL(string: XCTUnwrap(String(found).addingPercentEncoding(withAllowedCharacters: .urlFragmentAllowed.union(.init(charactersIn: "#%")))), relativeTo: folder.appendingPathComponent("", isDirectory: true)), name)
            XCTAssertNil(resolved.fragment, name)
            XCTAssertNil(resolved.query, name)
            XCTAssertEqual(try Data(contentsOf: URL(fileURLWithPath: resolved.path)), Self.png, name)
        }
    }

    /// 在存储面板里确认过替换才覆盖，图片仍然另取名字
    func testReplacesConfirmedMarkdown() async throws {
        let session = try await open(try await sample("a.docx")), target = folder.appendingPathComponent("旧.md")
        try Data("原来的内容".utf8).write(to: target)
        do { try await session.writeMarkdown(to: target); XCTFail("没有确认时不应该覆盖") } catch {}
        XCTAssertEqual(try String(contentsOf: target, encoding: .utf8), "原来的内容")
        try await session.writeMarkdown(to: target, replacing: true)
        XCTAssertTrue(try String(contentsOf: target, encoding: .utf8).hasPrefix("# 一、概述"))
        try await session.writeMarkdown(to: target, replacing: true)
        XCTAssertTrue(try String(contentsOf: target, encoding: .utf8).contains("assets/旧-2-1.png"))
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: folder.appendingPathComponent("assets").path).sorted(), ["旧-1.png", "旧-2-1.png"])
        // 写不进去时原来的文稿还在，也不留下图片
        try FileManager.default.setAttributes([.posixPermissions: 0o500], ofItemAtPath: folder.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: folder.path) }
        do { try await session.writeMarkdown(to: target, replacing: true); XCTFail("目录不能写时应该失败") } catch {}
        XCTAssertTrue(try String(contentsOf: target, encoding: .utf8).contains("assets/旧-2-1.png"))
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: folder.appendingPathComponent("assets").path).count, 2)
    }

    func testCleaningRemovesNamespacedLinks() async throws {
        let page = try await OfficePage.open("word.html")
        let html = "<svg><a xlink:href=\"javascript:window.hacked=1\"><text>一</text></a><a href=\"https://example.com\" xlink:href=\"javascript:window.hacked=1\"><text>二</text></a><a xlink:href=\"https://example.com\"><text>三</text></a><image xlink:href=\"data:image/png;base64,AA==\"/></svg><a href=\"javascript:window.hacked=1\">四</a><a href=\"#here\">五</a><a href=\" mailto:a@example.com\">六</a>"
        let token = page.files.register(.provider { _ in (Data(html.utf8), "text/html; charset=utf-8") })
        let left = try await page.call("await Word.load({ url, kind: 'html' }); return Array.from(document.querySelectorAll('#document a, #document image'), (el) => Array.from(el.attributes, (a) => `${a.name}=${a.value.trim()}`).join())", ["url": FileSchemeHandler.url(token).absoluteString]) as? [String]
        XCTAssertEqual(left, ["", "href=https://example.com", "xlink:href=https://example.com", "xlink:href=data:image/png;base64,AA==", "", "href=#here", "href=mailto:a@example.com"])
    }

    /// 没载入完就关闭，或关闭后马上又打开：之前那次的结果不能算数
    func testClosingWhileLoading() async throws {
        let rtf = folder.appendingPathComponent("a.rtf"), rich = NSAttributedString(string: "旧文档")
        try rich.data(from: NSRange(location: 0, length: rich.length), documentAttributes: [.documentType: NSAttributedString.DocumentType.rtf]).write(to: rtf)
        for url in [try await sample("close.docx"), rtf] {
            let session = WordSession(url: url)
            session.start()
            try await wait { session.canvas.web != nil }
            session.close()
            try await Task.sleep(for: .milliseconds(300))
            XCTAssertEqual(session.phase, .loading, "\(url.pathExtension) 已经关闭")
            XCTAssertFalse(session.isSuspended)
            session.start()
            try await wait { session.canvas.web != nil }
            session.close()
            session.start()
            try await wait { XCTAssertFalse(session.isSuspended, "显示为就绪，网页却还没有"); return session.phase == .ready }
            let characters = try await run(session, "return document.getElementById('document').textContent.trim().length") as? Int
            XCTAssertGreaterThan(characters ?? 0, 0)
        }
    }

    /// 纸张宽度写成 0 的文档按 A4 显示和打印
    func testZeroPaperSize() async throws {
        for (size, margin) in [(("0", "0"), "0"), (("0", "0"), "1440"), (("0", "16838"), "0"), (("11906", "0"), "1440"), (("11906", "16838"), "1440"), (("8000", "10000"), "500")] {
            let session = try await open(try await document("size-\(size.0)-\(size.1)-\(margin).docx", paragraph(text("正文")), size: size, margin: margin))
            let width = try await run(session, "return document.querySelector('section.docx p').offsetWidth") as? Int ?? 0
            XCTAssertGreaterThan(width, 300, "\(size) \(margin)")
            guard let (_, info) = await session.beginPrint() else { XCTFail("没有打印设置"); continue }
            XCTAssertEqual(info.paperSize.width, size.0 == "8000" ? 400 : 595, accuracy: 1, "\(size) \(margin)")
            XCTAssertEqual(info.paperSize.height, size.0 == "8000" ? 500 : 842, accuracy: 1, "\(size) \(margin)")
        }
    }

    func testMarkdownEdgeCases() async throws {
        let page = try await OfficePage.open("word.html")
        let cases = [
            ("<p><strong>甲</strong><strong>乙</strong></p>", "**甲乙**\n"), ("<p>前<strong> 空格 </strong>后</p>", "前 **空格** 后\n"),
            ("<ul><li>a<p>第二段</p></li><li><input type=\"checkbox\" checked=\"checked\">完成</li></ul>", "- a\n\n  第二段\n- [x] 完成\n"),
            ("<ol><li><p>一</p><pre>x\ny</pre></li></ol>", "1. 一\n\n   ```\n   x\n   y\n   ```\n"),
            ("<table><tr><td colspan=\"2\">宽</td><td>c</td></tr><tr><td>1</td><td>2</td><td>3</td></tr></table>", "| 宽 |  | c |\n| --- | --- | --- |\n| 1 | 2 | 3 |\n"),
            ("<p>a<br>b</p>", "a  \nb\n"), ("<p><code>a`b</code></p>", "``a`b``\n"), ("<blockquote><p>一</p><p>二</p></blockquote>", "> 一\n>\n> 二\n"),
            ("<p>文<sup><a href=\"#footnote-1\">[1]</a></sup></p><ol><li id=\"footnote-1\"><p>注 <a href=\"#footnote-ref-1\">↑</a></p></li></ol>", "文[^1]\n\n[^1]: 注\n"),
            // 脚注没有编号时当普通列表，不丢文字
            ("<p>文</p><ol><li id=\"footnote-\"><p>注</p></li></ol>", "文\n\n1. 注\n"),
            ("<p>&lt;script&gt; a_b _c_ &amp;amp;</p>", "\\<script> a_b \\_c\\_ \\&amp;\n"),
        ]
        for (html, markdown) in cases {
            let result = try await page.call("if (!window.toMarkdown) await new Promise((done) => { const s = document.createElement('script'); s.src = 'markdown.js'; s.onload = done; document.head.append(s); }); return toMarkdown(html, (src) => src)", ["html": html]) as? String
            XCTAssertEqual(result, markdown, html)
        }
    }

    func testLegacyFormats() async throws {
        let text = NSMutableAttributedString(string: "旧文档标题\n正文里有关键词。\n", attributes: [.font: NSFont.systemFont(ofSize: 14)])
        let range = NSRange(location: 0, length: text.length)
        let doc = folder.appendingPathComponent("a.doc"), rtf = folder.appendingPathComponent("a.rtf"), disguised = folder.appendingPathComponent("b.doc"), rtfd = folder.appendingPathComponent("a.rtfd")
        var bytes = try text.data(from: range, documentAttributes: [.documentType: NSAttributedString.DocumentType.docFormat])
        try bytes.write(to: doc)
        let rich = try text.data(from: range, documentAttributes: [.documentType: NSAttributedString.DocumentType.rtf])
        try rich.write(to: rtf)
        try rich.write(to: disguised)
        let attachment = NSTextAttachment(), wrapper = FileWrapper(regularFileWithContents: Self.png)
        wrapper.preferredFilename = "图.png"
        attachment.fileWrapper = wrapper
        text.append(NSAttributedString(attachment: attachment))
        try text.fileWrapper(from: NSRange(location: 0, length: text.length), documentAttributes: [.documentType: NSAttributedString.DocumentType.rtfd]).write(to: rtfd, options: .atomic, originalContentsURL: nil)
        for url in [doc, rtf, disguised, rtfd] {
            let session = try await open(url)
            XCTAssertEqual(session.phase, .ready, url.lastPathComponent)
            XCTAssertFalse(session.capabilities.contains(.convertToMD))
            let count = try await run(session, "return Word.find('关键词').count") as? Int
            XCTAssertEqual(count, 1, url.lastPathComponent)
            if url == rtfd { try await wait { try await self.run(session, "return document.images[0].naturalWidth") as? Int == 1 } }
            session.close()
        }
        // 加密标记和无法识别的内容交给系统预览
        bytes[523] |= 1
        try bytes.write(to: doc)
        try Data("<html>".utf8).write(to: rtf)
        for url in [doc, rtf] { let session = try await open(url); XCTAssertEqual(session.phase, .unreadable) }
    }

    func testBrokenAndEncryptedDocx() async throws {
        let broken = folder.appendingPathComponent("broken.docx"), locked = folder.appendingPathComponent("locked.docx")
        try Data([0x50, 0x4b, 3, 4, 0, 0]).write(to: broken)
        try Data([0xd0, 0xcf, 0x11, 0xe0, 0xa1, 0xb1, 0x1a, 0xe1] + [UInt8](repeating: 0, count: 2000)).write(to: locked)
        let first = try await open(broken), second = try await open(locked)
        XCTAssertEqual(first.phase, .unreadable)
        XCTAssertEqual(second.phase, .locked)
    }

    func testSuspendRestoresScrollAndZoom() async throws {
        let session = try await open(try await document("long.docx", (1...200).map { paragraph(text("第 \($0) 段")) }.joined()))
        _ = try await run(session, "Word.scale(1); scrollTo(0, 1200); await new Promise((done) => { const c = new MessageChannel(); c.port1.onmessage = done; c.port2.postMessage(0); }); dispatchEvent(new Event('scroll'))")
        let before = try await run(session, "return [scrollY, +document.getElementById('document').style.zoom * 100]") as? [Double]
        try await Task.sleep(for: .milliseconds(100))
        weak var web = session.canvas.web
        session.suspend()
        try await wait { web == nil }
        session.resume()
        try await wait { session.phase == .ready && !session.isSuspended }
        let after = try await run(session, "return [scrollY, +document.getElementById('document').style.zoom * 100]") as? [Double]
        XCTAssertEqual(before, after)
        XCTAssertEqual(after?[0], 1200)
    }
}
