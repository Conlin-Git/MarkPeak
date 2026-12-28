import AppKit
import Combine
import SwiftUI
import WebKit

/// 网页、网页存档和电子书。只在本机显示：不联网，不执行文件里的脚本
@MainActor
final class WebDocSession: ViewerSession, Suspendable {
    enum Format { case html, saved, epub }
    enum Mode: String, CaseIterable { case page = "页面", source = "源码" }

    let kind = FileKind.webDocument
    let shell = ShellState()
    let fileURL: URL?
    let format: Format
    let url: URL
    var capabilities: ViewerCapabilities {
        var value: ViewerCapabilities = [.searchable, .zoomable]
        if format == .html, editable { value.insert(.editable) }
        if format == .epub { value.insert(.hasOutline) }
        return value
    }

    @Published private(set) var webView: WKWebView?
    @Published private(set) var failure: String?
    @Published var mode = Mode.page { didSet { if mode != oldValue { modeChanged() } } }
    @Published private(set) var zoom: CGFloat = 1
    /// 源码编辑沿用纯文本引擎
    let source: PlainTextSession
    let editable: Bool
    /// 没有文稿绑定时（压缩包里的网页）从磁盘读到的源码
    @Published private(set) var diskText: String?

    @Published private(set) var book: EpubBook?
    @Published private(set) var chapter = 0
    @Published var outlineVisible = false
    @Published private(set) var page: SavedPage?

    let find = PageFindState()
    weak var host: NSView?
    /// 点了外部链接，测试时替换
    static var openLink: (URL) -> Void = { NSWorkspace.shared.open($0) }

    private let handler = FileSchemeHandler()
    private let store = PageStore()
    private let agent = PageAgent()
    private var token = ""
    private var loaded = false
    /// 最近开始的一次载入。连续翻页时，上一页载入完的通知可能晚到，不能算到新页头上
    private var current: WKNavigation?
    private var requested = false
    private var position = 0.0
    private var restoring = true
    private var expected = ""
    private var stale = false
    private var suspended = false
    private var settings: AnyCancellable?
    private var closing: CloseWatch?
    private var work: Task<Void, Never>?
    private var searching: Task<Void, Never>?
    /// 首屏加载、XHTML 兼容重载不算用户翻页。每次查找只在页面就绪后发起一次全书扫描。
    private var navigationRevision = 0
    private var pendingBookSearch: Int?
    private var saving: Task<Void, Never>?

    init(url: URL, text: String?) {
        (fileURL, self.url, editable) = (url, url, text != nil)
        source = PlainTextSession(url: url)
        switch url.pathExtension.lowercased() {
        case "epub": format = .epub
        case "webarchive", "mhtml", "mht": format = .saved
        default: format = .html
        }
        store.folder = url.deletingLastPathComponent()
        if let text { store.html = Data(text.utf8) }
        if format == .epub { zoom = max(0.6, min(3, UserDefaults.standard.object(forKey: "bookZoom") as? CGFloat ?? 1)) }
        agent.session = self
        find.changed = { [weak self] in self?.search() }
        settings = ReadingSettings.shared.$style.dropFirst().receive(on: RunLoop.main).sink { [weak self] _ in Task { await self?.applyTheme() } }
        closing = CloseWatch({ [weak self] in self?.hostWindow }) { [weak self] in self?.savePosition() }
        work = Task { [weak self] in await self?.open() }
        WebViewPool.shared.add(self)
    }

    deinit {
        work?.cancel()
        searching?.cancel()
    }

    // MARK: 打开

