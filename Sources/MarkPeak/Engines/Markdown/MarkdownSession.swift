import AppKit
import ImageIO
import MarkPeakStyle
import PDFKit
import SwiftUI
import UniformTypeIdentifiers
import WebKit

/// 每个文档窗口一个会话：持有预览 WKWebView，负责渲染、复制、导出、打印。
@MainActor
final class DocumentSession: NSObject, ObservableObject {
    /// 模式顺序即工具栏和「显示」菜单中的顺序。
    /// 编辑为分栏：左侧 Markdown 源码，右侧所见即所得，两侧都能编辑
    enum Mode: String, CaseIterable, Identifiable {
        case preview, edit
        var id: String { rawValue }
        var title: String {
            switch self {
            case .preview: return "预览"
            case .edit: return "编辑"
            }
        }
        var shortcut: KeyEquivalent {
            switch self {
            case .preview: return "1"
            case .edit: return "2"
            }
        }
        /// 右侧渲染结果可直接编辑
        var isEditable: Bool { self == .edit }
    }

    static let zoomKey = "zoom"

    @Published var mode: Mode = .preview {
        didSet { if mode != oldValue { modeDidChange(from: oldValue) } }
    }
    @Published private(set) var sourcePaneOpen = false
    var sourceVisible: Bool { mode.isEditable && sourcePaneOpen }

    final class ToastState: ObservableObject { @Published var message: String? }
    final class ToolbarState: ObservableObject { @Published var value = FormatState() }
    final class SearchState: ObservableObject {
        @Published var query = ""
        @Published var count = 0
        @Published var index = 0
        @Published var searching = false
        @Published var focus = 0
        @Published var matchCase = false
        @Published var regex = false
    }
    final class CountState: ObservableObject {
        @Published var total = 0
        @Published var selected = 0
    }
    /// 磁盘上的文稿被其他应用改写，而这里还有没保存的修改
    @Published private(set) var hasConflict = false
    let counter = CountState()
    @Published private(set) var quickOpenVisible = false
    /// 简历的样式设置和页数，普通文稿为 nil
    @Published private(set) var resume: ResumeState?
    @Published var resumeSheet: ResumeSheet?
    let search = SearchState()
    let toolbar = ToolbarState()
    let notice = ToastState()
    private(set) var toast: String? {
        get { notice.message }
        set { notice.message = newValue }
    }
    @Published private(set) var zoom: CGFloat

    // 查找
    @Published private(set) var findVisible = false
    var findQuery: String {
        get { search.query }
        set {
            guard !search.query.utf8.elementsEqual(newValue.utf8) else { return }
            search.query = newValue
            performFind()
        }
    }
    private(set) var findCount: Int { get { search.count } set { search.count = newValue } }
    private(set) var findIndex: Int { get { search.index } set { search.index = newValue } }
    private(set) var findSearching: Bool { get { search.searching } set { search.searching = newValue } }
    private(set) var findFocusRequest: Int { get { search.focus } set { search.focus = newValue } }
    private var pendingFind: DispatchWorkItem?
    nonisolated static let findDisplayLimit = 5_000

    /// 所见即所得：光标所在处的格式，顶部工具栏据此高亮
    struct FormatState: Equatable {
        var canUndo = false
        var canRedo = false
        var inside = false
        var block = "p"
        var bold = false
        var italic = false
        var strike = false
        var code = false
        var link = false
        var quote = false
        var table = false
        var list = ""

        init() {}

        init(_ dict: [String: Any]) {
            canUndo = dict["canUndo"] as? Bool ?? false
            canRedo = dict["canRedo"] as? Bool ?? false
            inside = dict["inside"] as? Bool ?? false
            block = dict["block"] as? String ?? "p"
            bold = dict["bold"] as? Bool ?? false
            italic = dict["italic"] as? Bool ?? false
            strike = dict["strike"] as? Bool ?? false
            code = dict["code"] as? Bool ?? false
            link = dict["link"] as? Bool ?? false
            quote = dict["quote"] as? Bool ?? false
            table = dict["table"] as? Bool ?? false
            list = dict["list"] as? String ?? ""
        }
    }

    private(set) var formatState: FormatState {
        get { toolbar.value }
        set { if toolbar.value != newValue { toolbar.value = newValue } }
    }

    /// 所见即所得模式下的编辑结果写回文档
    var onEdit: ((String) -> Void)?
    var applySourcePatch: ((String, NSRange, String) -> Void)?

    let webView: WKWebView
    weak var editor: NSTextView?
    var fileURL: URL? {
        didSet {
            guard fileURL != oldValue else { return }
            watchFile()
            if isLoaded, matchesRenderedSource {
                // 内容没有变化：只更新相对地址的基准，保留光标、撤销记录和尚未写回的输入
                webView.callAsyncJavaScript("MarkPeak.setBase(base)", arguments: ["base": baseHref],
                                            in: nil, in: .page, completionHandler: nil)
                return
            }
            lastRendered = nil
            scheduleRender(immediately: true)
        }
    }

    private var markdown = ""
    private(set) var sourceVersion = MarkdownDocument.nextVersion()
    private var lastRendered: UInt64?
    private var matchesRenderedSource: Bool { sourceVersion == lastRendered }
    var confirmPatch: ((UInt64) -> Void)?
    var onVersionedEdit: ((String, UInt64) -> Void)?
    private var renderRevision = 0
    private var editSequence = 0
    private var recoveringRevision: Int?
    private var layoutRevision = 0
    private var isLoaded = false
    private var focusEditorAfterLoad = false
    private var sourceOpenRequest: UUID?
    private var renderWork: DispatchWorkItem?
    private var toastToken = 0
    private let templateURL: URL?
    private var editorMatches: [NSRange] = []
    private var editorMatchIndex = -1
    private var editorFindWork: Task<Void, Never>?
    private var editorFindRequest: UInt64 = 0
    private var flagsMonitor: Any?
    private var webComposing = false
    private static let sessions = NSHashTable<DocumentSession>.weakObjects()
    private static var pendingAnchors: [URL: String] = [:]
    private static var pendingLines: [URL: Int] = [:]
    private var watcher: FileWatcher?
    /// 最近一次确认的磁盘内容，和它不同就是有未保存的修改
    private var diskText = ""
    private var diskFormat: MarkdownDocument.Format?
    private var activation: NSObjectProtocol?
    private var positionRestored = false
    private var countWork: Task<Void, Never>?
    private var selection = ""
    @Published var reverseScroll = false {
        didSet { webView.evaluateJavaScript("MarkPeak.syncScroll(\(reverseScroll))") }
    }
    private func jumpIfNeeded() {
        guard let url = fileURL?.resolvingSymlinksInPath().standardizedFileURL, isLoaded else { return }
        if let line = Self.pendingLines.removeValue(forKey: url) {
            webView.callAsyncJavaScript("MarkPeak.reveal(line)", arguments: ["line": line], in: nil, in: .page, completionHandler: nil)
            if sourceVisible { editorScrollToLine?(Double(line)) }
        }
        guard let id = Self.pendingAnchors.removeValue(forKey: url) else { return }
        webView.callAsyncJavaScript("MarkPeak.jump(id)", arguments: ["id": id], in: nil, in: .page, completionHandler: nil)
    }
    func toggleOutline() { webView.evaluateJavaScript("MarkPeak.toggleOutline()") }
    func refreshImages() { webView.evaluateJavaScript("MarkPeak.refreshImages()") }
    func statistics() {
        let text = markdown
        Task {
            let count = await Task.detached { TextCount.words(inMarkdown: text) }.value
            flash("\(count.formatted()) 字 · 预计阅读 \(TextCount.minutes(for: count)) 分钟")
        }
    }
    func saveImage(_ data: Data, toSource: Bool) {
        guard mode.isEditable, let dir = fileURL?.deletingLastPathComponent() else {
            flash("请先保存文稿，再插入剪贴板图片")
            return
        }
        do {
            guard let path = try storeImage(data, in: dir, name: UUID().uuidString) else { flash("不支持此图片或文件超过 25 MB"); return }
            let value = SourceFormatter.imageMarkdown(path: path, alt: "图片")
            if toSource, let editor { SourceFormatter.insertImages(value, in: editor) }
            else { webView.callAsyncJavaScript("MarkPeak.insertImages(md)", arguments: ["md": value], in: nil, in: .page, completionHandler: nil) }
        } catch { flash("无法保存图片：" + error.localizedDescription) }
    }

