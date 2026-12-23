import AppKit
import PDFKit
import SwiftUI
import UniformTypeIdentifiers

/// 撤销记录。不用 UndoManager：系统文稿会监听窗口的撤销管理器，把只读文稿也当成已修改
struct PDFHistory {
    struct Step { let redo: () -> Void, undo: () -> Void }
    private var steps: [Step] = []
    private var done = 0
    /// 上次保存时的位置。那之后撤销又做了别的修改，就再也回不到保存时的样子
    private var saved: Int? = 0

    var isDirty: Bool { done != saved }

    mutating func perform(_ step: Step) {
        steps.removeSubrange(done...)
        if let saved, saved > done { self.saved = nil }
        steps.append(step)
        done += 1
        step.redo()
    }

    mutating func undo() -> Bool {
        guard done > 0 else { return false }
        done -= 1
        steps[done].undo()
        return true
    }

    mutating func redo() -> Bool {
        guard done < steps.count else { return false }
        done += 1
        steps[done - 1].redo()
        return true
    }

    mutating func markSaved() { saved = done }
}

@MainActor
final class PDFSession: SavableSession {
    enum Stage { case loading, locked, failed, ready }
    enum Pane: String { case pages, outline }
    enum Layout: String, CaseIterable {
        case single, continuous, double
        var title: String { ["single": "单页", "continuous": "连续滚动", "double": "双页"][rawValue]! }
        var symbol: String { ["single": "rectangle.portrait", "continuous": "rectangle.split.1x2", "double": "rectangle.split.2x1"][rawValue]! }
        var mode: PDFDisplayMode { self == .single ? .singlePage : self == .continuous ? .singlePageContinuous : .twoUpContinuous }
    }

    let kind = FileKind.pdf
    let shell = ShellState()
    let search = PDFSearch()
    @Published var fileURL: URL?
    @Published private(set) var stage = Stage.loading
    @Published private(set) var document: PDFDocument?
    @Published private(set) var outline: [PDFOutlineItem] = []
    /// 页面增删、重排、旋转后加一，侧栏据此刷新
    @Published private(set) var pagesVersion = 0
    @Published private(set) var isBusy = false
    @Published private(set) var stampCount = 0
    @Published private(set) var selected: PDFAnnotation?
    @Published var tool: PDFMarkup? { didSet { if tool != nil { select(nil) } } }
    @Published var pane: Pane?
    @Published var pageIndex = 0
    @Published var scale: CGFloat = 1
    @Published var layout = Layout(rawValue: UserDefaults.standard.string(forKey: "pdfLayout") ?? "") ?? .continuous { didSet { UserDefaults.standard.set(layout.rawValue, forKey: "pdfLayout") } }
    @Published var night = UserDefaults.standard.bool(forKey: "pdfNightPaper") { didSet { UserDefaults.standard.set(night, forKey: "pdfNightPaper") } }

    weak var canvas: PDFCanvasView?
    /// 侧栏里选中的页，没有时按当前页处理
    var pickedPages: [PDFPage] = []
    /// 嵌在压缩包里预览时不能修改
    var isPreviewOnly = false
    private(set) var history = PDFHistory()
    private(set) var scanned = false
    private var password: String?
    private var diskDate: Date?
    private var markupColors: [PDFMarkup: NSColor] = [:]
    /// 合并进来的文件，页面内容还在里面
    private var sources: [PDFDocument] = []

    init(url: URL) { fileURL = url }

    // MARK: 打开和解锁

    private struct Loaded: @unchecked Sendable { let document: PDFDocument? }

    func load() async {
        guard let url = fileURL else { return }
        diskDate = Self.date(url)
        // 只读目录和交叉引用表，页面内容到显示时才读
        let loaded = await Task.detached { Loaded(document: PDFDocument(url: url)) }.value
        retire()
        selected = nil
        stampCount = 0
        guard let opened = loaded.document else { stage = .failed; return }
        // 只设了权限密码的文件不锁，也要解锁，否则会退回只读
        if opened.isEncrypted, let password { opened.unlock(withPassword: password) }
        document = opened
        opened.isLocked ? (stage = .locked) : show()
        changed()
    }

    @discardableResult
    func unlock(_ text: String) -> Bool {
        guard let document, document.unlock(withPassword: text) else { return false }
        password = text
        show()
        return true
    }

