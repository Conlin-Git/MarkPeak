import AppKit
import SwiftUI

/// 压缩包：只列目录，点到哪个文件才取哪个
@MainActor
final class ArchiveSession: ViewerSession {
    enum Preview {
        case none
        case loading(String)
        case file(URL)
        /// 太大，先问一下
        case confirm(ArchiveNode)
        case password(wrong: Bool)
        case message(String)
    }

    /// 超过这个大小的单个文件，取出来之前先提示
    nonisolated static let previewLimit: Int64 = 200 << 20
    /// 解压总量超过这个大小要确认；体积不大却能膨胀上百倍的也要
    nonisolated static let extractLimit: Int64 = 4 << 30
    nonisolated static func suspicious(total: Int64, archive: Int64) -> Bool { total > extractLimit || total > 512 << 20 && archive > 0 && total / archive > 100 }

    let kind = FileKind.archive
    let shell = ShellState()
    let capabilities: ViewerCapabilities = [.searchable]
    let fileURL: URL?
    private let url: URL
    @Published private(set) var listing: ArchiveListing?
    @Published private(set) var scanned = 0
    @Published private(set) var failure: String?
    @Published var query = "" { didSet { if query != oldValue { search() } } }
    /// 正在搜索时的结果，nil 表示显示整棵树
    @Published private(set) var results: [ArchiveNode]?
    @Published private(set) var selection: [ArchiveNode] = []
    @Published private(set) var preview = Preview.none
    @Published private(set) var progress: Double?
    @Published private(set) var searchFocus = 0
    private(set) var root = ArchiveNode("")
    let archiveSize: Int64
    /// 有风险时询问用户，测试时替换
    lazy var ask: (String, String, String) async -> Bool = { [weak self] title, detail, action in await self?.confirm(title, detail, action) ?? false }

    private let cache = ArchiveCache()
    private var files: [Int: URL] = [:]
    private var password: String?
    /// 解锁时文件太大没有验完，密码仍可能不对
    private var doubtful = false
    /// 输入密码后接着做的事
    private var pending: (() -> Void)?
    private var scan: Task<Void, Never>?
    private var loading: Task<Void, Never>?
    private var searching: Task<Void, Never>?
    private var extracting: Task<ArchiveReport, Error>?
    private var closing: CloseWatch?

    init(url: URL) {
        (fileURL, self.url) = (url, url)
        archiveSize = (try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize).map(Int64.init) ?? 0
        scan = Task { [weak self] in
            let work = Task.detached(priority: .userInitiated) { () -> (ArchiveListing, ArchiveNode) in
                let listing = try ArchiveReader.list(url) { count in Task { @MainActor [weak self] in self?.scanned = count } }
                return (listing, ArchiveNode.tree(listing.entries))
            }
            do {
                let (listing, root) = try await withTaskCancellationHandler { try await work.value } onCancel: { work.cancel() }
                guard let self else { return }
                self.root = root
                self.listing = listing
                // 只有一个文件（如 .csv.gz）时直接显示
                if listing.single, let only = root.children.first { self.select([only]) }
            } catch is CancellationError {} catch { self?.failure = error.localizedDescription }
        }
        closing = CloseWatch({ [weak self] in self?.shell.window }) { [weak self] in self?.close() }
    }

    deinit {
        [scan, loading, searching].forEach { $0?.cancel() }
        extracting?.cancel()
    }

    private func close() {
        [scan, loading, searching].forEach { $0?.cancel() }
        extracting?.cancel()
        (preview, files) = (.none, [:])
        cache.remove()
    }

    // MARK: 搜索

    func showFind() { searchFocus += 1 }

    private func search() {
        searching?.cancel()
        let text = query.trimmingCharacters(in: .whitespaces)
        guard !text.isEmpty else { results = nil; return }
        searching = Task { [root, weak self] in
            try? await Task.sleep(for: .milliseconds(120))
            guard !Task.isCancelled else { return }
            let work = Task.detached(priority: .userInitiated) { root.search(text) }
            let found = await withTaskCancellationHandler { await work.value } onCancel: { work.cancel() }
            if !Task.isCancelled { self?.results = found }
        }
    }

