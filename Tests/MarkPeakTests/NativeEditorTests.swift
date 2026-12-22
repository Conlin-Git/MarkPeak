import AppKit
import XCTest
import SwiftUI
@testable import MarkPeak

final class NativeEditorTests: XCTestCase {
    /// The full pass is the oracle for dirty ranges, including inherited attributes on inserted text.
    @MainActor func testIncrementalEditsMatchFullStylesAndIndices() {
        let initial = "---\ntitle: 示例\n---\n\n## 标题\n\n正文 **粗体** [link](x)\n\n```js\nconst a = 1;\n```\n\n~~~\nend\n"
        let storage = NSTextStorage(string: initial)
        let index = SourceTextIndex()
        index.rebuild(initial as NSString)
        MarkdownHighlighter.apply(to: storage, fontSize: 14, index: index)
        var seed: UInt64 = 198631
        func pick(_ limit: Int) -> Int {
            seed = seed &* 6364136223846793005 &+ 1
            return Int(seed >> 32) % limit
        }
        let insertions = ["", " abc", "＊", "测", "🙂", "\r", "\n", "\r\n", "\n\n", "```", "~~~\n", "---\n", "...\n", "# ", "~~x~~", "\n````\n"]
        for step in 0..<350 {
            let old = storage.string as NSString
            var from = pick(old.length + 1)
            var to = min(old.length, from + pick(7))
            if from < old.length, CFStringIsSurrogateLowCharacter(old.character(at: from)) { from -= 1 }
            if to < old.length, CFStringIsSurrogateLowCharacter(old.character(at: to)) { to += 1 }
            let before = NSRange(location: from, length: to - from)
            let inserted = insertions[pick(insertions.count)]
            let after = NSRange(location: from, length: inserted.utf16.count)
            storage.replaceCharacters(in: before, with: inserted)
            let text = storage.string as NSString
            let dirty = index.update(text, editedRange: after, delta: after.length - before.length)
            MarkdownHighlighter.apply(to: storage, fontSize: 14, index: index, range: dirty)
            let reference = SourceTextIndex()
            reference.rebuild(text)
            XCTAssertEqual(index.starts, reference.starts, "step \(step)")
            XCTAssertEqual(index.codeStyles, reference.codeStyles, "step \(step)")
            XCTAssertEqual(index.frontStyle, reference.frontStyle, "step \(step)")
            let whole = NSTextStorage(string: text as String)
            MarkdownHighlighter.apply(to: whole, fontSize: 14, index: reference)
            if !storage.isEqual(to: whole) {
                XCTFail("attributes differ on edit \(step) at \(before), inserted \(inserted.debugDescription), dirty \(dirty), text \(text)")
                return
            }
            for pos in Set([0, from, text.length]) {
                XCTAssertEqual(index.fence(at: pos, in: text)?.open, reference.fence(at: pos, in: text)?.open)
                XCTAssertEqual(index.fence(at: pos, in: text)?.close, reference.fence(at: pos, in: text)?.close)
            }
        }
    }

    @MainActor func testAlternativeLineEndingsMatchWholeDocumentRules() {
        for separator in ["\r", "\u{2028}", "\u{2029}", "\u{0085}", "\u{000B}", "\u{000C}"] {
            let prefix = "~~~" + separator
            let storage = NSTextStorage(string: prefix)
            let index = SourceTextIndex()
            index.rebuild(prefix as NSString)
            MarkdownHighlighter.apply(to: storage, fontSize: 14, index: index)
            XCTAssertEqual(index.codeStyles, [NSRange(location: 0, length: storage.length)])
            let pos = storage.length
            storage.replaceCharacters(in: NSRange(location: pos, length: 0), with: "x\n")
            let dirty = index.update(storage.string as NSString, editedRange: NSRange(location: pos, length: 2), delta: 2)
            MarkdownHighlighter.apply(to: storage, fontSize: 14, index: index, range: dirty)
            let full = NSRange(location: 0, length: storage.length)
            XCTAssertEqual(dirty, full)
            XCTAssertEqual(index.codeStyles, [full])
            XCTAssertEqual(storage.attribute(.foregroundColor, at: 0, effectiveRange: nil) as? NSColor, MarkdownHighlighter.fence)
        }
        let text = NSMutableString(string: String(repeating: "line\r\n", count: 100))
        let index = SourceTextIndex()
        index.rebuild(text)
        func replace(_ range: NSRange, with replacement: String) -> NSRange {
            text.replaceCharacters(in: range, with: replacement)
            let new = NSRange(location: range.location, length: replacement.utf16.count)
            return index.update(text, editedRange: new, delta: new.length - range.length)
        }
        XCTAssertLessThan(replace(NSRange(location: 1, length: 1), with: "x").length, 25)
        XCTAssertEqual(replace(NSRange(location: 5, length: 1), with: "").length, text.length)
        XCTAssertEqual(replace(NSRange(location: 5, length: 0), with: "\n").length, text.length)
        XCTAssertLessThan(replace(NSRange(location: 1, length: 1), with: "y").length, 25)
    }

