import AppKit
import SwiftUI
import WebKit
import XCTest
@testable import MarkPeak

@MainActor
private final class WindowDocument: ObservableObject {
    @Published var value = EditableTextDocument()
}

private struct WindowEditor: View {
    @ObservedObject var document: WindowDocument
    let session: MarkdownSession
    var body: some View { MarkdownView(document: $document.value, fileURL: nil, session: session) }
}

@MainActor
final class EditorWindowTests: XCTestCase {
    private func waitFor(_ label: String, _ check: () async throws -> Bool) async throws {
        for _ in 0..<100 {
            if (try? await check()) == true { return }
            try await Task.sleep(nanoseconds: 30_000_000)
        }
        throw NSError(domain: "EditorWindowTests", code: 1, userInfo: [NSLocalizedDescriptionKey: label])
    }

    func testNewDocumentFocusCompositionAndHiddenPane() async throws {
        _ = NSApplication.shared
        let template = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Resources/web/index.html")
        let session = MarkdownSession(templateURL: template)
        let model = WindowDocument()
        let host = NSHostingView(rootView: WindowEditor(document: model, session: session))
        let window = NSWindow(contentRect: NSRect(x: -4000, y: 0, width: 1000, height: 700),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.contentView = host
        window.orderBack(nil)
        defer { window.orderOut(nil) }

        try await waitFor("新文档应聚焦全宽正文") {
            try await session.webView.evaluateJavaScript("document.activeElement === document.querySelector('#content[contenteditable]')") as? Bool == true
        }
        XCTAssertEqual(session.mode, .edit)
        XCTAssertFalse(session.sourcePaneOpen)
        XCTAssertNil(session.editor)
        _ = try await session.webView.evaluateJavaScript("document.execCommand('insertText', false, '第一句')")
        try await waitFor("全宽输入写回") { model.value.text == "第一句\n" }
        _ = try await session.webView.evaluateJavaScript("document.execCommand('undo')")
        try await waitFor("全宽编辑撤销") { model.value.text.isEmpty }
        _ = try await session.webView.evaluateJavaScript("document.execCommand('redo')")
        try await waitFor("全宽编辑重做") { model.value.text == "第一句\n" }

        session.toggleSourcePane()
        try await waitFor("展开源码编辑器") { session.editor?.string == model.value.text }
        let editor = try XCTUnwrap(session.editor)
        let end = NSRange(location: (editor.string as NSString).length, length: 0)
        editor.setSelectedRange(end)
        editor.setMarkedText("zhong", selectedRange: NSRange(location: 5, length: 0),
                             replacementRange: NSRange(location: NSNotFound, length: 0))
        XCTAssertTrue(editor.hasMarkedText())
        editor.insertText("中文", replacementRange: NSRange(location: NSNotFound, length: 0))
        XCTAssertFalse(editor.hasMarkedText())
        try await waitFor("源码输入法提交") { model.value.text == "第一句\n中文" }
        try await waitFor("右侧刷新") {
            try await session.webView.evaluateJavaScript("document.querySelector('#content').textContent.includes('中文')") as? Bool == true
        }

        session.toggleSourcePane()
        let prior = editor.string
        _ = try await session.webView.evaluateJavaScript("document.querySelector('#content > p').textContent = '全宽修改'")
        try await waitFor("隐藏时正文写回") { model.value.text == "全宽修改" }
        XCTAssertEqual(editor.string, prior)
        session.toggleSourcePane()
        try await waitFor("重复展开应追平隐藏时的编辑") { editor.string == model.value.text }
        XCTAssertTrue(session.editor === editor)
        session.toggleSourcePane()
        try await waitFor("收起源码后焦点回到正文") { editor.window?.firstResponder !== editor }
        _ = try await session.webView.evaluateJavaScript("document.querySelector('#content p').textContent += '右'")
        session.toggleSourcePane()
        try await waitFor("切换源码后可继续输入") { editor.window?.firstResponder === editor }
        editor.insertText("左", replacementRange: NSRange(location: (editor.string as NSString).length, length: 0))
        try await waitFor("快速交接时两侧编辑都应写入文档") { model.value.text == "全宽修改右左" }
        session.mode = .preview
        session.mode = .edit
        XCTAssertTrue(session.sourceVisible)
    }
}
