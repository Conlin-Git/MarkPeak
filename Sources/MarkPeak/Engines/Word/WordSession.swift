import AppKit
import SwiftUI
import UniformTypeIdentifiers
import WebKit

/// Word 文档：docx 由网页还原版面，旧格式由系统读取。只看不改，需要编辑时转成 Markdown
@MainActor
final class WordSession: ViewerSession, Suspendable {
    enum Phase: Equatable { case loading, ready, locked, unreadable }
    struct Heading: Identifiable, Equatable { let id: Int, level: Int, title: String }

    let kind = FileKind.word
    let shell = ShellState()
    let url: URL
    var fileURL: URL? { url }
    let canvas = OfficeCanvas(frame: NSRect(x: 0, y: 0, width: 800, height: 600))
    let find = OfficeFind()

    @Published private(set) var phase = Phase.loading
    @Published private(set) var outline: [Heading] = []
    @Published var outlineVisible = false

    let isDocx: Bool
    var capabilities: ViewerCapabilities {
        guard phase == .ready else { return [] }
        var all: ViewerCapabilities = [.searchable, .zoomable, .printable]
        if !outline.isEmpty { all.insert(.hasOutline) }
        if isDocx { all.insert(.convertToMD) }
        return all
    }

    private var page: OfficePage?
    private var state: String?
    private var back = "#eceae4"
    private var watcher: FileWatcher?
    private var stamp: OfficeFiles.Stamp?
    private var work: Task<Void, Never>?
    private var converting = false
    /// 当前页面读取原文件的地址
    private var file = ""

    init(url: URL) {
        self.url = url
        // 看内容而不是扩展名：改过名的文件也能打开
        isDocx = FileKindRouter.head(of: url, count: 4).starts(with: [0x50, 0x4b, 3, 4])
        find.search = { [weak self] in await self?.ask("return Word.find(q)", ["q": $0]) }
        find.step = { [weak self] in await self?.ask("return Word.step(d)", ["d": $0]) }
        find.clear = { [weak self] in self?.page?.send("Word.clearFind()") }
    }

    func start() {
        guard work == nil else { return }
        watcher = FileWatcher(url) { [weak self] in self?.fileChanged() }
        WebViewPool.shared.add(self)
        rebuild()
    }

    func close() {
        work?.cancel()
        work = nil
        phase = .loading
        watcher = nil
        page = nil
        canvas.show(nil)
    }

    /// 重新载入网页。还没完成的那次作废，免得它的结果盖掉这一次
    private func rebuild() {
        work?.cancel()
        work = Task { await build() }
    }

    private func build() async {
        let url = url
        stamp = OfficeFiles.stamp(url)
        do {
            var legacy: LegacyDocument.Content?
            if !isDocx {
                // docx 加密后也是这种容器，系统读不出文字
                legacy = await Task.detached(priority: .userInitiated) { LegacyDocument.read(url) }.value
                guard !Task.isCancelled else { return }
                guard legacy != nil else { phase = url.pathExtension.lowercased().hasPrefix("doc") && url.pathExtension.count == 4 ? .locked : .unreadable; return }
            }
            let page = try await OfficePage.open("word.html")
            guard !Task.isCancelled else { return }
            page.onMessage = { [weak self] type, body in if type == "state" { self?.state = body["state"] as? String } }
            page.onCrash = { [weak self, weak page] in if let self, self.page === page { self.page = nil; self.canvas.show(nil); self.phase = .unreadable } }
            self.page = page
            canvas.show(page.web)
            page.send("Word.theme({ back })", ["back": back])
            let source: FileSchemeHandler.Source
            if let legacy {
                source = .provider { path in
                    guard path.hasPrefix("image/") else { return (Data(legacy.html.utf8), "text/html; charset=utf-8") }
                    return Int(path.dropFirst(6)).flatMap { legacy.images.indices.contains($0) ? legacy.images[$0] : nil }
                }
            } else { source = .file(url) }
            file = FileSchemeHandler.url(page.files.register(source)).absoluteString
            let options: [String: Any] = ["url": file, "kind": isDocx ? "docx" : "html"]
            let result = try await page.call("return await Word.load({ ...options, state: state ? JSON.parse(state) : null })", ["options": options, "state": state ?? ""]) as? [String: Any] ?? [:]
            guard !Task.isCancelled else { return }
            outline = (result["outline"] as? [[String: Any]] ?? []).enumerated().map { Heading(id: $0, level: ($1["level"] as? NSNumber)?.intValue ?? 1, title: $1["text"] as? String ?? "") }
            phase = .ready
            if find.visible { find.run() } else if let window = canvas.window, window.firstResponder === window { window.makeFirstResponder(page.web) }
        } catch {
            // 已经关闭或重新载入，这次的失败不算
            guard !Task.isCancelled else { return }
            page = nil
            canvas.show(nil)
            phase = .unreadable
        }
    }