    /// 只允许查看的加密文件：输入权限密码后可以修改
    func unlockEditing(_ text: String) -> Bool {
        guard let document, document.unlock(withPassword: text), document.permissionsStatus == .owner else { return false }
        password = text
        objectWillChange.send()
        flash("已解除限制")
        return true
    }

    /// 旁白等辅助功能开着时，PDFKit 会在批注变化后稍晚再读一次页面，那时文档已经释放就会崩溃。
    /// 换下来的文档和撤销记录里的页面多留一会儿
    private func retire() {
        let old = (document, history, sources)
        history = PDFHistory()
        sources = []
        DispatchQueue.main.asyncAfter(deadline: .now() + 5) { withExtendedLifetime(old) {} }
    }

    func close() {
        search.cancel(document)
        retire()
        document = nil
        outline = []
        pickedPages = []
        pagesVersion += 1
    }

    private func show() {
        stage = .ready
        pagesVersion += 1
        scanned = false
        Task { await scan() }
    }

    /// 画面出来以后再读目录和各页批注，几千页的文件也能马上显示
    private func scan() async {
        guard let document else { return }
        await Task.yield()
        outline = PDFOutlineItem.tree(document)
        for index in 0..<document.pageCount where !scanned {
            guard document === self.document else { return }
            document.page(at: index)?.annotations.forEach { _ = $0.jump }
            if index % 20 == 19 { await Task.yield() }
        }
        guard document === self.document else { return }
        scanned = true
        countStamps()
    }

    /// 页内链接第一次读取时才去找目标页，页面挪动过就找不到了，所以增删重排之前必须先全部读一遍
    private func resolveLinks() {
        guard !scanned, let document else { return }
        for index in 0..<document.pageCount { document.page(at: index)?.annotations.forEach { _ = $0.jump } }
        scanned = true
    }

    private static func date(_ url: URL) -> Date? { (try? FileManager.default.attributesOfItem(atPath: url.path))?[.modificationDate] as? Date }

    /// 文件设了限制，而且打开时没有用权限密码
    var isRestricted: Bool {
        guard let document, document.isEncrypted, document.permissionsStatus != .owner else { return false }
        return !(document.allowsCommenting && document.allowsDocumentChanges && document.allowsDocumentAssembly && document.allowsCopying)
    }
    var canEdit: Bool { stage == .ready && !isPreviewOnly && !isRestricted && !isBusy }

    var capabilities: ViewerCapabilities {
        guard stage == .ready else { return [] }
        var result: ViewerCapabilities = [.searchable, .zoomable, .printable, .convertToMD]
        if canEdit { result.insert(.editable) }
        if !outline.isEmpty { result.insert(.hasOutline) }
        return result
    }

    // MARK: 修改与撤销

    private func perform(redo: @escaping () -> Void, undo: @escaping () -> Void) {
        history.perform(.init(redo: redo, undo: undo))
        changed()
    }

    func undo() {
        guard !isBusy, history.undo() else { return }
        changed()
    }

    func redo() {
        guard !isBusy, history.redo() else { return }
        changed()
    }

    private func changed() {
        objectWillChange.send()
        UnsavedChanges.update(self)
    }

    private func refresh(_ page: PDFPage) {
        canvas?.annotationsChanged(on: page)
        NotificationCenter.default.post(name: .pdfPageRedrawn, object: page)
    }

    // MARK: 批注

    func select(_ annotation: PDFAnnotation?) {
        guard selected !== annotation else { return }
        selected = annotation
        canvas?.selectionChanged()
    }

    /// 有选中文字时直接标注；没有时进入标注状态，之后选中的文字都会标上
    func toggle(_ markup: PDFMarkup) {
        guard canEdit else { return }
        if tool == markup { tool = nil; return }
        if markup != .note, let selection = canvas?.selection, mark(selection, markup) { return }
        tool = markup
        flash(markup == .note ? "点击页面放置批注，按 Esc 取消" : "选中文字即可加\(markup.title)，按 Esc 结束")
    }

    @discardableResult
    func mark(_ selection: PDFSelection, _ markup: PDFMarkup) -> Bool {
        let items = markup.annotations(for: selection)
        guard canEdit, !items.isEmpty else { return false }
        if let color = markupColors[markup] { items.forEach { $0.0.color = color } }
        add(items)
        canvas?.clearSelection()
        return true
    }

