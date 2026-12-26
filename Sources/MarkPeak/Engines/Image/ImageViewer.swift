import SwiftUI

struct ImageViewer: View {
    let url: URL
    @StateObject private var session: ImageSession
    @Environment(\.isEmbeddedViewer) private var embedded
    @AppStorage("imageDetailsVisible") private var showsDetails = false
    @State private var width: CGFloat = 1000

    init(url: URL) {
        self.url = url
        _session = StateObject(wrappedValue: ImageSession(url: url))
    }

    var body: some View {
        AssetShell(url: url, session: session) {
            VStack(spacing: 0) {
                if session.draft != nil { CropBar(session: session) } else { ImageBar(session: session, embedded: embedded, showsDetails: $showsDetails) }
                HStack(spacing: 0) {
                    stage
                    // 窗口很窄时先保证画面
                    if showsDetails, width >= 600, session.draft == nil, let picture = session.picture, !picture.info.isVector {
                        Divider()
                        PictureDetailsView(picture: picture)
                    }
                }
            }
            .background(Color(nsColor: .markpeakPaper))
            .background(GeometryReader { geometry in Color.clear.onChange(of: geometry.size.width, initial: true) { width = $1 } })
        }
        .onAppear { session.isEmbedded = embedded }
        .onChange(of: url) { session.follow($1) }
    }

