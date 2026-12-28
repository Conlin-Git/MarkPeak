import AppKit
import SwiftUI
import XCTest
@testable import MarkPeak

/// 纯文本编辑器：大文件按键不卡，同时撤销、输入法、行号、字体和 JSON 提示保持原样
final class PlainTextTests: XCTestCase {
    private final class Model: ObservableObject { @Published var text: String; init(_ text: String) { self.text = text } }
    private struct Host: View {
        @ObservedObject var model: Model
        let session: PlainTextSession
        var body: some View { PlainTextCanvas(text: Binding(get: { model.text }, set: { model.text = $0 }), session: session) }
    }

    /// 放在不显示的窗口里的真实编辑器
    @MainActor private final class Bench {
        let model: Model, session: PlainTextSession, window: NSWindow
        var view: PlainTextEditor { session.textView! }
        init(_ text: String, _ name: String = "a.txt") {
            model = Model(text)
            session = PlainTextSession(url: URL(fileURLWithPath: "/" + name))
            window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 700, height: 500), styleMask: [.titled], backing: .buffered, defer: true)
            window.isReleasedWhenClosed = false
            window.contentView = NSHostingView(rootView: Host(model: model, session: session))
            settle()
        }
        func settle() {
            window.contentView?.layoutSubtreeIfNeeded()
            RunLoop.main.run(until: Date().addingTimeInterval(0.02))
            window.contentView?.layoutSubtreeIfNeeded()
        }
        func type(_ text: String, at location: Int? = nil) {
            view.insertText(text, replacementRange: NSRange(location: location ?? view.selectedRange().location, length: 0))
            settle()
        }
        /// 每段文字实际使用的字体
        var fonts: [String] { PlainTextTests.fonts(view.textStorage!) }
        /// 同样的文字重新打开时的字体
        var fresh: [String] { Bench(view.string).fonts }
    }
    private static func fonts(_ storage: NSTextStorage) -> [String] {
        let all = NSRange(location: 0, length: storage.length)
        storage.ensureAttributesAreFixed(in: all)
        var runs: [String] = []
        storage.enumerateAttribute(.font, in: all) { font, range, _ in
            let name = (font as? NSFont).map { "\($0.fontName) \($0.pointSize)" } ?? "无"
            if let last = runs.last, last.hasPrefix(name + "|") { runs[runs.count - 1] = last + (storage.string as NSString).substring(with: range) } else { runs.append(name + "|" + (storage.string as NSString).substring(with: range)) }
        }
        return runs
    }

    // MARK: 行号

    /// 用系统的行范围和按行枚举作对照，单独的 CR 和 Unicode 行分隔符也能开始新行。
    private func reference(_ location: Int, _ text: NSString) -> (Int, Int) {
        let start = text.lineRange(for: NSRange(location: min(location, text.length), length: 0)).location
        let head = text.substring(to: start) as NSString
        var count = 1
        head.enumerateSubstrings(in: NSRange(location: 0, length: head.length), options: [.byLines, .substringNotRequired]) { _, _, _, _ in count += 1 }
        return (count, start)
    }

    func testCursorLineMatchesTheSystemLineBreaks() {
        let pieces = ["a", "字", "\n", "\n", "\r\n", "\r", "\u{2028}", "\u{2029}", "\u{85}", "\u{0B}", "\u{0C}", " ", "😀", "x\n"]
        var seed = 7
        func next(_ limit: Int) -> Int { seed = (seed * 1_103_515_245 + 12_345) % 2_147_483_648; return seed / 65_536 % limit }
        for _ in 0..<300 {
            let text = (0..<next(14)).map { _ in pieces[next(pieces.count)] }.joined() as NSString
            for location in 0...text.length + 1 {
                let found = PlainTextSession.line(at: min(location, text.length), in: text), old = reference(location, text)
                XCTAssertEqual([found.line, found.start], [old.0, old.1], "\((text as String).debugDescription) \(location)")
            }
        }
        // 跨过分块的边界
        let long = (String(repeating: "a", count: 16_383) + "\r\n" + String(repeating: "b\n", count: 20_000)) as NSString
        for location in [16_383, 16_384, 16_385, 16_386, 40_000, long.length] {
            let found = PlainTextSession.line(at: location, in: long), old = reference(location, long)
            XCTAssertEqual([found.line, found.start], [old.0, old.1], "\(location)")
        }
    }

    @MainActor func testStatusFollowsTheCursor() {
        let bench = Bench("第一行\nabc\n\n末行")
        for (location, line, column) in [(0, 1, 1), (3, 1, 4), (4, 2, 1), (7, 2, 4), (8, 3, 1), (9, 4, 1), (11, 4, 3)] {
            bench.view.setSelectedRange(NSRange(location: location, length: 0))
            XCTAssertEqual([bench.session.line, bench.session.column], [line, column], "\(location)")
        }
    }

    @MainActor func testBoundaryStatusAndRulerAgreeOnMixedLines() {
        let bench = Bench("甲\r乙\r\n丙\u{2028}丁\u{85}尾\r")
        let text = bench.view.string as NSString
        var starts = [0]
        text.eachLineStart(upTo: text.length) { starts.append($0) }
        XCTAssertEqual(starts, [0, 2, 5, 7, 9, 11])
        for (index, start) in starts.enumerated() {
            bench.view.setSelectedRange(NSRange(location: start, length: 0))
            XCTAssertEqual([bench.session.line, bench.session.column], [index + 1, 1])
        }
    }

    // MARK: 字符串

    @MainActor func testContiguousCopyKeepsEveryByte() {
        typealias C = PlainTextCanvas.Coordinator
        for text in ["", "abc", "中文\n😀e\u{301}\u{0}尾", String(repeating: "长 text 😀\n", count: 5_000)] {
            let copy = C.contiguous(NSTextStorage(string: text).string)
            XCTAssertTrue(copy.isContiguousUTF8 && copy.utf8.elementsEqual(text.utf8))
            XCTAssertTrue(C.same(copy, text) && C.same(NSTextStorage(string: text).string, text))
            XCTAssertFalse(C.same(copy, text + "1"))
        }
        // 不成对的代理字符转成替换符，和原来一样
        let broken = NSString(characters: [0x61, 0xD83D, 0x62], length: 3) as String
        XCTAssertEqual(Array(C.contiguous(broken).utf8), Array(broken.utf8))
        // 看上去一样、写法不同的文字不能算相同
        XCTAssertFalse(C.same("e\u{301}", "\u{e9}"))
    }

    // MARK: 字体

    /// 以汉字开头的文件：刷新界面时不再给全文重设字体，各种编辑之后每个字的字体仍和重新打开时一样
    @MainActor func testFontsStayRightWithoutResettingTheWholeText() {
        let bench = Bench("汉字开头 with English 123\n第二行 abc\n")
        let mono = NSFont.monospacedSystemFont(ofSize: 13, weight: .regular)
        XCTAssertTrue(bench.fonts.contains { $0.hasPrefix(mono.fontName) && $0.contains("with English 123") }, "\(bench.fonts)")
        XCTAssertEqual(bench.fonts, bench.fresh)
        let steps: [(String, () -> Void)] = [
            ("汉字后输入英文", { bench.type("Latin", at: 2) }),
            ("英文后输入汉字", { bench.type("插入汉字", at: 12) }),
            ("接着输入英文", { bench.type("more") }),
            ("开头输入英文", { bench.type("A", at: 0) }),
            ("整篇替换", { bench.view.replaceAll(with: "全新的 content 内容\nnext 行") ; bench.settle() }),
            ("撤销", { bench.view.undoManager?.undo(); bench.settle() }),
            ("重做", { bench.view.undoManager?.redo(); bench.settle() }),
            ("磁盘上改了", { bench.model.text = "外部 change 改动\nplain"; bench.settle() }),
            ("清空后重新输入", { bench.view.replaceAll(with: ""); bench.settle(); bench.type("新字 new 文字") }),
            ("磁盘上清空", { bench.model.text = ""; bench.settle(); bench.type("english 中文 again") }),
        ]
        for (name, step) in steps {
            step()
            XCTAssertEqual(bench.model.text, bench.view.string, name)
            XCTAssertEqual(bench.fonts, bench.fresh, name)
        }
        // 移动光标、输入一个字都不会改动其他文字的属性，几兆的文件才不卡
        bench.model.text = String(repeating: "汉字开头的一行\n", count: 2_000)
        bench.settle()
        var touched: [Int] = []
        let watch = NotificationCenter.default.addObserver(forName: NSTextStorage.didProcessEditingNotification, object: bench.view.textStorage, queue: nil) { touched.append(($0.object as! NSTextStorage).editedRange.length) }
        bench.view.setSelectedRange(NSRange(location: 4_000, length: 0))
        bench.settle()
        bench.type("字")
        XCTAssertEqual(touched, [1])
        NotificationCenter.default.removeObserver(watch)
        bench.session.zoomIn()
        bench.settle()
        XCTAssertTrue(bench.fonts.allSatisfy { $0.contains(" 14.3|") }, "\(bench.fonts.prefix(3))")
        bench.type("缩放 zoom 之后")
        XCTAssertTrue(bench.fonts.allSatisfy { $0.contains(" 14.3|") }, "\(bench.fonts)")
    }

    // MARK: 输入法、撤销和外部改动

    @MainActor func testCompositionUndoAndReload() {
        let bench = Bench("一二三\nabc\n")
        bench.view.setSelectedRange(NSRange(location: 3, length: 0))
        bench.view.setMarkedText("ni", selectedRange: NSRange(location: 2, length: 0), replacementRange: NSRange(location: NSNotFound, length: 0))
        // 组字时界面刷新（比如缩放）不能打断，也不写进文稿
        bench.session.zoomIn()
        bench.settle()
        XCTAssertTrue(bench.view.hasMarkedText())
        XCTAssertEqual(bench.view.string, "一二三ni\nabc\n")
        XCTAssertEqual(bench.model.text, "一二三\nabc\n")
        bench.view.insertText("你", replacementRange: NSRange(location: NSNotFound, length: 0))
        bench.settle()
        XCTAssertEqual(bench.model.text, "一二三你\nabc\n")
        XCTAssertEqual([bench.session.line, bench.session.column], [1, 5])
        bench.view.undoManager?.undo()
        bench.settle()
        XCTAssertEqual(bench.model.text, "一二三\nabc\n")
        XCTAssertEqual(bench.view.string, bench.model.text)
        // 放弃组字
        bench.view.setMarkedText("hao", selectedRange: NSRange(location: 3, length: 0), replacementRange: NSRange(location: NSNotFound, length: 0))
        bench.view.setMarkedText("", selectedRange: NSRange(), replacementRange: NSRange(location: NSNotFound, length: 0))
        bench.settle()
        XCTAssertEqual(bench.view.string, "一二三\nabc\n")
        // 磁盘上改了：换成新内容，光标尽量留在原处，撤销记录清空
        bench.view.setSelectedRange(NSRange(location: 5, length: 0))
        bench.model.text = "e\u{301}二三\nabc\n"
        bench.settle()
        XCTAssertTrue(bench.view.string.utf8.elementsEqual("e\u{301}二三\nabc\n".utf8))
        XCTAssertEqual(bench.view.selectedRange().location, 5)
        XCTAssertEqual(bench.view.undoManager?.canUndo, false)
        // 只是组合写法不同也要换
        bench.model.text = "\u{e9}二三\nabc\n"
        bench.settle()
        XCTAssertTrue(bench.view.string.utf8.elementsEqual("\u{e9}二三\nabc\n".utf8))
    }

    // MARK: JSON 提示

    func testBoundaryCRAndMixedJSONLineNumbers() {
        XCTAssertEqual(JSONText.check("[\r1,\rwrong]")?.line, 3)
        XCTAssertEqual(JSONText.check("[\r\n1,\r2,\nwrong]")?.line, 4)
        for separator in ["\u{85}", "\u{2028}", "\u{2029}"] {
            XCTAssertEqual(JSONText.check("[\"甲\(separator)乙\",\nwrong]")?.line, 3)
        }
        XCTAssertEqual(JSONText.check("[\"甲\\u2028乙\",\nwrong]")?.line, 2)
    }

    @MainActor func testBoundaryJSONValidationDistinguishesSkippedFromValid() {
        let session = PlainTextSession(url: URL(fileURLWithPath: "/test.json"))
        session.validate("{}")
        XCTAssertTrue(session.jsonValidated)
        XCTAssertNil(session.problem)
        session.validate("[" + String(repeating: " ", count: 2_000_000))
        XCTAssertFalse(session.jsonValidated)
        XCTAssertNil(session.problem)
        session.validate("")
        XCTAssertNotNil(session.problem)
        session.validate("[]")
        XCTAssertTrue(session.jsonValidated)
        XCTAssertNil(session.problem)
    }

    func testBoundaryLogLinesWithCRAndCRLF() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: url) }
        let text = "上不\r第二行\r\n\r末行\n尾巴\r"
        for (encoding, bom): (String.Encoding, [UInt8]) in [
            (.utf8, []), (.utf16LittleEndian, [0xff, 0xfe]), (.utf16BigEndian, [0xfe, 0xff]),
            (.utf32LittleEndian, [0xff, 0xfe, 0, 0]), (.utf32BigEndian, [0, 0, 0xfe, 0xff])
        ] {
            try (Data(bom) + XCTUnwrap(text.data(using: encoding))).write(to: url, options: .atomic)
            let index = LineIndex(url)
            XCTAssertEqual((0..<index.count).map { index.line($0) }, ["上不", "第二行", "", "末行", "尾巴"])
            XCTAssertEqual(index.lines(containing: "末行"), [3])
        }
    }

    func testBoundaryLogEncodingUsesTextAfterASCIIHeader() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: url) }
        for separator in ["\r", "\n", "\r\n"] {
            for value in ["尾行目标", "尾行目标" + String(repeating: "中", count: 40_000)] {
                try XCTUnwrap(("header" + separator + value).data(using: EditableTextDocument.chinese)).write(to: url, options: .atomic)
                let index = LineIndex(url)
                XCTAssertTrue(index.line(1).hasPrefix("尾行目标"))
                XCTAssertEqual(index.lines(containing: "目标"), [1])
            }
        }
        // 64 KiB 的采样边缘落在四字节 UTF-8 字符中间。
        let utf8 = "head\n" + String(repeating: "a", count: 65_528) + "😀\n目标"
        try Data(utf8.utf8).write(to: url, options: .atomic)
        XCTAssertEqual(LineIndex(url).line(2), "目标")
    }

    func testBoundaryLogSampleDoesNotDiscardCompleteChineseCharacters() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: url) }
        for ending in ["中\n", "中", "中\r\n", "中A"] {
            let suffix = try XCTUnwrap(ending.data(using: EditableTextDocument.chinese))
            var bytes = Data(repeating: 65, count: 65_536 - suffix.count)
            bytes += suffix
            bytes += try XCTUnwrap("\n中文目标\n".data(using: EditableTextDocument.chinese))
            try bytes.write(to: url)
            let index = LineIndex(url)
            let row = ending.hasSuffix("\n") || ending.hasSuffix("\r\n") ? 2 : 1
            XCTAssertEqual(index.line(row), "中文目标", ending.debugDescription)
            XCTAssertEqual(index.lines(containing: "目标"), [row])
        }
        for remaining in 1...3 {
            let text = "首" + String(repeating: "x", count: 65_536 - remaining - 3) + "😀\n中文目标"
            try Data(text.utf8).write(to: url)
            XCTAssertEqual(LineIndex(url).line(1), "中文目标")
        }
    }

    func testBoundaryLogEncodingAfterLongASCIIPrefix() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: url) }
        for prefix in [65_536, 131_071, 200_000] {
            for encoding in [EditableTextDocument.chinese, .utf8] {
                let content = String(repeating: "a", count: prefix) + "中\n中文目标\n"
                try XCTUnwrap(content.data(using: encoding)).write(to: url)
                let index = LineIndex(url)
                XCTAssertEqual(index.line(1), "中文目标")
                XCTAssertEqual(index.lines(containing: "目标"), [1])
            }
        }
    }

    func testBoundaryLogSearchRespectsGB18030Characters() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: url) }
        // “中国”中间的两个字节与“泄”相同，四字节字符内部也可能包含 ASCII 数字。
        let text = "header\n中国\r中国泄水\r\n泄\n😀\n😀0123456789"
        let data = try XCTUnwrap(text.data(using: EditableTextDocument.chinese))
        try data.write(to: url, options: .atomic)
        let index = LineIndex(url)
        XCTAssertEqual(index.lines(containing: "泄"), [2, 3])
        XCTAssertEqual(index.lines(containing: "泄", limit: 1), [2])
        XCTAssertEqual(index.lines(containing: "国"), [1, 2])
        XCTAssertEqual(index.lines(containing: "😀"), [4, 5])
        for digit in 0...9 { XCTAssertEqual(index.lines(containing: String(digit)), [5]) }
    }

    @MainActor func testJSONHintFollowsEveryKeyInLargeFiles() {
        let rows = (0..<4_000).map { "  {\"id\": \($0), \"name\": \"名称\"}" }
        let bench = Bench("[\n" + rows.joined(separator: ",\n") + "\n]\n", "big.json")
        XCTAssertNil(bench.session.problem)
        let broken = (bench.view.string as NSString).range(of: "\"id\": 2000,").location
        bench.type("x", at: broken)
        XCTAssertEqual(bench.session.problem, JSONText.Problem(line: 2_002, message: "这里应该是带双引号的键"))
        bench.type("\n", at: 1)
        XCTAssertEqual(bench.session.problem?.line, 2_003)
        bench.view.insertText("", replacementRange: NSRange(location: broken + 1, length: 1))
        bench.settle()
        XCTAssertNil(bench.session.problem)
        // 外部改动
        bench.model.text = "[\n" + rows.joined(separator: ",\n") + "\n"
        bench.settle()
        XCTAssertEqual(bench.session.problem?.message, "方括号没有闭合")
        // 嵌套到上限的内容照常给出结论
        for (depth, message) in [(1_990, "结尾有多余的内容"), (2_500, "嵌套太深")] {
            bench.model.text = String(repeating: "{\"a\":", count: depth) + "1" + String(repeating: "}", count: depth) + " x"
            bench.settle()
            XCTAssertEqual(bench.session.problem?.message, message)
        }
    }

    // MARK: 着色

    private static let script = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("Resources/web/highlight.min.js")

    /// 各种语言遇到特殊字符、残缺语法，分词给出的范围都在文字以内
    func testColourRangesStayInsideTheText() async {
        SyntaxHighlighter.scriptURL = Self.script
        let odd = "let s = \"😀中文\u{0}\r\n未闭合 /* 注释 <a b='c'> {\"k\": 1.5e3, # x\n---\nfunc f(_ x: Int) { return `$x` }\n"
        let broken = odd + (NSString(characters: [0xD83D, 0x22, 0xDE00], length: 3) as String) + "尾"
        var total = 0
        for language in ["swift", "json", "python", "javascript", "typescript", "xml", "css", "bash", "yaml", "ini", "sql", "go", "rust", "java", "c", "cpp", "ruby", "php", "kotlin", "diff", "makefile", "markdown"] {
            for text in ["", odd, broken, String(odd.dropLast(9))] {
                let length = (text as NSString).length
                for span in await SyntaxHighlighter.shared.spans(text, language: language) { total += 1; XCTAssertTrue(span.range.location >= 0 && NSMaxRange(span.range) <= length, "\(language) \(span.range) \(length)") }
            }
        }
        XCTAssertGreaterThan(total, 200)
    }

    /// 颜色算好时文字已经变短或正在组字：不能把旧范围画到新文字上
    @MainActor func testStaleColoursAreDropped() async throws {
        SyntaxHighlighter.scriptURL = Self.script
        let long = (0..<3_000).map { "let value\($0) = \"text\" // note" }.joined(separator: "\n")
        let bench = Bench(long, "a.swift")
        func colored() -> Bool { bench.view.layoutManager?.temporaryAttribute(.foregroundColor, atCharacterIndex: 0, effectiveRange: nil) != nil }
        for round in 0..<4 {
            bench.view.replaceAll(with: long)
            bench.view.setSelectedRange(NSRange(location: 0, length: 0))
            bench.settle()
            try await Task.sleep(for: .milliseconds(170 + round * 15))
            if round % 2 == 0 { bench.view.replaceAll(with: "x") } else { bench.view.setMarkedText("n", selectedRange: NSRange(location: 1, length: 0), replacementRange: NSRange(location: NSNotFound, length: 0)) }
            try await Task.sleep(for: .milliseconds(200))
            if round % 2 == 0 { XCTAssertFalse(colored(), "\(round)") } else { bench.view.insertText("", replacementRange: NSRange(location: NSNotFound, length: 0)) }
        }
        bench.view.replaceAll(with: "let a = 1")
        bench.settle()
        for _ in 0..<200 where !colored() { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertTrue(colored())
    }

    // MARK: 大日志

    /// 日志在看的时候被截断或轮转：仍显示打开时的内容，不崩溃
    @MainActor func testRegressionFindFollowsReloadedDocument() {
        let bench = Bench("before needle")
        bench.session.search.query = "needle"
        bench.session.showFind()
        XCTAssertEqual(bench.session.search.ranges, [NSRange(location: 7, length: 6)])
        bench.model.text = "needle moved"
        bench.settle()
        XCTAssertEqual(bench.session.search.ranges, [NSRange(location: 0, length: 6)])
        bench.model.text = "x"
        bench.settle()
        XCTAssertTrue(bench.session.search.ranges.isEmpty)
    }

    @MainActor func testBoundarySingleRegexReplacementUsesSurroundingText() {
        for (query, replacement) in [(#"(?<=编号-)(\d+)"#, "ID-$1"), (#"^(\d+)|(\d+)"#, "$1ID-$2")] {
            let bench = Bench("😀编号-42\n")
            let session = bench.session
            session.search.regex = true
            session.search.query = query
            session.search.replacement = replacement
            session.showFind()
            XCTAssertEqual(session.search.ranges.count, 1)
            session.replace(all: false)
            bench.settle()
            XCTAssertEqual(bench.model.text, "😀编号-ID-42\n")
            bench.view.undoManager?.undo()
            bench.settle()
            XCTAssertEqual(bench.model.text, "😀编号-42\n")
        }
    }

    func testBoundaryRegexReplaceAllSkipsUnhighlightedEmptyMatches() throws {
        let query = #"\d+|^"#, source = "a12\nb34"
        let ranges = try XCTUnwrap(TextSearch.matches(query, in: source, matchCase: true, regex: true))
        let replaced = try XCTUnwrap(TextSearch.replaceAll(query, with: "X", in: source, matchCase: true, regex: true))
        XCTAssertEqual(ranges.count, 2)
        XCTAssertEqual(replaced.text, "aX\nbX")
        XCTAssertEqual(replaced.count, ranges.count)
        let many = String(repeating: "😀12\n", count: TextSearch.limit + 1)
        let result = try XCTUnwrap(TextSearch.replaceAll(#"(\d+)|^"#, with: "<$1>", in: many, matchCase: true, regex: true))
        XCTAssertEqual(result.count, TextSearch.limit + 1)
        XCTAssertTrue(result.text == String(repeating: "😀<12>\n", count: TextSearch.limit + 1))
    }

    @MainActor func testRegressionSearchDuringIndexing() async throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: url) }
        try Data("first\nneedle\nlast".utf8).write(to: url)
        let session = LargeTextSession(url: url)
        session.query = "needle"
        session.search()
        for _ in 0..<100 where session.hits.isEmpty { try await Task.sleep(for: .milliseconds(20)) }
        XCTAssertEqual(session.hits, [1])
    }

    func testRegressionMissingLogDiffersFromEmptyLog() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        XCTAssertTrue(LineIndex(url).readFailed)
        try Data().write(to: url)
        defer { try? FileManager.default.removeItem(at: url) }
        XCTAssertFalse(LineIndex(url).readFailed)
    }

    func testRegressionLongUnicodeLogLines() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: url) }
        let encodings: [(String.Encoding, [UInt8])] = [
            (.utf8, []), (.utf8, [0xef, 0xbb, 0xbf]),
            (.utf16LittleEndian, [0xff, 0xfe]), (.utf16BigEndian, [0xfe, 0xff]),
            (.utf32LittleEndian, [0xff, 0xfe, 0, 0]), (.utf32BigEndian, [0, 0, 0xfe, 0xff])
        ]
        for (encoding, bom) in encodings {
            let long = String(repeating: "中", count: 6_000)
            let text = "标题上\r\n" + long + "\n目标内容"
            try (Data(bom) + XCTUnwrap(text.data(using: encoding))).write(to: url, options: .atomic)
            let index = LineIndex(url)
            XCTAssertEqual(index.count, 3)
            XCTAssertEqual(index.line(0), "标题上")
            XCTAssertTrue(index.line(1) == String(long.prefix(4_000)))
            XCTAssertEqual(index.lines(containing: "目标"), [2])
        }
    }

    func testLogSurvivesTruncationAndRotation() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("log-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let text = (0..<200_000).map { "第 \($0) 行 \($0 % 1_000 == 0 ? "Error" : "ok")" }.joined(separator: "\n")
        for rotates in [false, true] {
            let url = folder.appendingPathComponent("a.log")
            try Data(text.utf8).write(to: url)
            let index = LineIndex(url)
            if rotates {
                try FileManager.default.moveItem(at: url, to: folder.appendingPathComponent("a.log.1"))
                try Data("新日志\n".utf8).write(to: url)
            } else {
                let handle = try FileHandle(forWritingTo: url)
                try handle.truncate(atOffset: 0)
                try handle.write(contentsOf: Data("重新开始\n".utf8))
                try handle.close()
            }
            XCTAssertEqual(index.count, 200_000)
            XCTAssertEqual(index.line(0), "第 0 行 Error")
            XCTAssertEqual(index.line(199_999), "第 199999 行 ok")
            XCTAssertEqual(index.lines(containing: "error").count, 200)
        }
    }
}