    private func open() async {
        let url = url, store = store
        do {
            switch format {
            case .html:
                if !editable {
                    let (data, text) = try await Task.detached { () -> (Data, String?) in
                        let data = try Data(contentsOf: url, options: .mappedIfSafe)
                        return (data, data.count <= EditableTextDocument.editLimit ? try? EditableTextDocument(data: data).text : nil)
                    }.value
                    diskText = text
                    // 太大或认不出编码的交给网页引擎自己判断
                    if let text { store.html = Data(text.utf8) } else { store.raw = data }
                }
                store.main = url.lastPathComponent
                store.strict = url.pathExtension.lowercased() == "xhtml"
                token = handler.register(.provider { store.html($0) }, policy: FileSchemeHandler.documentPolicy)
                expected = store.main
            case .saved:
                let page = try await Task.detached(priority: .userInitiated) { () -> SavedPage in
                    let data = try Data(contentsOf: url, options: .mappedIfSafe)
                    guard let page = url.pathExtension.lowercased() == "webarchive" ? SavedPage(webArchive: data) : SavedPage(mhtml: data) else {
                        throw CocoaError(.fileReadCorruptFile, userInfo: [NSLocalizedDescriptionKey: "网页存档已损坏，或里面没有网页。"])
                    }
                    return page
                }.value
                self.page = page
                // 存档里可能有内嵌框架，只允许框架显示存档自己的内容
                token = handler.register(.provider { path in page.content(path, token: store.token) }, policy: FileSchemeHandler.documentPolicy.replacingOccurrences(of: "frame-src 'none'", with: "frame-src anypeak-file:"))
                store.token = token
                expected = page.main
            case .epub:
                let book = try await Task.detached(priority: .userInitiated) { try EpubBook(url) }.value
                self.book = book
                store.strict = true
                token = handler.register(.provider { path in book.content(path, strict: store.strict && !store.isLoose(path)) }, policy: FileSchemeHandler.documentPolicy)
                // 位置存成“章节 + 本章读到的比例”
                if ReadingSettings.shared.restoresPosition, let saved = ReadingPositions.line(for: url), Int(saved) < book.chapters.count { (chapter, position) = (Int(saved), saved.truncatingRemainder(dividingBy: 1)) }
                expected = book.chapters[chapter]
            }
        } catch {
            failure = error.localizedDescription
            return
        }
        guard !Task.isCancelled else { return }
        await build()
    }

    private func build() async {
        let agent = agent
        let view = await OfflineWebView.make(handler: handler, scripts: false) { configuration in
            configuration.userContentController.addUserScript(WKUserScript(source: PageScript.source, injectionTime: .atDocumentStart, forMainFrameOnly: true, in: .defaultClient))
            configuration.userContentController.add(agent, contentWorld: .defaultClient, name: "page")
        }
        guard !Task.isCancelled else { return }
        view.navigationDelegate = agent
        view.uiDelegate = agent
        view.pageZoom = zoom
        view.allowsMagnification = true
        if format == .epub { view.underPageBackgroundColor = .markpeakPaper }
        webView = view
        load()
    }

    private func load(fragment: String = "") {
        (loaded, stale, requested) = (false, false, true)
        restoring = fragment.isEmpty
        var address = FileSchemeHandler.url(token, expected).absoluteString
        if !fragment.isEmpty { address += "#" + (fragment.addingPercentEncoding(withAllowedCharacters: .urlFragmentAllowed) ?? "") }
        if let url = URL(string: address) { current = webView?.load(URLRequest(url: url)) }
    }

    /// 网页进程意外退出：重新加载，回到原来的位置
    fileprivate func restart() { load() }

    /// 点页内链接等也会重新载入，同样要等它完成
    fileprivate func started(_ navigation: WKNavigation?) { current = navigation }

    fileprivate func finished(_ navigation: WKNavigation?) async {
        guard let webView, navigation === current else { return }
        func replaced() -> Bool { navigation !== current || webView !== self.webView }
        // 不规范的 XHTML 严格解析会中断，换成普通网页再显示一次
        let broken = store.strict ? await script("AP.broken()") as? Bool == true : false
        guard !replaced() else { return }
        if broken, store.loosen(expected) { load(); return }
        await applyTheme() // 版心和字号会改变正文高度，先应用再定位
        guard !replaced() else { return }
        if !restoring {
            let place = await script("AP.position()") as? Double ?? 0
            guard !replaced() else { return }
            position = min(0.999, place)
        } else if position > 0 {
            await script("AP.restore(\(position))")
            guard !replaced() else { return }
        }
        loaded = true
        if find.visible, !find.query.isEmpty { await runFind() }
    }

    private func applyTheme() async {
        guard format == .epub, let webView else { return }
        webView.underPageBackgroundColor = .markpeakPaper
        await script("AP.theme(\(Self.literal(PageScript.bookStyle(.shared))))")
    }

    @discardableResult
    func script(_ code: String) async -> Any? {
        guard let webView else { return nil }
        return await withCheckedContinuation { next in
            webView.evaluateJavaScript(code, in: nil, in: .defaultClient) { next.resume(returning: try? $0.get()) }
        }
    }
    static func literal(_ text: String) -> String { (try? JSONEncoder().encode(text)).map { String(decoding: $0, as: UTF8.self) } ?? "\"\"" }

    // MARK: 源码

