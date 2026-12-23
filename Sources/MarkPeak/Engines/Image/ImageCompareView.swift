import SwiftUI

/// 两张照片左右并排，缩放和拖动同步。取景按各自“适应窗口”换算，尺寸不同也能对上同一位置
struct ImageCompareView: View {
    let left: URL
    let right: URL
    @StateObject private var session = ImageCompareSession()

    var body: some View {
        HStack(spacing: 0) {
            pane(0)
            Divider()
            pane(1)
        }
        .overlay(alignment: .bottom) { controls.padding(.bottom, 14) }
        .background(Color(nsColor: .markpeakPaper))
        .task(id: [left, right]) { await session.load(left, right) }
    }

    private var controls: some View {
        HStack(spacing: 2) {
            ViewerTool("minus.magnifyingglass", "同时缩小") { session.zoom(0.8) }
            Text(verbatim: "\(Int((session.scale * 100).rounded()))%").font(.system(size: 12).monospacedDigit()).foregroundStyle(.secondary).frame(width: 44)
            ViewerTool("plus.magnifyingglass", "同时放大") { session.zoom(1.25) }
            ViewerTool("1.magnifyingglass", "实际像素，以左图为准") { session.actualSize() }
            ViewerTool("rectangle.inset.filled", "适应窗口，双击图片切换", active: session.fits) { session.fit() }
        }
        .padding(.horizontal, 8).padding(.vertical, 4)
        .background(.regularMaterial, in: Capsule())
        .overlay(Capsule().strokeBorder(Color.primary.opacity(0.08)))
        .shadow(color: .black.opacity(0.12), radius: 10, y: 3)
    }

    private func pane(_ side: Int) -> some View {
        ZStack {
            CompareCanvas(canvas: session.canvases[side])
            if session.failed[side] { Text("无法读取这张图片").foregroundStyle(.secondary) }
        }
        .overlay(alignment: .topLeading) {
            if !session.notes[side].isEmpty {
                Text(session.notes[side]).font(.system(size: 11).monospacedDigit())
                    .padding(.horizontal, 8).padding(.vertical, 4).background(.regularMaterial, in: Capsule()).padding(10)
            }
        }
        .clipped()
    }
}

private struct CompareCanvas: NSViewRepresentable {
    let canvas: ImageCanvas
    func makeNSView(context: Context) -> ImageCanvas { canvas }
    func updateNSView(_ view: ImageCanvas, context: Context) {}
}

@MainActor
final class ImageCompareSession: ObservableObject {
    let canvases = [ImageCanvas(), ImageCanvas()]
    @Published private(set) var scale = 1.0
    @Published private(set) var fits = true
    @Published private(set) var failed = [false, false]
    /// 两张图的像素尺寸
    @Published private(set) var notes = ["", ""]
    private var syncing = false

    init() {
        for side in 0...1 { canvases[side].onMove = { [weak self] in self?.follow(side) } }
    }

    private func follow(_ side: Int) {
        guard !syncing, canvases.allSatisfy({ $0.pixels.width > 0 }) else { return }
        syncing = true
        canvases[1 - side].viewport = canvases[side].viewport
        syncing = false
        // 布局过程中也会走到这里，不能当场改界面状态
        let now = (Double(canvases[0].scale), canvases[0].fits)
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            if abs(scale - now.0) > 0.0001 { scale = now.0 }
            if fits != now.1 { fits = now.1 }
        }
    }

    func zoom(_ factor: CGFloat) { canvases[0].zoom(by: factor) }
    func actualSize() { canvases[0].actualSize() }
    func fit() { canvases[0].fit() }

    func load(_ left: URL, _ right: URL) async {
        async let first: Void = load(left, into: 0)
        async let second: Void = load(right, into: 1)
        _ = await (first, second)
    }

    private func load(_ url: URL, into side: Int) async {
        func show(_ image: CGImage, _ size: CGSize, keepsView: Bool) {
            canvases[side].show(image, size: size, alpha: PictureCrop.hasAlpha(image), keepsView: keepsView)
            notes[side] = "\(Int(size.width)) × \(Int(size.height))"
        }
        (failed[side], notes[side]) = (false, "")
        if url.pathExtension.lowercased() == "svg" {
            let image = await VectorView.rasterize(url)
            guard !Task.isCancelled else { return }
            if let image { show(image, CGSize(width: image.width, height: image.height), keepsView: false) } else { failed[side] = true }
            return
        }
        let picture = await Task.detached(priority: .userInitiated) { ImageDecoder.load(url) }.value
        guard !Task.isCancelled else { return }
        guard let picture else { failed[side] = true; return }
        show(picture.image, picture.info.size, keepsView: false)
        guard !picture.isFull, let image = await Task.detached(priority: .userInitiated, operation: { ImageDecoder.full(picture) }).value, !Task.isCancelled else { return }
        show(image, CGSize(width: image.width, height: image.height), keepsView: true)
    }
}
