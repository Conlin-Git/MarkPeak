import AppKit
import WebKit

/// 把图片插进最近使用的 Markdown 窗口
@MainActor
enum MarkdownTarget {
    private static weak var last: NSWindow?
    private static var observer: NSObjectProtocol?

    /// 第一次打开图片时开始记，此前用的窗口以当时的主窗口为准
    static func watch() {
        guard observer == nil else { return }
        last = NSApp.mainWindow.flatMap { session(in: $0) == nil ? nil : $0 }
        observer = NotificationCenter.default.addObserver(forName: NSWindow.didBecomeMainNotification, object: nil, queue: .main) { note in
            MainActor.assumeIsolated { if let window = note.object as? NSWindow, session(in: window) != nil { last = window } }
        }
    }

    static func session(in window: NSWindow?) -> MarkdownSession? {
        func find(_ view: NSView) -> MarkdownSession? {
            if let web = view as? WKWebView { return web.navigationDelegate as? MarkdownSession }
            return view.subviews.lazy.compactMap(find).first
        }
        return window?.contentView.flatMap(find)
    }

    static func recent() -> MarkdownSession? {
        let open = NSDocumentController.shared.documents.flatMap { $0.windowControllers.compactMap(\.window) }
        let ordered = NSApp.orderedWindows.filter(open.contains) + open.reversed()
        return ([last].compactMap { $0 }.filter(open.contains) + ordered).lazy.compactMap(session).first
    }

    /// 网页和多数 Markdown 软件都能直接显示的格式，其余先转成 JPG 或 PNG
    static let webFormats: Set<String> = ["png", "jpg", "jpeg", "gif", "webp", "svg", "avif"]

    static func path(for file: URL, beside document: URL) -> String? {
        let folder = document.deletingLastPathComponent().resolvingSymlinksInPath().path
        return file.resolvingSymlinksInPath().path.hasPrefix(folder + "/") ? MarkdownSession.relativePath(of: file, from: document.deletingLastPathComponent()) : nil
    }

    /// 存进文稿旁的 assets，重名时编号
    nonisolated static func store(_ data: Data, name: String, ext: String, beside document: URL) throws -> String {
        let root = document.deletingLastPathComponent(), folder = root.appendingPathComponent("assets", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        guard folder.resolvingSymlinksInPath().deletingLastPathComponent().path == root.resolvingSymlinksInPath().path else { throw CocoaError(.fileWriteNoPermission) }
        for number in 1...10_000 {
            let file = (number == 1 ? name : "\(name)-\(number)") + "." + ext
            do {
                try data.write(to: folder.appendingPathComponent(file), options: .withoutOverwriting)
                return "assets/" + file
            } catch CocoaError.fileWriteFileExists { continue }
        }
        throw CocoaError(.fileWriteFileExists)
    }

    private static let caretAtEnd = """
    const root = document.querySelector('[contenteditable="true"]'), last = root?.lastElementChild;
    if (last) {
      root.focus({ preventScroll: true });
      const selection = getSelection();
      selection.selectAllChildren(last);
      selection.collapseToEnd();
      if (last.matches('p') && last.textContent.trim()) document.execCommand('insertParagraph');
    }

    """

    static func insert(path: String, alt: String, into session: MarkdownSession) {
        let markdown = SourceFormatter.imageMarkdown(path: path, alt: alt)
        if session.sourceVisible, let editor = session.editor {
            SourceFormatter.insertImages(markdown, in: editor)
        } else {
            // 只读预览时没有光标，插在文末另起一段
            let atEnd = !session.mode.isEditable
            session.mode = .edit
            session.webView.callAsyncJavaScript(atEnd ? caretAtEnd + "MarkPeak.insertImages(markdown)" : "MarkPeak.insertImages(markdown)", arguments: ["markdown": markdown], in: nil, in: .page, completionHandler: nil)
        }
    }
}