    private func fileChanged() {
        guard phase == .ready, FileManager.default.fileExists(atPath: url.path), stamp != OfficeFiles.stamp(url) else { return }
        stamp = OfficeFiles.stamp(url)
        guard page != nil else { return }
        phase = .loading
        rebuild()
    }

    private func ask(_ script: String, _ arguments: [String: Any] = [:]) async -> [String: Any]? {
        try? await page?.call(script, arguments) as? [String: Any]
    }

    func applyTheme(dark: Bool) {
        let theme = ReadingSettings.shared.style.theme
        // 纸面是白色，周围比界面底色深一点才分得清
        back = String(format: "#%06x", dark ? theme.dark.editor : theme.light.divider)
        page?.send("Word.theme({ back })", ["back": back])
    }

    // MARK: 查找、目录、缩放

    func showFind() { find.show() }
    func reveal(_ target: OpenTarget, query: String) { find.query = query; find.show() }
    func findNext() { find.next(1) }
    func findPrevious() { find.next(-1) }
    func toggleOutline() { outlineVisible.toggle() }
    func jump(_ heading: Heading) { page?.send("Word.jump(i)", ["i": heading.id]) }

    func zoomIn() { zoom(1) }
    func zoomOut() { zoom(-1) }
    func zoomReset() { zoom(0) }
    private func zoom(_ step: Int) {
        Task { if let percent = try? await page?.call("return Word.scale(s)", ["s": step]) as? NSNumber { flash("\(percent.intValue)%") } }
    }

    // MARK: 打印

