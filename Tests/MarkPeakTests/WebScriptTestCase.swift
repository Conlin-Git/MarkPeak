import AppKit
import WebKit
import XCTest

/// 在真实 WKWebView 中加载编辑页，用脚本驱动编辑并检查写回的源码。
@MainActor
class WebScriptTestCase: XCTestCase {
    static let template = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
        .deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("Resources/web/index.html")

    /// 脚本可用的工具：edit(源码, 改动) 返回写回后的源码；touch(文字) 在该文字后输入“改”
    static let helpers = #"""
        const root = document.getElementById('content');
        let revision = 100;
        const textNode = (needle) => {
          const walker = document.createTreeWalker(root, NodeFilter.SHOW_TEXT);
          for (let n = walker.nextNode(); n; n = walker.nextNode()) if (n.data.includes(needle)) return n;
          throw new Error('没有文字 ' + needle);
        };
        const caret = (needle, offset) => {
          const n = textNode(needle);
          getSelection().collapse(n, offset ?? n.data.indexOf(needle) + needle.length);
        };
        const written = () => {
          MarkPeak.finishVisualEdit(revision, -1);
          return MarkPeak.editSnapshot(revision).markdown;
        };
        const edit = (source, change, base = 'file:///tmp/doc/') => {
          MarkPeak.render(source, base, true, ++revision);
          change();
          return written();
        };
        const touch = (needle) => () => { const n = textNode(needle); n.data = n.data.replace(needle, needle + '改'); };
        const type = (text) => document.execCommand('insertText', false, text);
        const expect = (name, actual, wanted) => {
          if (actual !== wanted) throw new Error(name + '\n实际 ' + JSON.stringify(actual) + '\n期望 ' + JSON.stringify(wanted));
        };
        // 改一处文字，其余字节不变
        const keeps = (name, source, needle) => expect(name, edit(source, touch(needle)), source.replace(needle, needle + '改'));

        """#

    func open() async throws -> WKWebView {
        _ = NSApplication.shared
        let web = WKWebView(frame: CGRect(x: 0, y: 0, width: 850, height: 640), configuration: WKWebViewConfiguration())
        web.loadFileURL(Self.template, allowingReadAccessTo: Self.template.deletingLastPathComponent())
        for _ in 0..<150 {
            if (try? await web.evaluateJavaScript("document.readyState === 'complete' && !!window.MarkPeak")) as? Bool == true { return web }
            try await Task.sleep(nanoseconds: 40_000_000)
        }
        throw NSError(domain: "WebScriptTestCase.load", code: 1)
    }

    func check(_ script: String, arguments: [String: Any] = [:], file: StaticString = #filePath, line: UInt = #line) async throws {
        let web = try await open()
        let guarded = Self.helpers + "try {\n" + script + "\nreturn 'ok';\n} catch (error) { return error.message; }"
        let result: String = try await withCheckedThrowingContinuation { continuation in
            web.callAsyncJavaScript(guarded, arguments: arguments, in: nil, in: .page) { value in
                continuation.resume(with: value.map { $0 as? String ?? "empty result" })
            }
        }
        XCTAssertEqual(result, "ok", file: file, line: line)
    }
}