    /// 有特殊换行的文稿里，普通输入只重新着色所在的一段，结果仍与整篇着色一致
    @MainActor func testTypingWithSpecialLineBreaksStaysLocal() {
        let paragraph = "## 标题 `代码`\n\n正文 **粗体** [链接](x) _斜_ ~~删~~\n- [ ] 任务\n\n"
        for separator in ["\r", "\u{2028}", "\u{2029}", "\u{0085}", "\u{000B}", "\u{000C}"] {
            let initial = "---\ntitle: a\n---\n\n第一\(separator)行 [跨\(separator)行](x) *跨\(separator)行*\n\n```\n码\(separator)码\n```\n\n" + String(repeating: paragraph, count: 40)
            let storage = NSTextStorage(string: initial)
            let index = SourceTextIndex()
            index.rebuild(initial as NSString)
            MarkdownHighlighter.apply(to: storage, fontSize: 14, index: index)
            var seed: UInt64 = 77
            func pick(_ limit: Int) -> Int {
                seed = seed &* 6364136223846793005 &+ 1
                return Int(seed >> 32) % limit
            }
            let insertions = ["", "a", "字", "*", "[", "](x)", "`", "~", "🙂", " ", "# ", "\n", separator, "```", "\r"]
            for step in 0..<220 {
                let old = storage.string as NSString
                // 多数改动落在有特殊换行的开头几段
                var from = pick(step % 3 == 0 ? old.length + 1 : min(old.length, 90))
                var to = min(old.length, from + pick(4))
                if from < old.length, CFStringIsSurrogateLowCharacter(old.character(at: from)) { from -= 1 }
                if to < old.length, CFStringIsSurrogateLowCharacter(old.character(at: to)) { to += 1 }
                let inserted = insertions[pick(insertions.count)]
                let after = NSRange(location: from, length: inserted.utf16.count)
                storage.replaceCharacters(in: NSRange(location: from, length: to - from), with: inserted)
                let text = storage.string as NSString
                let dirty = index.update(text, editedRange: after, delta: after.length - (to - from))
                MarkdownHighlighter.apply(to: storage, fontSize: 14, index: index, range: dirty)
                let reference = SourceTextIndex()
                reference.rebuild(text)
                XCTAssertEqual(index.starts, reference.starts)
                XCTAssertEqual(index.codeStyles, reference.codeStyles)
                XCTAssertEqual(index.frontStyle, reference.frontStyle)
                let whole = NSTextStorage(string: text as String)
                MarkdownHighlighter.apply(to: whole, fontSize: 14, index: reference)
                if !storage.isEqual(to: whole) {
                    XCTFail("第 \(step) 步着色不同：\(separator.debugDescription) 插入 \(inserted.debugDescription) 于 \(from)，范围 \(dirty)，文字 \((text as String).prefix(160).debugDescription)")
                    return
                }
            }
            // 紧挨着特殊换行输入，范围只到所在的一段
            let text = NSMutableString(string: initial)
            let local = SourceTextIndex()
            local.rebuild(text)
            for position in [text.range(of: separator).location, text.length - 5] {
                text.insert("字", at: position)
                XCTAssertLessThan(local.update(text, editedRange: NSRange(location: position, length: 1), delta: 1).length, 60, separator.debugDescription)
            }
        }
    }