    /// 存进同级 assets 目录，返回相对路径。不是图片或太大时返回 nil
    private func storeImage(_ data: Data, in dir: URL, name: String) throws -> String? {
        guard data.count <= 25 * 1024 * 1024,
              let image = CGImageSourceCreateWithData(data as CFData, nil),
              let type = CGImageSourceGetType(image) as String?,
              let ext = UTType(type)?.preferredFilenameExtension,
              ["png","jpg","jpeg","gif","webp","heic","tiff","tif"].contains(ext) else { return nil }
        let folder = dir.appendingPathComponent("assets", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        guard folder.resolvingSymlinksInPath().deletingLastPathComponent().standardizedFileURL.path ==
                dir.resolvingSymlinksInPath().standardizedFileURL.path else { throw CocoaError(.fileWriteNoPermission) }
        try data.write(to: folder.appendingPathComponent(name + "." + ext), options: .withoutOverwriting)
        return "assets/" + name + "." + ext
    }

    init(templateURL: URL? = Bundle.main.url(forResource: "index", withExtension: "html", subdirectory: "web")) {
        zoom = CGFloat(UserDefaults.standard.object(forKey: Self.zoomKey) as? Double ?? 1)
        let config = WKWebViewConfiguration()
        config.preferences.isElementFullscreenEnabled = false
        config.defaultWebpagePreferences.allowsContentJavaScript = true
        config.userContentController.addUserScript(WKUserScript(source: ReadingSettings.shared.style.script, injectionTime: .atDocumentStart, forMainFrameOnly: true))
        let proxy = ScriptMessageProxy()
        config.userContentController.add(proxy, name: "markpeak")
        webView = WKWebView(frame: .zero, configuration: config)
        self.templateURL = templateURL
        super.init()
        Self.sessions.add(self)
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
        // 所见即所得中 ⌘ 点击打开链接：按下 / 松开 ⌘ 时立即刷新光标（WebKit 只在鼠标移动时更新光标）
        flagsMonitor = NSEvent.addLocalMonitorForEvents(matching: [.flagsChanged, .keyDown]) { [weak self] event in
            if event.type == .keyDown {
                let flags = event.modifierFlags.intersection([.command, .shift, .control, .option])
                if event.charactersIgnoringModifiers?.lowercased() == "z", flags == .command || flags == [.command, .shift],
                   let self, mode.isEditable, !webComposing, let window = webView.window, event.window === window,
                   (window.firstResponder as? NSTextInputClient)?.hasMarkedText() != true,
                   let responder = window.firstResponder as? NSView, responder === webView || responder.isDescendant(of: webView) {
                    if flags.contains(.shift) { redoEdit() } else { undoEdit() }
                    return nil
                }
            } else { self?.refreshCursorForModifiers(event) }
            return event
        }
    }

    deinit {
        if let flagsMonitor { NSEvent.removeMonitor(flagsMonitor) }
        if let activation { NotificationCenter.default.removeObserver(activation) }
        countWork?.cancel()
        editorFindWork?.cancel()
    }

    private func refreshCursorForModifiers(_ event: NSEvent) {
        guard mode.isEditable, let window = webView.window, event.window === window else { return }
        let location = window.mouseLocationOutsideOfEventStream
        guard webView.bounds.contains(webView.convert(location, from: nil)),
              let move = NSEvent.mouseEvent(with: .mouseMoved, location: location, modifierFlags: event.modifierFlags,
                                            timestamp: event.timestamp, windowNumber: window.windowNumber,
                                            context: nil, eventNumber: 0, clickCount: 0, pressure: 0)
        else { return }
        webView.mouseMoved(with: move)
    }

    // MARK: 渲染

    func attach(fileURL: URL?, markdown: String, version: UInt64 = MarkdownDocument.nextVersion()) {
        sourceVersion = version
        self.markdown = markdown
        self.fileURL = fileURL
        scheduleRender(immediately: true)
        scheduleCount()
    }

    func update(markdown: String, version: UInt64 = MarkdownDocument.nextVersion()) {
        guard sourceVersion != version else { return }
        sourceVersion = version
        self.markdown = markdown
        scheduleRender(immediately: false)
        scheduleCount()
    }

    private func scheduleRender(immediately: Bool) {
        renderWork?.cancel()
        guard isLoaded, !matchesRenderedSource else { return }
        if immediately {
            flushRender()
        } else {
            let work = DispatchWorkItem { [weak self] in self?.flushRender() }
            renderWork = work
            let bytes = markdown.utf8.count
            let delay = bytes > 204800 ? 0.4 : (bytes > 51200 ? 0.25 : 0.12)
            DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
        }
    }

    private var baseHref: String { fileURL?.deletingLastPathComponent().absoluteString ?? "" }

    private func flushRender() {
        let source = markdown
        lastRendered = sourceVersion
        renderRevision += 1
        editSequence = 0
        recoveringRevision = nil
        let revision = renderRevision
        var start: Any = NSNull()
        if !positionRestored, let fileURL {
            positionRestored = true
            if ReadingSettings.shared.restoresPosition, let line = ReadingPositions.line(for: fileURL) { start = line }
        }
        webView.callAsyncJavaScript("if (start !== null) MarkPeak.openAt(start); return MarkPeak.render(src, base, editable, revision)",
                                    arguments: ["src": source, "base": baseHref, "editable": mode.isEditable, "revision": revision, "start": start],
                                    in: nil, in: .page) { [weak self] result in
            guard let self, self.renderRevision == revision else { return }
            self.jumpIfNeeded()
            if self.focusEditorAfterLoad, case .success = result {
                self.focusEditorAfterLoad = false
                if self.mode.isEditable, !self.sourceVisible, !self.findVisible {
                    self.webView.window?.makeFirstResponder(self.webView)
                    self.webView.evaluateJavaScript("MarkPeak.focusEditor()")
                }
            }
            // 重新渲染后旧 DOM 上的撤销记录已失效（左侧源码用自己的撤销管理器，不受影响）
            if self.mode.isEditable { self.webView.undoManager?.removeAllActions() }
            if self.findVisible, !self.sourceVisible, case .success(let value) = result { self.applyFindInfo(value) }
            if self.sourceVisible, !self.aligningEditor { self.syncPreviewToEditor() }
        }
    }

    /// 所见即所得编辑产生的新 Markdown：记为已渲染，避免重新渲染打断输入
    private func applyEdit(_ source: String, sequence: Int) {
        editSequence = sequence
        markdown = source
        sourceVersion = MarkdownDocument.nextVersion()
        lastRendered = sourceVersion
        confirmPatch?(sourceVersion)
        limitUndoSnapshots()
        onVersionedEdit?(source, sourceVersion)
        onEdit?(source)
        scheduleCount()
    }

    /// SwiftUI 每次改动都在窗口的撤销记录里留一份全文，默认没有上限，只在右侧书写时内存会一直涨。
    /// 只丢弃最早的几份：“已修改”和自动保存照常，右侧和源码的撤销各有自己的记录
    private func limitUndoSnapshots() {
        guard let manager = webView.undoManager, manager.levelsOfUndo == 0 else { return }
        manager.levelsOfUndo = 20
    }

    private func receiveEdit(_ message: [String: Any]) {
        guard message["revision"] as? Int == renderRevision, matchesRenderedSource,
              let sequence = message["sequence"] as? Int, sequence > editSequence else { return }
        guard sequence == editSequence + 1,
              let offset = message["offset"] as? Int, let length = message["length"] as? Int,
              let replacement = message["replacement"] as? String,
              offset >= 0, length >= 0 else { recoverEditSnapshot(); return }
        let previous = markdown as NSString
        guard message["baseLength"] as? Int == previous.length,
              offset <= previous.length, length <= previous.length - offset else { recoverEditSnapshot(); return }
        let range = NSRange(location: offset, length: length)
        let result = previous.replacingCharacters(in: range, with: replacement)
        applySourcePatch?(markdown, range, replacement)
        applyEdit(result, sequence: sequence)
    }

    /// 补丁序号跳跃时从同一渲染版本恢复全文，忽略已被源码编辑取代的结果。
    private func recoverEditSnapshot() {
        let revision = renderRevision
        guard recoveringRevision != revision else { return }
        recoveringRevision = revision
        webView.callAsyncJavaScript("return MarkPeak.editSnapshot(revision)", arguments: ["revision": revision],
                                    in: nil, in: .page) { [weak self] result in
            guard let self, self.renderRevision == revision else { return }
            self.recoveringRevision = nil
            if case .success(let value) = result { self.applySnapshot(value, revision: revision) }
        }
    }

    private func applySnapshot(_ value: Any?, revision: Int) {
        guard revision == renderRevision, matchesRenderedSource,
              let snapshot = value as? [String: Any], let sequence = snapshot["sequence"] as? Int,
              sequence > editSequence, let text = snapshot["markdown"] as? String else { return }
        applyEdit(text, sequence: sequence)
    }

    /// 写回前自检没有通过：文稿保持上一次的内容，由用户决定如何处理刚才的修改
    private func showRejectedEdit(_ draft: String) {
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = "这次修改没有写回文稿"
        alert.informativeText = "写回前检查发现，结果会丢失没有编辑过的内容，已停止写回，文稿保持上一次的内容。\n\n"
            + "可以先拷贝刚才修改的段落，还原后在源码面板中粘贴。"
        alert.addButton(withTitle: "拷贝修改并还原")
        alert.addButton(withTitle: "直接还原")
        let handle: (NSApplication.ModalResponse) -> Void = { [weak self] response in
            if response == .alertFirstButtonReturn {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(draft, forType: .string)
            }
            self?.webView.evaluateJavaScript("MarkPeak.discardEdit()")
        }
        if let window = webView.window {
            alert.beginSheetModal(for: window, completionHandler: handle)
        } else {
            handle(alert.runModal())
        }
    }

    // MARK: 模式与滚动同步

    private func modeDidChange(from old: Mode) {
        focusEditorAfterLoad = !isLoaded && mode.isEditable
        if isLoaded {
            if !matchesRenderedSource {
                scheduleRender(immediately: true)
            } else {
                let revision = renderRevision
                webView.callAsyncJavaScript("return MarkPeak.setMode(editable)", arguments: ["editable": mode.isEditable],
                                            in: nil, in: .page) { [weak self] result in
                    guard let self, self.renderRevision == revision, case .success(let value) = result,
                          let info = value as? [String: Any] else { return }
                    if info["rebuilt"] as? Bool == true { self.webView.undoManager?.removeAllActions() }
                    self.applyFindInfo(info)
                }
            }
        }
        if !mode.isEditable { formatState = FormatState() }
        updateEditorLayout(previouslyShowingSource: old.isEditable && sourcePaneOpen)
    }

    func toggleSourcePane() {
        guard mode.isEditable else { return }
        if sourceOpenRequest != nil {
            sourceOpenRequest = nil
            return
        }
        if !sourcePaneOpen && isLoaded {
            // 用户可能在 80 ms 写回之前切换。先接收最后一笔右侧输入，再让源码接受按键。
            let request = UUID()
            let revision = renderRevision
            sourceOpenRequest = request
            webView.callAsyncJavaScript("return MarkPeak.finishVisualEdit(revision, sequence)",
                                        arguments: ["revision": revision, "sequence": editSequence],
                                        in: nil, in: .page) { [weak self] result in
                guard let self, self.sourceOpenRequest == request else { return }
                self.sourceOpenRequest = nil
                if case .success(let value) = result { self.applySnapshot(value, revision: revision) }
                self.sourcePaneOpen = true
                if self.mode.isEditable { self.updateEditorLayout(previouslyShowingSource: false) }
            }
            return
        }
        let wasVisible = sourceVisible
        sourcePaneOpen.toggle()
        updateEditorLayout(previouslyShowingSource: wasVisible)
    }

    private func updateEditorLayout(previouslyShowingSource: Bool) {
        layoutRevision += 1
        let revision = layoutRevision
        aligningEditor = sourceVisible
        if findVisible, previouslyShowingSource != sourceVisible {
            clearFindHighlights(inPreview: !previouslyShowingSource, select: false)
            if sourceVisible {
                resetFindInfo(searching: !findQuery.isEmpty)
                needsSourceFind = true
            } else {
                needsSourceFind = false
                performFind()
            }
        }
        DispatchQueue.main.async { [weak self] in
            guard let self, self.layoutRevision == revision else { return }
            if self.sourceVisible { self.alignEditorToPreview() }
            guard !self.findVisible else { return }
            if self.sourceVisible, let editor = self.editor {
                editor.window?.makeFirstResponder(editor)
                self.sourceSelectionDidChange()
            } else {
                self.webView.window?.makeFirstResponder(self.webView)
                if self.mode.isEditable {
                    self.webView.evaluateJavaScript("MarkPeak.focusEditor()")
                }
            }
        }
    }

    var editorScrollToLine: ((Double) -> Void)?
    /// 进入编辑后左侧源码尚未对齐到右侧阅读位置
    private(set) var aligningEditor = false

    private func alignEditorToPreview() {
        guard isLoaded else {
            aligningEditor = false
            return
        }
        let revision = layoutRevision
        webView.callAsyncJavaScript("return MarkPeak.anchor()", arguments: [:], in: nil, in: .page) { [weak self] result in
            guard let self, self.layoutRevision == revision else { return }
            if self.sourceVisible, case .success(let value) = result, let line = (value as? NSNumber)?.doubleValue {
                self.editorScrollToLine?(line)
            }
            self.aligningEditor = false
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

    // MARK: 查找（⌘F）：预览在渲染结果中查找，编辑在左侧源码中查找

    func showFind() {
        let wasVisible = findVisible
        findVisible = true
        findFocusRequest += 1
        if !wasVisible, !findQuery.isEmpty { performFind() }
    }

    func hideFind() {
        guard findVisible else { return }
        pendingFind?.cancel()
        findVisible = false
        clearFindHighlights(inPreview: !sourceVisible, select: true)
        resetFindInfo(searching: false)
        if !sourceVisible {
            webView.window?.makeFirstResponder(webView)
        } else if let editor {
            editor.window?.makeFirstResponder(editor)
        }
    }

    func findNext() { stepFind(1) }
    func findPrevious() { stepFind(-1) }

    private func stepFind(_ delta: Int) {
        guard findVisible else {
            showFind()
            return
        }
        if !sourceVisible {
            guard isLoaded else { return }
            webView.callAsyncJavaScript("return MarkPeak.findStep(d)", arguments: ["d": delta], in: nil, in: .page) { [weak self] result in
                if case .success(let value) = result { self?.applyFindInfo(value) }
            }
        } else if !editorMatches.isEmpty {
            selectEditorMatch((editorMatchIndex + delta + editorMatches.count) % editorMatches.count, reveal: true)
        }
    }

    func performFind() {
        pendingFind?.cancel()
        guard findVisible else { return }
        editorFindWork?.cancel()
        editorFindRequest &+= 1
        if findQuery.isEmpty { runFind(); return }
        resetFindInfo(searching: true)
        let job = DispatchWorkItem { [weak self] in self?.runFind() }
        pendingFind = job
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.1, execute: job)
    }

    private func runFind() {
        guard findVisible else { return }
        if !sourceVisible {
            guard isLoaded else { return }
            resetFindInfo(searching: !findQuery.isEmpty)
            let query = findQuery
            webView.callAsyncJavaScript("return MarkPeak.find(q)", arguments: ["q": query], in: nil, in: .page) { [weak self] result in
                guard let self, self.findVisible, !self.sourceVisible, query.utf8.elementsEqual(self.findQuery.utf8) else { return }
                switch result {
                case .success(let value): self.applyFindInfo(value)
                case .failure: self.resetFindInfo(searching: false)
                }
            }
        } else {
            searchEditor(reveal: true)
        }
    }

    private func applyFindInfo(_ value: Any?) {
        guard findVisible, !sourceVisible, let dict = value as? [String: Any],
              let query = dict["query"] as? String, query.utf8.elementsEqual(findQuery.utf8) else { return }
        findCount = (dict["count"] as? NSNumber)?.intValue ?? 0
        findIndex = (dict["index"] as? NSNumber)?.intValue ?? 0
        findSearching = false
    }

    private func resetFindInfo(searching: Bool) {
        findSearching = searching
        findCount = 0
        findIndex = 0
    }

    private func clearFindHighlights(inPreview: Bool, select: Bool) {
        if inPreview {
            guard isLoaded else { return }
            webView.callAsyncJavaScript("MarkPeak.closeFind(select)", arguments: ["select": select], in: nil, in: .page, completionHandler: nil)
        } else {
            editorFindWork?.cancel()
            editorFindRequest &+= 1
            needsSourceFind = false
            if let editor, let layout = editor.layoutManager {
                clearPaintedEditorMatches(layout, length: editor.textStorage?.length ?? 0)
            }
            editorMatches = []
            editorMatchIndex = -1
        }
    }

    private static let editorFindColor = NSColor.systemYellow.withAlphaComponent(0.35)
    private static let editorFindCurrentColor = NSColor.systemOrange.withAlphaComponent(0.75)

    private var paintedEditorMatches: [NSRange: Bool] = [:]
    private var needsSourceFind = false
    private var editorFindRevision: UInt64?
    private var editorRevision: UInt64? { (editor as? MarkPeakTextView)?.sourceIndex.revision }

    /// 首次创建或重新展开源码后，在文本追平时切换查找目标。
    func sourceEditorDidAppear() {
        guard sourceVisible, findVisible, needsSourceFind else { return }
        needsSourceFind = false
        searchEditor(reveal: true)
    }

    private func clearPaintedEditorMatches(_ layout: NSLayoutManager, length: Int) {
        if editorFindRevision != editorRevision, !paintedEditorMatches.isEmpty {
            // 组字或撤销会移动临时属性，旧命中的坐标已经失效。
            layout.removeTemporaryAttribute(.backgroundColor, forCharacterRange: NSRange(location: 0, length: length))
            paintedEditorMatches.removeAll(keepingCapacity: true)
            return
        }
        for range in paintedEditorMatches.keys {
            let valid = NSIntersectionRange(range, NSRange(location: 0, length: length))
            if valid.length > 0 { layout.removeTemporaryAttribute(.backgroundColor, forCharacterRange: valid) }
        }
        paintedEditorMatches.removeAll(keepingCapacity: true)
    }

    private var searchOptions: NSString.CompareOptions {
        var options: NSString.CompareOptions = search.matchCase ? [] : [.caseInsensitive]
        if search.regex { options.insert(.regularExpression) }
        return options
    }

    /// 查找和全部替换共用同一份结果。正则按行匹配 ^ 和 $，跳过零长度的匹配
    nonisolated static func matches(of query: String, in text: String, options: NSString.CompareOptions,
                                    limit: Int = .max) -> [NSRange] {
        let string = text as NSString
        var found: [NSRange] = []
        if options.contains(.regularExpression) {
            var flags: NSRegularExpression.Options = [.anchorsMatchLines]
            if options.contains(.caseInsensitive) { flags.insert(.caseInsensitive) }
            guard let regex = try? NSRegularExpression(pattern: query, options: flags) else { return [] }
            // 单次匹配可能很久没有结果，运行中也要能响应取消
            regex.enumerateMatches(in: text, options: .reportProgress, range: NSRange(location: 0, length: string.length)) { match, _, stop in
                if let range = match?.range, range.length > 0 { found.append(range) }
                if found.count >= limit || Task.isCancelled { stop.pointee = true }
            }
            return found
        }
        var start = 0
        while start < string.length, found.count < limit, !Task.isCancelled {
            let range = string.range(of: query, options: options, range: NSRange(location: start, length: string.length - start))
            if range.location == NSNotFound || range.length == 0 { break }
            found.append(range)
            start = NSMaxRange(range)
        }
        return found
    }

    func replaceFound(with replacement: String, all: Bool) {
        guard sourceVisible, let editor, !editor.hasMarkedText(), !findQuery.isEmpty,
              !findSearching, editorFindRevision == editorRevision,
              editorMatches.indices.contains(editorMatchIndex) else { return }
        guard all else {
            let range = editorMatches[editorMatchIndex]
            editor.insertText(replacement, replacementRange: range)
            // 从替换后的文字末尾继续找，避免替换内容含有查找内容时停在原处
            editor.setSelectedRange(NSRange(location: range.location + (replacement as NSString).length, length: 0))
            searchEditor(reveal: true)
            return
        }
        let request = editorFindRequest
        let snapshot = editor.string
        let query = findQuery
        let options = searchOptions
        findSearching = true
        Task {
            let value = await Task.detached(priority: .userInitiated) {
                let string = snapshot as NSString
                let result = NSMutableString()
                var end = 0
                for range in Self.matches(of: query, in: snapshot, options: options) {
                    result.append(string.substring(with: NSRange(location: end, length: range.location - end)))
                    result.append(replacement)
                    end = NSMaxRange(range)
                }
                result.append(string.substring(from: end))
                return result as String
            }.value
            // 只有当前请求可以结束搜索，过期结果不能清除下一次查询的状态。
            guard request == editorFindRequest else { return }
            findSearching = false
            guard editor === self.editor, editorFindRevision == editorRevision, query == findQuery,
                  options == searchOptions, !editor.hasMarkedText(), sourceVisible, findVisible else { return }
            let caret = editor.selectedRange().location
            editor.insertText(value, replacementRange: NSRange(location: 0, length: (editor.string as NSString).length))
            editor.setSelectedRange(NSRange(location: min(caret, (value as NSString).length), length: 0))
            editor.scrollRangeToVisible(editor.selectedRange())
        }
    }

    private func searchEditor(reveal: Bool, debounced: Bool = false) {
        editorFindWork?.cancel()
        editorFindRequest &+= 1
        let request = editorFindRequest
        let query = findQuery
        resetFindInfo(searching: !query.isEmpty)
        editorMatches = []
        if reveal || query.isEmpty { editorMatchIndex = -1 }
        guard let editor, let layout = editor.layoutManager else {
            needsSourceFind = !query.isEmpty
            return
        }
        needsSourceFind = false
        clearPaintedEditorMatches(layout, length: editor.textStorage?.length ?? 0)
        guard !query.isEmpty else { return }
        let revision = editorRevision
        let editorID = ObjectIdentifier(editor)
        let options = searchOptions
        if search.regex, (try? NSRegularExpression(pattern: query)) == nil {
            resetFindInfo(searching: false)
            flash("正则表达式无效")
            return
        }
        // 编辑器和布局只在主线程访问，工作任务持有不可变文本快照。
        editorFindWork = Task.detached(priority: .userInitiated) { [weak self, snapshot = editor.string] in
            if debounced { try? await Task.sleep(for: .milliseconds(150)) }
            guard !Task.isCancelled else { return }
            let matches = Self.matches(of: query, in: snapshot, options: options, limit: Self.findDisplayLimit + 1)
            guard !Task.isCancelled else { return }
            await self?.applyEditorFind(matches, request: request, editorID: editorID, revision: revision, reveal: reveal)
        }
    }

    private func applyEditorFind(_ matches: [NSRange], request: UInt64, editorID: ObjectIdentifier,
                                 revision: UInt64?, reveal: Bool) {
        guard request == editorFindRequest else { return }
        findSearching = false
        guard findVisible, sourceVisible, editorRevision == revision,
              let editor, ObjectIdentifier(editor) == editorID else { return }
        editorFindRevision = revision
        editorMatches = matches
        findCount = matches.count
        guard !matches.isEmpty else {
            editorMatchIndex = -1
            return
        }
        let index: Int
        if reveal {
            let caret = editor.selectedRange().location
            let next = editorMatchBoundary { $0.location < caret }
            index = next < matches.count ? next : 0
        } else {
            index = min(max(editorMatchIndex, 0), matches.count - 1)
        }
        selectEditorMatch(index, reveal: reveal)
    }

    private func editorMatchBoundary(precedes: (NSRange) -> Bool) -> Int {
        var low = 0, high = editorMatches.count
        while low < high {
            let mid = (low + high) / 2
            if precedes(editorMatches[mid]) { low = mid + 1 } else { high = mid }
        }
        return low
    }

    func updateEditorFindHighlights() {
        guard sourceVisible, findVisible, !editorMatches.isEmpty, editorFindRevision == editorRevision, let editor,
              let container = editor.textContainer, let layout = editor.layoutManager else { return }
        let origin = editor.textContainerOrigin
        let viewport = editor.visibleRect.offsetBy(dx: -origin.x, dy: -origin.y)
        let glyphs = layout.glyphRange(forBoundingRect: viewport, in: container)
        let visible = layout.characterRange(forGlyphRange: glyphs, actualGlyphRange: nil)
        let low = editorMatchBoundary { NSMaxRange($0) <= visible.location }
        var desired: [NSRange: Bool] = [:]
        for i in low..<min(editorMatches.count, low + Self.findDisplayLimit) {
            let range = editorMatches[i]
            if range.location >= NSMaxRange(visible) { break }
            desired[range] = i == editorMatchIndex
        }
        if editorMatches.indices.contains(editorMatchIndex) {
            let current = editorMatches[editorMatchIndex]
            if NSIntersectionRange(current, visible).length > 0 { desired[current] = true }
        }
        for (range, _) in paintedEditorMatches where desired[range] == nil {
            layout.removeTemporaryAttribute(.backgroundColor, forCharacterRange: range)
        }
        for (range, current) in desired where paintedEditorMatches[range] != current {
            layout.addTemporaryAttribute(.backgroundColor, value: current ? Self.editorFindCurrentColor : Self.editorFindColor,
                                         forCharacterRange: range)
        }
        paintedEditorMatches = desired
    }

    private func selectEditorMatch(_ index: Int, reveal: Bool) {
        guard let editor, !editor.hasMarkedText(), editorFindRevision == editorRevision, editorMatches.indices.contains(index),
              NSMaxRange(editorMatches[index]) <= (editor.textStorage?.length ?? 0) else { return }
        editorMatchIndex = index
        findIndex = index + 1
        let match = editorMatches[index]
        if reveal {
            editor.setSelectedRange(match)
            editor.scrollRangeToVisible(match)
            editor.showFindIndicator(for: match)
        }
        updateEditorFindHighlights()
    }

    func editorTextDidChange() {
        guard findVisible, sourceVisible else { return }
        searchEditor(reveal: false, debounced: true)
    }

    // MARK: 所见即所得格式

    /// 编辑中光标在左侧源码里：工具栏作用于源码
    private var sourceFocused: Bool {
        guard sourceVisible, let editor, let window = editor.window else { return false }
        return window.firstResponder === editor
    }

    func format(_ command: String) {
        guard mode.isEditable, isLoaded else { return }
        if sourceFocused, let editor {
            SourceFormatter.apply(command, in: editor)
            sourceSelectionDidChange()
            return
        }
        webView.window?.makeFirstResponder(webView)
        webView.callAsyncJavaScript("MarkPeak.format(cmd)", arguments: ["cmd": command], in: nil, in: .page, completionHandler: nil)
    }

    /// 左侧源码的光标移动：更新工具栏高亮
    func sourceSelectionDidChange() {
        guard sourceFocused, let editor else { return }
        let range = editor.selectedRange()
        select(range.length > 0 && range.length <= 1_000_000 ? (editor.string as NSString).substring(with: range) : "")
        var state = SourceFormatter.state(of: editor)
        state.canUndo = editor.undoManager?.canUndo ?? false
        state.canRedo = editor.undoManager?.canRedo ?? false
        if state != formatState { formatState = state }
    }

    /// 菜单里的撤销 / 重做：正文和源码走各自的记录，查找框等输入框仍由系统处理
    func undoFromMenu(redo: Bool) {
        let responder = webView.window?.firstResponder
        let otherWindow = NSApp.keyWindow.map { $0 !== webView.window } ?? false // 链接、代码语言等弹窗里的输入框
        if mode.isEditable, !otherWindow, responder === editor || !(responder is NSTextView) {
            if redo { redoEdit() } else { undoEdit() }
        } else {
            NSApp.sendAction(Selector(redo ? "redo:" : "undo:"), to: nil, from: nil)
        }
    }

    // 可视编辑区按 Markdown 补丁撤销，左侧源码使用独立撤销管理器。
    func undoEdit() {
        if sourceFocused, let manager = editor?.undoManager {
            if manager.canUndo { manager.undo() }
            return
        }
        webView.window?.makeFirstResponder(webView)
        webView.evaluateJavaScript("MarkPeak.undo()")
    }

    func redoEdit() {
        if sourceFocused, let manager = editor?.undoManager {
            if manager.canRedo { manager.redo() }
            return
        }
        webView.window?.makeFirstResponder(webView)
        webView.evaluateJavaScript("MarkPeak.redo()")
    }

    /// 插入本地图片：已保存的文档写相对路径，未保存的写绝对路径
    func insertImage() {
        guard mode.isEditable, isLoaded else { return }
        let toSource = sourceFocused
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.image]
        panel.allowsMultipleSelection = true
        panel.canChooseDirectories = false
        if let dir = fileURL?.deletingLastPathComponent() { panel.directoryURL = dir }
        let done: (NSApplication.ModalResponse) -> Void = { [weak self] response in
            guard let self, self.mode.isEditable, response == .OK else { return }
            let dir = self.fileURL?.deletingLastPathComponent()
            let markdown = panel.urls.map { url in
                let path = dir.map { Self.relativePath(of: url, from: $0) } ?? url.path
                return SourceFormatter.imageMarkdown(path: path, alt: url.deletingPathExtension().lastPathComponent)
            }.joined()
            if toSource, let editor = self.editor {
                editor.window?.makeFirstResponder(editor)
                SourceFormatter.insertImages(markdown, in: editor)
            } else {
                self.webView.window?.makeFirstResponder(self.webView)
                self.webView.callAsyncJavaScript("MarkPeak.insertImages(markdown)", arguments: ["markdown": markdown],
                                                 in: nil, in: .page, completionHandler: nil)
            }
        }
        let chooseImages = {
            if let window = self.webView.window {
                panel.beginSheetModal(for: window, completionHandler: done)
            } else {
                done(panel.runModal())
            }
        }
        if toSource {
            chooseImages()
        } else {
            webView.evaluateJavaScript("MarkPeak.rememberImageSelection()") { _, error in
                if error == nil, self.mode.isEditable { chooseImages() }
            }
        }
    }

    static func relativePath(of url: URL, from dir: URL) -> String {
        let base = dir.resolvingSymlinksInPath().standardizedFileURL.pathComponents
        let target = url.resolvingSymlinksInPath().standardizedFileURL.pathComponents
        var common = 0
        while common < base.count, common < target.count, base[common] == target[common] { common += 1 }
        let ups = Array(repeating: "..", count: base.count - common)
        return (ups + target[common...]).joined(separator: "/")
    }

    func editLink() {
        guard mode.isEditable, isLoaded else { return }
        if sourceFocused, let editor {
            let existing = SourceFormatter.link(in: editor)
            prompt(title: existing == nil ? "插入链接" : "编辑链接", message: "输入链接地址（网址、相对路径或 #标题锚点）",
                   value: existing?.href ?? "", placeholder: "https://",
                   removeTitle: existing == nil ? nil : "移除链接") { [weak self, weak editor] url in
                guard let self, let editor else { return }
                editor.window?.makeFirstResponder(editor)
                SourceFormatter.applyLink(url, in: editor)
                self.sourceSelectionDidChange()
            }
            return
        }
        webView.callAsyncJavaScript("return MarkPeak.linkInfo()", arguments: [:], in: nil, in: .page) { [weak self] result in
            guard let self, case .success(let value) = result, let info = value as? [String: Any] else { return }
            let hasLink = (info["hasLink"] as? Bool) ?? false
            self.prompt(title: hasLink ? "编辑链接" : "插入链接", message: "输入链接地址（网址、相对路径或 #标题锚点）",
                        value: info["href"] as? String ?? "", placeholder: "https://",
                        removeTitle: hasLink ? "移除链接" : nil) { [weak self] url in
                guard let self else { return }
                self.webView.window?.makeFirstResponder(self.webView)
                self.webView.callAsyncJavaScript("MarkPeak.applyLink(url)", arguments: ["url": url], in: nil, in: .page, completionHandler: nil)
            }
        }
    }

    private func editCodeLanguage(_ current: String) {
        prompt(title: "代码块语言", message: "如 swift、js、python；留空为纯文本", value: current, placeholder: "纯文本", removeTitle: nil) { [weak self] lang in
            guard let self else { return }
            self.webView.window?.makeFirstResponder(self.webView)
            self.webView.callAsyncJavaScript("MarkPeak.setCodeLang(lang)", arguments: ["lang": lang], in: nil, in: .page, completionHandler: nil)
        }
    }

    /// 单行输入弹窗；点「移除」时回调空字符串
    private func prompt(title: String, message: String, value: String, placeholder: String,
                        removeTitle: String?, completion: @escaping (String) -> Void) {
        let alert = NSAlert()
        alert.messageText = title
        alert.informativeText = message
        let field = NSTextField(frame: NSRect(x: 0, y: 0, width: 300, height: 24))
        field.stringValue = value
        field.placeholderString = placeholder
        alert.accessoryView = field
        alert.addButton(withTitle: "确定")
        alert.addButton(withTitle: "取消")
        if let removeTitle { alert.addButton(withTitle: removeTitle) }
        alert.window.initialFirstResponder = field
        let handle: (NSApplication.ModalResponse) -> Void = { response in
            switch response {
            case .alertFirstButtonReturn: completion(field.stringValue.trimmingCharacters(in: .whitespacesAndNewlines))
            case .alertThirdButtonReturn: completion("")
            default: break
            }
        }
        if let window = webView.window {
            alert.beginSheetModal(for: window, completionHandler: handle)
        } else {
            handle(alert.runModal())
        }
    }

    // MARK: 缩放

    func setZoom(_ value: CGFloat) {
        zoom = min(2.5, max(0.6, (value * 10).rounded() / 10))
        UserDefaults.standard.set(Double(zoom), forKey: Self.zoomKey)
        webView.pageZoom = zoom
    }

    // MARK: 复制

    // 所有文档共用系统剪贴板，后台编码完成时仅允许最新的复制操作写入。
    private static var richCopyRequest = UUID()

    func copyRich(to pasteboard: NSPasteboard = .general) {
        guard isLoaded else { return }
        let request = UUID()
        Self.richCopyRequest = request
        let changeCount = pasteboard.changeCount
        webView.callAsyncJavaScript("return await MarkPeak.copyRich(theme)", arguments: ["theme": ReadingSettings.shared.copyTheme.rawValue],
                                    in: nil, in: .page) { [weak self] result in
            guard let self, case .success(let value) = result, let dict = value as? [String: Any],
                  let html = dict["html"] as? String, let text = dict["text"] as? String else {
                self?.flash("复制失败")
                return
            }
            Task { @MainActor [weak self] in
                let embedded = await Task.detached(priority: .userInitiated) {
                    ImageEmbedder.clipboardHTML(html)
                }.value
                guard Self.richCopyRequest == request, pasteboard.changeCount == changeCount else { return }
                let item = NSPasteboardItem()
                item.setData(embedded, forType: .html)
                // AppKit 的 HTML 导入在主线程执行，保留原本的 RTF 格式兼容性。
                if let rtf = Self.rtf(fromHTML: html) { item.setData(rtf, forType: .rtf) }
                item.setString(text, forType: .string)
                guard Self.richCopyRequest == request, pasteboard.changeCount == changeCount else { return }
                pasteboard.clearContents()
                if pasteboard.writeObjects([item]) {
                    self?.flash("已复制为富文本，可直接粘贴到公众号、文档或邮件")
                } else {
                    self?.flash("复制失败")
                }
            }
        }
    }

    static func rtf(fromHTML html: String) -> Data? {
        guard html.utf8.count <= 204800 else { return nil }
        let local = html.replacingOccurrences(of: #"(?is)<(?:img|source|video|audio|iframe|link|object)\b[^>]*>"#,
                                              with: "", options: .regularExpression)
        let wrapped = "<!doctype html><meta charset=\"utf-8\">\(local)"
        guard let attributed = try? NSAttributedString(data: Data(wrapped.utf8),
                                                       options: [.documentType: NSAttributedString.DocumentType.html,
                                                                 .characterEncoding: String.Encoding.utf8.rawValue],
                                                       documentAttributes: nil) else { return nil }
        return try? attributed.data(from: NSRange(location: 0, length: attributed.length),
                                    documentAttributes: [.documentType: NSAttributedString.DocumentType.rtf])
    }

    // MARK: 导出

    private static let htmlExportQueue = DispatchQueue(label: "MarkPeak.htmlExport", qos: .userInitiated)

    private var exportBaseName: String {
        resume?.fileName ?? fileURL?.deletingPathExtension().lastPathComponent ?? "未命名"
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
        if resume != nil {
            // 简历固定 A4，不带页码，没有需要选择的选项
            export(type: .pdf, ext: "pdf", name: "PDF") { [weak self] url in try await self?.writePDF(to: url) }
            return
        }
        let options = ExportChoices()
        export(type: .pdf, ext: "pdf", name: "PDF", accessory: PDFOptionsView(choices: options)) { [weak self] url in
            options.pdf.save(to: .standard)
            try await self?.writePDF(to: url, options: options.pdf)
        }
    }

    func exportWord() {
        export(type: UTType("org.openxmlformats.wordprocessingml.document") ?? .data, ext: "docx", name: "Word 文档") { [weak self] url in
            try await self?.writeWord(to: url)
        }
    }

    func exportImage() {
        if resume != nil {
            export(type: .png, ext: "png", name: "图片") { [weak self] url in try await self?.writeImages(to: url) }
            return
        }
        let options = ExportChoices()
        export(type: .png, ext: "png", name: "长图", accessory: ImageOptionsView(choices: options)) { [weak self] url in
            options.image.save(to: .standard)
            try await self?.writeImages(to: url, options: options.image)
        }
    }

    private func export(type: UTType, ext: String, name: String, accessory: some View = EmptyView(), write: @escaping @MainActor (URL) async throws -> Void) {
        guard isLoaded else { return }
        askSaveURL(type: type, ext: ext, accessory: accessory is EmptyView ? nil : NSHostingView(rootView: accessory)) { [weak self] url in
            self?.flash("正在导出\(name)…", keep: true)
            Task { @MainActor in
                do {
                    try await write(url)
                    self?.flash("已导出\(name)")
                } catch {
                    self?.flash("没有导出\(name)")
                    self?.presentError(error)
                }
            }
        }
    }

    /// 右侧刚输入、还没写回的文字也要导出
    private func exportPage(width: CGFloat, height: CGFloat = 1200, style: ReadingStyle, dark: Bool = false) async throws -> ExportPage {
        guard let templateURL else { throw ExportPage.Failure(message: "找不到预览模板。") }
        if mode.isEditable, isLoaded {
            let revision = renderRevision
            let value = try? await webView.callAsyncJavaScript("return MarkPeak.finishVisualEdit(revision, sequence)",
                                                               arguments: ["revision": revision, "sequence": editSequence], in: nil, contentWorld: .page)
            applySnapshot(value ?? nil, revision: revision)
        }
        let page = ExportPage(templateURL: templateURL, width: width, height: height, style: style, dark: dark)
        try await page.open(markdown, base: baseHref)
        return page
    }

    func writePDF(to url: URL, options: PDFOptions = PDFOptions()) async throws {
        if resume != nil {
            try await resumePDF().write(to: url, options: .atomic)
            return
        }
        let page = try await exportPage(width: options.paper.size.width, style: ReadingSettings.shared.style)
        try await page.pdf(options, title: exportBaseName).write(to: url, options: .atomic)
    }

    private func resumePage() async throws -> ExportPage {
        try await exportPage(width: 794, height: 1123, style: ReadingSettings.shared.style)
    }

    func resumePDF() async throws -> Data {
        try await resumePage().resumePDF(title: exportBaseName)
    }

    func writeWord(to url: URL) async throws {
        var style = ReadingStyle()
        style.theme = .plain
        let page = try await exportPage(width: resume == nil ? 712 : 794, style: style)
        try await page.word(title: exportBaseName, resume: resume).write(to: url, options: .atomic)
    }

    /// 保存面板只确认过「名称.png」。已有「名称-1.png」等文件时改用「名称 2」，不覆盖它们
    static func unusedName(_ base: URL, count: Int) -> URL {
        let taken = { (name: URL) in (1...count).contains { FileManager.default.fileExists(atPath: "\(name.path)-\($0).png") } }
        var name = base, serial = 2
        while taken(name) {
            name = base.deletingLastPathComponent().appendingPathComponent("\(base.lastPathComponent) \(serial)")
            serial += 1
        }
        return name
    }

    /// 太长时分成「名称-1.png」「名称-2.png」…
    func writeImages(to url: URL, options: ImageOptions = ImageOptions()) async throws {
        var base = url.deletingPathExtension()
        let write: (CGImage, Int, Int) async throws -> Void = { [weak self] image, index, count in
            if count > 1 { self?.flash("正在导出长图 \(index + 1) / \(count)…", keep: true) }
            if count > 1, index == 0 { base = Self.unusedName(base, count: count) }
            let target = count == 1 ? url : base.deletingLastPathComponent().appendingPathComponent("\(base.lastPathComponent)-\(index + 1).png")
            try await Task.detached(priority: .userInitiated) { try ExportPage.png(image).write(to: target, options: .atomic) }.value
        }
        if resume != nil {
            try await resumePage().resumeImages(scale: 2.5, write: write)
            return
        }
        var style = ReadingSettings.shared.style
        style.width = Double(options.width.points)
        let page = try await exportPage(width: options.width.points, style: style, dark: options.dark)
        try await page.call("document.documentElement.classList.add('mp-image'); await new Promise(done => setTimeout(done, 0))")
        try await page.images(scale: options.width.scale, limit: 30_000 / options.width.scale, write: write)
    }

    /// 生成自包含的 HTML：内联样式表，本地图片转 data URI；深浅色跟随阅读者系统
    func writeHTML(to url: URL, completion: @escaping (Error?) -> Void) {
        webView.callAsyncJavaScript("return await MarkPeak.exportPage()", arguments: [:],
                                    in: nil, in: .page) { [weak self] result in
            guard let self else { return }
            let dict: [String: Any]
            switch result {
            case .success(let value): dict = value as? [String: Any] ?? [:]
            case .failure(let error): completion(error); return
            }
            let body = dict["body"] as? String ?? ""
            let images = dict["images"] as? [String: String] ?? [:]
            // 简历的版面写在正文容器上
            var article = "class=\"markpeak\""
            var page = ""
            if let cv = dict["cv"] as? [String: Any], let style = cv["style"] as? String, let vars = cv["vars"] as? String {
                article = "class=\"markpeak mp-cv\" data-cv=\"\(Self.escapeHTML(style))\"\(cv["photo"] as? Bool == true ? " data-cv-photo" : "")\(cv["left"] as? Bool == true ? " data-cv-left" : "") style=\"\(Self.escapeHTML(vars))\""
                page = "\n@page { size: A4; margin: 0; }"
            }
            let title = (dict["title"] as? String).flatMap { $0.isEmpty ? nil : $0 } ?? self.exportBaseName
            let escapedTitle = Self.escapeHTML(title)
            let theme = ReadingSettings.shared.style.htmlAttributes
            let cssURL = Bundle.main.url(forResource: "style", withExtension: "css", subdirectory: "web")
            Self.htmlExportQueue.async {
                let css = cssURL.flatMap { try? String(contentsOf: $0, encoding: .utf8) } ?? ""
                let header = """
                <!doctype html>
                <html lang="zh-CN"\(theme)>
                <head>
                <meta charset="utf-8">
                <meta name="viewport" content="width=device-width, initial-scale=1">
                <meta name="generator" content="MarkPeak">
                <title>\(escapedTitle)</title>
                <style>
                \(css)\(page)
                </style>
                </head>
                <body>
                <article \(article)>

                """
                let footer = "\n</article>\n</body>\n</html>\n"
                do {
                    try ImageEmbedder.writePage(header: header, body: body, footer: footer, originals: images, to: url)
                    DispatchQueue.main.async { completion(nil) }
                } catch {
                    DispatchQueue.main.async { completion(error) }
                }
            }
        }
    }

    func printDocument() {
        guard isLoaded else { return }
        guard let window = webView.window else { return }
        if resume != nil {
            Task {
                do {
                    guard let pdf = PDFDocument(data: try await resumePDF()) else { throw ExportPage.Failure(message: "无法生成打印内容。") }
                    let info = PDFOptions().printInfo
                    (info.topMargin, info.bottomMargin, info.leftMargin, info.rightMargin) = (0, 0, 0, 0)
                    pdf.printOperation(for: info, scalingMode: .pageScaleToFit, autoRotate: false)?
                        .runModal(for: window, delegate: nil, didRun: nil, contextInfo: nil)
                } catch { presentError(error) }
            }
            return
        }
        let info = PDFOptions().printInfo
        let operation = webView.printOperation(with: info)
        operation.jobTitle = exportBaseName
        if let view = operation.view, view.frame.isEmpty { view.frame = NSRect(origin: .zero, size: info.paperSize) }
        operation.runModal(for: window, delegate: nil, didRun: nil, contextInfo: nil)
    }

    private func askSaveURL(type: UTType, ext: String, accessory: NSView? = nil, then handler: @escaping (URL) -> Void) {
        let panel = NSSavePanel()
        if let accessory {
            accessory.setFrameSize(accessory.fittingSize)
            panel.accessoryView = accessory
        }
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

    /// keep：一直显示到下一条提示，用于耗时的导出
    func flash(_ message: String, keep: Bool = false) {
        toastToken += 1
        let token = toastToken
        withAnimation(.easeOut(duration: 0.18)) { toast = message }
        guard !keep else { return }
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.8) { [weak self] in
            guard let self, self.toastToken == token else { return }
            withAnimation(.easeIn(duration: 0.25)) { self.toast = nil }
        }
    }

    func handleMessage(_ body: Any) {
        guard let dict = body as? [String: Any], let type = dict["type"] as? String else { return }
        switch type {
        case "scroll":
            if reverseScroll, sourceVisible, let line = dict["line"] as? Double, line.isFinite, abs(line) < 100_000_000 { editorScrollToLine?(line) }
        case "position":
            guard ReadingSettings.shared.restoresPosition, let fileURL, let line = (dict["line"] as? NSNumber)?.doubleValue, line.isFinite else { return }
            ReadingPositions.save(line, for: fileURL)
        case "resume":
            let state = ResumeState(dict["state"])
            if resume != state { resume = state }
        case "selection": select(dict["text"] as? String ?? "")
        case "composition": webComposing = dict["active"] as? Bool == true
        case "imageTooLarge": flash("图片超过 25 MB")
        case "image":
            if let raw = dict["data"] as? String, raw.utf8.count <= 35_000_000, let data = Data(base64Encoded: raw) {
                saveImage(data, toSource: false)
            }
        case "copyText":
            guard let text = dict["text"] as? String else { return }
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(text, forType: .string)
        case "edited":
            receiveEdit(dict)
        case "editRejected":
            showRejectedEdit(dict["draft"] as? String ?? "")
        case "findChanged":
            applyFindInfo(dict)
        case "formatState":
            guard mode.isEditable, !sourceFocused, let state = dict["state"] as? [String: Any] else { return }
            formatState = FormatState(state)
        case "link":
            editLink()
        case "codeLang":
            editCodeLanguage(dict["lang"] as? String ?? "")
        case "openLink":
            if let href = dict["href"] as? String, let url = URL(string: href) { open(url) }
        default:
            break
        }
    }

    // MARK: 字数

    private func scheduleCount() {
        countWork?.cancel()
        let text = markdown
        countWork = Task { [counter] in
            try? await Task.sleep(for: .milliseconds(250))
            guard !Task.isCancelled else { return }
            let count = await Task.detached(priority: .utility) { TextCount.words(inMarkdown: text) }.value
            if !Task.isCancelled, counter.total != count { counter.total = count }
        }
    }

    private func select(_ text: String) {
        guard text != selection else { return }
        selection = text
        let count = text.isEmpty ? 0 : TextCount.words(in: text)
        if counter.selected != count { counter.selected = count }
    }

    // MARK: 设置

    static func applySettings() {
        for session in sessions.allObjects { session.applySettings() }
    }

    private func applySettings() {
        webView.underPageBackgroundColor = .markpeakPaper
        guard isLoaded else { return }
        webView.evaluateJavaScript(ReadingSettings.shared.style.script, completionHandler: nil)
        applyWritingOptions()
    }

    private func applyWritingOptions() {
        webView.callAsyncJavaScript("MarkPeak.setWriting(options)", arguments: ["options": ReadingSettings.shared.writingOptions],
                                    in: nil, in: .page, completionHandler: nil)
    }

    // MARK: 外部改动

    private var nsDocument: NSDocument? {
        if let document = webView.window?.windowController?.document as? NSDocument { return document }
        guard let path = fileURL?.resolvingSymlinksInPath().standardizedFileURL else { return nil }
        return NSDocumentController.shared.documents.first { $0.fileURL?.resolvingSymlinksInPath().standardizedFileURL == path }
    }

    private func watchFile() {
        hasConflict = false
        confirmDisk(Self.read(fileURL))
        watcher = fileURL.map { FileWatcher($0) { [weak self] in self?.diskDidChange() } }
        guard activation == nil else { return }
        activation = NotificationCenter.default.addObserver(forName: NSApplication.didBecomeActiveNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.watcher?.resume() }
        }
    }