    @ViewBuilder private var stage: some View {
        ZStack {
            ImageStageView(stage: session.stage).opacity(session.failed ? 0 : 1)
            if session.failed {
                ExternalOnly(url: session.url, reason: "无法读取这张图片，文件可能已损坏或格式不受支持。")
            } else if session.picture == nil {
                ProgressView().controlSize(.small)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .overlay(alignment: .topLeading) {
            if session.isLive, session.edit.isIdentity, session.draft == nil { LiveBadge(session: session).padding(12) }
        }
        .clipped()
    }
}

private struct ImageStageView: NSViewRepresentable {
    let stage: ImageStage
    func makeNSView(context: Context) -> ImageStage { stage }
    func updateNSView(_ view: ImageStage, context: Context) {}
}

/// 悬停播放，移开停止
private struct LiveBadge: View {
    @ObservedObject var session: ImageSession
    var body: some View {
        HStack(spacing: 4) {
            Image(systemName: "livephoto").font(.system(size: 12, weight: .medium))
            Text("LIVE").font(.system(size: 11, weight: .semibold))
        }
        .padding(.horizontal, 8).padding(.vertical, 5)
        .background(.regularMaterial, in: Capsule())
        .overlay(Capsule().strokeBorder(Color.primary.opacity(0.08)))
        .foregroundStyle(session.livePlaying ? Color.accentColor : Color.primary.opacity(0.8))
        .contentShape(Capsule())
        .onHover { session.playLive($0) }
        .hint("悬停播放实况（空格）")
        .accessibilityLabel("播放实况")
    }
}

private struct ImageBar: View {
    @ObservedObject var session: ImageSession
    let embedded: Bool
    @Binding var showsDetails: Bool
    @State private var resizing = false

    var body: some View {
        let info = session.picture?.info
        ViewerBar {
            if !embedded {
                ViewerTool("chevron.left", "上一张（←）") { session.step(-1) }
                if let index = session.index {
                    Text(verbatim: "\(index + 1) / \(session.siblings.count)").font(.system(size: 12).monospacedDigit()).foregroundStyle(.secondary).padding(.horizontal, 4)
                }
                ViewerTool("chevron.right", "下一张（→）") { session.step(1) }
                ViewerSeparator()
            }
            ViewerTool("minus.magnifyingglass", "缩小（⌘-）", disabled: info == nil) { session.zoomOut() }
            Text(verbatim: "\(Int((session.scale * 100).rounded()))%").font(.system(size: 12).monospacedDigit()).foregroundStyle(.secondary).frame(width: 44)
            ViewerTool("plus.magnifyingglass", "放大（⌘+）", disabled: info == nil) { session.zoomIn() }
            ViewerTool("1.magnifyingglass", "实际像素（⌘0）", active: !session.fits && abs(session.scale - 1) < 0.005, disabled: info == nil) { session.zoomReset() }
            ViewerTool("rectangle.inset.filled", "适应窗口，双击图片切换", active: session.fits && info != nil, disabled: info == nil) { session.fit() }
            if let info, info.isAnimated {
                ViewerSeparator()
                ViewerTool(session.playing ? "pause.fill" : "play.fill", session.playing ? "暂停（空格）" : "播放（空格）") { session.togglePlaying() }
            } else if let info, info.pages > 1 {
                ViewerSeparator()
                ViewerTool("chevron.up", info.isIcon ? "上一个尺寸（Page Up）" : "上一页（Page Up）", disabled: info.page == 0) { session.turnPage(-1) }
                Text(verbatim: "第 \(info.page + 1) / \(info.pages) \(info.isIcon ? "个尺寸" : "页")").font(.system(size: 12).monospacedDigit()).foregroundStyle(.secondary).padding(.horizontal, 4)
                ViewerTool("chevron.down", info.isIcon ? "下一个尺寸（Page Down）" : "下一页（Page Down）", disabled: info.page == info.pages - 1) { session.turnPage(1) }
            }
            if session.isLive {
                ViewerSeparator()
                ViewerTool(session.liveMuted ? "speaker.slash" : "speaker.wave.2", session.liveMuted ? "实况已静音，点按打开声音" : "实况有声音，点按静音") { session.liveMuted.toggle() }
                menu("livephoto", "导出实况照片") {
                    Button("导出为 GIF…") { session.exportLive(.gif) }
                    Button("导出为视频…") { session.exportLive(.movie) }
                    Button("导出为静态图…") { session.run(session.saveCopy) }
                }
            }
            if session.saving {
                ProgressView().controlSize(.small)
                Text("正在保存…").font(.caption)
            } else if session.canEdit {
                ViewerSeparator()
                ViewerTool("rotate.right", "向右旋转 90°") { session.change { $0.turnRight() } }
                ViewerTool("crop", "裁剪、拉直和翻转") { session.beginCrop() }
                ViewerTool("square.resize", "调整像素尺寸", active: session.edit.size != nil) { resizing = true }
                    .popover(isPresented: $resizing, arrowEdge: .bottom) { ResizePanel(session: session, visible: $resizing) }
                if !session.undoStack.isEmpty || !session.redoStack.isEmpty {
                    ViewerTool("arrow.uturn.backward", "撤销（⌘Z）", disabled: session.undoStack.isEmpty) { session.undo(redo: false) }
                    ViewerTool("arrow.uturn.forward", "重做（⇧⌘Z）", disabled: session.redoStack.isEmpty) { session.undo(redo: true) }
                }
            }
            if session.text != nil, let info, !info.isVector, !info.isAnimated {
                ViewerSeparator()
                ViewerTool("text.viewfinder", session.hasText ? "标出图中的文字和二维码，可直接划选" : "没有识别到文字", active: session.highlightsText, disabled: !session.hasText) { session.highlightsText.toggle() }
                menu("person.and.background.dotted", "提取主体") {
                    Button("拷贝主体") { session.copySubject() }
                    Button("主体另存为…") { session.saveSubject() }
                }
            }
            ViewerSeparator()
            ViewerTool("text.below.photo", "插入最近使用的 Markdown", disabled: info == nil) { session.insertIntoMarkdown() }
            ViewerTool("camera.aperture", showsDetails ? "收起拍摄信息" : "显示拍摄信息", active: showsDetails && info?.isVector == false, disabled: info?.isVector != false) { showsDetails.toggle() }
            ViewerSeparator()
            Button("另存为…") { session.run(session.saveCopy) }.controlSize(.small).disabled(info == nil || session.saving || session.loading).pointingHandCursor().hint("转换格式、压缩画质并另存")
            if session.hasUnsavedChanges, session.canOverwrite, !session.saving {
                Button("保存") { UnsavedChanges.saveNow(session) }.controlSize(.small).padding(.leading, 4).pointingHandCursor().hint("保存修改（⌘S）")
            }
        }
    }

    private func menu(_ symbol: String, _ help: String, @ViewBuilder _ items: () -> some View) -> some View {
        Menu(content: items) { Image(systemName: symbol) }
            .menuStyle(.button).menuIndicator(.hidden).fixedSize().buttonStyle(ToolButtonStyle())
            .accessibilityLabel(help).hint(help)
    }
}

// MARK: - 裁剪

enum CropRatio: String, CaseIterable, Identifiable {
    case free = "自由", original = "原比例", square = "1:1", r43 = "4:3", r34 = "3:4", r32 = "3:2", r23 = "2:3", r169 = "16:9", r916 = "9:16"
    var id: String { rawValue }
    func value(_ board: CGSize) -> Double? {
        switch self {
        case .free: return nil
        case .original: return board.width / board.height
        default:
            let parts = rawValue.split(separator: ":").compactMap { Double($0) }
            return parts[0] / parts[1]
        }
    }
}

private struct CropBar: View {
    @ObservedObject var session: ImageSession
    @State private var ratio = CropRatio.free

    var body: some View {
        let source = session.picture?.info.size ?? CGSize(width: 1, height: 1), draft = session.draft ?? .init()
        let board = draft.board(source), output = draft.natural(source)
        ViewerBar {
            // 放在最前面，窗口很窄时也点得到
            Button("完成") { session.endCrop(apply: true) }.controlSize(.small).buttonStyle(.borderedProminent).hint("应用裁剪（回车）")
            Button("取消") { session.endCrop(apply: false) }.controlSize(.small).padding(.leading, 6).hint("放弃裁剪（Esc）")
            Button("还原") { ratio = .free; session.setRatio(nil); session.changeDraft { $0 = .init() } }.controlSize(.small).disabled(draft.isIdentity).padding(.leading, 6).hint("还原成没有裁剪和旋转的样子")
            ViewerSeparator()
            Picker("比例", selection: $ratio) { ForEach(CropRatio.allCases) { Text($0.rawValue).tag($0) } }
                .labelsHidden().controlSize(.small).fixedSize().hint("裁剪比例")
                .onChange(of: ratio) { session.setRatio($1.value(board)) }
            ViewerSeparator()
            ViewerTool("rotate.left", "向左旋转 90°") { turn { $0.turnLeft() } }
            ViewerTool("rotate.right", "向右旋转 90°") { turn { $0.turnRight() } }
            ViewerTool("arrow.left.and.right.righttriangle.left.righttriangle.right", "水平翻转") { session.changeDraft { $0.flipHorizontal() } }
            ViewerTool("arrow.up.and.down.righttriangle.up.righttriangle.down", "垂直翻转") { session.changeDraft { $0.flipVertical() } }
            ViewerSeparator()
            Text("拉直").font(.system(size: 12)).foregroundStyle(.secondary)
            Slider(value: Binding(get: { draft.straighten }, set: { value in session.changeDraft { $0.straighten = abs(value) < 0.3 ? 0 : (value * 10).rounded() / 10 } }), in: -45...45)
                .controlSize(.small).frame(width: 150).padding(.horizontal, 6)
            Text(String(format: "%.1f°", draft.straighten)).font(.system(size: 12).monospacedDigit()).frame(width: 44, alignment: .trailing)
            ViewerSeparator()
            Text(verbatim: "\(Int(output.width)) × \(Int(output.height))").font(.system(size: 12).monospacedDigit()).foregroundStyle(.secondary).padding(.horizontal, 4)
        }
    }

    /// 转 90° 后宽高互换，固定比例跟着换成横竖相反的一种
    private func turn(_ change: (inout PictureCrop.Edit) -> Void) {
        session.changeDraft(change)
        let swapped: [CropRatio: CropRatio] = [.r43: .r34, .r34: .r43, .r32: .r23, .r23: .r32, .r169: .r916, .r916: .r169]
        if let next = swapped[ratio] { ratio = next } else if ratio == .original, let draft = session.draft, let source = session.picture?.info.size { session.setRatio(ratio.value(draft.board(source))) }
    }
}

// MARK: - 尺寸

struct ResizePanel: View {
    @ObservedObject var session: ImageSession
    @Binding var visible: Bool
    @State private var width = 0
    @State private var height = 0
    @State private var locked = true

    private var natural: CGSize { session.edit.natural(session.picture?.info.size ?? .zero) }
    private static let limit = 30_000

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 8) {
                field("宽", $width) { if locked { height = max(1, Int((Double($0) * natural.height / natural.width).rounded())) } }
                field("高", $height) { if locked { width = max(1, Int((Double($0) * natural.width / natural.height).rounded())) } }
                Text("像素").foregroundStyle(.secondary).fixedSize()
            }
            HStack(spacing: 6) {
                ForEach([100, 75, 50, 25], id: \.self) { percent in
                    Button("\(percent)%") {
                        width = max(1, Int((natural.width * Double(percent) / 100).rounded()))
                        height = max(1, Int((natural.height * Double(percent) / 100).rounded()))
                    }.controlSize(.small)
                }
            }
            Toggle("保持宽高比", isOn: $locked)
            HStack {
                Spacer()
                Button("取消") { visible = false }.keyboardShortcut(.cancelAction)
                Button("应用") { session.resize(to: CGSize(width: width, height: height)); visible = false }
                    .keyboardShortcut(.defaultAction).disabled(!(1...Self.limit).contains(width) || !(1...Self.limit).contains(height))
            }
        }
        .font(.system(size: 12)).padding(16).fixedSize()
        .onAppear { (width, height) = (Int(session.size.width), Int(session.size.height)) }
    }

    private func field(_ name: String, _ value: Binding<Int>, _ changed: @escaping (Int) -> Void) -> some View {
        HStack(spacing: 4) {
            Text(name).foregroundStyle(.secondary).fixedSize()
            TextField(name, value: Binding(get: { value.wrappedValue }, set: { value.wrappedValue = $0; changed($0) }), format: .number.grouping(.never)).textFieldStyle(.roundedBorder).labelsHidden().frame(width: 72)
        }
    }
}