    func testFenceBoundariesAndLargerCloser() {
        let text = "plain\r\n  ~~~~swift\r\ncode\r\n~~~\r\n~~~~~ \r\nafter\r\n```\nopen" as NSString
        let index = SourceTextIndex()
        index.rebuild(text)
        let block = index.fence(at: text.range(of: "code").location, in: text)
        XCTAssertEqual(block.map { text.substring(with: $0.open) }, "  ~~~~swift\r\n")
        XCTAssertEqual(block?.close.map(text.substring(with:)), "~~~~~ \r\n")
        XCTAssertNil(index.fence(at: text.range(of: "after").location, in: text))
        XCTAssertEqual(index.codeStyles.count, 2)
        XCTAssertEqual(text.substring(with: index.codeStyles[0]), "  ~~~~swift\r\ncode\r\n~~~\r\n~~~~~ ")
        XCTAssertEqual(text.substring(with: index.codeStyles[1]), "```\nopen")
        XCTAssertNotNil(index.fence(at: text.length, in: text))
        XCTAssertNil(index.fence(at: text.length, in: text)?.close)
    }

    @MainActor func testEditingLongerClosersKeepsFollowingTextOutOfCodeStyle() {
        for marker in ["~", "`"] {
            let opening = String(repeating: marker, count: 3)
            let storage = NSTextStorage(string: "\(opening)\nbody\n\(opening)\n**after**")
            let index = SourceTextIndex()
            index.rebuild(storage.string as NSString)
            MarkdownHighlighter.apply(to: storage, fontSize: 14, index: index)
            let closer = (storage.string as NSString).range(of: opening, options: .backwards)
            func edit(length: Int, replacement: String) {
                storage.replaceCharacters(in: NSRange(location: closer.location, length: length), with: replacement)
                let edited = NSRange(location: closer.location, length: replacement.utf16.count)
                let text = storage.string as NSString
                let dirty = index.update(text, editedRange: edited, delta: edited.length - length)
                MarkdownHighlighter.apply(to: storage, fontSize: 14, index: index, range: dirty)
                let position = text.range(of: "after").location
                let closes = replacement.count >= 3
                XCTAssertEqual(index.fence(at: position, in: text) == nil, closes)
                let color = storage.attribute(.foregroundColor, at: position, effectiveRange: nil) as? NSColor
                XCTAssertEqual(color != MarkdownHighlighter.fence, closes)
            }
            edit(length: 3, replacement: opening + marker)
            edit(length: 4, replacement: marker)
            edit(length: 1, replacement: opening)
        }
    }

    func testSmallEditKeepsHighlightLocalAndCrossingLimitRestylesAll() {
        let text = NSMutableString(string: String(repeating: "### title\nplain\n", count: 8000))
        let index = SourceTextIndex()
        index.rebuild(text)
        let pos = text.length / 2
        text.insert("中", at: pos)
        let dirty = index.update(text, editedRange: NSRange(location: pos, length: 1), delta: 1)
        XCTAssertLessThan(dirty.length, 30)
        let count = SourceTextIndex.highlightLimit + 1 - text.length
        text.append(String(repeating: "x", count: count))
        let bigRange = index.update(text, editedRange: NSRange(location: text.length - count, length: count), delta: count)
        XCTAssertEqual(bigRange, NSRange(location: 0, length: text.length))
    }
    @MainActor func testSearchKeepsOffscreenMatchesNavigableAndIgnoresStaleRanges() async throws {
        _ = NSApplication.shared
        let session = DocumentSession(templateURL: nil)
        let scroll = NSScrollView(frame: NSRect(x: 0, y: 0, width: 230, height: 90))
        let view = MarkPeakTextView(frame: NSRect(x: 0, y: 0, width: 230, height: 20_000))
        scroll.documentView = view
        let text = String(repeating: "hit 文本 😀\n", count: 5_000) + "hit last"
        view.string = text
        view.sourceIndex.rebuild(text as NSString)
        session.editor = view
        session.mode = .edit
        if !session.sourceVisible { session.toggleSourcePane() }
        session.showFind()
        session.findQuery = "文本"
        session.findQuery = "hit"
        XCTAssertTrue(session.findSearching)
        try await waitForSearch(in: session)
        XCTAssertEqual(session.findCount, 5_001)
        XCTAssertEqual(session.findIndex, 1)
        let last = (text as NSString).range(of: "hit", options: .backwards)
        let layout = try XCTUnwrap(view.layoutManager)
        XCTAssertNil(layout.temporaryAttribute(.backgroundColor, atCharacterIndex: last.location, effectiveRange: nil))
        session.findPrevious()
        XCTAssertEqual(session.findIndex, 5_001)
        XCTAssertEqual(view.selectedRange(), last)
        session.findPrevious()
        XCTAssertEqual(session.findIndex, 5_000)
        session.findNext()
        XCTAssertEqual(view.selectedRange(), last)

        // Simulate TextKit's synchronous character edit before the deferred search refresh (as during IME).
        view.string = "final"
        view.sourceIndex.rebuild("final")
        view.setSelectedRange(NSRange(location: 5, length: 0))
        session.updateEditorFindHighlights()
        session.findNext()
        XCTAssertEqual(view.selectedRange(), NSRange(location: 5, length: 0))
        session.editorTextDidChange()
        try await waitForSearch(in: session)
        XCTAssertEqual(session.findCount, 0)
        XCTAssertEqual(session.findIndex, 0)
    }

