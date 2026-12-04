import AppKit
import WebKit
import XCTest
@testable import MarkPeak

@MainActor
final class RichTransferTests: XCTestCase {
    func testCopyRepresentationsSelectionAndSelfContainedExport() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: directory) }
        let png = "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAAC0lEQVR4nGNgAAIAAAUAAXpeqz8AAAAASUVORK5CYII="
        try XCTUnwrap(Data(base64Encoded: png)).write(to: directory.appendingPathComponent("image.png"))

        _ = NSApplication.shared
        let template = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("Resources/web/index.html")
        let session = DocumentSession(templateURL: template)
        session.attach(fileURL: directory.appendingPathComponent("document.md"), markdown: "# 标题 & 文档\n\n**选中正文**\n\n![图](image.png)")
        for _ in 0..<150 {
            if (try? await session.webView.evaluateJavaScript("!!document.querySelector('#content strong')")) as? Bool == true { break }
            try await Task.sleep(nanoseconds: 40_000_000)
        }

        let out = directory.appendingPathComponent("page.html")
        let saved = expectation(description: "导出完成")
        session.writeHTML(to: out) { error in
            XCTAssertTrue(Thread.isMainThread)
            XCTAssertNil(error)
            saved.fulfill()
        }
        await fulfillment(of: [saved], timeout: 8)
        let page = try String(contentsOf: out, encoding: .utf8)
        XCTAssertTrue(page.contains("<title>标题 &amp; 文档</title>"))
        XCTAssertTrue(page.contains("data:image/png;base64," + png))
        XCTAssertFalse(page.contains("data-line="))

        let pasteboard = NSPasteboard.withUniqueName()
        defer { pasteboard.releaseGlobally() }
        _ = try await session.webView.evaluateJavaScript("""
            const range = document.createRange();
            range.selectNode(document.querySelector('#content strong'));
            const selection = window.getSelection();
            selection.removeAllRanges();
            selection.addRange(range);
            """)
        session.copyRich(to: pasteboard)
        for _ in 0..<200 {
            if pasteboard.string(forType: .string) != nil { break }
            try await Task.sleep(nanoseconds: 40_000_000)
        }
        XCTAssertEqual(pasteboard.string(forType: .string), "选中正文")
        let html = try XCTUnwrap(pasteboard.string(forType: .html))
        XCTAssertTrue(html.contains("<strong"))
        XCTAssertFalse(html.contains("<img"))
        let rtf = try XCTUnwrap(pasteboard.data(forType: .rtf))
        let rich = try NSAttributedString(data: rtf, options: [.documentType: NSAttributedString.DocumentType.rtf], documentAttributes: nil)
        XCTAssertTrue(rich.string.contains("选中正文"))
    }
}