    func addNote(at point: CGPoint, on page: PDFPage) {
        tool = nil
        guard canEdit else { return }
        let note = PDFMarkup.note(at: point, on: page)
        if let color = markupColors[.note] { note.color = color }
        add([(note, page)])
        select(note)
        canvas?.editNote()
    }

    private func add(_ items: [(PDFAnnotation, PDFPage)]) {
        perform(redo: { [weak self] in self?.attach(items) }, undo: { [weak self] in self?.detach(items) })
    }

    func remove(_ annotation: PDFAnnotation) {
        guard canEdit, let page = annotation.page else { return }
        perform(redo: { [weak self] in self?.detach([(annotation, page)]) }, undo: { [weak self] in self?.attach([(annotation, page)]) })
    }

    private func attach(_ items: [(PDFAnnotation, PDFPage)]) {
        for (annotation, page) in items {
            page.addAnnotation(annotation)
            refresh(page)
        }
        countStamps()
    }

    private func detach(_ items: [(PDFAnnotation, PDFPage)]) {
        for (annotation, page) in items {
            if selected === annotation { select(nil) }
            // 批注的弹出窗口是单独一条，要一起拿掉
            if let popup = annotation.popup { page.removeAnnotation(popup) }
            page.removeAnnotation(annotation)
            refresh(page)
        }
        countStamps()
    }

    /// 拖动、缩放、改文字和颜色都从旧值换到新值
    private func change<Value>(_ annotation: PDFAnnotation, _ key: ReferenceWritableKeyPath<PDFAnnotation, Value>, from old: Value, to new: Value) {
        func set(_ value: Value) -> () -> Void {
            { [weak self] in
                annotation[keyPath: key] = value
                guard let self, let page = annotation.page else { return }
                self.refresh(page)
                self.canvas?.selectionChanged()
            }
        }
        perform(redo: set(new), undo: set(old))
    }

    func move(_ annotation: PDFAnnotation, from old: CGRect, to new: CGRect) {
        guard old != new else { return }
        change(annotation, \.bounds, from: old, to: new)
    }

    func setText(_ text: String, of annotation: PDFAnnotation) {
        guard canEdit, annotation.page != nil, text != annotation.contents ?? "" else { return }
        change(annotation, \.contents, from: annotation.contents, to: text)
    }

    func setColor(_ color: NSColor, of annotation: PDFAnnotation) {
        guard canEdit else { return }
        let kind: PDFMarkup = annotation.isNote ? .note : annotation.type == "Underline" ? .underline : annotation.type == "StrikeOut" ? .strikeOut : .highlight
        markupColors[kind] = color
        change(annotation, \.color, from: annotation.color, to: color)
    }

    // MARK: 签名

    private func countStamps() {
        guard let document else { return }
        let count = (0..<document.pageCount).reduce(0) { $0 + (document.page(at: $1)?.annotations.filter(\.isSignature).count ?? 0) }
        if count != stampCount { stampCount = count }
    }

    /// 放在当前页看得见的位置中间，之后可以拖动和缩放
    func place(_ signature: URL) {
        guard canEdit, let (page, center) = canvas?.visibleCenter() else { return }
        place(signature, on: page, at: center)
        flash("拖动调整位置，拖四角缩放，按 Delete 删除")
    }

    @discardableResult
    func place(_ signature: URL, on page: PDFPage, at center: CGPoint) -> PDFAnnotation? {
        guard canEdit, let stamp = SignatureStamp.make(signature, turn: page.rotation) else { flash("这个签名文件无法读取"); return nil }
        let size = page.rotation % 180 == 0 ? stamp.bounds.size : CGSize(width: stamp.bounds.height, height: stamp.bounds.width)
        stamp.bounds = PDFGeometry.placed(size, turn: page.rotation, at: center, within: page.bounds(for: .cropBox))
        tool = nil
        add([(stamp, page)])
        select(stamp)
        return stamp
    }

    // MARK: 页面

    var targetPages: [PDFPage] {
        guard let document else { return [] }
        let picked = pickedPages.filter { document.index(for: $0) != NSNotFound }.sorted { document.index(for: $0) < document.index(for: $1) }
        return picked.isEmpty ? [document.page(at: pageIndex)].compactMap { $0 } : picked
    }

