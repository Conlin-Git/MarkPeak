import AppKit
import ImageIO
import SwiftUI
import UniformTypeIdentifiers

/// 看图和轻编辑。同一窗口里切换文件夹中的图片，编辑只记参数，保存时从原图生成
@MainActor
final class ImageSession: SavableSession {
    typealias Edit = PictureCrop.Edit

    let kind = FileKind.image
    let shell = ShellState()
    let capabilities: ViewerCapabilities = [.editable, .zoomable]
    let stage = ImageStage()
    var fileURL: URL? { url }
    /// 压缩包里的预览只看这一张，可以另存，不改临时解出来的文件
    @Published var isEmbedded = false

    @Published private(set) var url: URL
    @Published private(set) var picture: LoadedPicture?
    @Published private(set) var failed = false
    @Published private(set) var loading = true
    @Published private(set) var saving = false
    @Published private(set) var siblings: [URL] = []
    @Published private(set) var scale = 1.0
    @Published private(set) var fits = true
    @Published private(set) var playing = false
    @Published private(set) var livePlaying = false
    @Published private(set) var isLive = false
    @Published private(set) var hasText = false
    @Published private(set) var edit = Edit()
    @Published private(set) var undoStack: [Edit] = []
    @Published private(set) var redoStack: [Edit] = []
    /// 正在裁切时的草稿
    @Published private(set) var draft: Edit?
    @Published var highlightsText = false { didSet { text?.highlighted = highlightsText } }
    @Published var liveMuted = UserDefaults.standard.bool(forKey: "imageLiveMuted") {
        didSet { UserDefaults.standard.set(liveMuted, forKey: "imageLiveMuted"); stage.player?.muted = liveMuted }
    }

    private(set) var text: LiveText?
    private var cache: [URL: Task<LoadedPicture?, Never>] = [:]
    private var work: Task<Void, Never>?
    private var drawing: Task<Void, Never>?
    private var reading: Task<Void, Never>?
    private var naming: Task<Void, Never>?
    /// 画面变了，画好后要重新识别文字
    private var unread = false
    /// 由这里写进窗口文稿的地址，收到同样的变化时不必理会
    private var named: URL?
    private var shown = 0
    private var animation = 0
    private var frame = 0
    /// 播放时等着画的一帧
    private var pending: (image: CGImage, edit: Edit, size: CGSize, turn: Int)?
    private var painting = false
    /// 已另存过的编辑，关闭时不再询问
    private var exported: Edit?
    private var overwriting: URL?
    private static var allowed: Set<String> = []

    init(url: URL) {
        self.url = url
        MarkdownTarget.watch()
        stage.onKey = { [weak self] in self?.key($0) ?? false }
        stage.onUndo = { [weak self] in self?.undo(redo: $0) }
        stage.onVisibility = { [weak self] in self?.animate() }
        stage.onScreen = { [weak self] in self?.screenChanged() }
        stage.onClose = { [weak self] in self?.close() }
        stage.canvas.onMove = { [weak self] in self?.moved() }
        if LiveText.isSupported {
            text = LiveText(on: stage.canvas.picture)
            text?.onSaveSubject = { [weak self] in self?.saveSubject() }
        }
        load()
    }

    /// 界面框架不一定马上释放会话，关窗口时先放掉图片和解包的临时文件
    private func close() {
        [work, drawing, reading, naming].forEach { $0?.cancel() }
        cache.values.forEach { $0.cancel() }
        cache = [:]
        stopPlaying()
        resetEdits()
        text?.clear()
        (picture, raster) = (nil, nil)
        stage.canvas.picture.image = nil
        stage.show(vector: nil)
    }

    var isVector: Bool { picture?.info.isVector == true }
    var index: Int? { FolderPictures.index(of: url, in: siblings) }
    /// 编辑后的像素
    var size: CGSize { edit.output(picture?.info.size ?? .zero) }

    // MARK: 打开和切换

    /// 窗口文稿的地址变了：可能是用户改名，也可能是这里切图后写进去的
    func follow(_ target: URL) {
        guard !Self.same(target, named), !Self.same(target, url) else { return }
        url = target
        load()
    }

    /// 系统会改写路径的写法（如 /tmp 和 /private/tmp），按实际位置比较
    private static func same(_ first: URL, _ second: URL?) -> Bool { first.resolvingSymlinksInPath().path == second?.resolvingSymlinksInPath().path }