    /// 文稿内容变了：编辑源码时先记下，切回页面再显示；页面正显示着就直接刷新
    func update(_ text: String) {
        let data = Data(text.utf8)
        guard format == .html, data != store.html else { return }
        store.html = data
        if mode == .page { load() } else { stale = true }
    }

    private func modeChanged() {
        hideFind()
        if mode == .page, stale { load() }
        objectWillChange.send()
    }

    // MARK: 章节

    private func beginBookNavigation(samePage: Bool) {
        navigationRevision += 1
        find.fromEnd = nil
        guard find.visible else { return }
        find.index = 0
        if !samePage { find.count = 0; return }
        // 同章锚点不触发新页面查找。保留全部匹配，去掉旧位置的单独高亮。
        let revision = navigationRevision
        Task {
            guard revision == navigationRevision, find.visible, find.index == 0, find.count > 0 else { return }
            await script("if (globalThis.CSS?.highlights) CSS.highlights.delete('ap-now'); else getSelection().removeAllRanges()")
        }
    }

    func open(chapter target: Int, fragment: String = "") {
        guard let book, book.chapters.indices.contains(target) else { return }
        beginBookNavigation(samePage: target == chapter && loaded)
        // 同一页里跳转不会重新加载，直接滚过去
        if target == chapter, loaded {
            let revision = navigationRevision
            Task {
                guard revision == navigationRevision, find.index == 0 else { return }
                let place = await script("AP.anchor(\(Self.literal(fragment)))") as? Double ?? 0
                guard revision == navigationRevision, find.index == 0 else { return }
                position = min(0.999, place)
                savePosition()
            }
            return
        }
        (chapter, position) = (target, 0)
        expected = book.chapters[target]
        load(fragment: fragment)
        savePosition()
    }
    func turn(_ delta: Int) { open(chapter: chapter + delta) }
    func toggleOutline() { if format == .epub { outlineVisible.toggle() } }

    fileprivate func received(_ message: [String: Any]) {
        if let scroll = message["scroll"] as? Double, loaded {
            position = min(0.999, scroll)
            saving?.cancel()
            saving = Task { [weak self] in
                try? await Task.sleep(for: .seconds(1))
                if !Task.isCancelled { self?.savePosition() }
            }
        }
        if let delta = message["turn"] as? Int, format == .epub { turn(delta) }
    }

    func savePosition() {
        guard format == .epub, book != nil, !url.path.hasPrefix(ArchiveCache.base.path) else { return }
        ReadingPositions.save(Double(chapter) + position, for: url)
    }

    // MARK: 链接

    /// 只放行自己的内容；点击的外部链接交给浏览器，其余一律不动
    fileprivate func allows(_ action: WKNavigationAction) -> Bool {
        guard let target = action.request.url else { return false }
        let clicked = action.navigationType == .linkActivated, inFrame = action.targetFrame?.isMainFrame == false
        if target.scheme == FileSchemeHandler.scheme, target.host == token {
            let path = String(target.path.drop { $0 == "/" })
            if inFrame { return true }
            // 每次加载只放行一次，之后只响应页内链接，网页不能自己反复刷新
            if path == expected {
                if clicked, format == .epub { beginBookNavigation(samePage: loaded) }
                defer { requested = false }
                return requested || clicked
            }
            guard clicked else { return false }
            follow(path, fragment: target.fragment?.removingPercentEncoding ?? "")
            return false
        }
        if inFrame, target.scheme == "about" { return true }
        if clicked, ["http", "https", "mailto"].contains(target.scheme?.lowercased() ?? "") { Self.openLink(target) }
        return false
    }

    private func follow(_ path: String, fragment: String) {
        switch format {
        case .epub:
            if let target = book?.chapters.firstIndex(of: path) { open(chapter: target, fragment: fragment) }
        case .saved:
            if let page, page.contains(path) { expected = path; position = 0; load(fragment: fragment) } else if let address = page?.address(path).flatMap(URL.init(string:)) { Self.openLink(address) }
        case .html:
            guard let file = FileSchemeHandler.resolve(path, in: url.deletingLastPathComponent()) else { return }
            switch LinkPolicy.action(for: file) {
            case .missing: flash("找不到「\(file.lastPathComponent)」")
            case .reveal: Workspace.reveal(file)
            default: Workspace.open(file, beside: shell.window)
            }
        }
    }

    // MARK: 缩放