    // MARK: 预览

    func select(_ nodes: [ArchiveNode]) {
        guard nodes != selection || nodes.isEmpty else { return }
        selection = nodes
        loading?.cancel()
        pending = nil
        guard nodes.count == 1 else { preview = .none; return }
        show(nodes[0])
    }

    private func show(_ node: ArchiveNode, approved: Bool = false) {
        guard let target = root.target(of: node) else { preview = .message("这个链接指向压缩包外面，或目标不存在。"); return }
        guard !target.isFolder, let entry = target.entry else { preview = .none; return }
        if let ready = files[entry.index] { preview = .file(ready); return }
        if entry.encrypted, listing?.acceptsPassword == false { preview = .message(ArchiveError.encryptionUnsupported.localizedDescription); return }
        if entry.encrypted, password == nil { needPassword { [weak self] in self?.show(node, approved: approved) }; return }
        if !approved, target.size > Self.previewLimit { preview = .confirm(node); return }
        // 连续按方向键经过的文件不取
        let limit = approved ? Int64.max : Self.previewLimit
        loading?.cancel()
        loading = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(80))
            guard !Task.isCancelled, let self else { return }
            self.preview = .loading(target.name)
            do {
                let file = try await self.take(target, limit: limit)
                guard !Task.isCancelled else { return }
                self.files[entry.index] = file
                self.preview = .file(file)
            } catch is CancellationError {} catch {
                guard !Task.isCancelled else { return }
                switch error as? ArchiveError {
                case .tooLarge: self.preview = .confirm(node)
                case .wrongPassword: self.password = nil; self.needPassword(wrong: true) { [weak self] in self?.show(node, approved: approved) }
                default: self.preview = .message(error.localizedDescription)
                }
            }
        }
    }

    func openLarge(_ node: ArchiveNode) { show(node, approved: true) }

    /// 只取一个文件，放进临时缓存
    private func take(_ node: ArchiveNode, limit: Int64) async throws -> URL {
        guard let listing else { throw ArchiveError.missing }
        let slot = try cache.slot()
        let plan = root.plan([node]), url = url, password = password
        let work = Task.detached(priority: .userInitiated) { try ArchiveReader.extract(url, plan, listing: listing, into: slot, password: password, limit: limit) }
        do {
            let report = try await withTaskCancellationHandler { try await work.value } onCancel: { work.cancel() }
            if let failure = report.failures.first { throw ArchiveError.unreadable(failure) }
        } catch {
            try? FileManager.default.removeItem(at: slot)
            throw error
        }
        let file = slot.appendingPathComponent(node.name)
        chmod(file.path, 0o600) // 临时文件不需要可执行
        return file
    }

    // MARK: 密码

    private func needPassword(wrong: Bool = false, then action: @escaping () -> Void) {
        pending = action
        preview = .password(wrong: wrong)
    }

    /// 用最小的加密文件试一遍，对了才记住（只在本窗口内）。压缩包写的大小不可信，解到预览上限还没出错就不再往下解
    func unlock(_ text: String) async {
        guard let listing, let sample = listing.entries.filter({ $0.encrypted && $0.kind == .file }).min(by: { $0.size ?? .max < $1.size ?? .max }), let slot = try? cache.slot() else { return }
        let url = url, action = pending
        do {
            doubtful = false
            do {
                _ = try await Task.detached { try ArchiveReader.extract(url, [sample.index: ["sample"]], listing: listing, into: slot, password: text, limit: Self.previewLimit) }.value
            } catch ArchiveError.tooLarge { doubtful = true }
            password = text
            pending = nil
            action?()
        } catch {
            if error as? ArchiveError == .wrongPassword { preview = .password(wrong: true) } else { preview = .message(error.localizedDescription) }
        }
        try? FileManager.default.removeItem(at: slot)
    }

    // MARK: 解压

    func chooseFolder(for nodes: [ArchiveNode]) {
        guard !nodes.isEmpty, progress == nil else { return }
        guard hasPassword(nodes) else {
            if listing?.acceptsPassword == false { shell.present(ArchiveError.encryptionUnsupported) } else { needPassword { [weak self] in self?.chooseFolder(for: nodes) } }
            return
        }
        let panel = NSOpenPanel()
        (panel.canChooseFiles, panel.canChooseDirectories, panel.canCreateDirectories) = (false, true, true)
        panel.prompt = "解压到这里"
        panel.message = nodes == root.children ? "选择解压到哪个文件夹" : "选择把选中的 \(nodes.count) 项解压到哪个文件夹"
        panel.directoryURL = url.path.hasPrefix(ArchiveCache.base.path) ? nil : url.deletingLastPathComponent()
        let finish: (NSApplication.ModalResponse) -> Void = { [weak self] answer in
            guard answer == .OK, let folder = panel.url else { return }
            Task { await self?.extract(nodes, to: folder) }
        }
        if let window = shell.window ?? NSApp.keyWindow { panel.beginSheetModal(for: window, completionHandler: finish) } else { panel.begin(completionHandler: finish) }
    }

    private func hasPassword(_ nodes: [ArchiveNode]) -> Bool {
        var locked = false
        if password == nil, listing?.isEncrypted == true { nodes.forEach { $0.forEach { locked = locked || $0.isEncrypted } } }
        return !locked
    }

    /// 解压到选定的文件夹，返回实际放下的项目
    @discardableResult
    func extract(_ nodes: [ArchiveNode], to folder: URL) async -> [URL] {
        do {
            // 整包解压且顶层不止一项时，放进以压缩包命名的文件夹，免得散落一地
            let whole = nodes == root.children && nodes.count > 1
            let (stage, report) = try await unpack(nodes, near: folder)
            defer { try? FileManager.default.removeItem(at: stage) }
            let manager = FileManager.default
            var placed: [URL] = []
            if whole {
                let target = ArchiveReader.freeName(baseName, in: folder)
                try manager.moveItem(at: stage.appendingPathComponent("内容"), to: target)
                placed = [target]
            } else {
                for item in try manager.contentsOfDirectory(at: stage.appendingPathComponent("内容"), includingPropertiesForKeys: nil) {
                    let target = ArchiveReader.freeName(item.lastPathComponent, in: folder)
                    try manager.moveItem(at: item, to: target)
                    placed.append(target)
                }
            }
            finish(report, placed: placed, folder: folder)
            return placed
        } catch is CancellationError { shell.flash("已取消解压") } catch { shell.present(error) }
        return []
    }

    private var baseName: String {
        let name = url.deletingPathExtension().lastPathComponent
        return name.lowercased().hasSuffix(".tar") ? String(name.dropLast(4)) : name
    }

    private func finish(_ report: ArchiveReport, placed: [URL], folder: URL) {
        var text = placed.count == 1 ? "已解压「\(placed[0].lastPathComponent)」" : "已解压 \(placed.count) 项到「\(folder.lastPathComponent)」"
        if report.links > 0 { text += "，跳过 \(report.links) 个指向外部的链接" }
        guard !report.failures.isEmpty else { shell.flash(text); return }
        shell.present(NSError(domain: "AnyPeak.Archive", code: 1, userInfo: [NSLocalizedDescriptionKey: "有 \(report.failures.count) 项没能解压，其余已完成",
                                                                              NSLocalizedRecoverySuggestionErrorKey: report.failures.prefix(8).joined(separator: "\n")]))
    }

    /// 先解到同一磁盘的临时目录，全部完成再移过去。中途取消或出错不会留下半截文件
    private func unpack(_ nodes: [ArchiveNode], near folder: URL) async throws -> (stage: URL, report: ArchiveReport) {
        guard let listing else { throw ArchiveError.missing }
        guard hasPassword(nodes) else {
            guard listing.acceptsPassword else { throw ArchiveError.encryptionUnsupported }
            needPassword {}
            throw ArchiveError.passwordRequired
        }
        let plan = root.plan(nodes), total = ArchiveNode.total(nodes)
        let size = total.formatted(.byteCount(style: .file))
        if let free = try? folder.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey]).volumeAvailableCapacityForImportantUsage, free > 0, total > free {
            throw ArchiveError.unreadable("磁盘空间不够：解压后有 \(size)，可用空间只有 \(free.formatted(.byteCount(style: .file)))。")
        }
        if Self.suspicious(total: total, archive: archiveSize) {
            guard await ask("解压后有 \(size)，要继续吗？", "压缩包本身只有 \(archiveSize.formatted(.byteCount(style: .file)))。来历不明的压缩包可能用这种方式占满磁盘。", "继续解压") else { throw CancellationError() }
        }
        do { return try await run(plan, listing, near: folder, total: total, limit: max(total, Self.extractLimit)) } catch ArchiveError.tooLarge(let limit) {
            guard await ask("内容比压缩包标明的大，要继续吗？", "已经解出 \(limit.formatted(.byteCount(style: .file)))，还没有结束。", "继续解压") else { throw CancellationError() }
            return try await run(plan, listing, near: folder, total: total, limit: .max)
        }
    }

    private func run(_ plan: [Int: [String]], _ listing: ArchiveListing, near folder: URL, total: Int64, limit: Int64) async throws -> (stage: URL, report: ArchiveReport) {
        let manager = FileManager.default
        let stage = (try? manager.url(for: .itemReplacementDirectory, in: .userDomainMask, appropriateFor: folder, create: true)) ?? folder.appendingPathComponent(".anypeak-" + UUID().uuidString)
        let content = stage.appendingPathComponent("内容", isDirectory: true)
        let url = url, password = password
        progress = 0
        defer { (progress, extracting) = (nil, nil) }
        do {
            try manager.createDirectory(at: content, withIntermediateDirectories: true)
            let work = Task.detached(priority: .userInitiated) { [weak self] in
                var shown = Date.distantPast
                return try ArchiveReader.extract(url, plan, listing: listing, into: content, password: password, limit: limit) { bytes in
                    guard shown.timeIntervalSinceNow < -0.1 else { return }
                    shown = Date()
                    Task { @MainActor [weak self] in if self?.progress != nil { self?.progress = total > 0 ? min(1, Double(bytes) / Double(total)) : 0 } }
                }
            }
            extracting = work
            return (stage, try await work.value)
        } catch {
            try? manager.removeItem(at: stage)
            if doubtful, error as? ArchiveError == .wrongPassword { self.password = nil } // 下次重新问
            throw error
        }
    }

    func cancelExtract() { extracting?.cancel() }

    /// 拖到访达等处：写到系统指定的位置
    func export(_ node: ArchiveNode, to target: URL) async throws {
        let (stage, report) = try await unpack([node], near: target.deletingLastPathComponent())
        defer { try? FileManager.default.removeItem(at: stage) }
        try FileManager.default.moveItem(at: stage.appendingPathComponent("内容").appendingPathComponent(node.name), to: target)
        if let failure = report.failures.first { shell.flash(failure) }
    }

    private func confirm(_ title: String, _ detail: String, _ action: String) async -> Bool {
        let alert = NSAlert()
        (alert.messageText, alert.informativeText) = (title, detail)
        alert.addButton(withTitle: action)
        alert.addButton(withTitle: "取消")
        guard let window = shell.window ?? NSApp.keyWindow else { return alert.runModal() == .alertFirstButtonReturn }
        return await alert.beginSheetModal(for: window) == .alertFirstButtonReturn
    }
}