    func show(_ target: URL, page: Int? = nil) {
        url = target
        load(page: page)
        // 只有切图时才改窗口的文稿。刚打开时本来就一致，而嵌在压缩包里时窗口属于别的文件
        rename()
    }

    private func load(page: Int? = nil) {
        let target = url
        [work, drawing, reading, naming].forEach { $0?.cancel() }
        shown += 1
        loading = true
        failed = false
        raster = nil
        stopPlaying()
        let ready = page == nil ? decode(target, .userInitiated) : Task.detached(priority: .userInitiated) { [hdr] in ImageDecoder.load(target, page: page, hdr: hdr) }
        work = Task { [weak self] in
            if target.pathExtension.lowercased() == "svg" { await self?.showVector(target); return }
            let loaded = await ready.value
            guard let self, !Task.isCancelled else { return }
            loading = false
            guard let loaded else { fail(); return }
            present(loaded)
            await listSiblings()
            try? await Task.sleep(for: .milliseconds(200))
            guard !Task.isCancelled else { return }
            if !loaded.isFull { await sharpen(loaded) }
        }
    }

    /// 换成全分辨率，位置和编辑不变
    private func sharpen(_ loaded: LoadedPicture) async {
        var info = loaded.info
        info.showsHDR = info.isHDR && hdr
        let wanted = LoadedPicture(url: loaded.url, content: loaded.content, live: loaded.live, image: loaded.image, info: info, isFull: false)
        let image = await Task.detached(priority: .userInitiated) { ImageDecoder.full(wanted) }.value
        guard !Task.isCancelled, url == loaded.url else { return }
        guard let image else { if !loaded.isFull { refresh() }; return }
        // RAW 冲洗后的尺寸可能与文件里登记的略有出入
        info.size = CGSize(width: image.width, height: image.height)
        picture = LoadedPicture(url: loaded.url, content: loaded.content, live: loaded.live, image: image, info: info, isFull: true, revision: loaded.revision)
        // 换屏幕时重新解码的是同一张图，已识别的文字和选中的内容都留着
        refresh(reads: !loaded.isFull)
    }

    private var hdr: Bool { ((stage.window?.screen ?? NSScreen.main)?.maximumPotentialExtendedDynamicRangeColorComponentValue ?? 1) > 1 }
    /// 窗口移到另一块屏幕：HDR 照片按新屏幕的能力重新解码
    private func screenChanged() {
        // 嵌在压缩包里时外壳不登记窗口，面板要靠它贴在窗口上
        if shell.window == nil { shell.window = stage.window }
        guard let picture, picture.info.isHDR, picture.info.showsHDR != hdr else { return }
        cache = [:]
        Task { await sharpen(picture) }
    }

    private func decode(_ target: URL, _ priority: TaskPriority) -> Task<LoadedPicture?, Never> {
        if let ready = cache[target] {
            guard priority == .userInitiated else { return ready }
            // 预加载后图片可能已被其他程序替换。重新显示前在后台核对版本。
            let checked: Task<LoadedPicture?, Never> = Task.detached(priority: priority) { [hdr] in
                if let loaded = await ready.value, let saved = loaded.revision, saved == FileRevision(target) { return loaded }
                return Task.isCancelled ? nil : ImageDecoder.load(target, hdr: hdr)
            }
            cache[target] = checked
            return checked
        }
        guard target.pathExtension.lowercased() != "svg" else { return Task { nil } }
        let task = Task.detached(priority: priority) { [hdr] in Task.isCancelled ? nil : ImageDecoder.load(target, hdr: hdr) }
        cache[target] = task
        return task
    }

    private func present(_ loaded: LoadedPicture) {
        stage.show(vector: nil)
        picture = loaded
        isLive = loaded.live != nil
        frame = loaded.info.page
        resetEdits()
        stage.canvas.show(loaded.image, size: loaded.info.size, alpha: PictureCrop.hasAlpha(loaded.image), keepsView: false)
        playing = loaded.info.isAnimated
        animate()
        // 大图等换成全分辨率再识别，只识别一次，抠出的主体也清楚
        readText(loaded.isFull ? loaded.image : nil)
    }

