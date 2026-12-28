import AppKit
import PDFKit
import WebKit
import XCTest
@testable import MarkPeak

final class DelimitedTextTests: XCTestCase {
    private func edit(_ source: String, tabs: Bool = false, _ edits: [(Int, Int, String)]) -> String {
        var table = DelimitedText(source, tabs: tabs)
        table.set(edits.map { .init(row: $0.0, column: $0.1, value: $0.2) })
        return table.text
    }

    func testReadsQuotesNewlinesAndBlankLines() {
        let table = DelimitedText("a,\"b \"\"q\"\"\",c\n\n\"跨\n行\",2,\"x\"tail\nlast,\n")
        XCTAssertEqual(table.count, 4)
        XCTAssertEqual(table.columns, 3)
        XCTAssertEqual(table.fields(0), ["a", "b \"q\"", "c"])
        XCTAssertEqual(table.fields(1), [""])
        XCTAssertEqual(table.fields(2), ["跨\n行", "2", "xtail"])
        XCTAssertEqual(table.fields(3), ["last", ""])
        XCTAssertEqual(String(decoding: table.packed(), as: UTF8.self), "a\u{1f}b \"q\"\u{1f}c\u{1e}\u{1e}跨\n行\u{1f}2\u{1f}xtail\u{1e}last\u{1f}")
        XCTAssertEqual(DelimitedText("").count, 0)
        XCTAssertEqual(DelimitedText("a").count, 1)
        XCTAssertEqual(DelimitedText("a\r\nb\rc\n").count, 3)
    }

    func testUnpairedQuoteDoesNotSwallowTheRest() {
        let table = DelimitedText("a,5\" 屏\n\"没有配对,2\n3,4\n")
        XCTAssertEqual(table.count, 3)
        XCTAssertEqual(table.fields(1), ["\"没有配对", "2"])
    }

    func testRegressionSimpleCellEditsMatchFullScan() {
        var table = DelimitedText("name,value\r\n1,\"二\"\r\n3,4\r\n5,6")
        for index in 0..<120 {
            let value = ["", "longer", "新", "a,b", "1\n2", "5", "\"", "x"][index % 8]
            table.set([.init(row: index % 3 + 1, column: (index / 3) % 2, value: value)])
            let rescanned = DelimitedText(table.text)
            XCTAssertEqual(table.starts, rescanned.starts)
            XCTAssertEqual(table.columns, rescanned.columns)
            XCTAssertEqual(table.packed(), rescanned.packed())
        }
    }

    func testRegressionTSVWithThousandsSeparators() {
        var table = DelimitedText("2026\t1,234,567\n2025\t2,345,678\n", tabs: true)
        XCTAssertEqual(table.fields(0), ["2026", "1,234,567"])
        table.set([.init(row: 1, column: 1, value: "5,000")])
        XCTAssertEqual(table.text, "2026\t1,234,567\n2025\t5,000\n")
        XCTAssertEqual(DelimitedText("a,b\n1,2", tabs: true).separator, 44)
    }

    func testBoundaryTSVWithBlankWindowsLinesAndThousandsSeparators() {
        let text = "2025\t1,234,567\r\n\r\n2026\t2,345,678\r\n"
        var table = DelimitedText(text, tabs: true)
        XCTAssertEqual(table.fields(0), ["2025", "1,234,567"])
        table.set([.init(row: 2, column: 1, value: "9,000")])
        XCTAssertEqual(table.text, "2025\t1,234,567\r\n\r\n2026\t9,000\r\n")
    }

    func testBoundaryTSVWithShortLastRecord() {
        for tail in ["0", "0\n", "尾行\r\n"] {
            var table = DelimitedText("2025\t1,234,567\n2026\t2,345,678\n" + tail, tabs: true)
            XCTAssertEqual(table.fields(0), ["2025", "1,234,567"])
            table.set([.init(row: 0, column: 1, value: "9000")])
            XCTAssertEqual(table.text, "2025\t9000\n2026\t2,345,678\n" + tail)
        }
    }

    func testBoundaryRaggedTSVMaintainsAmountColumn() {
        let input = "2025\t1,234,567\t甲\n2026\t2,345,678\t乙\n2027\t3,456,789"
        var table = DelimitedText(input, tabs: true)
        XCTAssertEqual(table.fields(0), ["2025", "1,234,567", "甲"])
        table.set([.init(row: 0, column: 1, value: "9000")])
        XCTAssertEqual(table.text, input.replacingOccurrences(of: "1,234,567", with: "9000"))
        XCTAssertEqual(DelimitedText("id,description\n1,\"中文\t制表符\"\n2,plain", tabs: true).separator, 44)
    }

    func testBoundaryQuotedTabsInCommaSeparatedTSV() {
        for content in ["1,\"x\ty\"\n2,\"x\ty\tz\"", "1,\"x\ty\"\n2,\"x\tz\""] {
            var table = DelimitedText(content, tabs: true)
            XCTAssertEqual(table.separator, 44)
            table.set([.init(row: 1, column: 1, value: "new")])
            XCTAssertEqual(table.text, "1,\"x\ty\"\n2,\"new\"")
        }
        let tabs = DelimitedText("1\t\"x,y\"\n2\t\"x,y,z\"", tabs: true)
        XCTAssertEqual(tabs.fields(1), ["2", "x,y,z"])
    }

    func testBoundaryDecimalCommaAndQuotedTabInOtherFormats() {
        for separator in [";", "|"] {
            for header in ["", "名称;数量;单价\n"] {
                let text = (header + "\"x\ty\";3;4,56\n\"y\tz\";1;1,23").replacingOccurrences(of: ";", with: separator)
                var table = DelimitedText(text, tabs: true)
                let row = header.isEmpty ? 0 : 1
                XCTAssertEqual(table.fields(row), ["x\ty", "3", "4,56"])
                table.set([.init(row: row, column: 1, value: "999")])
                XCTAssertEqual(table.text, text.replacingOccurrences(of: "\(separator)3\(separator)", with: "\(separator)999\(separator)"))
            }
        }
    }

    func testBoundaryEmptyLastFieldKeepsItsRecord() {
        for prefix in ["", "上行\n", "上行\r\n", "上行\r\n\r\n"] {
            var table = DelimitedText(prefix + "尾行")
            let count = table.count
            table.set([.init(row: count - 1, column: 0, value: "")])
            XCTAssertEqual(table.count, count)
            XCTAssertEqual(table.text, prefix + "\"\"")
            XCTAssertEqual(DelimitedText(table.text).count, count)
        }
        var table = DelimitedText("甲,乙\r\n,尾行")
        table.deleteColumns(1..<2)
        XCTAssertEqual(table.text, "甲\r\n\"\"")
        XCTAssertEqual(table.count, 2)
    }

    func testDetectsSeparator() {
        for (text, separator) in [("a;b;c\n1,5;2;3\n", ";"), ("a\tb\n1,2\t3\n", "\t"), ("a|b|c\n1|2|3", "|"), ("名,值\n甲,1", ","), ("只有一列\n内容", ","), ("sep=;\na,b;c\n", ";")] {
            XCTAssertEqual(DelimitedText(text).separator, Array(separator.utf8)[0], text)
        }
        XCTAssertEqual(DelimitedText("一列\n二", tabs: true).separator, 9)
    }

    func testEditingKeepsEveryOtherByte() {
        let source = "\"id\", name ,\"note\"\n1,\"张, 三\",\"含\n换行\"\n\n3,\"\"\"引号\"\"\",\n4,尾"
        XCTAssertEqual(edit(source, [(1, 0, "9")]), source.replacingOccurrences(of: "1,\"张", with: "9,\"张"))
        XCTAssertEqual(edit(source, [(1, 1, "李")]), source.replacingOccurrences(of: "\"张, 三\"", with: "\"李\""), "原来带引号的继续带")
        XCTAssertEqual(edit(source, [(4, 1, "a,b\"c\nd")]), source.replacingOccurrences(of: "4,尾", with: "4,\"a,b\"\"c\nd\""))
        XCTAssertEqual(edit(source, [(4, 3, "x")]), source + ",,x", "超出的列补分隔符")
        XCTAssertEqual(edit(source, [(5, 1, "新")]), source + "\n,新,", "末尾没有换行的继续没有")
        XCTAssertEqual(edit("a,b\n", [(2, 0, "c")]), "a,b\n,\nc,\n")
        XCTAssertEqual(edit("", [(0, 1, "b")]), ",b")
        XCTAssertEqual(edit("a,b\r\nc\nd,e", [(0, 0, "x"), (2, 1, "y"), (1, 0, "z")]), "x,b\r\nz\nd,y", "混用的换行符不变")
    }

    func testRowsAndColumns() {
        let source = "a,\"b\",c\n\n1,2,3\n4\n"
        var table = DelimitedText(source)
        table.insertRows(at: 2, count: 2)
        XCTAssertEqual(table.text, "a,\"b\",c\n\n,,\n,,\n1,2,3\n4\n")
        table.deleteRows(2..<4)
        XCTAssertEqual(table.text, source)
        table.insertColumns(at: 1, count: 1)
        XCTAssertEqual(table.text, "a,,\"b\",c\n\n1,,2,3\n4,\n")
        table.deleteColumns(1..<2)
        XCTAssertEqual(table.text, source)
        table = DelimitedText("a\nb\nc")
        table.deleteRows(2..<3)
        XCTAssertEqual(table.text, "a\nb")
        table.insertRows(at: 2, count: 1)
        XCTAssertEqual(table.text, "a\nb\n\n")
    }

    /// 末尾没有换行时删掉最后一行，前面的空行要留下
    func testDeletingLastRowKeepsBlankRowBefore() {
        for (source, rows, expected) in [
            ("a\n\nb", 2..<3, "a\n\n"), ("\nb", 1..<2, "\n"), ("a\n\n\nb", 3..<4, "a\n\n\n"), ("a\n\nb\nc", 2..<4, "a\n\n"), ("a,b\n\nc,d", 2..<3, "a,b\n\n"), ("a\r\n\r\nb", 2..<3, "a\r\n\r\n"),
            ("a\nb", 1..<2, "a"), ("a,b\nc,d", 1..<2, "a,b"), ("a,b\n,\nc,d", 2..<3, "a,b\n,"), ("a\n\nb\n", 2..<3, "a\n\n"), ("a\n\nb", 1..<2, "a\nb"), ("a\n\nb", 1..<3, "a"), ("a", 0..<1, ""), ("\"\"\nb", 1..<2, "\"\""),
        ] {
            var table = DelimitedText(source)
            let before = table.count
            table.deleteRows(rows)
            XCTAssertEqual(table.text, expected, source.debugDescription)
            XCTAssertEqual(table.count, before - rows.count, source.debugDescription)
        }
    }

    /// 只有一列时，末尾的空行要有自己的换行符才算一行
    func testAppendingBlankRowsToSingleColumn() {
        for (source, row, count, expected) in [
            ("a\nb", 2, 1, "a\nb\n\n"), ("a\nb", 2, 3, "a\nb\n\n\n\n"), ("a\nb\n", 2, 1, "a\nb\n\n"), ("a", 1, 1, "a\n\n"), ("a", 0, 1, "\na"),
            ("", 0, 1, "\n"), ("", 0, 2, "\n\n"), ("a\r\nb", 2, 1, "a\r\nb\r\n\r\n"), ("a\n\n", 2, 1, "a\n\n\n"), ("a\n\n", 1, 1, "a\n\n\n"), ("\n", 1, 1, "\n\n"),
            ("a,b\nc,d", 2, 1, "a,b\nc,d\n,"), ("a,b\nc,d\n", 2, 2, "a,b\nc,d\n,\n,\n"),
        ] {
            var table = DelimitedText(source)
            let before = table.count
            table.insertRows(at: row, count: count)
            XCTAssertEqual(table.text, expected, source.debugDescription)
            XCTAssertEqual(table.count, before + count, source.debugDescription)
            XCTAssertEqual(table.packed().filter { $0 == 0x1e }.count, table.count - 1, source.debugDescription)
        }
        // 直接在下方输入内容时，末尾有没有换行仍与原来一样
        XCTAssertEqual(edit("a\nb", [(2, 0, "c")]), "a\nb\nc")
        XCTAssertEqual(edit("a\nb", [(3, 0, "c")]), "a\nb\n\nc")
        XCTAssertEqual(edit("a\nb\n", [(2, 0, "c")]), "a\nb\nc\n")
        XCTAssertEqual(edit("", [(0, 0, "a")]), "a")
    }