// MARK: - 另存选项

@MainActor
final class ExportOptions: ObservableObject {
    @Published var format: PictureFormat { didSet { panel?.allowedContentTypes = [format.type]; estimate() } }
    @Published var quality: Double { didSet { UserDefaults.standard.set(quality, forKey: "imageExportQuality"); estimate() } }
    @Published private(set) var bytes: Int?
    weak var panel: NSSavePanel?
    let flattens: Bool
    private let session: ImageSession
    private var work: Task<Void, Never>?

    init(session: ImageSession) {
        self.session = session
        let own = session.format
        format = own.map { $0.isWritable ? $0 : .png } ?? (session.isVector ? .png : .jpeg)
        quality = UserDefaults.standard.object(forKey: "imageExportQuality") as? Double ?? 0.85
        flattens = session.isVector || session.picture.map { PictureCrop.hasAlpha($0.image) } == true
        estimate()
    }

    /// 实际压一遍得出大小
    private func estimate() {
        work?.cancel()
        bytes = nil
        work = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(250))
            guard let self, !Task.isCancelled else { return }
            let size = try? await session.encode(format, quality: quality).count
            if !Task.isCancelled { bytes = size }
        }
    }
}

struct ExportOptionsView: View {
    @ObservedObject var options: ExportOptions

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 10) {
                Picker("格式", selection: $options.format) {
                    ForEach(PictureFormat.allCases.filter(\.isWritable)) { Text($0.title).tag($0) }
                }.fixedSize()
                if options.format.isLossy {
                    Text("画质")
                    Slider(value: $options.quality, in: 0.1...1).frame(width: 150)
                    Text(verbatim: "\(Int((options.quality * 100).rounded()))%").monospacedDigit().frame(width: 40, alignment: .trailing)
                }
                Text(options.bytes.map { "约 " + Int64($0).formatted(.byteCount(style: .file)) } ?? "正在计算大小…").foregroundStyle(.secondary).frame(minWidth: 90, alignment: .leading)
            }
            if options.flattens, !options.format.keepsAlpha { note("\(options.format.title) 不支持透明，透明部分会变成白色。") }
            if !PictureFormat.webp.isWritable { note("系统不能写 WebP。需要更小的文件时可以选 AVIF 或 HEIC。") }
        }
        .font(.system(size: 12)).padding(.horizontal, 20).padding(.vertical, 12)
        .frame(width: 520, alignment: .leading)
    }
    private func note(_ text: String) -> some View { Text(text).font(.system(size: 11)).foregroundStyle(.secondary) }
}

// MARK: - 拍摄信息

struct PictureDetailsView: View {
    let picture: LoadedPicture
    @State private var groups: [PictureDetails.Group] = []

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                ForEach(groups) { group in
                    VStack(alignment: .leading, spacing: 8) {
                        Text(group.title).font(.system(size: 12, weight: .semibold))
                        Grid(alignment: .leadingFirstTextBaseline, horizontalSpacing: 10, verticalSpacing: 6) {
                            ForEach(group.rows) { row in
                                GridRow {
                                    Text(row.name).foregroundStyle(.secondary).frame(width: 50, alignment: .leading)
                                    Text(row.value).textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading)
                                }
                            }
                        }
                    }
                }
            }
            .font(.system(size: 12)).padding(16)
        }
        .frame(width: 250)
        .task(id: ObjectIdentifier(picture)) {
            let picture = picture
            groups = await Task.detached { PictureDetails.groups(picture.content, info: picture.info) }.value
        }
    }
}
