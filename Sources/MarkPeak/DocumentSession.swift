import AppKit
import SwiftUI
import UniformTypeIdentifiers
import WebKit

/// 每个文档窗口一个会话：持有预览 WKWebView，负责渲染、复制、导出、打印。
@MainActor
final class DocumentSession: NSObject, ObservableObject {
    enum Mode: String, CaseIterable, Identifiable {
        case preview, split, edit
        var id: String { rawValue }
        var title: String {
            switch self {
            case .preview: return "预览"
            case .split: return "分栏"
            case .edit: return "编辑"
            }
        }
        var shortcut: KeyEquivalent {
            switch self {
            case .preview: return "1"
            case .split: return "2"
            case .edit: return "3"
            }
        }
    }

    static let zoomKey = "zoom"

    @Published var mode: Mode = .preview {
        didSet { if mode != oldValue { modeDidChange() } }
    }
    @Published private(set) var toast: String?
    @Published private(set) var zoom: CGFloat

    let webView: WKWebView
    weak var editor: NSTextView?
    var fileURL: URL? {
        didSet {
            guard fileURL != oldValue else { return }
            lastRendered = nil
            scheduleRender(immediately: true)
        }
    }

    private var markdown = ""
    private var lastRendered: String?
    private var isLoaded = false
    private var renderWork: DispatchWorkItem?
    private var toastToken = 0
    private let templateURL: URL?

    override init() {
        zoom = CGFloat(UserDefaults.standard.object(forKey: Self.zoomKey) as? Double ?? 1)
        let config = WKWebViewConfiguration()
        config.preferences.isElementFullscreenEnabled = false
        config.defaultWebpagePreferences.allowsContentJavaScript = true
        let proxy = ScriptMessageProxy()
        config.userContentController.add(proxy, name: "markpeak")
        webView = WKWebView(frame: .zero, configuration: config)
        templateURL = Bundle.main.url(forResource: "index", withExtension: "html", subdirectory: "web")
        super.init()
        proxy.target = self
        webView.navigationDelegate = self
        webView.uiDelegate = self
        webView.setValue(false, forKey: "drawsBackground")
        webView.underPageBackgroundColor = .markpeakPaper
        webView.allowsMagnification = false
        webView.pageZoom = zoom
        if let templateURL {
            webView.loadFileURL(templateURL, allowingReadAccessTo: URL(fileURLWithPath: "/"))
        }
    }

    // MARK: 渲染

    func attach(fileURL: URL?, markdown: String) {
        self.markdown = markdown
        self.fileURL = fileURL
        scheduleRender(immediately: true)
    }

    func update(markdown: String) {
        self.markdown = markdown
        scheduleRender(immediately: false)
    }