    /// 内容里恰好有分隔用的控制字符时，行列不能错位
    func testPackingEscapesControlCharacters() {
        let table = DelimitedText("a\u{1e}1,b\u{1f}2\n\"c\u{1d}0\",d\n")
        XCTAssertEqual(String(decoding: table.packed(), as: UTF8.self), "a\u{1d}11\u{1f}b\u{1d}22\u{1e}c\u{1d}00\u{1f}d")
        XCTAssertEqual(String(decoding: table.packed(1..<2), as: UTF8.self), "c\u{1d}00\u{1f}d")
        XCTAssertEqual(table.fields(0), ["a\u{1e}1", "b\u{1f}2"])
    }

    func testDifferenceCoversOnlyChangedRows() {
        let old = DelimitedText("a\nb\nc\nd\n")
        func change(_ text: String) -> [Range<Int>] { let found = DelimitedText(text).difference(from: old); return [found.removed, found.inserted] }
        XCTAssertEqual(change("a\nX\nc\nd\n"), [1..<2, 1..<2])
        XCTAssertEqual(change("a\nb\nb\nc\nd\n"), [2..<2, 2..<3])
        XCTAssertEqual(change("a\nd\n"), [1..<3, 1..<1])
        XCTAssertEqual(change("a\nb\nc\nd\n"), [4..<4, 4..<4])
    }

    func testEncodingAndLineBreaksSurviveEditing() throws {
        let source = "编号,内容\r\n1,\"第一行\r\n第二行\"\r\n2,\"引\"\"号\"\r\n"
        for encoding in [EditableTextDocument.chinese, .utf8] {
            let original = source.data(using: encoding)!
            var document = try EditableTextDocument(data: original)
            var table = DelimitedText(document.text)
            table.set([.init(row: 2, column: 0, value: "二")])
            document.text = table.text
            XCTAssertEqual(try document.encoded(), source.replacingOccurrences(of: "2,\"引", with: "二,\"引").data(using: encoding)!)
        }
    }

    func testLargeFile() {
        let source = (0..<60_000).map { "\($0),\"名称 \($0)\",\(Double($0) * 1.5),2024-01-01,备注" }.joined(separator: "\r\n")
        var table = DelimitedText(source)
        XCTAssertEqual(table.count, 60_000)
        let start = Date()
        table.set([.init(row: 30_000, column: 1, value: "改")])
        XCTAssertLessThan(Date().timeIntervalSince(start), 1.5)
        XCTAssertEqual(table.text, source.replacingOccurrences(of: "\"名称 30000\"", with: "\"改\""))
    }
}

/// 在真实网页里读写 Excel。文件由页面里的 JSZip 现做，写法模仿 Excel
@MainActor
final class WorkbookTests: XCTestCase {
    private var folder: URL!

