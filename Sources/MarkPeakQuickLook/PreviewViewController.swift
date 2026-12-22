import AppKit
import MarkPeakStyle
import Quartz
import WebKit

/// 访达按空格时显示的预览。直接使用主应用里的网页模板和主题设置，与应用中的预览一致。
@objc(PreviewViewController)
final class PreviewViewController: NSViewController, QLPreviewingController, WKNavigationDelegate {
    private static let limit = 2 * 1024 * 1024
    private var webView: WKWebView!
    private var source = ""
    private var base = ""
    private var template: URL?
    private var completion: ((Error?) -> Void)?

    override func loadView() {
        let config = WKWebViewConfiguration()
        let style = ReadingStyle(defaults: UserDefaults(suiteName: "com.conlin.MarkPeak") ?? .standard)
        config.userContentController.addUserScript(WKUserScript(source: style.script, injectionTime: .atDocumentStart, forMainFrameOnly: true))
        webView = WKWebView(frame: NSRect(x: 0, y: 0, width: 860, height: 900), configuration: config)
        webView.navigationDelegate = self
        view = webView
        preferredContentSize = webView.frame.size
    }

    func preparePreviewOfFile(at url: URL, completionHandler handler: @escaping (Error?) -> Void) {
        do {
            let file = try FileHandle(forReadingFrom: url)
            defer { try? file.close() }
            let data = try file.read(upToCount: Self.limit + 1) ?? Data()
            source = Self.text(data.prefix(Self.limit), complete: data.count <= Self.limit)
            if data.count > Self.limit { source += "\n\n---\n\n*文稿较长，这里只预览开头部分。*\n" }
        } catch {
            handler(error)
            return
        }
        base = url.deletingLastPathComponent().absoluteString
        // MarkPeak.app/Contents/PlugIns/MarkPeakQuickLook.appex
        let template = Bundle.main.bundleURL.deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("Resources/web/index.html")
        self.template = template
        completion = handler
        webView.loadFileURL(template, allowingReadAccessTo: URL(fileURLWithPath: "/"))
    }

    /// 与主应用支持的编码一致。截断的文件末尾可能是半个字，去掉几个字节再试
    private static func text(_ data: Data, complete: Bool) -> String {
        let gb18030 = String.Encoding(rawValue: CFStringConvertEncodingToNSStringEncoding(CFStringEncoding(CFStringEncodings.GB_18030_2000.rawValue)))
        if data.starts(with: [0xFF, 0xFE]) || data.starts(with: [0xFE, 0xFF]), let text = String(data: data, encoding: .utf16) { return text }
        let body = data.starts(with: [0xEF, 0xBB, 0xBF]) ? data.dropFirst(3) : data
        for encoding in [String.Encoding.utf8, gb18030] {
            for cut in 0...(complete ? 0 : 3) {
                if let text = String(data: body.dropLast(cut), encoding: encoding) { return text }
            }
        }
        return String(decoding: body, as: UTF8.self)
    }

    private func finish(_ error: Error?) {
        completion?(error)
        completion = nil
    }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        webView.callAsyncJavaScript("MarkPeak.render(src, base, false, 1)", arguments: ["src": source, "base": base], in: nil, in: .page) { [weak self] result in
            if case .failure(let error) = result { self?.finish(error) } else { self?.finish(nil) }
        }
    }

    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) { finish(error) }
    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) { finish(error) }
    func webViewWebContentProcessDidTerminate(_ webView: WKWebView) { finish(CocoaError(.fileReadUnknown)) }

    /// 预览里只加载模板，不跟随链接离开
    func webView(_ webView: WKWebView, decidePolicyFor action: WKNavigationAction, decisionHandler: @escaping @MainActor (WKNavigationActionPolicy) -> Void) {
        decisionHandler(action.navigationType != .linkActivated && action.request.url?.standardizedFileURL == template?.standardizedFileURL ? .allow : .cancel)
    }
}