    private func scheduleRender(immediately: Bool) {
        renderWork?.cancel()
        guard isLoaded, markdown != lastRendered else { return }
        if immediately {
            flushRender()
        } else {
            let work = DispatchWorkItem { [weak self] in self?.flushRender() }
            renderWork = work
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.12, execute: work)
        }
    }

    private func flushRender() {
        let source = markdown
        lastRendered = source
        let base = fileURL?.deletingLastPathComponent().absoluteString ?? ""
        webView.callAsyncJavaScript("return MarkPeak.render(src, base)", arguments: ["src": source, "base": base],
                                    in: nil, in: .page) { [weak self] _ in
            guard let self, self.mode == .split else { return }
            self.syncPreviewToEditor()
        }
    }

    // MARK: 模式与滚动同步

    private func modeDidChange() {
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            switch self.mode {
            case .preview:
                self.webView.window?.makeFirstResponder(self.webView)
            case .split, .edit:
                if let editor = self.editor { editor.window?.makeFirstResponder(editor) }
                if self.mode == .split { self.syncPreviewToEditor() }
            }
        }
    }

    func scrollPreview(toLine line: Int, atEnd: Bool) {
        guard isLoaded else { return }
        webView.callAsyncJavaScript("MarkPeak.scrollToLine(line, atEnd)", arguments: ["line": line, "atEnd": atEnd],
                                    in: nil, in: .page, completionHandler: nil)
    }

    var editorScrollSync: (() -> Void)?

    func syncPreviewToEditor() {
        editorScrollSync?()
    }

    // MARK: 缩放

    func setZoom(_ value: CGFloat) {
        zoom = min(2.5, max(0.6, (value * 10).rounded() / 10))
        UserDefaults.standard.set(Double(zoom), forKey: Self.zoomKey)
        webView.pageZoom = zoom
    }

    // MARK: 复制

    func copyRich() {
        guard isLoaded else { return }
        webView.callAsyncJavaScript("return MarkPeak.richCopy(true)", arguments: [:], in: nil, in: .page) { [weak self] result in
            guard let self, case .success(let value) = result, let dict = value as? [String: Any],
                  let html = dict["html"] as? String, let text = dict["text"] as? String else {
                self?.flash("复制失败")
                return
            }
            let item = NSPasteboardItem()
            item.setString(ImageEmbedder.embedLocalImages(in: html), forType: .html)
            if let rtf = Self.rtf(fromHTML: html) { item.setData(rtf, forType: .rtf) }
            item.setString(text, forType: .string)
            NSPasteboard.general.clearContents()
            NSPasteboard.general.writeObjects([item])
            self.flash("已复制为富文本，可直接粘贴到公众号、文档或邮件")
        }
    }

    static func rtf(fromHTML html: String) -> Data? {
        let wrapped = "<!doctype html><meta charset=\"utf-8\">\(html)"
        guard let attributed = try? NSAttributedString(data: Data(wrapped.utf8),
                                                       options: [.documentType: NSAttributedString.DocumentType.html,
                                                                 .characterEncoding: String.Encoding.utf8.rawValue],
                                                       documentAttributes: nil) else { return nil }
        return try? attributed.data(from: NSRange(location: 0, length: attributed.length),
                                    documentAttributes: [.documentType: NSAttributedString.DocumentType.rtf])
    }

    // MARK: 导出

    private var exportBaseName: String {
        fileURL?.deletingPathExtension().lastPathComponent ?? "未命名"
    }

    func exportHTML() {
        guard isLoaded else { return }
        askSaveURL(type: .html, ext: "html") { [weak self] url in
            self?.writeHTML(to: url) { error in
                if let error { self?.presentError(error) } else { self?.flash("已导出 HTML") }
            }
        }
    }

    func exportPDF() {
        guard isLoaded else { return }
        askSaveURL(type: .pdf, ext: "pdf") { [weak self] url in
            self?.writePDF(to: url) { ok in
                if ok { self?.flash("已导出 PDF") }
            }
        }
    }

    /// 生成自包含的 HTML：内联样式表，本地图片转 data URI；深浅色跟随阅读者系统
    func writeHTML(to url: URL, completion: @escaping (Error?) -> Void) {
        webView.callAsyncJavaScript("return {body: MarkPeak.exportBody(), title: MarkPeak.title()}", arguments: [:],
                                    in: nil, in: .page) { [weak self] result in
            guard let self else { return }
            let dict: [String: Any]
            switch result {
            case .success(let value): dict = value as? [String: Any] ?? [:]
            case .failure(let error): completion(error); return
            }
            let body = dict["body"] as? String ?? ""
            let title = (dict["title"] as? String).flatMap { $0.isEmpty ? nil : $0 } ?? self.exportBaseName
            let css = Bundle.main.url(forResource: "style", withExtension: "css", subdirectory: "web")
                .flatMap { try? String(contentsOf: $0, encoding: .utf8) } ?? ""
            let page = """
            <!doctype html>
            <html lang="zh-CN">
            <head>
            <meta charset="utf-8">
            <meta name="viewport" content="width=device-width, initial-scale=1">
            <meta name="generator" content="MarkPeak">
            <title>\(Self.escapeHTML(title))</title>
            <style>
            \(css)
            </style>
            </head>
            <body>
            <article class="markpeak">
            \(body)
            </article>
            </body>
            </html>

            """
            do {
                try ImageEmbedder.embedLocalImages(in: page).write(to: url, atomically: true, encoding: .utf8)
                completion(nil)
            } catch {
                completion(error)
            }
        }
    }

    /// A4 分页 PDF，打印样式强制浅色
    func writePDF(to url: URL, completion: @escaping (Bool) -> Void) {
        let info = makePrintInfo()
        info.jobDisposition = .save
        info.dictionary()[NSPrintInfo.AttributeKey.jobSavingURL] = url
        runPrint(info: info, showPanel: false, completion: completion)
    }

    func printDocument() {
        guard isLoaded else { return }
        runPrint(info: makePrintInfo(), showPanel: true, completion: nil)
    }

    private func makePrintInfo() -> NSPrintInfo {
        let info = (NSPrintInfo.shared.copy() as? NSPrintInfo) ?? NSPrintInfo()
        info.paperSize = NSSize(width: 595.28, height: 841.89) // A4
        info.topMargin = 54
        info.bottomMargin = 54
        info.leftMargin = 50
        info.rightMargin = 50
        info.horizontalPagination = .fit
        info.verticalPagination = .automatic
        info.isHorizontallyCentered = false
        info.isVerticallyCentered = false
        return info
    }

    private var printCompletion: ((Bool) -> Void)?

    private func runPrint(info: NSPrintInfo, showPanel: Bool, completion: ((Bool) -> Void)?) {
        guard let window = webView.window else { completion?(false); return }
        let operation = webView.printOperation(with: info)
        operation.showsPrintPanel = showPanel
        operation.showsProgressPanel = true
        operation.jobTitle = exportBaseName
        if let view = operation.view, view.frame.isEmpty {
            view.frame = NSRect(x: 0, y: 0, width: info.paperSize.width, height: info.paperSize.height)
        }
        printCompletion = completion
        operation.runModal(for: window, delegate: self,
                           didRun: #selector(printOperationDidRun(_:success:contextInfo:)), contextInfo: nil)
    }

    @objc private func printOperationDidRun(_ operation: NSPrintOperation, success: Bool, contextInfo: UnsafeMutableRawPointer?) {
        printCompletion?(success)
        printCompletion = nil
    }

    private func askSaveURL(type: UTType, ext: String, then handler: @escaping (URL) -> Void) {
        let panel = NSSavePanel()
        panel.allowedContentTypes = [type]
        panel.canCreateDirectories = true
        panel.isExtensionHidden = false
        panel.nameFieldStringValue = "\(exportBaseName).\(ext)"
        if let dir = fileURL?.deletingLastPathComponent() { panel.directoryURL = dir }
        let done: (NSApplication.ModalResponse) -> Void = { response in
            guard response == .OK, let url = panel.url else { return }
            handler(url)
        }
        if let window = webView.window {
            panel.beginSheetModal(for: window, completionHandler: done)
        } else {
            done(panel.runModal())
        }
    }

    private func presentError(_ error: Error) {
        if let window = webView.window {
            NSAlert(error: error).beginSheetModal(for: window)
        } else {
            NSAlert(error: error).runModal()
        }
    }

    // MARK: 提示

    func flash(_ message: String) {
        toastToken += 1
        let token = toastToken
        withAnimation(.easeOut(duration: 0.18)) { toast = message }
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.8) { [weak self] in
            guard let self, self.toastToken == token else { return }
            withAnimation(.easeIn(duration: 0.25)) { self.toast = nil }
        }
    }

    fileprivate func handleMessage(_ body: Any) {
        guard let dict = body as? [String: Any], let type = dict["type"] as? String else { return }
        if type == "copyText", let text = dict["text"] as? String {
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(text, forType: .string)
        }
    }

    private static func escapeHTML(_ s: String) -> String {
        s.replacingOccurrences(of: "&", with: "&amp;").replacingOccurrences(of: "<", with: "&lt;")
            .replacingOccurrences(of: ">", with: "&gt;").replacingOccurrences(of: "\"", with: "&quot;")
    }
}

