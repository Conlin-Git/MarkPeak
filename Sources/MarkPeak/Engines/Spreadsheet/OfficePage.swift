import AppKit
import WebKit

/// 表格和 Word 共用的离线网页：只能读自带的脚本和当前文件，不联网，也不运行文件里带的脚本
@MainActor
final class OfficePage: NSObject {
    struct Failure: LocalizedError {
        let message: String
        var errorDescription: String? { message }
    }

    /// 自带的脚本和样式
    static var folder = Bundle.main.url(forResource: "office", withExtension: nil, subdirectory: "web")
    /// 比默认策略更严：只运行自带目录里的脚本，不允许行内脚本和 eval，文件里的 javascript: 链接和事件属性都不会执行。
    /// 按指令名替换，默认策略的写法调整后也不会失效
    static let policy = FileSchemeHandler.policy.components(separatedBy: "; ").map { $0.hasPrefix("script-src ") ? "script-src 'self'" : $0.replacingOccurrences(of: " file:", with: "") }.joined(separator: "; ")

    /// 点击文件里的网页链接。测试时替换，不真正打开浏览器
    static var openLink: (URL) -> Void = { NSWorkspace.shared.open($0) }

    let web: WKWebView
    let files: FileSchemeHandler
    var onMessage: ((String, [String: Any]) -> Void)?
    var onCrash: (() -> Void)?
    private let home: URL
    private var loading: CheckedContinuation<Void, Error>?

    static func open(_ name: String) async throws -> OfficePage {
        guard let folder else { throw Failure(message: "应用缺少 Office 组件，请重新安装。") }
        let files = FileSchemeHandler()
        let token = files.register(.folder(folder), policy: policy)
        let relay = Relay()
        let web = await OfflineWebView.make(handler: files) { $0.userContentController.add(relay, name: "office") }
        let page = OfficePage(web, files, FileSchemeHandler.url(token, name))
        relay.page = page
        try await withCheckedThrowingContinuation { continuation in
            page.loading = continuation
            web.load(URLRequest(url: page.home))
        }
        return page
    }

    private init(_ web: WKWebView, _ files: FileSchemeHandler, _ home: URL) {
        (self.web, self.files, self.home) = (web, files, home)
        super.init()
        web.navigationDelegate = self
        web.setValue(false, forKey: "drawsBackground") // 加载时不闪白
        web.allowsMagnification = false
    }

    @discardableResult
    func call(_ script: String, _ arguments: [String: Any] = [:]) async throws -> Any? {
        do { return try await web.callAsyncJavaScript(script, arguments: arguments, in: nil, contentWorld: .page) } catch {
            // 只留脚本抛出的原因，系统的说法是“发生了 JavaScript 异常”
            let reason = (error as NSError).userInfo["WKJavaScriptExceptionMessage"] as? String
            throw reason.map { Failure(message: $0.replacingOccurrences(of: #"^\w*Error: "#, with: "", options: .regularExpression)) } ?? error
        }
    }

    /// 不关心结果的调用
    func send(_ script: String, _ arguments: [String: Any] = [:]) {
        web.callAsyncJavaScript(script, arguments: arguments, in: nil, in: .page) { _ in }
    }

    /// WebKit 会一直持有消息接收者，中间隔一层才能释放页面
    private final class Relay: NSObject, WKScriptMessageHandler {
        weak var page: OfficePage?
        func userContentController(_ controller: WKUserContentController, didReceive message: WKScriptMessage) {
            guard let body = message.body as? [String: Any], let type = body["type"] as? String else { return }
            page?.onMessage?(type, body)
        }
    }
}

extension OfficePage: WKNavigationDelegate {
    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) { finish(nil) }
    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) { finish(error) }
    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) { finish(error) }
    func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
        finish(Failure(message: "内容太大，页面意外退出。"))
        onCrash?()
    }
    private func finish(_ error: Error?) {
        if let error { loading?.resume(throwing: error) } else { loading?.resume() }
        loading = nil
    }

    /// 页面本身不能跳走。网页和邮件链接交给系统，其余地址不处理
    func webView(_ webView: WKWebView, decidePolicyFor action: WKNavigationAction, decisionHandler: @escaping @MainActor (WKNavigationActionPolicy) -> Void) {
        guard let url = action.request.url else { decisionHandler(.cancel); return }
        if action.navigationType == .linkActivated, ["http", "https", "mailto"].contains(url.scheme?.lowercased() ?? "") { Self.openLink(url) }
        let inside = url.scheme == home.scheme && url.host == home.host && url.path == home.path
        decisionHandler(inside && (action.navigationType != .linkActivated || url.fragment != nil) ? .allow : .cancel)
    }
}

/// 放网页的容器。网页被释放、重建时容器不变；撤销由会话处理，不混进系统文稿的撤销记录
final class OfficeCanvas: NSView {
    var onUndo: ((_ redo: Bool) -> Void)?
    /// 正在网页的输入框里打字时，撤销针对输入的文字
    var typing = false
    private let typed = UndoManager()
    private(set) weak var web: WKWebView?

    override var undoManager: UndoManager? { typed }

    func show(_ view: WKWebView?) {
        web?.removeFromSuperview()
        typed.removeAllActions()
        typing = false
        web = view
        guard let view else { return }
        view.frame = bounds
        view.autoresizingMask = [.width, .height]
        addSubview(view)
    }

    @objc func undo(_ sender: Any?) { if typing { typed.undo() } else { onUndo?(false) } }
    @objc func redo(_ sender: Any?) { if typing { typed.redo() } else { onUndo?(true) } }
}

/// 写盘：先写临时文件再替换，保留标签、权限等属性；失败时原文件不受影响
enum OfficeFiles {
    struct Stamp: Equatable { let date: Date?, size: Int? }

    static func stamp(_ url: URL) -> Stamp {
        var url = url
        url.removeAllCachedResourceValues()
        let values = try? url.resourceValues(forKeys: [.contentModificationDateKey, .fileSizeKey])
        return Stamp(date: values?.contentModificationDate, size: values?.fileSize)
    }

    static func replace(_ url: URL, with data: Data, expected: Stamp? = nil) throws {
        let target = url.resolvingSymlinksInPath(), manager = FileManager.default
        let folder = try manager.url(for: .itemReplacementDirectory, in: .userDomainMask, appropriateFor: target, create: true)
        defer { try? manager.removeItem(at: folder) }
        let draft = folder.appendingPathComponent(target.lastPathComponent)
        try data.write(to: draft)
        if let expected, stamp(url) != expected { throw FileRevision.Conflict(name: url.lastPathComponent) }
        _ = try manager.replaceItemAt(target, withItemAt: draft)
    }

    /// 同名文件存在时在后面加序号，不覆盖
    static func unused(_ name: String, _ ext: String, in folder: URL) -> URL {
        var url = folder.appendingPathComponent("\(name).\(ext)"), index = 2
        while FileManager.default.fileExists(atPath: url.path) {
            url = folder.appendingPathComponent("\(name) \(index).\(ext)")
            index += 1
        }
        return url
    }
}