    func zoomIn() { mode == .source ? source.zoomIn() : setZoom(zoom + 0.1) }
    func zoomOut() { mode == .source ? source.zoomOut() : setZoom(zoom - 0.1) }
    func zoomReset() { mode == .source ? source.zoomReset() : setZoom(1) }
    private func setZoom(_ value: CGFloat) {
        let place = position
        zoom = (min(3, max(0.6, value)) * 10).rounded() / 10
        webView?.pageZoom = zoom
        if format == .epub { UserDefaults.standard.set(zoom, forKey: "bookZoom") }
        // 字号变了，正文高度也变，回到原来读的地方
        Task { await script("AP.restore(\(place))") }
    }

    // MARK: 查找

    func reveal(_ target: OpenTarget, query: String) { find.query = query; showFind() }
    func showFind() {
        guard mode == .page else { source.showFind(); return }
        find.visible = true
        find.focus += 1
        if !find.query.isEmpty { search() }
    }
    func hideFind() {
        source.hideFind()
        guard find.visible else { return }
        searching?.cancel()
        searching = nil
        pendingBookSearch = nil
        find.visible = false
        find.chapters = []
        find.count = 0
        find.index = 0
        find.fromEnd = nil
        Task { if !find.visible { await script("AP.find('')") } }
    }
    func findNext() { mode == .source ? source.findNext() : step(1) }
    func findPrevious() { mode == .source ? source.findPrevious() : step(-1) }

    private func search() {
        searching?.cancel()
        guard find.visible else { return }
        find.chapters = []
        find.count = 0
        find.index = 0
        find.fromEnd = nil
        pendingBookSearch = format == .epub && !find.query.isEmpty ? navigationRevision : nil
        // 首次加载或翻章期间，由 finished 在正确的页面上继续本次查找。
        guard loaded else { return }
        let navigation = current
        searching = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(150))
            guard !Task.isCancelled, let self, self.current === navigation else { return }
            await self.runFind()
        }
    }

    private func runFind() async {
        guard loaded, find.visible else { return }
        let query = find.query, navigation = current
        let count = await script("AP.find(\(Self.literal(query)))") as? Int ?? 0
        // 章节加载完成时也会查找，关闭查找条或切换章节后不能用旧结果滚动页面。
        guard !Task.isCancelled, find.visible, query == find.query, navigation === current else { return }
        let origin = pendingBookSearch
        pendingBookSearch = nil
        // 手动选择的章节只标出匹配，不滚动、也不把第一处算作已经定位。
        let locate = format != .epub || origin == navigationRevision || find.fromEnd != nil
        find.count = count
        find.index = count == 0 || !locate ? 0 : find.fromEnd == true ? count : 1
        find.fromEnd = nil
        if let origin, let book {
            let term = query.trimmingCharacters(in: .whitespaces)
            searching = Task { [weak self] in
                let scan = Task.detached(priority: .userInitiated) { book.chapters.indices.filter { !Task.isCancelled && book.text($0).range(of: term, options: .caseInsensitive) != nil } }
                let found = await withTaskCancellationHandler { await scan.value } onCancel: { scan.cancel() }
                guard !Task.isCancelled, let self, find.visible, find.query == query else { return }
                find.chapters = found
                // 手动翻章后仍保留全书命中，下一次显式查找才跳转。
                guard navigationRevision == origin, find.count == 0 else { return }
                if let next = found.first(where: { $0 > self.chapter }) ?? found.first { jump(to: next, last: false) }
            }
        }
        if find.index > 0 { await script("AP.go(\(find.index - 1))") }
    }

    private func step(_ delta: Int) {
        guard find.visible else { showFind(); return }
        let next = find.index == 0 && delta < 0 ? find.count : find.index + delta
        if find.count > 0, (1...find.count).contains(next) || find.chapters.allSatisfy({ $0 == chapter }) {
            find.index = (next - 1 + find.count) % find.count + 1
            Task { if find.visible, find.index > 0 { await script("AP.go(\(find.index - 1))") } }
        } else if let target = delta > 0 ? find.chapters.first(where: { $0 > chapter }) ?? find.chapters.first : find.chapters.last(where: { $0 < chapter }) ?? find.chapters.last { jump(to: target, last: delta < 0) }
    }

    private func jump(to target: Int, last: Bool) {
        open(chapter: target)
        find.fromEnd = last
    }

    // MARK: 后台释放

    var hostWindow: NSWindow? { host?.window ?? shell.window }
    var canSuspend: Bool { loaded && mode == .page && !find.visible }
    var isSuspended: Bool { suspended }
    func suspend() {
        guard !suspended, webView != nil else { return }
        savePosition()
        webView?.stopLoading()
        (webView, loaded, suspended) = (nil, false, true)
    }
    func resume() {
        guard suspended else { return }
        suspended = false
        work = Task { [weak self] in await self?.build() }
    }
}