    /// 没有未保存的修改时直接换成磁盘上的内容，并保持阅读位置；否则交给用户选择
    private func diskDidChange(flushed: Bool = false) {
        guard let fileURL, let data = try? Data(contentsOf: fileURL), let disk = try? MarkdownDocument(data: data) else { return }
        let own = OwnWrites.contains(data), sameText = disk.text.utf8.elementsEqual(markdown.utf8)
        // 只改了编码或换行符：文字相同也要重新载入，否则下次保存会改回去
        let converted = sameText && !own && diskFormat != nil && diskFormat != disk.format
        if own || sameText, !converted {
            confirmDisk(disk)
            hasConflict = false
            // 内容相同但时间变了：同步修改时间，避免保存时误报
            if sameText, let date = Self.modificationDate(of: fileURL) { nsDocument?.fileModificationDate = date }
            return
        }
        // 磁盘上还是上次确认过的内容（如切回应用时的检查），只是这里有没保存的修改，不算冲突。刚存过盘又变回旧内容的除外
        if diskFormat == disk.format, disk.text.utf8.elementsEqual(diskText.utf8), !OwnWrites.contains(text: markdown) {
            hasConflict = false
            if let date = Self.modificationDate(of: fileURL) { nsDocument?.fileModificationDate = date }
            return
        }
        if mode.isEditable, isLoaded, !flushed {
            // 先收下右侧还没写回的输入，再判断有没有修改
            let revision = renderRevision
            webView.callAsyncJavaScript("return MarkPeak.finishVisualEdit(revision, sequence)", arguments: ["revision": revision, "sequence": editSequence],
                                        in: nil, in: .page) { [weak self] result in
                guard let self else { return }
                if case .success(let value) = result { self.applySnapshot(value, revision: revision) }
                self.diskDidChange(flushed: true)
            }
            return
        }
        // 直接比较内容。NSDocument 的已修改标记要等下一个事件才更新，会漏掉刚输入的文字
        guard converted || diskText.utf8.elementsEqual(markdown.utf8) || OwnWrites.contains(text: markdown), editor?.hasMarkedText() != true, !webComposing else {
            hasConflict = !converted
            return
        }
        loadFromDisk()
    }