    func rotate(_ pages: [PDFPage], by degrees: Int) {
        guard canEdit, !pages.isEmpty else { return }
        func turn(_ degrees: Int) -> () -> Void {
            { [weak self] in self?.rearrange { for page in pages { page.rotation = ((page.rotation + degrees) % 360 + 360) % 360 } } }
        }
        perform(redo: turn(degrees), undo: turn(-degrees))
    }

    func delete(_ pages: [PDFPage]) {
        guard canEdit, let document else { return }
        // 同一页只算一次，已经不在文档里的不算
        let places = Set(pages.map(document.index(for:))).filter { $0 != NSNotFound }.sorted().compactMap { index in document.page(at: index).map { (page: $0, index: index) } }
        guard !places.isEmpty else { return }
        guard places.count < document.pageCount else { flash("至少要保留一页"); return }
        resolveLinks()
        // 指向这些页的目录和链接要一起失效，否则保存后会跳到第一页
        let gone = Set(places.map { ObjectIdentifier($0.page) })
        func leads(_ destination: PDFDestination?) -> Bool { destination?.page.map { gone.contains(ObjectIdentifier($0)) } ?? false }
        var orphans: [(PDFOutline, PDFDestination)] = []
        document.outlineRoot?.forEachDescendant { node in
            if let destination = node.destination, leads(destination) { orphans.append((node, destination)) }
        }
        var links: [(PDFAnnotation, PDFPage)] = []
        for index in 0..<document.pageCount {
            guard let page = document.page(at: index), !gone.contains(ObjectIdentifier(page)) else { continue }
            links += page.annotations.filter { leads($0.jump) }.map { ($0, page) }
        }
        perform(redo: { [weak self] in
            self?.rearrange {
                orphans.forEach { $0.0.destination = nil }
                links.forEach { $0.1.removeAnnotation($0.0) }
                for place in places.reversed() { document.removePage(at: place.index) }
            }
        }, undo: { [weak self] in
            self?.rearrange {
                for place in places { document.insert(place.page, at: place.index) }
                orphans.forEach { $0.0.destination = $0.1 }
                links.forEach { $0.1.addAnnotation($0.0) }
            }
        })
    }

    /// index 是移动前的插入位置
    func move(_ pages: [PDFPage], to index: Int) {
        guard canEdit, let document else { return }
        let old = (0..<document.pageCount).compactMap(document.page(at:)), index = min(max(0, index), old.count)
        let picked = Set(pages.map(ObjectIdentifier.init)), isPicked = { (page: PDFPage) in picked.contains(ObjectIdentifier(page)) }
        let new = old[..<index].filter { !isPicked($0) } + old.filter(isPicked) + old[index...].filter { !isPicked($0) }
        guard !zip(old, new).allSatisfy({ $0 === $1 }) else { return }
        resolveLinks()
        let lifted = Self.displaced(from: old, to: new), ids = Set(lifted.map(ObjectIdentifier.init))
        func arrange(_ order: [PDFPage]) -> () -> Void {
            { [weak self] in
                self?.rearrange {
                    for page in lifted { document.removePage(at: document.index(for: page)) }
                    for (index, page) in order.enumerated() where ids.contains(ObjectIdentifier(page)) { document.insert(page, at: index) }
                }
            }
        }
        perform(redo: arrange(new), undo: arrange(old))
    }

    /// 重排时要取出来再插回去的页，越少越好：插入一页的代价随文件变大，链接多的千页文件要几十毫秒。
    /// 先后次序没变的最长一串留在原处，其余的才搬
    private static func displaced(from old: [PDFPage], to new: [PDFPage]) -> [PDFPage] {
        let places = Dictionary(uniqueKeysWithValues: zip(old.map(ObjectIdentifier.init), old.indices))
        let steps = new.map { places[ObjectIdentifier($0)]! }
        // ends[n] 是长度为 n + 1 的递增串里，末尾最小的那一串的末尾
        var ends: [Int] = [], previous = [Int?](repeating: nil, count: steps.count)
        for index in steps.indices {
            var low = 0, high = ends.count
            while low < high {
                let middle = (low + high) / 2
                if steps[ends[middle]] < steps[index] { low = middle + 1 } else { high = middle }
            }
            if low > 0 { previous[index] = ends[low - 1] }
            if low == ends.count { ends.append(index) } else { ends[low] = index }
        }
        var kept = Set<Int>(), next = ends.last
        while let index = next {
            kept.insert(index)
            next = previous[index]
        }
        return new.indices.filter { !kept.contains($0) }.map { new[$0] }
    }