    private func showVector(_ target: URL) async {
        let view = VectorView(), opened = await view.load(target)
        guard !Task.isCancelled else { return }
        loading = false
        guard opened else { fail(); return }
        view.onMove = { [weak self] in self?.moved() }
        text?.clear()
        (hasText, isLive, playing) = (false, false, false)
        resetEdits()
        picture = LoadedPicture(url: target, content: target, live: nil, image: Self.blank, info: PictureInfo(type: .svg, size: view.natural, isVector: true), isFull: true)
        stage.show(vector: view)
        moved()
        await listSiblings()
    }
    private static let blank = CGContext(data: nil, width: 1, height: 1, bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpaceCreateDeviceGray(), bitmapInfo: 0)!.makeImage()!

    private func fail() {
        failed = true
        picture = nil
        isLive = false
        resetEdits()
        Task { await listSiblings() }
    }

    /// 列出同文件夹的图片，并预解码前后各一张，其余释放
    private func listSiblings(asked: Bool = false) async {
        guard !isEmbedded else { return }
        let target = url, folder = target.deletingLastPathComponent().path
        guard asked || Self.allowed.contains(folder) || !FolderPictures.asksPermission(target) else { return }
        let found = await Task.detached(priority: .userInitiated) { FolderPictures.list(beside: target) }.value
        guard target == url, !Task.isCancelled else { return }
        if !found.isEmpty { Self.allowed.insert(folder) }
        if siblings != found { siblings = found }
        guard let index else { return }
        let near = [index - 1, index, index + 1].filter(found.indices.contains).map { found[$0] }
        for (key, task) in cache where !near.contains(key) {
            task.cancel()
            cache[key] = nil
        }
        near.forEach { _ = decode($0, .utility) }
    }

    func step(_ delta: Int) {
        guard !isEmbedded, draft == nil else { return }
        Task {
            if index == nil { await listSiblings(asked: true) }
            guard !siblings.isEmpty else { flash("无法读取所在的文件夹"); return }
            // 当前文件被删掉或改名后，从它原来的位置接着看
            let name = url.lastPathComponent, after = siblings.firstIndex { $0.lastPathComponent.localizedStandardCompare(name) == .orderedDescending } ?? siblings.count
            let next = index.map { $0 + delta } ?? (delta > 0 ? after : after - 1)
            guard siblings.indices.contains(next) else { flash(delta < 0 ? "已经是第一张" : "已经是最后一张"); return }
            guard await leave() else { return }
            show(siblings[next])
        }
    }

    func turnPage(_ delta: Int) {
        guard let info = picture?.info, info.pages > 1, !info.isAnimated, draft == nil, (0..<info.pages).contains(info.page + delta) else { return }
        Task { if await leave() { show(url, page: info.page + delta) } }
    }

    private func leave() async -> Bool {
        guard !saving else { return false }
        return hasUnsavedChanges ? await UnsavedChanges.confirm(self) : true
    }