    private static func modificationDate(of url: URL) -> Date? {
        (try? FileManager.default.attributesOfItem(atPath: url.path))?[.modificationDate] as? Date
    }

    private static func read(_ url: URL?) -> MarkdownDocument? {
        url.flatMap { try? MarkdownDocument(data: Data(contentsOf: $0)) }
    }

    private func confirmDisk(_ document: MarkdownDocument?) {
        diskText = document?.text ?? ""
        diskFormat = document?.format
    }

    func loadFromDisk() {
        guard let fileURL, let document = nsDocument, let type = document.fileType else { return }
        do {
            try document.revert(toContentsOf: fileURL, ofType: type)
            confirmDisk(Self.read(fileURL))
            hasConflict = false
        } catch { presentError(error) }
    }

    /// 以这里的内容为准：认下磁盘上的新时间，之后照常保存
    func keepMine() {
        guard let fileURL, let document = nsDocument else { return }
        if let date = Self.modificationDate(of: fileURL) { document.fileModificationDate = date }
        confirmDisk(Self.read(fileURL))
        hasConflict = false
        document.updateChangeCount(.changeDone)
        document.autosave(withImplicitCancellability: false) { _ in }
    }

    func copyMine() {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(markdown, forType: .string)
        flash("已拷贝这里的全文")
    }