    func printDocument() {
        guard let window = canvas.window else { return }
        Task {
            guard let (web, info) = await beginPrint() else { return }
            let operation = web.printOperation(with: info)
            operation.jobTitle = url.deletingPathExtension().lastPathComponent
            operation.view?.frame = NSRect(origin: .zero, size: info.paperSize)
            operation.runModal(for: window, delegate: self, didRun: #selector(printed(_:success:context:)), contextInfo: nil)
        }
    }

    /// 切到打印排版，并按文档的纸张和页边距设置
    func beginPrint() async -> (WKWebView, NSPrintInfo)? {
        guard let page, let layout = await ask("return Word.beginPrint()") else { return nil }
        let info = NSPrintInfo.shared.copy() as! NSPrintInfo
        func number(_ key: String) -> CGFloat { CGFloat((layout[key] as? NSNumber)?.doubleValue ?? 0) }
        let margins = (layout["margins"] as? [NSNumber] ?? []).map { CGFloat($0.doubleValue) }
        info.paperSize = NSSize(width: number("width"), height: number("height"))
        if margins.count == 4 { (info.topMargin, info.rightMargin, info.bottomMargin, info.leftMargin) = (margins[0], margins[1], margins[2], margins[3]) }
        info.isHorizontallyCentered = false
        info.isVerticallyCentered = false
        return (page.web, info)
    }
    func endPrint() { page?.send("Word.endPrint()") }
    @objc private func printed(_ operation: NSPrintOperation, success: Bool, context: UnsafeMutableRawPointer?) { endPrint() }

    // MARK: 转 Markdown

    /// 存在原文件旁边，重名时加序号；目录不能写时让用户选位置
    func convertToMarkdown() {
        guard phase == .ready, isDocx, !converting else { return }
        let folder = url.deletingLastPathComponent(), name = url.deletingPathExtension().lastPathComponent
        let target = OfficeFiles.unused(name, "md", in: folder)
        if FileManager.default.isWritableFile(atPath: folder.path) { convert(to: target); return }
        guard let window = shell.window else { return }
        let panel = NSSavePanel()
        panel.nameFieldStringValue = "\(name).md"
        panel.allowedContentTypes = [.markdownText]
        panel.message = "原文件所在的文件夹不能写入，请选择保存位置。图片会放在旁边的 assets 文件夹。"
        panel.beginSheetModal(for: window) { [weak self] in if $0 == .OK, let target = panel.url { self?.convert(to: target, replacing: true) } }
    }

    private func convert(to target: URL, replacing: Bool = false) {
        converting = true
        shell.flash("正在转换…", keep: true)
        Task {
            defer { converting = false }
            do {
                let count = try await writeMarkdown(to: target, replacing: replacing)
                shell.flash(count == 0 ? "已转为「\(target.lastPathComponent)」" : "已转为「\(target.lastPathComponent)」，\(count) 张图片在 assets 文件夹")
                Workspace.open(target, beside: shell.window)
            } catch {
                shell.flash("转换失败")
                shell.present(error)
            }
        }
    }

    /// 返回写出的图片数量。replacing：用户在存储面板里确认过替换已有的文件
    @discardableResult
    func writeMarkdown(to target: URL, replacing: Bool = false) async throws -> Int {
        if isSuspended { resume(); await work?.value }
        guard let page else { throw OfficePage.Failure(message: "文档还没有打开。") }
        let name = target.deletingPathExtension().lastPathComponent
        let prefix = MarkdownDraft.prefix(name, in: target.deletingLastPathComponent())
        guard let result = try await page.call("return await Word.convert({ url, prefix })", ["url": file, "prefix": "assets/\(prefix)"]) as? [String: Any], let markdown = result["markdown"] as? String else {
            throw OfficePage.Failure(message: "没有可以转换的内容。")
        }
        let images = (result["images"] as? [[String: String]] ?? []).compactMap { item in item["src"].flatMap { src in item["data"]?.data(using: .isoLatin1).map { (src, $0) } } }
        try await Task.detached(priority: .userInitiated) { try MarkdownDraft.write(markdown, images: images, to: target, replacing: replacing) }.value
        return images.count
    }

    // MARK: 后台释放

    var hostWindow: NSWindow? { canvas.window ?? shell.window }
    var canSuspend: Bool { phase == .ready && !converting }
    var isSuspended: Bool { phase == .ready && page == nil }
    func suspend() {
        page = nil
        canvas.show(nil)
    }
    func resume() {
        guard isSuspended else { return }
        phase = .loading
        rebuild()
    }
}

/// 把转换结果写成 Markdown 文件和旁边的 assets 图片。除了用户确认替换的文稿，不覆盖任何已有文件
enum MarkdownDraft {
    /// 图片名的前半部分。assets 里已经有同名开头的图片时换一个
    static func prefix(_ name: String, in folder: URL) -> String {
        let assets = folder.appendingPathComponent("assets"), existing = (try? FileManager.default.contentsOfDirectory(atPath: assets.path)) ?? []
        let base = name.replacingOccurrences(of: "/", with: "-")
        var prefix = base + "-", index = 2
        while existing.contains(where: { $0.hasPrefix(prefix) }) { prefix = "\(base)-\(index)-"; index += 1 }
        return prefix
    }

    static func write(_ markdown: String, images: [(String, Data)], to target: URL, replacing: Bool = false) throws {
        let folder = target.deletingLastPathComponent()
        var written: [URL] = []
        do {
            if !images.isEmpty { try FileManager.default.createDirectory(at: folder.appendingPathComponent("assets"), withIntermediateDirectories: true) }
            for (path, data) in images {
                let file = folder.appendingPathComponent(path)
                try data.write(to: file, options: .withoutOverwriting)
                written.append(file)
            }
            try Data(markdown.utf8).write(to: target, options: replacing ? .atomic : .withoutOverwriting)
        } catch {
            written.forEach { try? FileManager.default.removeItem(at: $0) }
            throw error
        }
    }
}
