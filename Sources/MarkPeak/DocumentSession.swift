import AppKit
import ImageIO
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
    @Published var reverseScroll = false {
        didSet { webView.evaluateJavaScript("MarkPeak.syncScroll(\(reverseScroll))") }
    }
    private func jumpIfNeeded() {
        guard let url = fileURL?.resolvingSymlinksInPath().standardizedFileURL, isLoaded,
              let id = Self.pendingAnchors.removeValue(forKey: url) else { return }
        webView.callAsyncJavaScript("MarkPeak.jump(id)", arguments: ["id": id], in: nil, in: .page, completionHandler: nil)
    }
    func toggleOutline() { webView.evaluateJavaScript("MarkPeak.toggleOutline()") }
    func refreshImages() { webView.evaluateJavaScript("MarkPeak.refreshImages()") }
    func statistics() {
        let text = markdown
        Task {
            let count = await Task.detached { text.filter { !$0.isWhitespace }.count }.value
            flash("\(count) 字 · 预计阅读 \(max(1, (count + 399) / 400)) 分钟")
        }
    }
    func saveImage(_ data: Data, toSource: Bool) {
        guard mode.isEditable, let dir = fileURL?.deletingLastPathComponent() else {
            flash("请先保存文稿，再插入剪贴板图片")
            return
        }
        do {
            guard data.count <= 25 * 1024 * 1024,
                  let image = CGImageSourceCreateWithData(data as CFData, nil),
                  let type = CGImageSourceGetType(image) as String?,
                  let ext = UTType(type)?.preferredFilenameExtension,
                  ["png","jpg","jpeg","gif","webp","heic","tiff","tif"].contains(ext)
            else { flash("不支持此图片或文件超过 25 MB"); return }
            let folder = dir.appendingPathComponent("assets", isDirectory: true)
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            guard folder.resolvingSymlinksInPath().deletingLastPathComponent().standardizedFileURL.path ==
                    dir.resolvingSymlinksInPath().standardizedFileURL.path else { throw CocoaError(.fileWriteNoPermission) }
            let name = UUID().uuidString + "." + ext
            try data.write(to: folder.appendingPathComponent(name), options: .withoutOverwriting)
            let value = SourceFormatter.imageMarkdown(path: "assets/" + name, alt: "图片")
            if toSource, let editor { SourceFormatter.insertImages(value, in: editor) }
            else { webView.callAsyncJavaScript("MarkPeak.insertImages(md)", arguments: ["md": value], in: nil, in: .page, completionHandler: nil) }
        } catch { flash("无法保存图片：" + error.localizedDescription) }
    }

    init(templateURL: URL? = Bundle.main.url(forResource: "index", withExtension: "html", subdirectory: "web")) {
        zoom = CGFloat(UserDefaults.standard.object(forKey: Self.zoomKey) as? Double ?? 1)
        let config = WKWebViewConfiguration()
        config.preferences.isElementFullscreenEnabled = false
        config.defaultWebpagePreferences.allowsContentJavaScript = true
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
    }

    func update(markdown: String, version: UInt64 = MarkdownDocument.nextVersion()) {
        guard sourceVersion != version else { return }
        sourceVersion = version
        self.markdown = markdown
        scheduleRender(immediately: false)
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
        webView.callAsyncJavaScript("return MarkPeak.render(src, base, editable, revision)",
                                    arguments: ["src": source, "base": baseHref, "editable": mode.isEditable, "revision": revision],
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
        onVersionedEdit?(source, sourceVersion)
        onEdit?(source)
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
            regex.enumerateMatches(in: text, range: NSRange(location: 0, length: string.length)) { match, _, stop in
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
        webView.callAsyncJavaScript("return MarkPeak.richCopy(true)", arguments: [:], in: nil, in: .page) { [weak self] result in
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
                self?.flash(ok ? "已导出 PDF" : "没有导出 PDF，请确认目标文件夹可以写入")
            }
        }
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
            let title = (dict["title"] as? String).flatMap { $0.isEmpty ? nil : $0 } ?? self.exportBaseName
            let escapedTitle = Self.escapeHTML(title)
            let cssURL = Bundle.main.url(forResource: "style", withExtension: "css", subdirectory: "web")
            Self.htmlExportQueue.async {
                let css = cssURL.flatMap { try? String(contentsOf: $0, encoding: .utf8) } ?? ""
                let header = """
                <!doctype html>
                <html lang="zh-CN">
                <head>
                <meta charset="utf-8">
                <meta name="viewport" content="width=device-width, initial-scale=1">
                <meta name="generator" content="MarkPeak">
                <title>\(escapedTitle)</title>
                <style>
                \(css)
                </style>
                </head>
                <body>
                <article class="markpeak">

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

    func handleMessage(_ body: Any) {
        guard let dict = body as? [String: Any], let type = dict["type"] as? String else { return }
        switch type {
        case "scroll":
            if reverseScroll, sourceVisible, let line = dict["line"] as? Double, line.isFinite, abs(line) < 100_000_000 { editorScrollToLine?(line) }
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
        if findVisible, !sourceVisible, !findQuery.isEmpty { performFind() }
    }

    func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
        isLoaded = false
        lastRendered = nil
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