    override func setUp() async throws {
        OfficePage.folder = WebScriptTestCase.template.deletingLastPathComponent().appendingPathComponent("office")
        folder = FileManager.default.temporaryDirectory.appendingPathComponent("sheet-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    }
    override func tearDown() async throws { try? FileManager.default.removeItem(at: folder) }

    /// 有的 .xls 边框线型超出规范，缺少线型名。导出 PDF 时只影响这一格的样式，不能崩溃，也不能丢掉其他格的样式
    func testPDFSurvivesUnreadableStyles() throws {
        let info: [String: Any] = [
            "widths": [100, 100, 100], "heights": [20, 20], "head": 1, "merges": [[Int]](),
            "text": "甲\u{1f}乙\u{1f}丙\u{1e}一\u{1f}二\u{1f}三", "looks": "0,1,9;1,,0",
            "styles": ##"[{"border":{"top":{"color":"#FF0000"}}},{"bold":true,"fill":"#4472C4"}]"##,
        ]
        let data = try XCTUnwrap(SheetPDF(info)).draw(title: "样式")
        let page = try XCTUnwrap(PDFDocument(data: data)?.page(at: 0))
        for text in ["甲", "丙", "二"] { XCTAssertTrue(PDFTextRepair.plain(page.string ?? "").contains(text), text) }
        // 第二个样式的蓝色底纹还在
        let image = page.thumbnail(of: page.bounds(for: .mediaBox).size, for: .mediaBox)
        let bitmap = try XCTUnwrap(image.tiffRepresentation.flatMap(NSBitmapImageRep.init(data:)))
        let blue = stride(from: 0, to: bitmap.pixelsWide, by: 3).contains { x in stride(from: 0, to: bitmap.pixelsHigh, by: 3).contains { y in
            guard let color = bitmap.colorAt(x: x, y: y)?.usingColorSpace(.deviceRGB) else { return false }
            return color.blueComponent > 0.6 && color.redComponent < 0.45
        } }
        XCTAssertTrue(blue)
    }

    /// 列比左右留白还窄时，数字也要缩小到完整显示，不能只露出几位
    func testPDFShrinksNumbersInNarrowColumns() throws {
        for width in [1, 8, 10, 11, 40] {
            let info: [String: Any] = [
                "widths": [width, 100], "heights": [20, 20], "head": 1, "merges": [[Int]](), "looks": "0,;0,", "styles": #"[{"number":true,"align":"right"}]"#,
                "text": "12345678\u{1f}甲\u{1e}87654321\u{1f}乙",
            ]
            let page = try XCTUnwrap(PDFDocument(data: XCTUnwrap(SheetPDF(info)).draw(title: "窄"))?.page(at: 0)), string = page.string ?? ""
            let found = (string as NSString).range(of: "87654321")
            XCTAssertNotEqual(found.location, NSNotFound, "\(width)：\(string)")
            guard found.location != NSNotFound, let box = page.selection(for: found)?.bounds(for: page) else { continue }
            XCTAssertLessThanOrEqual(box.width, CGFloat(width) * 0.75 + 0.5, "\(width)")
        }
    }

    private static let ns = "xmlns=\"http://schemas.openxmlformats.org/spreadsheetml/2006/main\" xmlns:r=\"http://schemas.openxmlformats.org/officeDocument/2006/relationships\""
    private static let rels = "http://schemas.openxmlformats.org/officeDocument/2006/relationships"
    private nonisolated static let rows = """
    <row r="1" spans="1:3"><c r="A1" s="1" t="s"><v>0</v></c><c r="B1" s="1" t="s"><v>1</v></c></row>\
    <row r="2" spans="1:3"><c r="A2" t="s"><v>2</v></c><c r="B2" s="2"><v>45292</v></c><c r="C2" s="3"><v>12.5</v></c></row>\
    <row r="4"><c r="B4" s="2"/></row>
    """

    /// 返回写好的 xlsx。tail 接在 sheetData 后面，extra 是额外的部件
    private func workbook(_ name: String, rows: String = WorkbookTests.rows, tail: String = "", extra: [String: String] = [:]) async throws -> URL {
        let sheet = { (rows: String, tail: String) in "<worksheet \(Self.ns)><dimension ref=\"A1:C4\"/><sheetViews><sheetView workbookViewId=\"0\"><pane ySplit=\"1\" state=\"frozen\"/></sheetView></sheetViews><cols><col min=\"1\" max=\"1\" width=\"30\" customWidth=\"1\"/></cols><sheetData>\(rows)</sheetData>\(tail)</worksheet>" }
        var files = [
            "[Content_Types].xml": "<Types xmlns=\"http://schemas.openxmlformats.org/package/2006/content-types\"><Default Extension=\"rels\" ContentType=\"application/vnd.openxmlformats-package.relationships+xml\"/><Default Extension=\"xml\" ContentType=\"application/xml\"/><Override PartName=\"/xl/workbook.xml\" ContentType=\"application/vnd.openxmlformats-officedocument.spreadsheetml.sheet.main+xml\"/><Override PartName=\"/xl/worksheets/sheet1.xml\" ContentType=\"application/vnd.openxmlformats-officedocument.spreadsheetml.worksheet+xml\"/><Override PartName=\"/xl/worksheets/sheet2.xml\" ContentType=\"application/vnd.openxmlformats-officedocument.spreadsheetml.worksheet+xml\"/><Override PartName=\"/xl/styles.xml\" ContentType=\"application/vnd.openxmlformats-officedocument.spreadsheetml.styles+xml\"/><Override PartName=\"/xl/sharedStrings.xml\" ContentType=\"application/vnd.openxmlformats-officedocument.spreadsheetml.sharedStrings+xml\"/></Types>",
            "_rels/.rels": "<Relationships xmlns=\"http://schemas.openxmlformats.org/package/2006/relationships\"><Relationship Id=\"rId1\" Type=\"\(Self.rels)/officeDocument\" Target=\"xl/workbook.xml\"/></Relationships>",
            "xl/workbook.xml": "<workbook \(Self.ns)><sheets><sheet name=\"员工 &amp; 名单\" sheetId=\"1\" r:id=\"rId1\"/><sheet name=\"第二张\" sheetId=\"2\" r:id=\"rId2\"/></sheets></workbook>",
            "xl/_rels/workbook.xml.rels": "<Relationships xmlns=\"http://schemas.openxmlformats.org/package/2006/relationships\"><Relationship Id=\"rId1\" Type=\"\(Self.rels)/worksheet\" Target=\"worksheets/sheet1.xml\"/><Relationship Id=\"rId2\" Type=\"\(Self.rels)/worksheet\" Target=\"worksheets/sheet2.xml\"/><Relationship Id=\"rId3\" Type=\"\(Self.rels)/styles\" Target=\"styles.xml\"/><Relationship Id=\"rId4\" Type=\"\(Self.rels)/sharedStrings\" Target=\"sharedStrings.xml\"/></Relationships>",
            "xl/worksheets/sheet1.xml": sheet(rows, tail), "xl/worksheets/sheet2.xml": sheet("<row r=\"1\"><c r=\"A1\" t=\"s\"><v>2</v></c></row>", ""),
            "xl/sharedStrings.xml": "<sst \(Self.ns)><si><t>姓名</t></si><si><t>日期</t></si><si><t>张三</t></si></sst>",
            "xl/styles.xml": "<styleSheet \(Self.ns)><numFmts count=\"1\"><numFmt numFmtId=\"164\" formatCode=\"yyyy&quot;年&quot;m&quot;月&quot;d&quot;日&quot;\"/></numFmts><fonts count=\"2\"><font><sz val=\"11\"/></font><font><b/><sz val=\"12\"/><color rgb=\"FFFFFFFF\"/></font></fonts><fills count=\"3\"><fill><patternFill patternType=\"none\"/></fill><fill><patternFill patternType=\"gray125\"/></fill><fill><patternFill patternType=\"solid\"><fgColor rgb=\"FF4472C4\"/></patternFill></fill></fills><borders count=\"1\"><border/></borders><cellXfs count=\"4\"><xf numFmtId=\"0\" fontId=\"0\" fillId=\"0\" borderId=\"0\"/><xf numFmtId=\"0\" fontId=\"1\" fillId=\"2\" borderId=\"0\"/><xf numFmtId=\"164\" fontId=\"0\" fillId=\"0\" borderId=\"0\"/><xf numFmtId=\"4\" fontId=\"0\" fillId=\"0\" borderId=\"0\"/></cellXfs></styleSheet>",
        ]
        files.merge(extra) { $1 }
        let page = try await OfficePage.open("sheet.html")
        let text = try await page.call("const zip = new JSZip(); for (const [k, v] of Object.entries(files)) zip.file(k, v); return await zip.generateAsync({ type: 'binarystring', compression: 'DEFLATE' })", ["files": files]) as? String
        let url = folder.appendingPathComponent(name)
        try XCTUnwrap(text?.data(using: .isoLatin1)).write(to: url)
        return url
    }

    private func open(_ url: URL, text: String? = nil, write: ((String) -> Void)? = nil) async throws -> SheetSession {
        let session = SheetSession(url: url)
        session.write = write
        session.start(text)
        try await wait { session.phase != .loading }
        return session
    }
    private func wait(_ limit: Double = 10, _ check: () async throws -> Bool) async throws {
        let end = Date().addingTimeInterval(limit)
        while Date() < end { if try await check() { return }; try await Task.sleep(for: .milliseconds(20)) }
        XCTFail("等待超时")
    }
    private func run(_ session: SheetSession, _ script: String) async throws -> Any? { try await XCTUnwrap(session.canvas.web).callAsyncJavaScript(script, arguments: [:], in: nil, contentWorld: .page) }
    private func parts(_ url: URL) async throws -> [String: String] {
        let page = try await OfficePage.open("sheet.html")
        return try await page.call("const zip = await JSZip.loadAsync(data), all = {}; for (const [k, f] of Object.entries(zip.files)) all[k] = await f.async('string'); return all", ["data": XCTUnwrap(String(data: Data(contentsOf: url), encoding: .isoLatin1))]) as? [String: String] ?? [:]
    }

    func testSavingReplacesOnlyEditedCells() async throws {
        let url = try await workbook("a.xlsx"), before = try await parts(url)
        let session = try await open(url)
        XCTAssertEqual(session.sheets, ["员工 & 名单", "第二张"])
        XCTAssertFalse(session.readonly)
        XCTAssertTrue(session.frozen)
        XCTAssertFalse(session.hasUnsavedChanges)
        _ = try await run(session, "Sheet.grid.events.edit([[1, 0, '李 <四> & \"五\"'], [1, 1, '2025/3/4'], [3, 2, '1,234.5'], [6, 0, '007']])")
        try await wait { session.hasUnsavedChanges }
        XCTAssertFalse(session.canSuspend)
        try await session.save()
        try await wait { !session.hasUnsavedChanges }

        let after = try await parts(url)
        XCTAssertEqual(Set(before.keys), Set(after.keys))
        for (name, content) in before where name != "xl/worksheets/sheet1.xml" { XCTAssertEqual(after[name], content, name) }
        let expected = try XCTUnwrap(before["xl/worksheets/sheet1.xml"])
            .replacingOccurrences(of: "ref=\"A1:C4\"", with: "ref=\"A1:C7\"")
            .replacingOccurrences(of: "<row r=\"2\" spans=\"1:3\"><c r=\"A2\" t=\"s\"><v>2</v></c><c r=\"B2\" s=\"2\"><v>45292</v></c>", with: "<row r=\"2\"><c r=\"A2\" t=\"inlineStr\"><is><t xml:space=\"preserve\">李 &lt;四&gt; &amp; \"五\"</t></is></c><c r=\"B2\" s=\"2\"><v>45720</v></c>")
            .replacingOccurrences(of: "<c r=\"B4\" s=\"2\"/></row>", with: "<c r=\"B4\" s=\"2\"/><c r=\"C4\"><v>1234.5</v></c></row><row r=\"7\"><c r=\"A7\" t=\"inlineStr\"><is><t xml:space=\"preserve\">007</t></is></c></row>")
        XCTAssertEqual(after["xl/worksheets/sheet1.xml"], expected)

        // 重新打开，日期格式和其他表不变
        let again = try await open(url)
        let shown = try await run(again, "return [Sheet.grid.source.text(1, 0), Sheet.grid.source.text(1, 1), Sheet.grid.source.text(1, 2), Sheet.grid.source.text(6, 0)]") as? [String]
        XCTAssertEqual(shown, ["李 <四> & \"五\"", "2025年3月4日", "12.50", "007"])
    }

    func testUndoingEverythingLeavesFileClean() async throws {
        let session = try await open(try await workbook("u.xlsx"))
        _ = try await run(session, "Sheet.grid.events.edit([[1, 0, '甲']]); Sheet.grid.events.edit([[8, 2, '5']])")
        try await wait { session.hasUnsavedChanges }
        session.canvas.undo(nil)
        session.canvas.undo(nil)
        try await wait { !session.hasUnsavedChanges }
        let restored = try await run(session, "return Sheet.grid.source.text(1, 0)") as? String
        XCTAssertEqual(restored, "张三")
        session.canvas.redo(nil)
        try await wait { session.hasUnsavedChanges }
    }

    /// 页面里的检查工具：没有标记为未保存的格子，文件里必须和界面上一样；标记了的，文件里必须是记下的原值
    private static let ledger = """
    const book = Sheet.grid.source.book, look = (cell) => (Workbook.display(cell) === '' ? '' : `${cell.t}:${Workbook.display(cell)}`);
    const dirty = () => book.sheets.some((sheet) => sheet.edits.size);
    const check = async (step) => {
      const disk = await Workbook.open(book.base);
      book.sheets.forEach((sheet, index) => { for (let r = 0; r < 12; r++) for (let c = 0; c < 6; c++) {
        const edited = sheet.edits.get(r)?.has(c), found = look(disk.sheets[index].data[r]?.[c]), wanted = look(edited ? book.original.get(`${index},${r},${c}`) : sheet.data[r]?.[c]);
        if (found !== wanted) throw new Error(`${step}：第 ${index} 张表 ${r},${c} ${edited ? '记下的原值' : '界面上'}是 ${wanted}，文件里是 ${found}`);
      } });
    };
    const store = async () => { await Sheet.save(); Sheet.saved(); };

    """
    /// 返回空字符串表示没有问题
    private func audit(_ session: SheetSession, _ script: String) async throws -> String? {
        try await run(session, "try {\n" + Self.ledger + script + "\nreturn ''; } catch (error) { return error.message; }") as? String
    }

    func testUndoWhileSavingStaysUnsaved() async throws {
        let session = try await open(try await workbook("w.xlsx"))
        let problem = try await audit(session, """
        const steps = [], type = (text) => Sheet.grid.events.edit([[1, 0, text]]), note = async (step) => { await check(step); steps.push(`${dirty()}`); };
        type('一'); await Sheet.save(); Sheet.undo(); Sheet.saved(); await note('写盘时撤销');
        await store(); await note('再存一次'); steps.push(Sheet.grid.source.text(1, 0));
        type('二'); await Sheet.save(); type('三'); Sheet.saved(); await note('写盘时继续改');
        Sheet.undo(); await note('撤销到刚存的内容'); Sheet.undo(); await note('撤销到更早'); await store(); await note('再存');
        type('四'); await Sheet.save(); Sheet.undo(); Sheet.redo(); Sheet.saved(); await note('撤销又重做');
        type('五'); const work = Sheet.save(); type('六'); await work; Sheet.saved(); await note('生成时继续改'); Sheet.undo(); await note('撤销生成时的修改');
        type('七'); await Sheet.save(); type('八'); await store(); await note('写盘失败后再存');
        Sheet.grid.events.edit([[8, 2, '新格']]); await Sheet.save(); Sheet.undo(); Sheet.saved(); await note('撤销新增的格子'); await store(); await note('新格不留在文件里');
        if (steps.join() !== 'true,false,张三,true,false,true,false,false,true,false,false,true,false') throw new Error(steps.join());
        """)
        XCTAssertEqual(problem, "")
    }

    /// 随机穿插编辑、撤销、重做和保存，任何时候都不能把没写进文件的内容当成已保存
    func testRandomEditsAroundSavingNeverLoseData() async throws {
        let error = Self.rows.replacingOccurrences(of: "<row r=\"4\">", with: "<row r=\"3\"><c r=\"A3\" t=\"e\"><v>#N/A</v></c><c r=\"B3\" t=\"b\"><v>1</v></c></row><row r=\"4\">")
        let made = try await OfficePage.open("sheet.html").call("""
        const wb = XLSX.utils.book_new(); XLSX.utils.book_append_sheet(wb, XLSX.utils.aoa_to_sheet([['甲', 1, true], ['乙', 2.5], [{ t: 'e', v: 42 }, '丙']]), '数据'); XLSX.utils.book_append_sheet(wb, XLSX.utils.aoa_to_sheet([['二']]), '第二张');
        return XLSX.write(wb, { type: 'binary', bookType: 'biff8', bookSST: true });
        """) as? String
        let old = folder.appendingPathComponent("random.xls")
        try XCTUnwrap(made?.data(using: .isoLatin1)).write(to: old)
        for url in [try await workbook("random.xlsx", rows: error), old] {
            let session = try await open(url)
            XCTAssertFalse(session.readonly, session.reason)
            let problem = try await audit(session, """
            Sheet.grid.events.edit([[2, 0, '盖住错误值']]); await store(); Sheet.undo(); await store(); await check('撤销回错误值'); Sheet.redo(); Sheet.undo();
            let seed = 11, saving = false, trail = [];
            const random = (n) => (seed = seed * 48271 % 2147483647) % n;
            for (let i = 0; i < 260; i++) {
              const kind = random(10);
              if (kind < 4) { if (random(5) === 0) Sheet.show(random(2)); Sheet.grid.events.edit([[random(4), random(3), ['', '7', '文' + i, 'TRUE'][random(4)]]]); trail.push('改'); }
              else if (kind < 7) { Sheet.undo(); trail.push('撤销'); } else if (kind < 8) { Sheet.redo(); trail.push('重做'); }
              else if (!saving) { const work = Sheet.save(); if (random(2)) Sheet.undo(); await work; saving = true; trail.push('写'); }
              else { if (random(4)) Sheet.saved(); saving = false; trail.push('写完'); }
              if (!saving || random(3) === 0) await check(`${i} ${trail.slice(-8)}`);
            }
            await store(); await check('最后');
            if (dirty()) throw new Error('还有没保存的');
            """)
            XCTAssertEqual(problem, "", url.lastPathComponent)
        }
    }

    /// 在页面里把一次保存停在写盘之前，做完 during 再继续
    private func save(_ session: SheetSession, during: () async throws -> Void) async throws {
        let web = try XCTUnwrap(session.canvas.web)
        _ = try await run(session, "const real = Sheet.save; Sheet.save = async () => { Sheet.save = real; const text = await real(); await new Promise((go) => { window.go = go; }); return text; }")
        let work = Task { try await session.save() }
        try await wait { try await self.run(session, "return !!window.go") as? Bool == true }
        try await during()
        _ = try await web.callAsyncJavaScript("window.go(); delete window.go", arguments: [:], in: nil, contentWorld: .page)
        try await work.value
    }

    func testRegressionDirtyWorkbookWithoutPageMustNotReportSuccess() async throws {
        let url = try await workbook("crash.xlsx"), session = try await open(url)
        let original = try Data(contentsOf: url)
        _ = try await run(session, "Sheet.grid.events.edit([[1, 0, '修改']])")
        try await wait { session.dirty }
        let web = try XCTUnwrap(session.canvas.web)
        web.navigationDelegate?.webViewWebContentProcessDidTerminate?(web)
        try await wait { session.phase == .unreadable }
        do { try await session.save(); XCTFail("页面已退出，不能报告保存成功") } catch {}
        XCTAssertTrue(session.hasUnsavedChanges)
        XCTAssertEqual(try Data(contentsOf: url), original)
    }

    func testRegressionLongCellContinuesOnNextPage() async throws {
        let csv = folder.appendingPathComponent("long.csv"), pdf = folder.appendingPathComponent("long.pdf")
        let body = "A,B\nx,HEADMARK " + String(repeating: "abcdef ", count: 700) + "ENDMARK\ny,FINALROW\n"
        try Data(body.utf8).write(to: csv)
        let session = try await open(csv, text: body)
        try await session.writePDF(to: pdf)
        let document = try XCTUnwrap(PDFDocument(url: pdf))
        let text = try XCTUnwrap(document.string)
        XCTAssertGreaterThan(document.pageCount, 1)
        for marker in ["HEADMARK", "ENDMARK", "FINALROW"] { XCTAssertEqual(text.components(separatedBy: marker).count, 2, marker) }
    }

    func testClosingStateWhileSaving() async throws {
        let url = try await workbook("g.xlsx"), session = try await open(url)
        _ = try await run(session, "Sheet.grid.events.edit([[1, 0, '甲']])")
        try await wait { session.hasUnsavedChanges }
        try await save(session) {
            session.canvas.undo(nil)
            try await self.wait { !session.dirty }
            XCTAssertTrue(session.hasUnsavedChanges, "写完之前不能直接关掉窗口")
            XCTAssertFalse(session.canSuspend)
        }
        XCTAssertTrue(session.hasUnsavedChanges, "文件里是甲，界面上已经撤销")
        try await session.save()
        XCTAssertFalse(session.hasUnsavedChanges)
        let again = try await open(url), shown = try await run(again, "return Sheet.grid.source.text(1, 0)") as? String
        XCTAssertEqual(shown, "张三")

        // 写盘时开始在另一格输入，还没回车
        _ = try await run(session, "Sheet.grid.events.edit([[1, 0, '乙']])")
        try await wait { session.hasUnsavedChanges }
        try await save(session) { _ = try await self.run(session, "Sheet.grid.select(5, 0); Sheet.grid.begin('type'); Sheet.grid.editor.value = '输入中'; Sheet.grid.changed(true)") }
        XCTAssertFalse(session.dirty)
        XCTAssertTrue(session.hasUnsavedChanges, "正在输入的内容还没保存")
        try await session.save()
        XCTAssertFalse(session.hasUnsavedChanges)
        let last = try await open(url), typed = try await run(last, "return [Sheet.grid.source.text(1, 0), Sheet.grid.source.text(5, 0)]") as? [String]
        XCTAssertEqual(typed, ["乙", "输入中"])
    }

    func testSavingTwiceAtOnce() async throws {
        let url = try await workbook("twice.xlsx"), session = try await open(url)
        for round in 0..<5 {
            _ = try await run(session, "Sheet.grid.events.edit([[1, 0, '第 \(round) 次']])")
            try await wait { session.hasUnsavedChanges }
            async let first: Void = session.save()
            async let second: Void = session.save()
            async let third: Void = session.save()
            _ = try await (first, second, third)
            XCTAssertFalse(session.hasUnsavedChanges)
        }
        try await Task.sleep(for: .milliseconds(400))
        XCTAssertFalse(session.conflict, "自己写盘不算外部修改")
        XCTAssertEqual(session.phase, .ready)
        let again = try await open(url), shown = try await run(again, "return Sheet.grid.source.text(1, 0)") as? String
        XCTAssertEqual(shown, "第 4 次")
    }

    func testFailedSaveCanBeRetried() async throws {
        let url = try await workbook("f.xlsx"), session = try await open(url), original = try Data(contentsOf: url)
        _ = try await run(session, "Sheet.grid.events.edit([[1, 0, '甲']])")
        try await wait { session.hasUnsavedChanges }
        try FileManager.default.setAttributes([.posixPermissions: 0o500], ofItemAtPath: folder.path)
        do { try await session.save(); XCTFail("目录不能写时应该失败") } catch {}
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: folder.path)
        XCTAssertEqual(try Data(contentsOf: url), original)
        XCTAssertTrue(session.hasUnsavedChanges)
        XCTAssertFalse(session.conflict)
        try await session.save()
        XCTAssertFalse(session.hasUnsavedChanges)
        let again = try await open(url), shown = try await run(again, "return Sheet.grid.source.text(1, 0)") as? String
        XCTAssertEqual(shown, "甲")
    }

    func testExternalChangeWhileGeneratingIsNotOverwritten() async throws {
        let url = try await workbook("e.xlsx"), session = try await open(url)
        let other = try await workbook("other.xlsx", rows: "<row r=\"1\"><c r=\"A1\"><v>9</v></c></row>"), theirs = try Data(contentsOf: other)
        _ = try await run(session, "Sheet.grid.events.edit([[1, 0, '我的']])")
        try await wait { session.hasUnsavedChanges }
        do {
            try await save(session) { try theirs.write(to: url, options: .atomic) }
            XCTFail("不应该覆盖")
        } catch { XCTAssertTrue(session.conflict) }
        XCTAssertEqual(try Data(contentsOf: url), theirs)
        XCTAssertTrue(session.hasUnsavedChanges)
        // 写完之后的外部修改照常发现
        session.useDisk()
        try await wait { session.phase == .ready }
        _ = try await run(session, "Sheet.grid.events.edit([[1, 0, '再改']])")
        try await wait { session.hasUnsavedChanges }
        try await session.save()
        try theirs.write(to: url, options: .atomic)
        try await wait { guard session.phase == .ready, session.canvas.web != nil else { return false }; return try await self.run(session, "return Sheet.grid.source.text(1, 0)") as? String == "" }
        XCTAssertFalse(session.conflict)
    }

    func testLegacyExcelLimits() async throws {
        let made = try await OfficePage.open("sheet.html").call("""
        const ws = XLSX.utils.aoa_to_sheet([['甲', '乙']]); ws.A65520 = { t: 's', v: '接近末尾' }; ws.IU1 = { t: 's', v: '最右' }; ws['!ref'] = 'A1:IU65520';
        const wb = XLSX.utils.book_new(); XLSX.utils.book_append_sheet(wb, ws, '数据');
        return XLSX.write(wb, { type: 'binary', bookType: 'biff8', bookSST: true });
        """) as? String
        let url = folder.appendingPathComponent("limit.xls")
        try XCTUnwrap(made?.data(using: .isoLatin1)).write(to: url)
        let session = try await open(url)
        XCTAssertFalse(session.readonly, session.reason)
        let size = try await run(session, "return [Sheet.grid.rows.count, Sheet.grid.cols.count]") as? [Int]
        XCTAssertEqual(size, [65536, 256])
        _ = try await run(session, "Sheet.grid.events.edit([[65536, 0, '超出']]); Sheet.grid.events.edit([[0, 256, '超出']]); Sheet.grid.events.edit([[1, 0, '长'.repeat(32768)]]); Sheet.grid.select(65535, 0); Sheet.paste('一\\n二'); Sheet.grid.select(0, 255); Sheet.paste('一\\t二')")
        let edited = try await run(session, "return Sheet.grid.source.book.sheets[0].edits.size") as? Int
        XCTAssertEqual(edited, 0)
        _ = try await run(session, "Sheet.grid.events.edit([[65535, 255, '角落'], [1, 0, '长'.repeat(32767)]])")
        try await wait { session.hasUnsavedChanges }
        try await session.save()
        let again = try await open(url), shown = try await run(again, "const s = Sheet.grid.source; return [s.text(0, 0), s.text(65519, 0), s.text(0, 254), s.text(65535, 255), String(s.text(1, 0).length)]") as? [String]
        XCTAssertEqual(shown, ["甲", "接近末尾", "最右", "角落", "32767"])
        // xlsx 的范围不变
        let modern = try await open(try await workbook("limit.xlsx"))
        _ = try await run(modern, "Sheet.grid.events.edit([[70000, 300, '远处']])")
        try await wait { modern.hasUnsavedChanges }
    }

    func testContentThatCannotSurviveIsReadonly() async throws {
        let formula = Self.rows.replacingOccurrences(of: "<v>12.5</v>", with: "<f>A1+1</f><v>12.5</v>")
        let cases: [(String, String, String, [String: String])] = [
            ("公式", formula, "", [:]), ("条件格式", Self.rows, "<conditionalFormatting sqref=\"A1\"><cfRule type=\"cellIs\" priority=\"1\"/></conditionalFormatting>", [:]),
            ("宏", Self.rows, "", ["xl/vbaProject.bin": "x"]), ("图表", Self.rows, "", ["xl/charts/chart1.xml": "<c/>"]), ("数据透视表", Self.rows, "", ["xl/pivotTables/pivotTable1.xml": "<p/>"]),
            ("工作表受保护", Self.rows, "<sheetProtection sheet=\"1\"/>", [:]),
        ]
        for (index, (word, rows, tail, extra)) in cases.enumerated() {
            let url = try await workbook("r\(index).xlsx", rows: rows, tail: tail, extra: extra), original = try Data(contentsOf: url)
            let session = try await open(url)
            XCTAssertTrue(session.readonly, word)
            XCTAssertTrue(session.reason.contains(word), session.reason)
            XCTAssertFalse(session.capabilities.contains(.editable))
            _ = try await run(session, "Sheet.grid.events.edit([[1, 0, '改']]); Sheet.paste('改')")
            XCTAssertFalse(session.hasUnsavedChanges)
            XCTAssertEqual(try Data(contentsOf: url), original)
            session.close()
        }
    }

    func testLegacyExcelKeepsOtherRecords() async throws {
        let page = try await OfficePage.open("sheet.html")
        let made = try await page.call("""
        const wb = XLSX.utils.book_new(), rows = Array.from({ length: 80 }, (_, r) => ['行' + r, r * 1.5, r % 2 === 0]);
        XLSX.utils.book_append_sheet(wb, XLSX.utils.aoa_to_sheet(rows), '数据'); XLSX.utils.book_append_sheet(wb, XLSX.utils.aoa_to_sheet([['第二张']]), '二');
        wb.Sheets['数据']['!merges'] = [{ s: { r: 90, c: 0 }, e: { r: 91, c: 1 } }]; wb.Sheets['数据']['B2'].z = '0.000';
        return XLSX.write(wb, { type: 'binary', bookType: 'biff8', bookSST: true });
        """) as? String
        let url = folder.appendingPathComponent("old.xls")
        try XCTUnwrap(made?.data(using: .isoLatin1)).write(to: url)
        let dump = "const all = []; for (const s of Sheet.grid.source.book.sheets) s.data.forEach((row, r) => row.forEach((cell, c) => all.push(`${s.name}!${r},${c}=${cell.t}:${cell.v}:${cell.z}`))); return all.concat(JSON.stringify(Sheet.grid.source.merges))"
        let session = try await open(url)
        XCTAssertFalse(session.readonly, session.reason)
        let old = try await run(session, dump) as? [String], before = try XCTUnwrap(old), long = String(repeating: "长", count: 9000)
        _ = try await run(session, "Sheet.grid.events.edit([[1, 1, '7.25'], [40, 0, '长'.repeat(9000)], [85, 4, '新增']]); Sheet.show(1); Sheet.grid.events.edit([[0, 0, '也改']])")
        try await wait { session.hasUnsavedChanges }
        try await session.save()
        let again = try await open(url), new = try await run(again, dump) as? [String], after = try XCTUnwrap(new)
        XCTAssertEqual(Set(after).subtracting(before), ["数据!1,1=n:7.25:0.000", "数据!40,0=s:\(long):General", "数据!85,4=s:新增:General", "二!0,0=s:也改:General"])
        XCTAssertEqual(Set(before).subtracting(after), ["数据!1,1=n:1.5:0.000", "数据!40,0=s:行40:General", "二!0,0=s:第二张:General"])
        XCTAssertFalse(again.readonly)
    }

    func testReplacingKeepsFileAttributes() throws {
        let url = folder.appendingPathComponent("p.xlsx"), tag = "com.anypeak.test"
        try Data("旧".utf8).write(to: url)
        try FileManager.default.setAttributes([.posixPermissions: 0o640], ofItemAtPath: url.path)
        XCTAssertEqual(setxattr(url.path, tag, "x", 1, 0, 0), 0)
        try OfficeFiles.replace(url, with: Data("新".utf8))
        XCTAssertEqual(try Data(contentsOf: url), Data("新".utf8))
        XCTAssertEqual(try FileManager.default.attributesOfItem(atPath: url.path)[.posixPermissions] as? Int, 0o640)
        XCTAssertEqual(getxattr(url.path, tag, nil, 0, 0, 0), 1)
        XCTAssertThrowsError(try OfficeFiles.replace(folder.appendingPathComponent("没有/x.xlsx"), with: Data()))
    }

    func testRefusesToOverwriteExternalChange() async throws {
        let url = try await workbook("c.xlsx"), session = try await open(url)
        _ = try await run(session, "Sheet.grid.events.edit([[1, 0, '我的']])")
        try await wait { session.hasUnsavedChanges }
        let other = try await workbook("other.xlsx", rows: "<row r=\"1\"><c r=\"A1\"><v>9</v></c></row>"), theirs = try Data(contentsOf: other)
        try theirs.write(to: url, options: .atomic)
        do { try await session.save(); XCTFail("不应该覆盖") } catch { XCTAssertTrue(session.conflict) }
        XCTAssertEqual(try Data(contentsOf: url), theirs)
        session.useDisk()
        try await wait { session.phase == .ready }
        XCTAssertFalse(session.hasUnsavedChanges)
        let shown = try await run(session, "return Sheet.grid.source.text(0, 0)") as? String
        XCTAssertEqual(shown, "9")
    }

    func testBoundarySameSizeAndDateWorkbookReplacement() async throws {
        let url = try await workbook("same.xlsx")
        let files = try await parts(url)
        let original = WorkspaceTests.zip(files.map { ($0.key, $0.value) })
        let theirs = WorkspaceTests.zip(files.map { ($0.key, $0.value.replacingOccurrences(of: "张三", with: "李四")) })
        XCTAssertNotEqual(original, theirs)
        XCTAssertEqual(original.count, theirs.count)
        try original.write(to: url)
        let date = Date(timeIntervalSince1970: 1_700_000_000)
        try FileManager.default.setAttributes([.modificationDate: date], ofItemAtPath: url.path)
        let session = try await open(url)
        _ = try await run(session, "Sheet.grid.events.edit([[1, 0, '本地修改']])")
        try await wait { session.dirty }
        // 用另一份同长度的有效工作簿替换，模拟保留原时间的同步工具。
        try theirs.write(to: url, options: .atomic)
        try FileManager.default.setAttributes([.modificationDate: date], ofItemAtPath: url.path)
        do { try await session.save(); XCTFail("不应该覆盖替换进来的工作簿") } catch { XCTAssertTrue(session.conflict) }
        XCTAssertEqual(try Data(contentsOf: url), theirs)
        XCTAssertTrue(session.hasUnsavedChanges)
    }

    func testBoundaryDiscardDuringWorkbookGeneration() async throws {
        let url = try await workbook("discard.xlsx"), original = try Data(contentsOf: url)
        let session = try await open(url)
        _ = try await run(session, "Sheet.grid.events.edit([[1, 0, '不保存']])")
        try await wait { session.dirty }
        do {
            try await save(session) { session.discardChanges() }
        } catch is CancellationError {}
        try await wait { session.phase == .ready }
        XCTAssertFalse(session.hasUnsavedChanges)
        XCTAssertEqual(try Data(contentsOf: url), original)
    }

    func testInputFollowsCellFormat() async throws {
        let page = try await OfficePage.open("sheet.html")
        let result = try await page.call("""
        const kinds = (text, old) => { const c = Workbook.parse(text, old, false); return c.t + ':' + (c.v ?? ''); };
        const date = { z: 'yyyy/m/d', xf: 1 }, text = { z: '@' }, percent = { z: '0.00%' };
        return [kinds('12'), kinds('-1,234.50'), kinds('1e3'), kinds('0012'), kinds('13800138000'), kinds('110101199001011234'), kinds('TRUE'), kinds('12abc'), kinds(''), kinds('1,2'), kinds('12%', percent), kinds('12%'),
          kinds('2024-01-01', date), kinds('2024年2月30日', date), kinds('2024/1/1 12:00', date), kinds('5', text), kinds('.5'), kinds('-')];
        """) as? [String]
        XCTAssertEqual(result, ["n:12", "n:-1234.5", "n:1000", "s:0012", "n:13800138000", "s:110101199001011234", "b:true", "s:12abc", "z:", "s:1,2", "n:0.12", "s:12%", "n:45292", "s:2024年2月30日", "n:45292.5", "s:5", "n:0.5", "s:-"])
    }

    func testTextTableEditsPatchesAndCopies() async throws {
        let url = folder.appendingPathComponent("t.csv"), source = "名称,说明,数量\n甲,\"含,逗号\",1\n乙,a|b,2\n"
        try Data(source.utf8).write(to: url)
        var text = source
        let session = try await open(url, text: source) { text = $0 }
        XCTAssertFalse(session.readonly)
        _ = try await run(session, "Sheet.grid.events.edit([[2, 2, '20']])")
        try await wait { text != source }
        XCTAssertEqual(text, source.replacingOccurrences(of: "a|b,2", with: "a|b,20"))
        // 撤销由文稿完成，这里模拟它把内容改回去
        session.sync(source)
        try await wait { try await self.run(session, "return Sheet.grid.source.text(2, 2)") as? String == "2" }
        _ = try await run(session, "Sheet.grid.select(0, 0, 2, 2)")
        let board = NSPasteboard(name: .init("anypeak.test.\(UUID().uuidString)"))
        await session.copyMarkdown(to: board)
        XCTAssertEqual(board.string(forType: .string), "| 名称 | 说明 | 数量 |\n| --- | --- | ---: |\n| 甲 | 含,逗号 | 1 |\n| 乙 | a\\|b | 2 |\n")
        board.releaseGlobally()
        try await wait { session.selection.bottom == 2 }
        _ = try await run(session, "Sheet.grid.select(1, 1)")
        try await wait { session.selection.bottom == 1 }
        session.restructure(.rowAbove)
        XCTAssertEqual(text, "名称,说明,数量\n,,\n甲,\"含,逗号\",1\n乙,a|b,2\n")
        session.restructure(.deleteRows)
        XCTAssertEqual(text, source)
        session.restructure(.deleteColumns)
        XCTAssertEqual(text, "名称,数量\n甲,1\n乙,2\n")
        try await wait { try await self.run(session, "return Sheet.grid.source.text(1, 1)") as? String == "1" }
        XCTAssertFalse(session.hasUnsavedChanges, "文本表格由系统文稿保存")
    }

    /// 结束网页进程，模拟内容太大时的崩溃
    private func crash(_ session: SheetSession) { if let pid = session.canvas.web?.value(forKey: "_webProcessIdentifier") as? Int32, pid > 0 { kill(pid, SIGKILL) } }

    /// 没载入完就关闭，或关闭后马上又打开：之前那次的结果不能算数
    func testClosingWhileLoading() async throws {
        let csv = folder.appendingPathComponent("close.csv")
        try Data("甲,乙\n1,2\n".utf8).write(to: csv)
        for url in [try await workbook("close.xlsx"), csv] {
            let session = SheetSession(url: url)
            session.start(nil)
            try await wait { session.canvas.web != nil }
            session.close()
            try await Task.sleep(for: .milliseconds(300))
            XCTAssertEqual(session.phase, .loading, "\(url.pathExtension) 已经关闭")
            XCTAssertFalse(session.isSuspended)
            session.start(nil)
            try await wait { session.canvas.web != nil }
            session.close()
            session.start(nil)
            try await wait { XCTAssertFalse(session.isSuspended, "显示为就绪，网页却还没有"); return session.phase == .ready }
            let shown = try await run(session, "return Sheet.grid.source.text(0, 0)") as? String
            XCTAssertEqual(shown, url == csv ? "甲" : "姓名")
        }
    }

    func testCrashWhileLoadingRetriesOnce() async throws {
        let url = try await workbook("crash.xlsx"), once = SheetSession(url: url)
        once.start(nil)
        try await wait { once.canvas.web != nil }
        crash(once)
        try await wait { once.phase == .ready }
        // 显示出来之后崩溃，照常重新载入
        crash(once)
        try await wait { once.phase == .loading }
        try await wait { once.phase == .ready }
        let shown = try await run(once, "return Sheet.grid.source.text(1, 0)") as? String
        XCTAssertEqual(shown, "张三")

        let always = SheetSession(url: url)
        always.start(nil)
        var last: WKWebView?, crashes = 0
        try await wait {
            if let web = always.canvas.web, web !== last { last = web; crashes += 1; self.crash(always) }
            return always.phase == .unreadable
        }
        try await Task.sleep(for: .milliseconds(500))
        XCTAssertEqual(crashes, 2, "不反复重来")
        XCTAssertEqual(always.phase, .unreadable)
        XCTAssertNil(always.canvas.web)
    }

    func testReleasingRemovesEventMonitor() async throws {
        let url = folder.appendingPathComponent("monitor.csv")
        try Data("甲\n".utf8).write(to: url)
        let method = try XCTUnwrap(class_getClassMethod(NSEvent.self, #selector(NSEvent.removeMonitor(_:)))), original = method_getImplementation(method)
        typealias Remove = @convention(c) (AnyClass, Selector, Any) -> Void
        var removed = 0
        let counting: @convention(block) (AnyClass, Any) -> Void = { removed += 1; unsafeBitCast(original, to: Remove.self)($0, #selector(NSEvent.removeMonitor(_:)), $1) }
        method_setImplementation(method, imp_implementationWithBlock(counting))
        defer { method_setImplementation(method, original) }
        weak var kept: SheetSession?
        do { kept = try await open(url) }
        try await wait { kept == nil }
        XCTAssertEqual(removed, 1)
    }

    /// 表格部件写坏了的文件仍能查看，但弄不清标题行在哪里，不让修改
    func testDamagedTableStillOpens() async throws {
        let rels = { (body: String) in "<Relationships xmlns=\"http://schemas.openxmlformats.org/package/2006/relationships\">\(body)</Relationships>" }
        let table = "<Relationship Id=\"rId1\" Type=\"\(Self.rels)/table\" Target=\"../tables/table1.xml\"/>", part = "xl/worksheets/_rels/sheet1.xml.rels"
        let cases: [(String, [String: String], Bool)] = [
            ("表格是空的", [part: rels(table), "xl/tables/table1.xml": "<x/>"], true),
            ("表格没有范围", [part: rels(table), "xl/tables/table1.xml": "<table \(Self.ns) id=\"1\" name=\"a\"/>"], true),
            ("表格正常", [part: rels(table), "xl/tables/table1.xml": "<table \(Self.ns) id=\"1\" name=\"a\" ref=\"A1:B2\"/>"], false),
        ]
        for (index, (name, extra, readonly)) in cases.enumerated() {
            let session = try await open(try await workbook("d\(index).xlsx", extra: extra))
            XCTAssertEqual(session.phase, .ready, name)
            guard session.phase == .ready else { continue }
            XCTAssertEqual(session.readonly, readonly, name)
            let shown = try await run(session, "return [Sheet.grid.source.text(1, 0), String(Sheet.grid.source.sheet.locked.length)]") as? [String]
            XCTAssertEqual(shown, ["张三", name == "表格正常" ? "1" : "0"], name)
        }
    }

    /// 几万个不同的值里搜索后确认筛选，不能卡住
    func testFilteringManyValuesIsFast() async throws {
        let url = folder.appendingPathComponent("many.csv")
        try Data((["编号"] + (0..<30_000).map { "订单 \($0)" }).joined(separator: "\n").utf8).write(to: url)
        let session = try await open(url)
        let result = try await run(session, """
        Sheet.filter(true); Sheet.grid.events.filter(0, { left: 0, top: 0 });
        const panel = document.querySelector('.filter-panel'), box = panel.querySelector('input'); box.value = '订单 1'; box.oninput();
        const start = performance.now(); panel.querySelector('.main').click();
        return [performance.now() - start, Sheet.grid.view.length, Sheet.grid.source.text(Sheet.grid.view[1], 0), Sheet.grid.source.text(Sheet.grid.view.at(-1), 0)];
        """) as? [Any]
        let time = try XCTUnwrap(result?[0] as? Double)
        XCTAssertEqual(result?[1] as? Int, 11_112)
        XCTAssertEqual(result?[2] as? String, "订单 1")
        XCTAssertEqual(result?[3] as? String, "订单 19999")
        XCTAssertLessThan(time, 1500)
    }

    private func lines(_ session: SheetSession) async throws -> [String] {
        try await run(session, "const s = Sheet.grid.source; return s.lines.map((_, r) => Array.from({ length: s.usedCols }, (_, c) => s.text(r, c)).join('|'))") as? [String] ?? []
    }

    /// 连续撤销、撤销后马上再改：表格、界面和文稿始终是同一份内容
    func testSyncingInQuickSuccession() async throws {
        let url = folder.appendingPathComponent("sync.csv"), rows = (0..<3000).map { "\($0),值 \($0)" }, source = rows.joined(separator: "\n") + "\n"
        try Data(source.utf8).write(to: url)
        var text = source
        let session = try await open(url, text: source) { text = $0 }
        func changed(_ change: (inout [String]) -> Void) -> String { var next = rows; change(&next); return next.joined(separator: "\n") + "\n" }
        let first = changed { $0.removeSubrange(10..<20) }, second = changed { $0.removeSubrange(2000..<2005); $0.removeSubrange(10..<20) }
        session.sync(first)
        session.sync(second)
        try await wait { session.table?.text == second }
        try await Task.sleep(for: .milliseconds(200))
        XCTAssertEqual(session.table?.text, second)
        var shown = try await lines(session)
        XCTAssertEqual(shown, second.split(separator: "\n").map { $0.replacingOccurrences(of: ",", with: "|") })

        // 同步还没算完，用户又插了一行：以用户的操作为准，不能被旧结果盖掉
        session.sync(source)
        session.restructure(.rowAbove)
        let mine = text
        try await Task.sleep(for: .milliseconds(400))
        XCTAssertEqual(session.table?.text, mine)
        shown = try await lines(session)
        XCTAssertEqual(shown, mine.split(separator: "\n").map { $0.replacingOccurrences(of: ",", with: "|") })
        session.sync(source)
        try await wait { session.table?.text == source }
        // 撤销后马上重做，内容又回到现在这样
        session.sync(first)
        session.sync(source)
        try await Task.sleep(for: .milliseconds(400))
        XCTAssertEqual(session.table?.text, source)
        shown = try await lines(session)
        XCTAssertEqual(shown.count, rows.count)
    }

    func testControlCharactersInCells() async throws {
        let url = folder.appendingPathComponent("control.csv"), source = "名称,值\n含\u{1e}记录,含\u{1f}单元\n末行,含\u{1d}1组\n"
        try Data(source.utf8).write(to: url)
        var text = source
        let session = try await open(url, text: source) { text = $0 }
        let shown = try await run(session, "const s = Sheet.grid.source; return [String(s.usedRows), s.text(1, 0), s.text(1, 1), s.text(2, 0), s.text(2, 1), String(Sheet.find('末行').count), String(Sheet.find('含\\x1f单').count)]") as? [String]
        XCTAssertEqual(shown, ["3", "含\u{1e}记录", "含\u{1f}单元", "末行", "含\u{1d}1组", "1", "1"])
        _ = try await run(session, "Sheet.grid.events.edit([[2, 0, '新\\x1f行']])")
        try await wait { text != source }
        XCTAssertEqual(text, source.replacingOccurrences(of: "末行", with: "新\u{1f}行"), "改的是对应的那一行")
        let edited = try await run(session, "const s = Sheet.grid.source; s.cache.clear(); return [s.text(2, 0), s.text(2, 1)]") as? [String]
        XCTAssertEqual(edited, ["新\u{1f}行", "含\u{1d}1组"])
        session.sync(source)
        try await wait { try await self.run(session, "return Sheet.grid.source.text(2, 0)") as? String == "末行" }
        let csv = folder.appendingPathComponent("out.csv"), pdf = folder.appendingPathComponent("out.pdf")
        try await session.writeCSV(to: csv)
        XCTAssertEqual(String(decoding: try Data(contentsOf: csv).dropFirst(3), as: UTF8.self), source.replacingOccurrences(of: "\n", with: "\r\n"))
        try await session.writePDF(to: pdf)
        let printed = PDFTextRepair.plain(PDFDocument(url: pdf)?.string ?? "")
        for part in ["记录", "单元", "末行"] { XCTAssertTrue(printed.contains(part), printed) }
    }

    /// 合并区域里有隐藏的行时，下面的行照常画出来
    func testMergesSkipHiddenRowsInPDF() async throws {
        let rows = (1...6).map { "<row r=\"\($0)\"\($0 == 3 || $0 == 4 ? " hidden=\"1\"" : "")><c r=\"A\($0)\"><v>\($0)00\($0)</v></c><c r=\"B\($0)\"><v>\($0)11\($0)</v></c></row>" }.joined()
        let session = try await open(try await workbook("m.xlsx", rows: rows, tail: "<mergeCells count=\"1\"><mergeCell ref=\"A2:A4\"/></mergeCells>"))
        let merges = try await run(session, "return Sheet.pages().merges") as? [[Int]]
        XCTAssertEqual(merges, [[1, 0, 1, 1]])
        let pdf = folder.appendingPathComponent("m.pdf")
        try await session.writePDF(to: pdf)
        let printed = PDFDocument(url: pdf)?.string ?? ""
        for part in ["2002", "5005", "6006", "5115"] { XCTAssertTrue(printed.contains(part), "\(part)：\(printed)") }
        XCTAssertFalse(printed.contains("3113"))
    }

    func testFilterFindAndExport() async throws {
        let url = folder.appendingPathComponent("f.csv"), rows = (1...300).map { "\($0),\($0 % 3 == 0 ? "甲" : "乙"),第 \($0) 行" }
        try Data((["编号,组,说明"] + rows).joined(separator: "\n").utf8).write(to: url)
        let session = try await open(url)
        XCTAssertTrue(session.readonly, "没有文稿时只读")
        let found = try await run(session, "const r = Sheet.find('第 29'); return [r.count, Sheet.grid.selection.r]") as? [Int]
        XCTAssertEqual(found, [11, 29])
        _ = try await run(session, "Sheet.filter(true); Sheet.grid.events.filter(1, { left: 0, top: 0 }); const p = document.querySelector('.filter-panel'), pick = (t) => [...p.querySelectorAll('label')].find((l) => l.textContent.startsWith(t)).querySelector('input').click(); pick('乙'); p.querySelector('.main').click()")
        try await wait { session.selection.shown == 100 }
        let target = folder.appendingPathComponent("out.csv")
        try await session.writeCSV(to: target)
        let exported = String(decoding: try Data(contentsOf: target), as: UTF8.self)
        XCTAssertTrue(try Data(contentsOf: target).starts(with: Data([0xef, 0xbb, 0xbf]) + Data("编号,组,说明\r\n3,甲,第 3 行\r\n".utf8)), "带 BOM，只有筛选出的行")
        XCTAssertEqual(exported.components(separatedBy: "\r\n").count, 102)
        let pdf = folder.appendingPathComponent("out.pdf")
        try await session.writePDF(to: pdf)
        let document = try XCTUnwrap(PDFDocument(url: pdf))
        XCTAssertGreaterThan(document.pageCount, 1)
        for index in 0..<document.pageCount { XCTAssertTrue(document.page(at: index)?.string?.contains("编号") == true, "标题行每页重复") }
        XCTAssertTrue(document.string?.contains("第 300 行") == true)
        XCTAssertFalse(document.string?.contains("第 299 行") == true)
    }

    func testBoundaryPastingNonTextLeavesSelectedCellsIntact() async throws {
        let url = folder.appendingPathComponent("paste.csv"), source = "标题,值\n甲,乙"
        try Data(source.utf8).write(to: url)
        var text = source
        let session = try await open(url, text: source) { text = $0 }
        let shown = try await run(session, """
        Sheet.grid.select(1, 0, 1, 1);
        const send = (type, value) => {
          const data = new DataTransfer();
          data.setData(type, value);
          window.dispatchEvent(new ClipboardEvent('paste', { clipboardData: data, cancelable: true }));
        };
        send('text/html', '<img>');
        const before = Sheet.copyText();
        send('text/plain', '替换');
        return [before, Sheet.copyText()];
        """) as? [String]
        XCTAssertEqual(shown, ["甲\t乙", "替换\t替换"])
        try await wait { text == "标题,值\n替换,替换" }
    }

    func testBoundaryFindFollowsSheetEditsAndFilters() async throws {
        let url = folder.appendingPathComponent("find.csv"), source = "组,值\nA,目标\nB,目标"
        try Data(source.utf8).write(to: url)
        let session = try await open(url, text: source) { _ in }
        session.find.query = "目标"
        session.showFind()
        try await wait { session.find.count == 2 }
        let counts = try await run(session, """
        Sheet.filter(true); Sheet.grid.events.filter(0, { left: 0, top: 0 });
        const panel = document.querySelector('.filter-panel');
        [...panel.querySelectorAll('label')].find(l => l.textContent.startsWith('B')).querySelector('input').click();
        panel.querySelector('.main').click();
        const hits = () => Sheet.step(1).count, counts = [hits()];
        Sheet.grid.events.edit([[1, 1, '已改']]); counts.push(hits());
        Sheet.filter(false); counts.push(hits());
        return counts;
        """) as? [Int]
        XCTAssertEqual(counts, [1, 0, 1])
        try await wait { session.find.count == 1 }
        let book = try await open(try await workbook("find.xlsx"))
        let steps = try await run(book, """
        const count = () => Sheet.step(1).count, counts = [Sheet.find('张三').count];
        Sheet.grid.events.edit([[1, 0, '改名']]); counts.push(count());
        Sheet.undo(); counts.push(count());
        Sheet.redo(); counts.push(count());
        return counts;
        """) as? [Int]
        XCTAssertEqual(steps, [2, 1, 2, 1])
    }

    func testBoundarySheetFindKeepsNearestHitWithoutRescanningTheBook() async throws {
        let rows = [2, 4, 6, 8].map { "<row r=\"\($0)\"><c r=\"A\($0)\" t=\"s\"><v>2</v></c></row>" }.joined()
        let session = try await open(try await workbook("next.xlsx", rows: rows))
        let steps = try await run(session, """
        const grid = Sheet.grid, data = grid.source, text = data.text.bind(data);
        const row = () => grid.selection.r + 1;
        const initial = Sheet.find('张三'), steps = [initial.count, row()];
        let reads = 0;
        data.text = (r, c) => { if (r === 7 && c === 0) reads++; return text(r, c); };
        // 排除正常重绘对可见单元格的取值，只统计搜索。
        const paint = grid.paint; grid.paint = () => {};
        grid.events.edit([[1, 0, '改名']]);
        grid.paint = paint; data.text = text;
        steps.push(reads, row(), Sheet.step(1).count, row());
        grid.events.edit([[3, 0, '改名']]); Sheet.step(-1);
        steps.push(row(), Sheet.grid.source === data ? 0 : 1);
        Sheet.undo(); Sheet.step(1); steps.push(row());
        Sheet.redo(); Sheet.step(1); steps.push(row());
        return steps;
        """) as? [Int]
        // 5 个命中。删掉 A2 后前进到 A4，再删掉 A4 后后退会回绕到第二张表的 A1。
        XCTAssertEqual(steps, [5, 2, 0, 2, 4, 4, 1, 1, 6, 6])
    }

    private func filteredTable(_ source: String = "组,金额\nA,10\nB,20") async throws -> SheetSession {
        let url = folder.appendingPathComponent(UUID().uuidString + ".csv")
        try Data(source.utf8).write(to: url)
        let session = try await open(url, text: source) { _ in }
        _ = try await run(session, """
        Sheet.filter(true); Sheet.grid.events.filter(0, { left: 0, top: 0 });
        const panel = document.querySelector('.filter-panel');
        [...panel.querySelectorAll('label')].find(l => l.querySelector('span').textContent === 'B').querySelector('input').click();
        panel.querySelector('.main').click();
        Sheet.grid.select(1, 0);
        """)
        return session
    }

    func testBoundaryFilteredPasteAndDeleteNeverSelectHeader() async throws {
        let session = try await filteredTable()
        let result = try await run(session, #"""
        const g = Sheet.grid, data = g.source;
        Sheet.paste('B\t99');
        const selected = Sheet.copyText(), csv = Sheet.csv(), hits = Sheet.find('99').count;
        g.editor.dispatchEvent(new KeyboardEvent('keydown', {key:'Delete', bubbles:true, cancelable:true}));
        return [selected, csv, String(hits), ...[0,1,2].map(r => data.text(r,0)+'|'+data.text(r,1))];
        """#) as? [String]
        XCTAssertEqual(result, ["B\t99", "组,金额\r\n", "0", "组|金额", "|", "B|20"])
    }

    func testBoundaryFilteredTabStaysOnEditedRecord() async throws {
        let session = try await filteredTable()
        let result = try await run(session, """
        const g = Sheet.grid, data = g.source;
        function type(text, key) {
          g.begin('type'); g.editor.value = text;
          g.editor.dispatchEvent(new KeyboardEvent('keydown', { key, bubbles:true, cancelable:true }));
        }
        type('B', 'Tab');
        const pos = g.rowOf(g.selection.r) + ',' + g.selection.c;
        type('99', 'Enter');
        return [pos, ...[0,1,2].map(r => data.text(r,0)+'|'+data.text(r,1))];
        """) as? [String]
        XCTAssertEqual(result, ["1,1", "组|金额", "B|99", "B|20"])
        try await wait { session.table?.text == "组,金额\nB,99\nB,20" }
    }

    func testBoundaryFilteredNavigationKeepsOriginalTarget() async throws {
        for action in ["Enter", "ArrowDown", "click", "find"] {
            let session = try await filteredTable("组,姓名\nA,甲\nB,隐藏\nA,乙\nA,丙")
            let result = try await run(session, """
            const g = Sheet.grid, action = '\(action)';
            if (action === 'find') Sheet.find('A');
            g.begin('type'); g.editor.value = 'B';
            if (action === 'click') {
              const rect = g.root.getBoundingClientRect(), el = g.root.querySelector('.x-spreadsheet-overlayer');
              const x = rect.left + 54 + g.cols.offset(1) + 12, y = rect.top + 24 + g.rows.offset(2) + 12;
              for (const type of ['mousedown','mouseup','click']) el.dispatchEvent(new MouseEvent(type,
                {clientX:x,clientY:y,bubbles:true,button:0,detail:1,cancelable:true}));
            } else if (action === 'find') { g.commit(); Sheet.step(1); }
            else g.editor.dispatchEvent(new KeyboardEvent('keydown', {key:action, bubbles:true, cancelable:true}));
            return [g.source.text(g.rowOf(g.selection.r),1), g.view.join(','), g.source.text(2,1)];
            """) as? [String]
            XCTAssertEqual(result, ["乙", "0,3,4", "隐藏"], action)
        }
    }

    func testBoundaryFilteredMultiPastePreservesSourceRows() async throws {
        let session = try await filteredTable("组,姓名\nA,甲\nB,隐藏\nA,乙\nA,丙")
        let result = try await run(session, #"""
        const g = Sheet.grid, data = g.source;
        Sheet.paste('B\t甲1\nA\t乙1');
        const first = Sheet.copyText();
        Sheet.paste('B\t甲2\nB\t乙2');
        const second = Sheet.copyText();
        g.clear();
        return [first, second, ...[0,1,2,3,4].map(r => data.text(r,0)+'|'+data.text(r,1))];
        """#) as? [String]
        XCTAssertEqual(result, ["B\t甲1\nA\t乙1", "B\t甲2\nB\t乙2", "组|姓名", "|", "B|隐藏", "|", "A|丙"])
    }

    func testBoundaryFilteredNarrowSelectionReleasesOtherRows() async throws {
        for selectFirst in [true, false] {
            let session = try await filteredTable("组,名\nA,甲\nB,隐藏\nA,乙\nA,丙")
            let values = try await run(session, """
            const g = Sheet.grid, key = key => g.editor.dispatchEvent(new KeyboardEvent('keydown',{key,bubbles:true,cancelable:true}));
            Sheet.paste('B\\nB');
            if (\(selectFirst)) g.select(1,0);
            g.begin('type'); g.editor.value = 'A'; key('Enter'); key('Tab');
            const selected = Sheet.copyText(); key('Delete');
            return [selected,g.view.join(','),...[1,2,3,4].map(r=>g.source.text(r,1))];
            """) as? [String]
            XCTAssertEqual(values, ["丙", "0,1,4", "甲", "隐藏", "乙", ""])
        }
    }

    func testBoundaryHistoryCommitsBeforeChoosingRedoStack() async throws {
        let session = try await open(try await workbook("editing-history.xlsx"))
        let values = try await run(session, """
        const g = Sheet.grid;
        g.select(1,0);
        const original = Sheet.copyText();
        g.begin('type'); g.editor.value = '第一次';
        Sheet.undo(); const undone = Sheet.copyText() === original;
        Sheet.redo(); const redone = Sheet.copyText();
        Sheet.undo();
        g.begin('type'); g.editor.value = '第二次';
        Sheet.redo(); const changed = Sheet.copyText();
        Sheet.undo(); Sheet.redo();
        return [String(undone), redone, changed, Sheet.copyText()];
        """) as? [String]
        XCTAssertEqual(values, ["true", "第一次", "第二次", "第二次"])
    }

    private func hiddenRowsWorkbook(_ name: String, hidden: Set<Int>) async throws -> URL {
        let rows = (1...6).map { i in
            let flag = hidden.contains(i) ? " hidden=\"1\"" : ""
            return "<row r=\"\(i)\"\(flag)><c r=\"A\(i)\"><v>\(i == 6 ? 2 : 1)</v></c><c r=\"B\(i)\"><v>\(i * 10)</v></c></row>"
        }.joined()
        return try await workbook(name, rows: rows)
    }

    private func filterOutTwo(_ session: SheetSession) async throws {
        _ = try await run(session, """
        Sheet.filter(true); Sheet.grid.events.filter(0, {left:0, top:0});
        const panel = document.querySelector('.filter-panel');
        [...panel.querySelectorAll('label')].find(l=>l.querySelector('span').textContent === '2').querySelector('input').click();
        panel.querySelector('.main').click();
        Sheet.grid.select(1,0);
        """)
    }

    func testBoundaryEnterSkipsHeldAndWorkbookHiddenRows() async throws {
        for key in ["Enter", "ArrowDown"] {
            let url = try await hiddenRowsWorkbook(key + ".xlsx", hidden: [4])
            let session = try await open(url)
            try await filterOutTwo(session)
            let target = try await run(session, """
            const g = Sheet.grid, key = key => g.editor.dispatchEvent(new KeyboardEvent('keydown',{key,bubbles:true,cancelable:true}));
            Sheet.paste('2\\n2'); key('\(key)');
            const target = g.rowOf(g.selection.r); key('Delete'); return target;
            """) as? Int
            XCTAssertEqual(target, 4)
            try await session.save()
            let saved = try await open(url)
            let values = try await run(saved, "return [1,2,3,4,5].map(r=>Sheet.grid.source.text(r,0))") as? [String]
            XCTAssertEqual(values, ["2","2","1","","2"])
        }
    }

    func testBoundaryFilteredPasteSkipsFileHiddenRows() async throws {
        let url = try await hiddenRowsWorkbook("hidden-paste.xlsx", hidden: [3,4])
        let session = try await open(url)
        try await filterOutTwo(session)
        let selected = try await run(session, #"""
        const g = Sheet.grid; g.select(1,1); Sheet.paste('甲\n乙');
        const copy = Sheet.copyText(); g.clear(); return copy;
        """#) as? String
        XCTAssertEqual(selected, "甲\n乙")
        try await session.save()
        let saved = try await open(url)
        let values = try await run(saved, "return [1,2,3,4,5].map(r=>Sheet.grid.source.text(r,1))") as? [String]
        XCTAssertEqual(values, ["","30","40","","60"])
    }

    func testBoundaryEndNavigationStopsAtLastMatchingRecord() async throws {
        for action in ["PageDown", "ArrowDown"] {
            let session = try await filteredTable("组,名\nA,甲\nB,隐\nA,乙\nA,丙\nA,丁")
            let result = try await run(session, """
            const g = Sheet.grid, key = '\(action)';
            Sheet.paste('A\\nA\\nA\\nB');
            g.editor.dispatchEvent(new KeyboardEvent('keydown',{key,metaKey:key==='ArrowDown',bubbles:true,cancelable:true}));
            const target = g.rowOf(g.selection.r); g.clear();
            return [String(target), ...[1,2,3,4,5].map(r=>g.source.text(r,0))];
            """) as? [String]
            XCTAssertEqual(result, ["4","A","B","A","","B"], action)
        }
    }

    func testBoundaryRaggedPasteClearOnlyTouchesWrittenCells() async throws {
        let session = try await filteredTable("组,名\nA,甲\nB,隐\nA,乙\nA,丙")
        let result = try await run(session, #"""
        const g = Sheet.grid;
        Sheet.paste('B\t新甲\nB\nA\t新丙');
        const copy = Sheet.copyText(); Sheet.paste('再填'); g.clear();
        const rows = [1,2,3,4].map(r=>g.source.text(r,0)+'|'+g.source.text(r,1));
        g.select(1,0,3,1); g.clear();
        return [copy, ...rows, g.source.text(3,1)];
        """#) as? [String]
        XCTAssertEqual(result, ["B\t新甲\nB\nA\t新丙", "|", "B|隐", "|乙", "|", ""])
    }

    func testBoundaryRaggedPasteWithShortFirstRowCopiesCompleteMarkdown() async throws {
        let session = try await filteredTable("组,名\nA,甲\nB,隐\nA,乙")
        let values = try await run(session, #"""
        const g = Sheet.grid;
        Sheet.paste('B\nB\t新乙');
        const plain = Sheet.copyText(), markdown = Sheet.copyMarkdown();
        g.clear();
        return [plain, markdown, g.source.text(1,1), g.source.text(2,1), g.source.text(3,1)];
        """#) as? [String]
        XCTAssertEqual(values, ["B\nB\t新乙", "| B |  |\n| --- | --- |\n| B | 新乙 |\n", "甲", "隐", ""])
    }

    func testBoundaryFilteredUndoKeepsLaterSelection() async throws {
        let source = "组,姓名\nA,甲\nB,隐藏\nA,乙\nA,丙"
        let session = try await filteredTable(source)
        _ = try await run(session, """
        const g = Sheet.grid;
        Sheet.paste('B');
        g.select(2, 1);
        """)
        try await wait { session.selection.range == "B4" && session.table?.fields(1).first == "B" }
        session.sync(source)
        try await wait { try await self.run(session, "return Sheet.grid.source.text(1,0)") as? String == "A" }
        let result = try await run(session, """
        const g = Sheet.grid;
        Sheet.paste('改乙');
        return [1,2,3,4].map(r => g.source.text(r,1));
        """) as? [String]
        XCTAssertEqual(result, ["甲", "隐藏", "改乙", "丙"])
    }

    func testBoundaryFindDuringFilteredInputCommitsToOriginalRow() async throws {
        for action in ["step", "find", "select", "filter"] {
            let session = try await filteredTable("组,姓名\nB,隐藏\nA,甲\nA,乙\nA,丙")
            let result = try await run(session, """
            const g = Sheet.grid, action = '\(action)';
            Sheet.find('乙'); g.select(1,0);
            g.begin('type'); g.editor.value = 'B';
            g.editor.dispatchEvent(new KeyboardEvent('keydown', {key:'Tab', bubbles:true, cancelable:true}));
            g.begin('type'); g.editor.value = '新甲';
            if (action === 'step') Sheet.step(1);
            if (action === 'find') Sheet.find('乙');
            if (action === 'select') g.select(2,1);
            if (action === 'filter') Sheet.filter(false);
            g.commit();
            return [0,1,2,3,4].map(r => g.source.text(r,1));
            """) as? [String]
            XCTAssertEqual(result, ["姓名", "隐藏", "新甲", "乙", "丙"], action)
        }
    }

    func testBoundaryFilteredFindWhileTypingSurvivesWorkbookSave() async throws {
        let rows = (1...5).map { i in
            let group = i == 3 ? 2 : 1
            return "<row r=\"\(i)\"><c r=\"A\(i)\"><v>\(group)</v></c><c r=\"B\(i)\"><v>\(i * 10)</v></c></row>"
        }.joined()
        let url = try await workbook("editing-find.xlsx", rows: rows)
        let session = try await open(url)
        _ = try await run(session, """
        const g = Sheet.grid;
        Sheet.filter(true); g.events.filter(0, {left:0, top:0});
        const panel = document.querySelector('.filter-panel');
        [...panel.querySelectorAll('label')].find(l=>l.querySelector('span').textContent === '2').querySelector('input').click();
        panel.querySelector('.main').click();
        Sheet.find('40'); g.select(1,0);
        g.begin('type'); g.editor.value = '2';
        g.editor.dispatchEvent(new KeyboardEvent('keydown', {key:'Tab', bubbles:true, cancelable:true}));
        g.begin('type'); g.editor.value = '99';
        Sheet.step(1); g.commit();
        """)
        try await session.save()
        let reloaded = try await open(url)
        let values = try await run(reloaded, "return [1,2,3,4].map(row=>Sheet.grid.source.text(row,1))") as? [String]
        XCTAssertEqual(values, ["99", "30", "40", "50"])
    }

    func testBoundaryCrossSheetUndoWithHiddenTargetKeepsSelection() async throws {
        let rows = (1...5).map { i in
            let group = i == 2 ? 2 : 1
            return "<row r=\"\(i)\"><c r=\"A\(i)\"><v>\(group)</v></c><c r=\"B\(i)\"><v>\(i * 10)</v></c></row>"
        }.joined()
        let session = try await open(try await workbook("undo-across.xlsx", rows: rows))
        let result = try await run(session, #"""
        const g = Sheet.grid;
        g.select(1,0);
        Sheet.paste('3\n3');
        Sheet.filter(true); g.events.filter(0, { left:0, top:0 });
        const panel = document.querySelector('.filter-panel');
        [...panel.querySelectorAll('label')].find(l=>l.querySelector('span').textContent === '3').querySelector('input').click();
        panel.querySelector('.main').click();
        g.select(g.view.indexOf(4),1); Sheet.show(1); Sheet.undo();
        const selected = Sheet.copyText();
        g.clear();
        return [selected, g.source.text(3,1), g.source.text(4,1)];
        """#) as? [String]
        XCTAssertEqual(result, ["50", "40", ""])
    }

    func testBoundaryHiddenFirstUndoDoesNotRetainUnselectedRows() async throws {
        let rows = [1, 2, 2, 2, 1].enumerated().map { index, value in
            "<row r=\"\(index + 1)\"><c r=\"A\(index + 1)\"><v>\(value)</v></c></row>"
        }.joined()
        let session = try await open(try await workbook("hidden-first.xlsx", rows: rows))
        let result = try await run(session, #"""
        const g = Sheet.grid;
        g.select(1,0); Sheet.paste('3\n1');
        Sheet.filter(true); g.events.filter(0, {left:0, top:0});
        const panel = document.querySelector('.filter-panel');
        panel.querySelector('input[type=search]').value = '1';
        panel.querySelector('.main').click();
        const before = g.view.join(',');
        g.select(g.view.indexOf(4),0); Sheet.show(1); Sheet.undo();
        return [before, g.view.join(','), String(g.rowOf(g.selection.r)), Sheet.csv()];
        """#) as? [String]
        XCTAssertEqual(result, ["0,2,4", "0,4", "4", "1\r\n1\r\n"])
    }

    func testBoundaryRejectedPasteDoesNotSelectUnchangedCells() async throws {
        let made = try await OfficePage.open("sheet.html").call("""
        const wb = XLSX.utils.book_new();
        XLSX.utils.book_append_sheet(wb, XLSX.utils.aoa_to_sheet([['甲', '乙']]), '数据');
        return XLSX.write(wb, {type:'binary', bookType:'biff8', bookSST:true});
        """) as? String
        let url = folder.appendingPathComponent("rejected.xls")
        try XCTUnwrap(made?.data(using: .isoLatin1)).write(to: url)
        let session = try await open(url)
        let result = try await run(session, #"""
        const g = Sheet.grid;
        g.select(0,0); Sheet.paste('新\t'+'长'.repeat(32768));
        const selected = Sheet.copyText(); g.clear();
        return [selected, g.source.text(0, 0), g.source.text(0, 1)];
        """#) as? [String]
        XCTAssertEqual(result, ["甲", "", "乙"])
    }

    func testBoundaryClearingFilterKeepsOriginalRecord() async throws {
        let session = try await filteredTable("组,名\nA,甲\nA,乙\nB,隐藏")
        let values = try await run(session, """
        const g = Sheet.grid, key = key => g.editor.dispatchEvent(new KeyboardEvent('keydown',{key,bubbles:true,cancelable:true}));
        g.begin('type'); g.editor.value = 'B'; key('Enter'); key('Tab');
        const before = Sheet.copyText();
        Sheet.filter(false);
        const after = Sheet.copyText(); key('Delete');
        return [before,after,...[1,2,3].map(r=>g.source.text(r,1))];
        """) as? [String]
        XCTAssertEqual(values, ["乙", "乙", "甲", "", "隐藏"])
    }

    func testBoundaryReverseSelectionUndoThenWidePaste() async throws {
        let session = try await filteredTable("组,名\nA,甲\nA,乙\nB,隐藏\nA,丙")
        let values = try await run(session, #"""
        const g = Sheet.grid;
        g.select(2,0); g.move(-1,0,true);
        Sheet.patch({from:1, count:1, rows:['B\x1f甲'], columns:2});
        const before = Sheet.copyText();
        Sheet.paste("A\t乙改\t备注");
        const after = Sheet.copyText(); g.clear();
        return [before, after, ...[1,2,3,4].map(r=>g.source.text(r,1))];
        """#) as? [String]
        XCTAssertEqual(values, ["A", "A\t乙改\t备注", "甲", "", "隐藏", "丙"])
    }

    func testBoundaryClearingFilterDoesNotExpandAcrossHiddenRecords() async throws {
        let session = try await filteredTable("组,名\nA,甲\nB,隐藏\nA,乙")
        let result = try await run(session, """
        const g = Sheet.grid;
        g.select(2,1,1,1); Sheet.filter(false); g.clear();
        return [1,2,3].map(r=>g.source.text(r,1));
        """) as? [String]
        XCTAssertEqual(result, ["甲", "隐藏", ""])
    }

    func testBoundaryUndoOnFilteredColumnRestoresCrossSheetMatch() async throws {
        let rows = """
        <row r="1"><c r="A1" t="s"><v>0</v></c></row>
        <row r="2"><c r="A2"><v>1</v></c></row>
        <row r="3"><c r="A3"><v>2</v></c><c r="B3"><v>98765</v></c></row>
        <row r="4"><c r="A4"><v>2</v></c></row>
        """
        let session = try await open(try await workbook("filtered.xlsx", rows: rows))
        let counts = try await run(session, """
        Sheet.grid.events.edit([[2, 0, '1']]);
        Sheet.filter(true); Sheet.grid.events.filter(0, { left: 0, top: 0 });
        const panel = document.querySelector('.filter-panel');
        [...panel.querySelectorAll('label')].find(l => l.querySelector('span').textContent === '1').querySelector('input').click();
        panel.querySelector('.main').click();
        const counts = [Sheet.find('98765').count];
        Sheet.undo(); counts.push(Sheet.grid.view.includes(2) ? 1 : 0);
        Sheet.show(1); counts.push(Sheet.find('98765').count);
        Sheet.redo(); counts.push(Sheet.find('98765').count);
        Sheet.undo(); Sheet.grid.events.edit([[2, 0, '1']]); counts.push(Sheet.find('98765').count);
        return counts;
        """) as? [Int]
        XCTAssertEqual(counts, [0, 1, 1, 0, 0])
    }

    func testSuspendRestoresSheetAndScroll() async throws {
        let rows = (1...400).map { "<row r=\"\($0)\"><c r=\"A\($0)\"><v>\($0)</v></c></row>" }.joined()
        let session = try await open(try await workbook("s.xlsx", rows: rows))
        _ = try await run(session, "Sheet.show(1); Sheet.show(0); Sheet.grid.select(200, 0); Sheet.grid.scrollTo(0, 3000)")
        try await wait { session.selection.range == "A201" }
        XCTAssertTrue(session.canSuspend)
        weak var web = session.canvas.web
        session.suspend()
        XCTAssertTrue(session.isSuspended)
        try await wait { web == nil }
        session.resume()
        try await wait { session.phase == .ready && !session.isSuspended }
        let state = try await run(session, "return [Sheet.grid.scroll.y, Sheet.grid.selection.r]") as? [Int]
        XCTAssertEqual(state, [3000, 200])
    }

    func testPageIsOfflineAndRunsNoForeignScript() async throws {
        let page = try await OfficePage.open("sheet.html")
        let result = try await page.call("""
        const blocked = async (work) => { try { await work(); return false; } catch { return true; } };
        const image = await new Promise((done) => { const i = new Image(); i.onload = () => done(false); i.onerror = () => done(true); i.src = 'https://example.com/a.png'; });
        const link = document.createElement('div'); link.innerHTML = '<img src="x:y" onerror="window.hacked = 1">'; document.body.append(link);
        const inline = document.createElement('script'); inline.textContent = 'window.hacked = 1'; document.body.append(inline);
        await new Promise((done) => { const c = new MessageChannel(); c.port1.onmessage = done; c.port2.postMessage(0); });
        return [await blocked(() => fetch('https://example.com')), image, await blocked(async () => new Function('return 1')()), window.hacked === undefined];
        """) as? [Bool]
        XCTAssertEqual(result, [true, true, true, true])
    }

    /// 只运行自带目录里的脚本，同一协议下其他地址给出的脚本也不行
    func testOnlyBundledScriptsRun() async throws {
        let page = try await OfficePage.open("sheet.html")
        let token = page.files.register(.provider { _ in (Data("window.hacked = 1".utf8), "text/javascript") })
        let result = try await page.call("""
        const load = (src) => new Promise((done) => { const s = document.createElement('script'); s.src = src; s.onload = () => done(true); s.onerror = () => done(false); document.head.append(s); });
        return [await load('markdown.js'), typeof window.toMarkdown === 'function', await load(foreign), window.hacked === undefined];
        """, ["foreign": FileSchemeHandler.url(token, "a.js").absoluteString]) as? [Bool]
        XCTAssertEqual(result, [true, true, false, true])
        XCTAssertFalse(OfficePage.policy.contains(" file:"))
        XCTAssertFalse(OfficePage.policy.contains("unsafe-eval"))
        XCTAssertEqual(OfficePage.policy.components(separatedBy: "script-src").count, 2)
    }
}