/// 网页引擎在后台线程取内容，这里加锁保存当前的源码和几个开关
final class PageStore: @unchecked Sendable {
    private let lock = NSLock()
    private var values = (html: Data(), raw: Data?.none, folder: URL(fileURLWithPath: "/"), main: "", token: "", strict: false, loose: Set<String>())

    var html: Data { get { lock.withLock { values.html } } set { lock.withLock { values.html = newValue } } }
    var raw: Data? { get { lock.withLock { values.raw } } set { lock.withLock { values.raw = newValue } } }
    var folder: URL { get { lock.withLock { values.folder } } set { lock.withLock { values.folder = newValue } } }
    var main: String { get { lock.withLock { values.main } } set { lock.withLock { values.main = newValue } } }
    var token: String { get { lock.withLock { values.token } } set { lock.withLock { values.token = newValue } } }
    var strict: Bool { get { lock.withLock { values.strict } } set { lock.withLock { values.strict = newValue } } }

    func isLoose(_ path: String) -> Bool { lock.withLock { values.loose.contains(path) } }
    /// 第一次放宽时返回 true
    func loosen(_ path: String) -> Bool { lock.withLock { values.loose.insert(path).inserted } }

    /// 网页本身用正在编辑的内容，其余从所在目录读，出不去
    func html(_ path: String) -> (data: Data, mime: String)? {
        let (main, folder, raw, html, strict) = lock.withLock { (values.main, values.folder, values.raw, values.html, values.strict && !values.loose.contains(path)) }
        if path == main {
            if let raw { return (raw, "text/html") }
            return strict ? (html, "application/xhtml+xml; charset=utf-8") : (html, "text/html; charset=utf-8")
        }
        guard let file = FileSchemeHandler.resolve(path, in: folder), let data = try? Data(contentsOf: file, options: .mappedIfSafe) else { return nil }
        return (data, FileSchemeHandler.mime(file))
    }
}

/// 网页的查找状态
@MainActor
final class PageFindState: ObservableObject {
    @Published var visible = false
    @Published var query = "" { didSet { if query != oldValue { changed() } } }
    @Published var focus = 0
    @Published var index = 0
    @Published var count = 0
    /// 电子书里含有关键字的章节
    @Published var chapters: [Int] = []
    /// 只有查找触发的翻章需要定位到首处或末处，手动翻章保留阅读位置。
    var fromEnd: Bool?
    var changed: () -> Void = {}

    var status: String {
        if query.isEmpty { return "" }
        let others = chapters.count > 1 ? " · \(chapters.count) 章" : ""
        if count > 0, index == 0 { return "共 \(count) 处" + others }
        return count == 0 ? (chapters.isEmpty ? "无结果" : "") : "\(index)/\(count)" + others
    }
}

/// 单独一层，避免网页视图反过来强引用会话
@MainActor
private final class PageAgent: NSObject, WKNavigationDelegate, WKUIDelegate, WKScriptMessageHandler {
    weak var session: WebDocSession?

    func webView(_ webView: WKWebView, decidePolicyFor action: WKNavigationAction, decisionHandler: @escaping @MainActor (WKNavigationActionPolicy) -> Void) {
        decisionHandler(session?.allows(action) == true ? .allow : .cancel)
    }
    func webView(_ webView: WKWebView, decidePolicyFor response: WKNavigationResponse, decisionHandler: @escaping @MainActor (WKNavigationResponsePolicy) -> Void) {
        decisionHandler(response.canShowMIMEType ? .allow : .cancel) // 不触发下载
    }
    func webView(_ webView: WKWebView, didStartProvisionalNavigation navigation: WKNavigation!) { session?.started(navigation) }
    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) { Task { await session?.finished(navigation) } }
    func webView(_ webView: WKWebView, createWebViewWith configuration: WKWebViewConfiguration, for action: WKNavigationAction, windowFeatures: WKWindowFeatures) -> WKWebView? { nil }
    func webViewWebContentProcessDidTerminate(_ webView: WKWebView) { session?.restart() }
    func userContentController(_ controller: WKUserContentController, didReceive message: WKScriptMessage) { (message.body as? [String: Any]).map { session?.received($0) } }
}
