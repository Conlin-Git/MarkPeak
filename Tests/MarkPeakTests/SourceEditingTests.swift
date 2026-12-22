import AppKit
import os
import XCTest
@testable import MarkPeak

/// 源码面板的查找替换，以及带 CRLF 换行的格式操作。
@MainActor
final class SourceEditingTests: XCTestCase {
    private func source(_ text: String) -> (DocumentSession, MarkPeakTextView) {
        _ = NSApplication.shared
        let session = DocumentSession(templateURL: nil)
        let view = MarkPeakTextView(frame: NSRect(x: 0, y: 0, width: 400, height: 300))
        view.string = text
        view.sourceIndex.rebuild(text as NSString)
        session.editor = view
        session.mode = .edit
        if !session.sourceVisible { session.toggleSourcePane() }
        return (session, view)
    }

    private func settle(_ session: DocumentSession) async throws {
        try await Task.sleep(for: .milliseconds(200))
        for _ in 0..<200 where session.findSearching { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertFalse(session.findSearching)
    }

    func testReplaceMovesOnWhenReplacementContainsQuery() async throws {
        let (session, view) = source("foo 1 foo 2 foo 3")
        let coordinator = EditorView(text: .constant(""), session: session).makeCoordinator()
        coordinator.textView = view
        view.textStorage?.delegate = coordinator
        view.delegate = coordinator
        session.showFind()
        session.findQuery = "foo"
        try await settle(session)
        for expected in ["foobar 1 foo 2 foo 3", "foobar 1 foobar 2 foo 3", "foobar 1 foobar 2 foobar 3"] {
            session.replaceFound(with: "foobar", all: false)
            XCTAssertEqual(view.string, expected)
            try await settle(session)
        }
        view.setSelectedRange(NSRange(location: 4, length: 0))
        session.replaceFound(with: "x", all: true)
        try await settle(session)
        XCTAssertEqual(view.string, "xbar 1 xbar 2 xbar 3")
        XCTAssertLessThan(view.selectedRange().location, view.string.utf16.count, "光标不应跳到文末")
    }

    func testRegularExpressionsMatchByLineAndSkipEmptyMatches() async throws {
        for (text, query, count, replaced) in [
            ("- a\n- b\n- c", "^- ", 3, "#a\n#b\n#c"), ("aaab", "^a", 1, "#aab"), ("foo\nbar\nzoo", "o$", 2, "fo#\nbar\nzo#"),
            ("baaa ca", "a*", 2, "b# c#"), ("Ab ab", "AB", 2, "# #"), ("a.b", "a.b", 1, "#"),
        ] {
            let (session, view) = source(text)
            session.search.regex = true
            session.showFind()
            session.findQuery = query
            try await settle(session)
            XCTAssertEqual(session.findCount, count, query)
            session.replaceFound(with: "#", all: true)
            try await settle(session)
            XCTAssertEqual(view.string, replaced, query)
        }
        // 替换内容按普通文本处理
        let (session, view) = source("a1 a2")
        session.search.regex = true
        session.showFind()
        session.findQuery = "a(\\d)"
        try await settle(session)
        session.replaceFound(with: "$1\\n", all: true)
        try await settle(session)
        XCTAssertEqual(view.string, "$1\\n $1\\n")
    }

    func testRunawayRegularExpressionStopsWhenCancelled() async throws {
        let text = "开头\n" + String(repeating: "a", count: 40) + "b\n结尾"
        let finished = OSAllocatedUnfairLock(initialState: false)
        let search = Task.detached {
            _ = DocumentSession.matches(of: "(a+)+$", in: text, options: [.regularExpression])
            finished.withLock { $0 = true }
        }
        try await Task.sleep(for: .milliseconds(300))
        XCTAssertFalse(finished.withLock { $0 }, "这条正则应当长时间没有结果")
        search.cancel()
        for _ in 0..<100 where !finished.withLock({ $0 }) { try await Task.sleep(for: .milliseconds(30)) }
        XCTAssertTrue(finished.withLock { $0 }, "取消后仍在运行")
    }

    func testFormattingWithWindowsLineBreaks() {
        func format(_ text: String, _ selection: NSRange, _ command: String) -> String {
            let (_, view) = source(text)
            view.setSelectedRange(selection)
            SourceFormatter.apply(command, in: view)
            return view.string
        }
        let caret = NSRange(location: 1, length: 0)
        XCTAssertEqual(format("abc\r\nnext\r\n", caret, "codeblock"), "```\nabc\n```\r\nnext\r\n")
        XCTAssertEqual(format("one\r\ntwo\r\nend", NSRange(location: 0, length: 10), "bold"), "**one**\r\n**two**\r\nend")
        XCTAssertEqual(format("abc\r\nnext", caret, "h2"), "## abc\r\nnext")
        XCTAssertEqual(format("abc\r\nnext", caret, "hr"), "abc\n\n---\n\r\nnext")
        XCTAssertEqual(format("abc\nnext\n", caret, "codeblock"), "```\nabc\n```\nnext\n")
    }

    func testTabIndentsTheWholeListItem() {
        func tab(_ text: String, at location: Int) -> (String, NSRange) {
            let (_, view) = source(text)
            view.setSelectedRange(NSRange(location: location, length: 0))
            view.insertTab(nil)
            return (view.string, view.selectedRange())
        }
        XCTAssertEqual(tab("- a\n- ", at: 6).0, "- a\n    - ")
        XCTAssertEqual(tab("- a\n- ", at: 6).1, NSRange(location: 10, length: 0))
        XCTAssertEqual(tab("1. a\n2. bc", at: 9).0, "1. a\n    2. bc")
        XCTAssertEqual(tab("正文", at: 1).0, "正    文")
        XCTAssertEqual(tab("```\n- a\n```", at: 6).0, "```\n-     a\n```")
    }
}