    /// 把其他 PDF 的全部页面插到 index 处
    func merge(_ urls: [URL], at index: Int) {
        guard canEdit, let document else { return }
        var pages: [PDFPage] = []
        for url in urls {
            guard let other = PDFDocument(url: url) else { flash("「\(url.lastPathComponent)」无法读取"); return }
            guard !other.isLocked, !other.isEncrypted || other.allowsDocumentAssembly else { flash("「\(url.lastPathComponent)」有密码，请先打开它并移除密码"); return }
            sources.append(other)
            pages += PDFFiles.copies((0..<other.pageCount).compactMap(other.page(at:)))
        }
        guard !pages.isEmpty else { return }
        resolveLinks()
        // 选文件期间页数可能变少
        let index = min(max(0, index), document.pageCount)
        perform(redo: { [weak self] in
            self?.rearrange { for (offset, page) in pages.enumerated() { document.insert(page, at: index + offset) } }
        }, undo: { [weak self] in
            self?.rearrange { for offset in pages.indices.reversed() { document.removePage(at: index + offset) } }
        })
        flash("插入了 \(pages.count) 页")
    }

    /// 增删、重排和旋转页面，之后仍停在原来看的那一页
    private func rearrange(_ body: () -> Void) {
        select(nil)
        let page = canvas?.currentPage
        body()
        pagesVersion += 1
        document.map { outline = PDFOutlineItem.tree($0) }
        countStamps()
        canvas?.layoutChanged(keeping: page)
    }

