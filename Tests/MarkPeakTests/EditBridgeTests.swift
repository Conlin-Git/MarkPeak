import AppKit
import WebKit
import XCTest
@testable import MarkPeak

@MainActor
final class EditBridgeTests: XCTestCase {
    private let template = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        .appendingPathComponent("Resources/web/index.html")

    private func open(_ text: String) async throws -> MarkdownSession {
        _ = NSApplication.shared
        let session = MarkdownSession(templateURL: template)
        session.mode = .edit
        session.attach(fileURL: nil, markdown: text)
        for _ in 0..<150 {
            let ready = try? await session.webView.evaluateJavaScript("!!document.querySelector('#content[contenteditable]')")
            if ready as? Bool == true { return session }
            try await Task.sleep(nanoseconds: 40_000_000)
        }
        throw NSError(domain: "EditBridgeTests.WKWebView", code: 1)
    }

    private func edit(_ script: String, in session: MarkdownSession) async throws -> String {
        let delivered = expectation(description: "文档接收可视化编辑")
        var value = ""
        session.onEdit = { text in value = text; delivered.fulfill() }
        _ = try await session.webView.evaluateJavaScript(script)
        await fulfillment(of: [delivered], timeout: 5)
        session.onEdit = nil
        return value
    }

    func testUnicodePatchesAndStructuralFallback() async throws {
        let prefix = "---\ntitle: 测试\n---\n\n__Keep Me__\n\n"
        let suffix = "\n\n- [x] unchanged\n"
        let original = prefix + "原文😀" + suffix
        let session = try await open(original)
        var patches = [(String, NSRange, String)]()
        session.applySourcePatch = { patches.append(($0, $1, $2)) }
        let changed = try await edit("document.querySelectorAll('#content > p')[1].firstChild.data = '改文😀'", in: session)
        XCTAssertEqual(changed, prefix + "改文😀" + suffix)
        let emoji = try await edit("document.querySelectorAll('#content > p')[1].firstChild.data = '改文😁'", in: session)
        XCTAssertEqual(emoji, prefix + "改文😁" + suffix)
        XCTAssertEqual(patches.last?.1.length, 2)
        XCTAssertEqual(patches.last?.2, "😁")
        let split = try await edit("""
            const p = document.querySelectorAll('#content > p')[1];
            p.after(Object.assign(document.createElement('p'), { textContent: '新段落' }));
            """, in: session)
        XCTAssertEqual(split, prefix + "改文😁\n\n新段落" + suffix)
        let removed = try await edit("document.querySelectorAll('#content > p')[2].remove()", in: session)
        XCTAssertEqual(removed, emoji)
        let cleared = try await edit("document.querySelectorAll('#content > p')[1].textContent = ''", in: session)
        XCTAssertEqual(cleared, prefix + "- [x] unchanged\n")
        let restored = try await edit("document.querySelectorAll('#content > p')[1].textContent = '恢复'", in: session)
        XCTAssertEqual(restored, prefix + "恢复" + suffix)
        let snap = try await session.webView.evaluateJavaScript("MarkPeak.editSnapshot(1)") as? [String: Any]
        XCTAssertEqual(snap?["markdown"] as? String, restored)
        XCTAssertEqual(snap?["sequence"] as? Int, 6)
    }