    // MARK: 简历

    /// 先收下右侧还没写回的输入，再在最新的源码上修改。修改走可视化编辑的写回通道，可以撤销
    func rewrite(_ change: @escaping (String) -> String, completion: (@MainActor () -> Void)? = nil) {
        flushSource { session in
            let next = change(session.markdown)
            guard !next.utf8.elementsEqual(session.markdown.utf8) else { completion?(); return }
            session.webView.callAsyncJavaScript("MarkPeak.rewrite(next)", arguments: ["next": next], in: nil, in: .page) { _ in completion?() }
        }
    }

    private func flushSource(then body: @escaping @MainActor (DocumentSession) -> Void) {
        guard isLoaded else { return }
        let revision = renderRevision
        webView.callAsyncJavaScript("return MarkPeak.finishVisualEdit(revision, sequence)", arguments: ["revision": revision, "sequence": editSequence],
                                    in: nil, in: .page) { [weak self] result in
            guard let self, self.renderRevision == revision else { return }
            if case .success(let value) = result { self.applySnapshot(value, revision: revision) }
            body(self)
        }
    }

    /// 检查源码，再把简历导出一遍，看关键信息能不能从 PDF 里读出来
    func checkResume() async -> ResumeReport {
        let state = resume ?? ResumeState()
        var missing = false
        if !state.photo.isEmpty, !state.photo.contains("://"), let dir = fileURL?.deletingLastPathComponent() {
            missing = !FileManager.default.fileExists(atPath: dir.appendingPathComponent(state.photo).path)
        }
        var report = ResumeReport()
        do {
            let pdf = try await resumePDF()
            // 排版顺序和招聘系统常用的提取方式一致：按页面从上到下
            report.text = PDFDocument(data: pdf)?.string ?? ""
            report.issues = ResumeCheck.run(markdown, pages: state.pages, photoMissing: missing) + ResumeCheck.scanned(report.text, state: state)
        } catch {
            report.issues = ResumeCheck.run(markdown, pages: state.pages, photoMissing: missing)
            report.issues.append(ResumeIssue(level: .problem, line: nil, message: "没有生成 PDF：\(error.localizedDescription)"))
        }
        if state.overflow > 0 { report.issues.insert(ResumeIssue(level: .problem, line: nil, message: "智能一页已经压到最紧，仍超出约 \(state.overflow) 行"), at: 0) }
        return report
    }