    func chooseMerge() {
        guard canEdit, let window = shell.window, let document else { return }
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.pdf]
        panel.allowsMultipleSelection = true
        panel.message = "选择要插入的 PDF，页面会放在选中页之后"
        panel.prompt = "插入"
        let index = targetPages.last.map { document.index(for: $0) + 1 } ?? document.pageCount
        panel.beginSheetModal(for: window) { [weak self] answer in
            guard answer == .OK else { return }
            self?.merge(panel.urls, at: index)
        }
    }

    func exportPages() {
        let pages = targetPages
        guard let document, !pages.isEmpty, allowsCopying() else { return }
        let numbers = pages.map { document.index(for: $0) + 1 }
        let name = numbers.count == 1 ? "第 \(numbers[0]) 页" : "\(numbers.count) 页"
        chooseTarget(suffix: name) { [weak self] url in
            do { try PDFFiles.export(pages, to: url); self?.flash("已导出\(name)") } catch { self?.shell.present(error) }
        }
    }

    // MARK: 保存

    var hasUnsavedChanges: Bool { history.isDirty }

    func save() async throws { try await save(flattens: false) }

    /// flattens：把签名画进页面内容，保存后不能再移动，也不能撤销
    func save(flattens: Bool) async throws {
        guard let url = fileURL else { return }
        guard diskDate == nil || Self.date(url) == nil || Self.date(url) == diskDate else {
            throw PDFFiles.Failure(message: "「\(url.lastPathComponent)」已被其他应用修改。为避免覆盖，请用「另存为」保存。")
        }
        try await write(to: url, .init(password: password, flattens: flattens))
        diskDate = Self.date(url)
        if flattens { await reload() } else { history.markSaved() }
        changed()
    }

    /// 写到别处，当前窗口和未保存状态不变
    func write(to url: URL, flattens: Bool = false, removesPassword: Bool = false) async throws {
        try await write(to: url, .init(password: password, flattens: flattens, removesPassword: removesPassword))
    }

    private func write(to url: URL, _ options: PDFFiles.Options) async throws {
        guard let document, !isBusy else { throw CancellationError() }
        canvas?.commitChanges()
        // 链接第一次读取时会改动批注，和后台写盘同时进行会冲突，先读完
        resolveLinks()
        isBusy = true // 写盘期间不能改
        defer { isBusy = false }
        // 写盘和显示可以同时进行，一千页要写两秒多，放在后台才能继续翻页。
        // 只有勾选框例外：系统写它们时会临时改动状态，窗口同时在读，这样的文件在主线程写
        let source = Loaded(document: document)
        let draft = document.hasButtons ? try PDFFiles.draft(document, for: url) : try await Task.detached { try PDFFiles.draft(source.document!, for: url) }.value
        try await Task.detached { try PDFFiles.finish(draft, to: url, options: options) }.value
    }

    func discardChanges() {
        retire()
        changed()
        Task { await reload() }
    }

    /// 重新读取文件，停在原来的位置
    private func reload() async {
        let place = canvas?.position
        await load()
        place.map { canvas?.restore($0) }
    }

    func saveFlattened() {
        Task {
            do { try await save(flattens: true); flash("签名已固化并保存") } catch { shell.present(error) }
        }
    }

    func saveAs(flattens: Bool = false, removesPassword: Bool = false) {
        chooseTarget(suffix: removesPassword ? "无密码" : flattens ? "已签名" : "副本") { [weak self] url in
            guard let self else { return }
            Task {
                do {
                    // 选了原文件就等于保存
                    if url.standardizedFileURL == self.fileURL?.standardizedFileURL, !removesPassword { try await self.save(flattens: flattens) } else {
                        try await self.write(to: url, flattens: flattens, removesPassword: removesPassword)
                        if url.standardizedFileURL == self.fileURL?.standardizedFileURL { self.password = nil; await self.reload() }
                    }
                    self.flash("已保存「\(url.lastPathComponent)」")
                } catch { self.shell.present(error) }
            }
        }
    }

    private func chooseTarget(suffix: String, _ body: @escaping (URL) -> Void) {
        guard let window = shell.window, let url = fileURL else { return }
        let panel = NSSavePanel()
        panel.allowedContentTypes = [.pdf]
        panel.directoryURL = url.deletingLastPathComponent()
        panel.nameFieldStringValue = "\(url.deletingPathExtension().lastPathComponent)-\(suffix).pdf"
        panel.beginSheetModal(for: window) { answer in
            if answer == .OK, let target = panel.url { body(target) }
        }
    }

    // MARK: 通用操作

    func zoomIn() { canvas?.zoom(by: 1.2) }
    func zoomOut() { canvas?.zoom(by: 1 / 1.2) }
    func zoomReset() { canvas?.zoom(to: 1) }

    func toggleOutline() {
        guard !outline.isEmpty else { flash("这份文件没有目录"); return }
        pane = pane == .outline ? nil : .outline
    }

    func printOperation() -> NSPrintOperation? {
        let info = NSPrintInfo.shared.copy() as! NSPrintInfo
        info.horizontalPagination = .fit
        info.verticalPagination = .fit
        let operation = document?.printOperation(for: info, scalingMode: .pageScaleDownToFit, autoRotate: true)
        operation?.jobTitle = fileURL?.lastPathComponent
        return operation
    }

    func printDocument() {
        guard document?.allowsPrinting != false || document?.permissionsStatus == .owner else { flash("这份文件不允许打印"); return }
        guard let window = shell.window else { return }
        printOperation()?.runModal(for: window, delegate: nil, didRun: nil, contextInfo: nil)
    }

    func showFind() {
        search.visible = true
        search.focus += 1
        if let text = canvas?.selection?.string, text.count < 100, !text.contains("\n"), !text.isEmpty { search.query = text }
        find()
    }

    func hideFind() {
        search.visible = false
        search.cancel(document)
        canvas?.showMatches([], current: nil)
        canvas?.focus()
    }

    func reveal(_ target: OpenTarget, query: String) {
        guard case .page(let page) = target else { return }
        Task { [weak self] in
            // 刚打开时等画布就绪；加密文件要等用户输入密码
            for _ in 0..<200 where self?.canvas == nil || self?.document == nil { try? await Task.sleep(for: .milliseconds(50)) }
            guard let self, let canvas, let found = document?.page(at: page) else { return }
            canvas.go(to: found)
            guard !query.isEmpty else { return }
            search.preferredPage = page
            search.query = query
            search.visible = true
            find()
        }
    }

    func find() {
        guard search.visible, let document else { return }
        search.start(document) { [weak self] in
            guard let self else { return }
            self.canvas?.showMatches(self.search.matches, current: self.search.current)
        }
    }

    func findNext() { step(1) }
    func findPrevious() { step(-1) }
    private func step(_ delta: Int) {
        guard search.visible else { showFind(); return }
        search.step(delta)
        canvas?.showMatches(search.matches, current: search.current)
    }

    /// PDF 可能来自他人，和 Markdown 里的链接同样处理：不直接运行程序，其他协议先给用户看完整地址
    func follow(_ url: URL) {
        switch LinkPolicy.action(for: url) {
        case .missing: flash("找不到文件：" + url.lastPathComponent)
        case .markdown: Workspace.open(url, beside: shell.window)
        case .open: NSWorkspace.shared.open(url)
        case .reveal:
            Workspace.reveal(url.resolvingSymlinksInPath())
            flash("为安全起见，已在访达中显示：" + url.lastPathComponent)
        case .confirm:
            guard let window = shell.window else { return }
            let alert = NSAlert()
            alert.alertStyle = .warning
            alert.messageText = "用其他应用打开这个链接？"
            alert.informativeText = url.absoluteString
            alert.addButton(withTitle: "取消")
            alert.addButton(withTitle: "打开")
            alert.beginSheetModal(for: window) { if $0 == .alertSecondButtonReturn { NSWorkspace.shared.open(url) } }
        }
    }

    private func allowsCopying() -> Bool {
        guard document?.allowsCopying == false, document?.permissionsStatus != .owner else { return true }
        flash("这份文件不允许复制内容")
        return false
    }

    func convertToMarkdown() {
        guard allowsCopying() else { return }
        Task {
            guard let text = await markdownDraft() else { return }
            EditableTextDocument.useTemplate(text)
            NSDocumentController.shared.newDocument(nil)
        }
    }

    /// 逐页提取，页与页之间让出主线程。没有文字时提示并返回 nil
    func markdownDraft() async -> String? {
        guard let document else { return nil }
        if document.pageCount > 20 { shell.flash("正在提取文字…", keep: true) }
        var pages: [[PDFToMarkdown.Line]] = [], blank = 0
        for index in 0..<document.pageCount {
            guard let page = document.page(at: index) else { continue }
            let lines = autoreleasepool { PDFToMarkdown.lines(page) }
            if lines.isEmpty { blank += 1 }
            pages.append(lines)
            await Task.yield()
        }
        guard blank < pages.count else { flash("没有可提取的文字，这份文件可能是扫描件"); return nil }
        flash(blank > 0 ? "已提取，其中 \(blank) 页没有文字" : "已提取全文")
        return PDFToMarkdown.markdown(pages)
    }
}