    /// DocumentGroup 每次改动都在窗口的撤销记录里留一份全文，只在右侧书写时也不能无限增加
    func testVisualEditsKeepFewUndoSnapshots() async throws {
        final class Snapshot {}
        struct Reference { weak var value: Snapshot? }
        let session = try await open("第一段\n")
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 600, height: 400), styleMask: [.titled], backing: .buffered, defer: true)
        window.contentView = session.webView
        let manager = try XCTUnwrap(session.webView.undoManager)
        manager.groupsByEvent = false
        var snapshots: [Reference] = []
        session.onVersionedEdit = { _, _ in
            let snapshot = Snapshot()
            snapshots.append(Reference(value: snapshot))
            manager.beginUndoGrouping()
            manager.registerUndo(withTarget: window) { _ in _ = snapshot }
            manager.endUndoGrouping()
        }
        for i in 1...45 {
            let text = try await edit("document.querySelector('#content p').textContent = '第 \(i) 次'; 1", in: session)
            XCTAssertEqual(text, "第 \(i) 次\n")
        }
        XCTAssertEqual(snapshots.count, 45)
        XCTAssertEqual(snapshots.filter { $0.value != nil }.count, 20)
        XCTAssertNotNil(snapshots.last?.value)
        // 右侧的撤销用页面自己的记录，仍能回到最初
        for _ in 1...45 { _ = try await session.webView.evaluateJavaScript("MarkPeak.undo(); 1") }
        let source = try await session.webView.evaluateJavaScript("MarkPeak.editSnapshot(1).markdown") as? String
        XCTAssertEqual(source, "第一段\n")
    }

    func testLateDeliveryAndModeSwitch() async throws {
        let session = try await open("第一行\n")
        XCTAssertFalse(session.sourceVisible)
        XCTAssertFalse(session.sourcePaneOpen)
        let changed = try await edit("""
            document.querySelector('#content p').textContent = '最后一次修改';
            MarkPeak.setMode(false);
            """, in: session)
        XCTAssertEqual(changed, "最后一次修改\n")
        let snapshot = try await session.webView.evaluateJavaScript("MarkPeak.editSnapshot(1)") as? [String: Any]
        XCTAssertEqual(snapshot?["sequence"] as? Int, 1)
        session.mode = .preview
        session.mode = .edit
        XCTAssertFalse(session.sourceVisible)
        session.toggleSourcePane()
        for _ in 0..<100 where !session.sourceVisible { try await Task.sleep(nanoseconds: 20_000_000) }
        session.mode = .preview
        session.mode = .edit
        XCTAssertTrue(session.sourceVisible)
        // 模拟在下一次 native render 之后才到达的旧消息。
        session.attach(fileURL: URL(fileURLWithPath: "/tmp/MarkPeak-edit-test.md"), markdown: "新版")
        let stale = try await session.webView.evaluateJavaScript("""
            window.webkit.messageHandlers.markpeak.postMessage({
              type: 'edited', revision: 1, sequence: 2, offset: 0, length: 0, replacement: '旧版'
            });
            MarkPeak.editSnapshot(1) === null;
            """) as? Bool
        XCTAssertEqual(stale, true)
        let next = try await edit("document.querySelector('#content p').textContent += '继续'", in: session)
        XCTAssertEqual(next, "新版继续")
    }

    func testDroppedPatchRecoversWithoutOverwritingNewerSource() async throws {
        let session = try await open("ab")
        let bridge = session.webView.configuration.userContentController
        bridge.removeScriptMessageHandler(forName: "markpeak")
        bridge.add(DroppingFirstEdit(session: session), name: "markpeak")
        _ = try await session.webView.evaluateJavaScript("document.querySelector('#content p').textContent = 'A😀b'")
        for _ in 0..<100 {
            if (try await session.webView.evaluateJavaScript("MarkPeak.editSnapshot(1).sequence") as? Int) == 1 { break }
            try await Task.sleep(nanoseconds: 20_000_000)
        }
        let recovered = try await edit("document.querySelector('#content p').textContent += 'c'", in: session)
        XCTAssertEqual(recovered, "A😀bc")
        let continued = try await edit("document.querySelector('#content p').textContent += 'd'", in: session)
        XCTAssertEqual(continued, "A😀bcd")

        session.update(markdown: "e\u{301}ab")
        for _ in 0..<100 {
            if (try await session.webView.evaluateJavaScript("MarkPeak.editSnapshot(2) !== null") as? Bool) == true { break }
            try await Task.sleep(nanoseconds: 20_000_000)
        }
        session.update(markdown: "éab")
        for _ in 0..<100 {
            if (try await session.webView.evaluateJavaScript("MarkPeak.editSnapshot(3) !== null") as? Bool) == true { break }
            try await Task.sleep(nanoseconds: 20_000_000)
        }
        let updated = try await edit("document.querySelector('#content p').firstChild.replaceData(1, 1, 'X')", in: session)
        XCTAssertEqual(Array(updated.utf8), Array("éXb".utf8))
    }
}

@MainActor
private final class DroppingFirstEdit: NSObject, WKScriptMessageHandler {
    weak var session: MarkdownSession?
    init(session: MarkdownSession) { self.session = session }
    func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage) {
        if let body = message.body as? [String: Any], body["type"] as? String == "edited", body["sequence"] as? Int == 1,
           body["revision"] as? Int == 1 { return }
        session?.handleMessage(message.body)
    }
}