    /// 标题、代理图标、侧栏选中项和文件信息都跟着窗口的文稿走。快速翻看时停下来再改
    private func rename() {
        guard !isEmbedded else { return }
        naming = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(120))
            guard let self, !Task.isCancelled, !isEmbedded, let document = shell.window?.windowController?.document as? NSDocument, !Self.same(url, document.fileURL) else { return }
            named = url
            document.fileURL = url
            document.fileModificationDate = try? url.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate
        }
    }

    // MARK: 缩放

    private func moved() {
        let now = stage.vector.map { (Double($0.scale), $0.fits) } ?? (Double(stage.canvas.scale), stage.canvas.fits)
        // 布局过程中也会走到这里，不能当场改界面状态
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            if abs(scale - now.0) > 0.0001 { scale = now.0 }
            if fits != now.1 { fits = now.1 }
        }
    }
    func zoomIn() { zoom(1.25) }
    func zoomOut() { zoom(0.8) }
    private func zoom(_ factor: CGFloat) {
        guard draft == nil else { return }
        if let vector = stage.vector { vector.zoom(to: vector.scale * factor) } else { stage.canvas.zoom(by: factor) }
    }
    func zoomReset() {
        guard draft == nil else { return }
        if let vector = stage.vector { vector.zoom(to: 1) } else { stage.canvas.actualSize() }
    }
    func fit() { if let vector = stage.vector { vector.fit() } else { stage.canvas.fit() } }

    // MARK: 动图和实况

    private func key(_ event: NSEvent) -> Bool {
        guard event.modifierFlags.intersection([.command, .control, .option]).isEmpty else { return false }
        switch event.keyCode {
        case 123, 124:
            guard !isEmbedded else { return false }
            // 按住不放时等这一张出来再切下一张，否则一直看不到画面
            if !(event.isARepeat && loading) { step(event.keyCode == 123 ? -1 : 1) }
        case 116: turnPage(-1)
        case 121: turnPage(1)
        case 49: togglePlaying()
        case 53 where draft != nil: endCrop(apply: false)
        case 36 where draft != nil, 76 where draft != nil: endCrop(apply: true)
        default: return false
        }
        return true
    }

    func togglePlaying() {
        if picture?.info.isAnimated == true {
            playing.toggle()
            animate()
        } else if isLive { playLive(!livePlaying) }
    }

    /// 逐帧解码，不把整个动图放进内存。标签页不在前面时暂停
    private func animate() {
        animation += 1
        guard playing, draft == nil, let picture, picture.info.isAnimated, stage.window?.occlusionState.contains(.visible) != false else { return }
        let current = animation, edit = edit
        let options = [kCGImageAnimationStartIndex: frame] as CFDictionary
        CGAnimateImageAtURLWithBlock(picture.content as CFURL, options) { [weak self] index, image, stop in
            MainActor.assumeIsolated {
                guard let self, self.animation == current else { stop.pointee = true; return }
                self.frame = index
                self.pending = (image, edit, edit.output(picture.info.size), current)
                self.paint()
            }
        }
    }

    /// 带着旋转、裁剪播放时每帧都要重画，大图一帧要十几毫秒，放到后台画。画不过来时只画最新的一帧
    private func paint() {
        guard !painting else { return }
        if let next = pending, next.edit.isIdentity {
            pending = nil
            stage.canvas.picture.image = NSImage(cgImage: next.image, size: next.size)
            return
        }
        painting = true
        Task { [weak self] in
            while let next = self?.pending {
                self?.pending = nil
                let turned = await Task.detached(priority: .userInitiated) { PictureCrop.apply(next.edit, to: next.image) }.value
                guard let self else { return }
                if let turned, animation == next.turn { stage.canvas.picture.image = NSImage(cgImage: turned, size: next.size) }
            }
            self?.painting = false
        }
    }

    private func stopPlaying() {
        animation += 1
        playing = false
        stage.show(player: nil)
        livePlaying = false
    }

    func playLive(_ on: Bool) {
        guard on else { stage.player?.stop(); return }
        guard let pair = picture?.live, edit.isIdentity, draft == nil, !livePlaying else { return }
        livePlaying = true
        let current = shown
        Task {
            let player = stage.player ?? makePlayer(pair)
            guard await player.prepare() else {
                guard current == shown else { return }
                (isLive, livePlaying) = (false, false)
                flash("同名的视频不是这张照片的实况")
                return
            }
            guard current == shown, livePlaying else { return }
            if stage.player !== player { stage.show(player: player) }
            player.play()
        }
    }
    private func makePlayer(_ pair: LivePair) -> LivePlayer {
        let player = LivePlayer(pair)
        player.muted = liveMuted
        player.onEnd = { [weak self] in self?.livePlaying = false }
        return player
    }

    // MARK: 图中文字和主体

    private func readText(_ image: CGImage?) {
        unread = false
        reading?.cancel()
        text?.clear()
        hasText = false
        highlightsText = false
        guard let image, let text, picture?.info.isAnimated != true else { return }
        reading = Task { [weak self] in
            // 连续翻看时不识别
            try? await Task.sleep(for: .milliseconds(450))
            guard !Task.isCancelled else { return }
            let found = await text.read(image)
            if !Task.isCancelled { self?.hasText = found }
        }
    }

    func copySubject(to board: NSPasteboard = .general) {
        withSubject { [weak self] image in
            board.clearContents()
            board.writeObjects([image])
            self?.flash("已拷贝主体")
        }
    }
    func saveSubject() {
        withSubject { [weak self] image in
            guard let self, let cut = image.cgImage(forProposedRect: nil, context: nil, hints: nil) else { return }
            Task {
                do {
                    guard let target = await self.ask(name: self.stem + " 主体", types: [.png]) else { return }
                    try await Task.detached { try Self.writePNG(cut, to: target) }.value
                    self.flash("已存为「\(target.lastPathComponent)」")
                } catch { self.shell.present(error) }
            }
        }
    }
    private func withSubject(_ use: @escaping (NSImage) -> Void) {
        guard let text else { return }
        shell.flash("正在识别主体…", keep: true)
        let current = shown
        Task {
            if picture?.isFull != true { await work?.value }
            await drawing?.value
            await reading?.value
            guard current == shown else { shell.notice.message = nil; return }
            guard let image = await text.subject() else { flash("没有识别到明显的主体"); return }
            flash("已识别主体")
            use(image)
        }
    }
    nonisolated static func writePNG(_ image: CGImage, to target: URL) throws {
        try PictureWriter.replace(target) { temporary in
            guard let output = CGImageDestinationCreateWithURL(temporary as CFURL, UTType.png.identifier as CFString, 1, nil) else { return false }
            CGImageDestinationAddImage(output, image, nil)
            return CGImageDestinationFinalize(output)
        }
    }

    // MARK: 编辑

    var hasUnsavedChanges: Bool { !edit.isIdentity && edit != exported }
    var canEdit: Bool { picture != nil && !isVector && !isEmbedded && !saving && !loading }

    func change(_ update: (inout Edit) -> Void) {
        guard canEdit else { return }
        var next = edit
        update(&next)
        guard next != edit else { return }
        undoStack.append(edit)
        redoStack = []
        set(next)
    }

    func undo(redo: Bool) {
        guard !saving, !loading, draft == nil, let next = redo ? redoStack.popLast() : undoStack.popLast() else { return }
        if redo { undoStack.append(edit) } else { redoStack.append(edit) }
        set(next)
    }

    private func set(_ next: Edit) {
        edit = next
        if livePlaying { playLive(false) }
        refresh()
        UnsavedChanges.update(self)
    }

    func discardChanges() {
        resetEdits()
        refresh()
    }

    private func resetEdits() {
        (edit, undoStack, redoStack, exported, draft) = (Edit(), [], [], nil, nil)
        if stage.crop != nil { stage.show(crop: nil) }
        UnsavedChanges.update(self)
    }

    /// 按当前编辑重画。连续操作只画最后一次
    private func refresh(reads: Bool = true) {
        guard let picture, !isVector else { return }
        unread = unread || reads
        drawing?.cancel()
        let base = picture.image, edit = edit, source = picture.info.size
        if picture.info.isAnimated, playing { animate(); fitEdited(); return }
        drawing = Task { [weak self] in
            let image: CGImage? = edit.isIdentity ? base : await Task.detached(priority: .userInitiated) { PictureCrop.apply(edit, to: base, scale: Double(base.width) / source.width) }.value
            guard let self, let image, !Task.isCancelled else { return }
            stage.canvas.show(image, size: edit.output(source), alpha: PictureCrop.hasAlpha(image), keepsView: true)
            if unread { readText(image) }
        }
    }
    private func fitEdited() {
        guard let picture, let first = PictureCrop.apply(edit, to: picture.image) else { return }
        stage.canvas.show(first, size: size, alpha: PictureCrop.hasAlpha(first), keepsView: true)
    }

    func beginCrop() {
        guard let picture, canEdit, draft == nil else { return }
        if livePlaying { playLive(false) }
        animation += 1
        var start = edit
        start.size = nil
        draft = start
        let view = CropStage(image: picture.image, source: picture.info.size, edit: start)
        view.onCrop = { [weak self] rect in self?.changeDraft { $0.crop = rect } }
        stage.show(crop: view)
    }

    func changeDraft(_ update: (inout Edit) -> Void) {
        guard var next = draft else { return }
        update(&next)
        draft = next
        stage.crop?.edit = next
    }

    func setRatio(_ ratio: Double?) {
        guard let picture, let draft else { return }
        stage.crop?.ratio = ratio
        if let ratio { changeDraft { $0.crop = CropBox.fitted(ratio, board: draft.board(picture.info.size)) } }
    }

    func endCrop(apply: Bool) {
        guard let next = draft, let picture else { return }
        draft = nil
        stage.show(crop: nil)
        if apply { change { $0 = next.rescaled(from: $0, source: picture.info.size) } }
        animate()
    }

    func resize(to target: CGSize) {
        guard let picture else { return }
        change { $0.size = target == $0.natural(picture.info.size) ? nil : target }
    }

    // MARK: 保存

    var format: PictureFormat? { PictureFormat(picture?.info.type) }
    /// RAW、PSD、图标、.livp 和系统写不了的格式只能另存
    var canOverwrite: Bool {
        guard let picture, let format, format.isWritable, !isEmbedded, picture.content == url else { return false }
        return picture.info.pages == 1 || format == .gif || format == .tiff
    }
    private var stem: String { url.deletingPathExtension().lastPathComponent }

    /// ⌘S 和关闭前的保存：先建议另存，确认后才覆盖原图。同一张图确认过一次后不再问
    func save() async throws {
        guard !saving, !loading, draft == nil else { throw CancellationError() }
        guard hasUnsavedChanges else { return }
        guard canOverwrite else { try await saveCopy(); return }
        if overwriting != url {
            let alert = NSAlert()
            alert.messageText = "要覆盖原图「\(url.lastPathComponent)」吗？"
            alert.informativeText = overwriteNote
            alert.addButton(withTitle: "另存为…")
            alert.addButton(withTitle: "取消")
            alert.addButton(withTitle: "覆盖原图").hasDestructiveAction = true
            let answer: NSApplication.ModalResponse
            if let window = shell.window { answer = await alert.beginSheetModal(for: window) } else { answer = alert.runModal() }
            switch answer {
            case .alertFirstButtonReturn: try await saveCopy(); return
            case .alertThirdButtonReturn: break
            default: throw CancellationError()
            }
        }
        try await overwrite()
    }

    /// 实况照片的视频是旁边的另一个文件，裁剪和旋转不会改到它
    var overwriteNote: String {
        let note = "覆盖后不能恢复成原来的样子。另存为新文件会保留原图。"
        guard isLive, let movie = picture?.live?.movie else { return note }
        return note + "\n\n实况视频「\(movie.lastPathComponent)」会原样保留，播放实况时仍是修改前的画面。"
    }

    func overwrite() async throws {
        guard !saving, !loading, draft == nil, let picture, let format, canOverwrite else { throw CancellationError() }
        guard let expected = picture.revision else { throw FileRevision.Conflict(name: url.lastPathComponent) }
        let target = url, edit = edit, current = shown
        try expected.check(target)
        saving = true
        defer { saving = false }
        try await Task.detached(priority: .userInitiated) {
            try PictureWriter.write(picture.content, info: picture.info, edit: edit, format: format, quality: nil, to: target, expected: expected)
        }.value
        guard current == shown, target == url else { return }
        overwriting = target
        await reload(page: picture.info.page)
    }

    /// 重新读取刚写好的原图
    private func reload(page: Int) async {
        cache[url]?.cancel()
        cache[url] = nil
        resetEdits()
        (shell.window?.windowController?.document as? NSDocument)?.fileModificationDate = try? url.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate
        show(url, page: page == 0 ? nil : page)
        await work?.value
    }

    func saveCopy() async throws {
        guard !saving, !loading, draft == nil, let picture else { throw CancellationError() }
        let current = shown
        saving = true
        defer { saving = false }
        let options = ExportOptions(session: self)
        guard let target = await ask(name: stem, types: [options.format.type], options: options) else { throw CancellationError() }
        guard current == shown else { throw CancellationError() }
        try await export(to: target, format: options.format, quality: options.quality)
        guard current == shown else { return }
        if Self.same(target, url) { await reload(page: picture.info.page) } else { exported = edit; UnsavedChanges.update(self) }
        flash("已存为「\(target.lastPathComponent)」")
    }

    func export(to target: URL, format: PictureFormat, quality: Double) async throws {
        let source = try await exportSource(), edit = edit
        let expected = Self.same(target, source.url) ? source.revision : nil
        try await Task.detached(priority: .userInitiated) {
            try source.revision?.check(source.url)
            try PictureWriter.write(source.content, info: source.info, edit: edit, format: format, quality: quality, to: target, expected: expected)
        }.value
    }

    func encode(_ format: PictureFormat, quality: Double) async throws -> Data {
        let source = try await exportSource(), edit = edit
        return try await Task.detached(priority: .userInitiated) { try PictureWriter.encode(source.content, info: source.info, edit: edit, format: format, quality: quality) }.value
    }

    /// SVG 先转成位图再导出
    private func exportSource() async throws -> LoadedPicture {
        guard let picture else { throw PictureWriter.Failure.read }
        guard isVector else { return picture }
        if let raster, raster.source === picture { return raster.image }
        guard let image = await VectorView.rasterize(picture.content) else { throw PictureWriter.Failure.read }
        // 等待时另一次导出可能已经转好了
        if let raster, raster.source === picture { return raster.image }
        let folder = try ImageScratch.folder()
        do {
            let file = folder.appendingPathComponent("picture.png")
            try Self.writePNG(image, to: file)
            guard let loaded = ImageDecoder.load(file) else { throw PictureWriter.Failure.read }
            raster = (picture, loaded)
            return loaded
        } catch {
            try? FileManager.default.removeItem(at: folder)
            throw error
        }
    }
    /// SVG 转成的位图，放在临时目录。记着是哪张图的，转换途中可能已切到别的图
    private var raster: (source: LoadedPicture, image: LoadedPicture)? { didSet { if let old = oldValue?.image.url { try? FileManager.default.removeItem(at: old.deletingLastPathComponent()) } } }
    deinit {
        [work, drawing, reading, naming].forEach { $0?.cancel() }
        cache.values.forEach { $0.cancel() }
        if let file = raster?.image.url { try? FileManager.default.removeItem(at: file.deletingLastPathComponent()) }
    }

    private func ask(name: String, types: [UTType], options: ExportOptions? = nil) async -> URL? {
        let panel = NSSavePanel()
        if !isEmbedded { panel.directoryURL = url.deletingLastPathComponent() }
        panel.allowedContentTypes = types
        panel.isExtensionHidden = false
        // 默认不与原图重名，避免顺手覆盖
        let folder = url.deletingLastPathComponent(), ext = types.first?.preferredFilenameExtension ?? ""
        var candidate = name, number = 2
        while FileManager.default.fileExists(atPath: folder.appendingPathComponent(candidate).appendingPathExtension(ext).path) { candidate = "\(name) \(number)"; number += 1 }
        panel.nameFieldStringValue = candidate
        if let options {
            options.panel = panel
            let view = NSHostingView(rootView: ExportOptionsView(options: options))
            view.frame.size = view.fittingSize
            panel.accessoryView = view
        }
        let answer: NSApplication.ModalResponse
        if let window = shell.window { answer = await panel.beginSheetModal(for: window) } else { answer = panel.runModal() }
        return answer == .OK ? panel.url : nil
    }

    /// 工具条上的操作：出错时提示，取消不提示
    func run(_ action: @escaping () async throws -> Void) {
        Task { do { try await action() } catch { shell.notice.message = nil; shell.present(error) } }
    }

    enum LiveKind { case gif, movie }
    func exportLive(_ kind: LiveKind) {
        guard let pair = picture?.live else { return }
        run { [self] in
            let type = kind == .gif ? UTType.gif : UTType(filenameExtension: pair.movie.pathExtension) ?? .quickTimeMovie
            guard let target = await ask(name: stem, types: [type]) else { return }
            try await exportLive(kind, to: target)
            flash("已存为「\(target.lastPathComponent)」")
        }
    }
    func exportLive(_ kind: LiveKind, to target: URL) async throws {
        guard let pair = picture?.live else { return }
        shell.flash(kind == .gif ? "正在生成 GIF…" : "正在导出视频…", keep: true)
        if kind == .gif { try await LiveExport.gif(pair.movie, to: target) } else { try await Task.detached { try LiveExport.movie(pair.movie, to: target) }.value }
        shell.notice.message = nil
    }

    // MARK: 插入 Markdown

    func insertIntoMarkdown() {
        guard let picture else { return }
        guard let session = MarkdownTarget.recent() else { flash("没有打开的 Markdown 文稿"); return }
        guard let document = session.fileURL else { flash("请先保存 Markdown 文稿，再插入图片"); return }
        run { [self] in
            let ext = url.pathExtension.lowercased(), name = stem
            let path: String
            if edit.isIdentity, MarkdownTarget.webFormats.contains(ext) {
                // 已在文稿文件夹里的直接引用，其余复制一份，移动文稿时图片不会丢
                if let own = MarkdownTarget.path(for: url, beside: document) { path = own } else {
                    let file = picture.content
                    path = try await Task.detached { try MarkdownTarget.store(Data(contentsOf: file), name: name, ext: ext, beside: document) }.value
                }
            } else {
                let format: PictureFormat = PictureCrop.hasAlpha(picture.image) || picture.info.type == .png ? .png : .jpeg
                let data = try await encode(format, quality: 0.9)
                path = try await Task.detached { try MarkdownTarget.store(data, name: name, ext: format.ext, beside: document) }.value
            }
            MarkdownTarget.insert(path: path, alt: name, into: session)
            flash("已插入「\(document.lastPathComponent)」")
        }
    }
}