extension Notification.Name {
    /// 某一页的批注有变化，缩略图要重画。object 是 PDFPage
    static let pdfPageRedrawn = Notification.Name("AnyPeakPDFPageRedrawn")
}

/// 目录的一项
struct PDFOutlineItem: Identifiable {
    let id: Int
    let title: String
    let page: Int?
    let node: PDFOutline
    let children: [PDFOutlineItem]?

    static func tree(_ document: PDFDocument) -> [PDFOutlineItem] {
        var next = 0
        var numbers: [ObjectIdentifier: Int] = [:]
        for index in 0..<document.pageCount { document.page(at: index).map { numbers[ObjectIdentifier($0)] = index } }
        func items(_ node: PDFOutline, depth: Int) -> [PDFOutlineItem] {
            guard depth < 12 else { return [] }
            return (0..<node.numberOfChildren).compactMap { index in
                guard let child = node.child(at: index) else { return nil }
                next += 1
                let id = next
                let page = child.destination?.page.flatMap { numbers[ObjectIdentifier($0)] }
                let below = items(child, depth: depth + 1)
                let title = (child.label ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                return PDFOutlineItem(id: id, title: title.isEmpty ? "未命名" : title, page: page, node: child, children: below.isEmpty ? nil : below)
            }
        }
        return document.outlineRoot.map { items($0, depth: 0) } ?? []
    }
}

/// 全文查找。PDFKit 在后台逐页查，找到一处报告一处
@MainActor
final class PDFSearch: ObservableObject {
    @Published var visible = false
    @Published var query = ""
    @Published var focus = 0
    @Published private(set) var matches: [PDFSelection] = []
    @Published private(set) var index = 0
    @Published private(set) var isSearching = false
    static let limit = 2000
    private var update: (() -> Void)?
    private var pending = false
    private var listener: Listener?
    /// 从这一页开始找，查完后停在它的第一处
    var preferredPage: Int?

    var current: PDFSelection? { matches.indices.contains(index) ? matches[index] : nil }

    var status: String {
        if query.isEmpty { return "" }
        if matches.isEmpty { return isSearching ? "查找中" : "无结果" }
        return "\(index + 1)/\(matches.count >= Self.limit ? "2,000+" : "\(matches.count)")"
    }

