import WebKit
import XCTest
@testable import MarkPeak

@MainActor
final class ExportTests: WebScriptTestCase {
    func testExportedPageIsSelfContainedInBothModes() async throws {
        let manager = FileManager.default
        let directory = manager.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try manager.createDirectory(at: directory, withIntermediateDirectories: false)
        defer { try? manager.removeItem(at: directory) }
        _ = NSApplication.shared
        for mode in MarkdownSession.Mode.allCases {
            let session = MarkdownSession(templateURL: Self.template)
            session.mode = mode
            session.attach(fileURL: directory.appendingPathComponent("文稿.md"), markdown: """
                # 标题

                公式 $E=mc^2$ 与 [其他](./other.md) ![缺图](img/none.png)

                <video src="a.mp4"></video>

                ```mermaid
                graph TD
                A-->B
                ```

                - [ ] 任务
                """)
            for _ in 0..<150 {
                if (try? await session.webView.evaluateJavaScript("document.querySelectorAll('#content > *').length > 3")) as? Bool == true { break }
                try await Task.sleep(nanoseconds: 20_000_000)
            }
            let output = directory.appendingPathComponent("\(mode.rawValue).html")
            let saved = expectation(description: "导出 \(mode.title)")
            session.writeHTML(to: output) { error in
                XCTAssertNil(error)
                saved.fulfill()
            }
            await fulfillment(of: [saved], timeout: 20)
            let page = try String(contentsOf: output, encoding: .utf8)
            XCTAssertTrue(page.contains("<title>标题</title>"), mode.title)
            // 公式只有一份 MathML，图表已渲染
            XCTAssertTrue(page.contains("<math"), mode.title)
            XCTAssertFalse(page.contains("katex-html"), mode.title)
            XCTAssertTrue(page.contains("<svg"), mode.title)
            // 相对地址保持原样，不出现本机路径
            XCTAssertTrue(page.contains("href=\"./other.md\""), mode.title)
            XCTAssertTrue(page.contains("src=\"a.mp4\""), mode.title)
            XCTAssertTrue(page.contains("src=\"img/none.png\""), mode.title)
            XCTAssertFalse(page.contains(directory.lastPathComponent), mode.title)
            XCTAssertFalse(page.contains("file://"), mode.title)
            // 编辑用的空段落和属性不进入导出结果
            XCTAssertFalse(page.contains("<p><br></p>"), mode.title)
            XCTAssertFalse(page.contains("data-mp-"), mode.title)
            // 导出不影响正在编辑的页面
            let live = try await session.webView.evaluateJavaScript("document.getElementById('content').textContent.includes('$E=mc^2$')") as? Bool
            XCTAssertEqual(live, mode == .edit, mode.title)
        }
    }
}