    @MainActor func testNewlineBeforeListContentAndEmptyItem() {
        _ = NSApplication.shared
        let view = MarkPeakTextView(frame: NSRect(x: 0, y: 0, width: 300, height: 200))
        for (text, expected) in [("- hello", "- \n- hello"), ("- \nnext", "\nnext")] {
            view.string = text
            view.setSelectedRange(NSRange(location: 2, length: 0))
            view.insertNewline(nil)
            XCTAssertEqual(view.string, expected)
        }
    }

    @MainActor func testAbortedReplacementReleasesOnlyItsOwnSearch() async throws {
        _ = NSApplication.shared
        let session = DocumentSession(templateURL: nil)
        let view = MarkPeakTextView(frame: NSRect(x: 0, y: 0, width: 300, height: 200))
        view.string = "hit next"
        view.sourceIndex.rebuild(view.string as NSString)
        session.editor = view
        session.mode = .edit
        if !session.sourceVisible { session.toggleSourcePane() }
        session.showFind()
        session.findQuery = "hit"
        try await waitForSearch(in: session)
        session.replaceFound(with: "invalid", all: true)
        XCTAssertTrue(session.findSearching)
        session.editor = nil
        try await waitForSearch(in: session)
        session.editor = view
        session.replaceFound(with: "invalid", all: true)
        session.findQuery = "next"
        try await waitForSearch(in: session)
        XCTAssertEqual(view.string, "hit next")
        XCTAssertEqual(view.selectedRange().location, 4)
    }

    @MainActor private func waitForSearch(in session: DocumentSession) async throws {
        for _ in 0..<200 where session.findSearching {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertFalse(session.findSearching)
    }

    @MainActor func testExternalUpdatePreservesUnicodeAndSelection() {
        _ = NSApplication.shared
        let session = DocumentSession(templateURL: nil)
        let editor = EditorView(text: .constant(""), session: session)
        let coordinator = editor.makeCoordinator()
        let view = MarkPeakTextView(frame: NSRect(x: 0, y: 0, width: 250, height: 150))
        view.string = "🙂文字😀 END"
        view.sourceIndex.rebuild(view.string as NSString)
        view.textStorage?.delegate = coordinator
        coordinator.textView = view
        view.setSelectedRange(NSRange(location: (view.string as NSString).length, length: 0))
        coordinator.applyExternal("🙃文字😁 END")
        XCTAssertEqual(view.string, "🙃文字😁 END")
        XCTAssertEqual(view.selectedRange().location, view.string.utf16.count)
        coordinator.replaceExternal(NSRange(location: 2, length: 2), with: "中文输入")
        XCTAssertEqual(view.string, "🙃中文输入😁 END")
        XCTAssertEqual(view.selectedRange().location, view.string.utf16.count)
    }
}