    func start(_ document: PDFDocument, _ update: @escaping () -> Void) {
        cancel(document)
        guard !query.isEmpty else { update(); return }
        self.update = update
        isSearching = true
        let words = Self.variants(query)
        let listener = Listener(document) { [weak self] listener, selection in
            guard let self, self.listener === listener else { return }
            if let selection, self.matches.count < Self.limit { self.add(selection); return }
            // 查完了，或者已经够多，后面的不再查
            self.listener = nil
            if document.isFinding { document.cancelFindString() }
            self.finish(document, sorts: words.count > 1)
        }
        self.listener = listener
        document.beginFindStrings(words, withOptions: [.caseInsensitive, .diacriticInsensitive, .widthInsensitive])
    }

    func cancel(_ document: PDFDocument?) {
        listener = nil
        if document?.isFinding == true { document?.cancelFindString() }
        isSearching = false
        matches = []
        index = 0
        update = nil
    }

    func step(_ delta: Int) {
        guard !matches.isEmpty else { return }
        index = (index + delta + matches.count) % matches.count
    }

    /// 系统生成的 PDF 常把「工」「文」记成同形的部首「⼯」「⽂」，按原字查不到，两种写法都查
    static func variants(_ text: String) -> [String] {
        let other = String(String.UnicodeScalarView(text.unicodeScalars.map { radicals[$0] ?? $0 }))
        return other.unicodeScalars.elementsEqual(text.unicodeScalars) ? [text] : [text, other]
    }
    private static let radicals: [UnicodeScalar: UnicodeScalar] = {
        var result: [UnicodeScalar: UnicodeScalar] = [:]
        // 康熙部首在后，同一个字优先用它
        for value in UInt32(0x2E80)...0x2FD5 {
            let plain = PDFTextRepair.plain(value)
            if plain != value, let from = UnicodeScalar(plain), let to = UnicodeScalar(value) { result[from] = to }
        }
        return result
    }()

    private func add(_ selection: PDFSelection) {
        matches.append(selection)
        guard preferredPage == nil else { return }
        // 第一处马上显示，其余攒一批再刷新
        guard matches.count > 1 else { update?(); return }
        guard !pending else { return }
        pending = true
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) { [weak self] in
            self?.pending = false
            self?.update?()
        }
    }

    private func finish(_ document: PDFDocument, sorts: Bool) {
        isSearching = false
        if sorts, matches.count > 1 {
            let shown = current
            var places: [ObjectIdentifier: (page: Int, area: CGRect)] = [:]
            for match in matches {
                guard let page = match.pages.first else { continue }
                places[ObjectIdentifier(match)] = (document.index(for: page), match.bounds(for: page))
            }
            matches.sort { first, second in
                guard let a = places[ObjectIdentifier(first)], let b = places[ObjectIdentifier(second)] else { return false }
                if a.page != b.page { return a.page < b.page }
                return abs(a.area.midY - b.area.midY) > 2 ? a.area.midY > b.area.midY : a.area.minX < b.area.minX
            }
            // 用户还没往下翻时回到第一处
            index = index == 0 ? 0 : matches.firstIndex { $0 === shown } ?? 0
        }
        if let page = preferredPage {
            index = matches.firstIndex { $0.pages.first.map { document.index(for: $0) >= page } == true } ?? 0
            preferredPage = nil
        }
        update?()
    }

    /// 每次查找换一个，旧的查找晚到的结果就不会混进来。结果可能来自后台线程，统一按先后顺序转到主线程
    private final class Listener: NSObject, PDFDocumentDelegate, @unchecked Sendable {
        private struct Found: @unchecked Sendable { let selection: PDFSelection? }
        private let body: @MainActor (Listener, PDFSelection?) -> Void

        init(_ document: PDFDocument, _ body: @escaping @MainActor (Listener, PDFSelection?) -> Void) {
            self.body = body
            super.init()
            document.delegate = self
            NotificationCenter.default.addObserver(self, selector: #selector(ended), name: .PDFDocumentDidEndFind, object: document)
        }

        func didMatchString(_ instance: PDFSelection) { send(instance) }
        @objc private func ended() { send(nil) }
        private func send(_ selection: PDFSelection?) {
            let found = Found(selection: selection)
            DispatchQueue.main.async { self.body(self, found.selection) }
        }
    }
}