    func reveal(line: Int) {
        webView.callAsyncJavaScript("MarkPeak.reveal(line)", arguments: ["line": line], in: nil, in: .page, completionHandler: nil)
        if sourceVisible { editorScrollToLine?(Double(line)) }
    }

    /// 为某个岗位复制一份，在旁边的标签页打开
    func createVersion() {
        guard fileURL != nil else { flash("请先保存简历，再按岗位另存"); return }
        prompt(title: "为岗位另存一份", message: "从当前内容复制，之后各改各的。岗位名称会用在文件名里", value: "", placeholder: "例如：前端工程师-某公司", removeTitle: nil) { [weak self] job in
            self?.createVersion(job: job)
        }
    }

    func createVersion(job: String) {
        flushSource { session in
            guard let fileURL = session.fileURL else { return }
            do {
                let created = try ResumeVersions.create(from: session.markdown, file: fileURL, base: session.resume?.base ?? "", job: job)
                Self.open(created, beside: session.webView.window)
            } catch { session.presentError(error) }
        }
    }

    /// 与主简历的差异，读不到主简历时返回 nil
    func compareWithMain() -> [ResumeVersions.Change]? {
        guard let fileURL, let base = resume?.base, !base.isEmpty,
              let main = try? MarkdownDocument(data: Data(contentsOf: ResumeVersions.main(for: fileURL, base: base))).text else { return nil }
        return ResumeVersions.compare(main, markdown)
    }