// MARK: - WebKit 代理

extension DocumentSession: WKNavigationDelegate, WKUIDelegate {
    func webView(_ webView: WKWebView, decidePolicyFor action: WKNavigationAction,
                 decisionHandler: @escaping @MainActor (WKNavigationActionPolicy) -> Void) {
        guard let url = action.request.url else { decisionHandler(.cancel); return }
        if let templateURL, url.standardizedFileURL == templateURL.standardizedFileURL, action.navigationType != .linkActivated {
            decisionHandler(.allow)
            return
        }
        decisionHandler(.cancel)
        if action.navigationType == .linkActivated { open(url) }
    }

    func webView(_ webView: WKWebView, createWebViewWith configuration: WKWebViewConfiguration,
                 for action: WKNavigationAction, windowFeatures: WKWindowFeatures) -> WKWebView? {
        if let url = action.request.url { open(url) }
        return nil
    }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        isLoaded = true
        lastRendered = nil
        scheduleRender(immediately: true)
    }

    func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
        isLoaded = false
        lastRendered = nil
        webView.reload()
    }

    private func open(_ url: URL) {
        let markdownExtensions: Set<String> = ["md", "markdown", "mdown", "mkd", "mkdn"]
        if url.isFileURL, markdownExtensions.contains(url.pathExtension.lowercased()) {
            var components = URLComponents(url: url, resolvingAgainstBaseURL: false)
            components?.fragment = nil
            NSDocumentController.shared.openDocument(withContentsOf: components?.url ?? url, display: true) { _, _, _ in }
        } else {
            NSWorkspace.shared.open(url)
        }
    }
}

/// 避免 WKUserContentController 强引用会话造成循环引用
private final class ScriptMessageProxy: NSObject, WKScriptMessageHandler {
    weak var target: DocumentSession?

    func userContentController(_ controller: WKUserContentController, didReceive message: WKScriptMessage) {
        let body = message.body
        MainActor.assumeIsolated { target?.handleMessage(body) }
    }
}