    func setResume(_ values: [(key: String, value: String?)]) {
        rewrite { FrontMatter.setting(values, in: $0) }
    }

    /// 普通文稿改用简历排版，或恢复成普通文稿
    func toggleResume() {
        setResume(resume == nil ? [("resume", ResumeState.Style.classic.rawValue), ("one-page", "true")] : [("resume", nil), ("one-page", nil)])
    }

    /// 照片存在文稿旁边，没保存过的简历先保存再选
    func choosePhoto() {
        guard let dir = fileURL?.deletingLastPathComponent() else {
            guard let document = webView.window?.windowController?.document as? NSDocument else { flash("请先保存简历，再选择形象照"); return }
            document.save(withDelegate: self, didSave: #selector(savedForPhoto(_:didSave:contextInfo:)), contextInfo: nil)
            return
        }
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.image]
        panel.prompt = "用作形象照"
        panel.directoryURL = dir
        let done: (NSApplication.ModalResponse) -> Void = { [weak self] response in
            guard response == .OK, let url = panel.url else { return }
            self?.usePhoto(url, in: dir)
        }
        if let window = webView.window { panel.beginSheetModal(for: window, completionHandler: done) } else { done(panel.runModal()) }
    }

    @objc private func savedForPhoto(_ document: NSDocument, didSave: Bool, contextInfo: UnsafeMutableRawPointer?) {
        guard didSave, let url = document.fileURL else { return }
        fileURL = url
        // 等保存面板收起再打开下一个
        DispatchQueue.main.async { [weak self] in self?.choosePhoto() }
    }

    /// 取景参数只对原来的照片有意义，换照片时一起清掉
    static let photoCropKeys: [(key: String, value: String?)] = [("photo-zoom", nil), ("photo-rotate", nil), ("photo-position", nil)]

    /// 已经在文稿文件夹里的照片直接引用，其他位置的复制一份，换电脑或移动文件夹后仍能显示
    func usePhoto(_ url: URL, in dir: URL) {
        do {
            let relative = Self.relativePath(of: url, from: dir)
            if !relative.hasPrefix("..") {
                setResume([("photo", relative)] + Self.photoCropKeys)
            } else if let path = try storeImage(Data(contentsOf: url), in: dir, name: "形象照-" + UUID().uuidString.prefix(6)) {
                setResume([("photo", path)] + Self.photoCropKeys)
            } else {
                flash("不支持此图片或文件超过 25 MB")
            }
        } catch { flash("无法保存照片：" + error.localizedDescription) }
    }

    /// 拖动滑块时只更新画面，松手后由 savePhoto 写回
    func tunePhoto(_ values: [String: Any]) {
        webView.callAsyncJavaScript("MarkPeak.tunePhoto(values)", arguments: ["values": values], in: nil, in: .page, completionHandler: nil)
    }

    func savePhoto(width: Double, crop: PictureCrop.Photo, left: Bool) {
        let place = (x: Int(crop.x.rounded()), y: Int(crop.y.rounded()))
        setResume([("photo-width", "\(Int(width.rounded()))mm"),
                   ("photo-zoom", crop.zoom > 1.004 ? String(format: "%g", (crop.zoom * 100).rounded() / 100) : nil),
                   ("photo-rotate", crop.turn == 0 ? nil : String(format: "%g", crop.turn)),
                   ("photo-position", place.x == 50 && place.y == 50 ? nil : "\(place.x)% \(place.y)%"),
                   ("photo-shape", crop.shape == .rect ? nil : crop.shape.rawValue),
                   ("photo-side", left ? "left" : nil)])
    }

    // MARK: 打开其他文稿

    func toggleQuickOpen() {
        if quickOpenVisible { closeQuickOpen(); return }
        guard FolderBrowser.shared.root(for: fileURL) != nil else {
            flash("请先保存文稿，或在「文件」菜单打开一个文件夹")
            return
        }
        quickOpenVisible = true
    }

    func closeQuickOpen() {
        quickOpenVisible = false
        webView.window?.makeFirstResponder(sourceVisible ? editor : webView)
    }

    /// 在当前窗口旁以标签页打开，已经打开的直接切过去
    static func open(_ url: URL, line: Int? = nil, beside window: NSWindow?) {
        let target = url.resolvingSymlinksInPath().standardizedFileURL
        if let line { pendingLines[target] = line }
        NSDocumentController.shared.openDocument(withContentsOf: openable(url), display: true) { document, already, error in
            if let error {
                pendingLines[target] = nil
                if let window { NSAlert(error: error).beginSheetModal(for: window) } else { NSAlert(error: error).runModal() }
                return
            }
            guard let opened = document?.windowControllers.first?.window else { return }
            if !already, let window, opened !== window, window.tabGroup?.windows.contains(opened) != true {
                window.addTabbedWindow(opened, ordered: .above)
            }
            opened.makeKeyAndOrderFront(nil)
            sessions.allObjects.first { $0.fileURL?.resolvingSymlinksInPath().standardizedFileURL == target }?.jumpIfNeeded()
        }
    }

    /// 系统不能直接打开符号链接（如 CLAUDE.md 指向 AGENTS.md），换成它指向的文件
    static func openable(_ url: URL) -> URL {
        guard (try? url.resourceValues(forKeys: [.isSymbolicLinkKey]))?.isSymbolicLink == true else { return url }
        return url.resolvingSymlinksInPath().standardizedFileURL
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
        webView.evaluateJavaScript(ReadingSettings.shared.style.script, completionHandler: nil)
        applyWritingOptions()
        scheduleRender(immediately: true)
        if findVisible, !sourceVisible, !findQuery.isEmpty { performFind() }
    }

    func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
        isLoaded = false
        lastRendered = nil
        positionRestored = false
        webView.reload()
    }

    private func open(_ url: URL) {
        switch LinkPolicy.action(for: url) {
        case .missing:
            flash("找不到文件：" + url.lastPathComponent)
        case .markdown:
            var components = URLComponents(url: url, resolvingAgainstBaseURL: false)
            components?.fragment = nil
            let target = (components?.url ?? url).resolvingSymlinksInPath().standardizedFileURL
            Self.pendingAnchors[target] = url.fragment?.removingPercentEncoding ?? url.fragment
            NSDocumentController.shared.openDocument(withContentsOf: target, display: true) { _, _, error in
                if error != nil { Self.pendingAnchors[target] = nil; return }
                Self.sessions.allObjects.first { $0.fileURL?.resolvingSymlinksInPath().standardizedFileURL == target }?.jumpIfNeeded()
            }
        case .open:
            NSWorkspace.shared.open(url)
        case .reveal:
            NSWorkspace.shared.activateFileViewerSelecting([url.resolvingSymlinksInPath()])
            flash("为安全起见，已在访达中显示：" + url.lastPathComponent)
        case .confirm:
            confirmOpening(url)
        }
    }

    /// 文稿里的链接可能来自他人，其他协议会直接启动对应的应用，先给用户看完整地址
    private func confirmOpening(_ url: URL) {
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = "用其他应用打开这个链接？"
        alert.informativeText = url.absoluteString
        alert.addButton(withTitle: "取消")
        alert.addButton(withTitle: "打开")
        let handle: (NSApplication.ModalResponse) -> Void = { response in
            if response == .alertSecondButtonReturn { NSWorkspace.shared.open(url) }
        }
        if let window = webView.window {
            alert.beginSheetModal(for: window, completionHandler: handle)
        } else {
            handle(alert.runModal())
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
