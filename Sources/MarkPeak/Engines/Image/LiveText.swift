import AppKit
import VisionKit

/// 系统的实况文本：划选图中文字、识别二维码和链接、右键提取主体。全部在本机识别
@MainActor
final class LiveText: NSObject, ImageAnalysisOverlayViewDelegate {
    static let isSupported = ImageAnalyzer.isSupported

    let overlay = ImageAnalysisOverlayView()
    var onSaveSubject: (() -> Void)?
    private let analyzer = ImageAnalyzer()

    init(on picture: NSImageView) {
        super.init()
        overlay.delegate = self
        overlay.trackingImageView = picture
        overlay.autoresizingMask = [.width, .height]
        overlay.frame = picture.bounds
        // 不用 visualLookUp，它会把图片特征发给苹果的服务器
        overlay.preferredInteractionTypes = [.textSelection, .dataDetectors, .imageSubject]
        // 悬浮按钮会跟着图片一起缩放，改由工具条提供
        overlay.isSupplementaryInterfaceHidden = true
        picture.addSubview(overlay)
    }

    var highlighted: Bool {
        get { overlay.selectableItemsHighlighted }
        set { overlay.selectableItemsHighlighted = newValue }
    }

    func clear() {
        overlay.resetSelection()
        overlay.selectableItemsHighlighted = false
        overlay.analysis = nil
    }

    /// 系统只识别长边小于 8192 的图，长截图、全景和一亿像素的照片会直接报错，先缩小再给它。
    /// 其余原样给：系统自己会缩到约 1258 万像素，提前缩小不省内存，缩多了抠出的主体还会变糊
    nonisolated static func fitted(_ image: CGImage, limit: Int = 8191) -> CGImage {
        let scale = Double(limit) / Double(max(image.width, image.height))
        let size = CGSize(width: max(1, (Double(image.width) * scale).rounded(.down)), height: max(1, (Double(image.height) * scale).rounded(.down)))
        guard scale < 1, let context = PictureCrop.canvas(like: image, size) else { return image }
        context.interpolationQuality = .high
        context.draw(image, in: CGRect(origin: .zero, size: size))
        return context.makeImage() ?? image
    }

    /// 返回图中有没有可选的文字或二维码
    func read(_ image: CGImage) async -> Bool {
        let input = await Task.detached(priority: .userInitiated) { Self.fitted(image) }.value
        guard !Task.isCancelled, let analysis = try? await analyzer.analyze(input, orientation: .up, configuration: .init([.text, .machineReadableCode])), !Task.isCancelled else { return false }
        overlay.analysis = analysis
        overlay.setContentsRectNeedsUpdate()
        return analysis.hasResults(for: [.text, .machineReadableCode])
    }

    var transcript: String { overlay.analysis?.transcript ?? "" }

    func subject() async -> NSImage? {
        // 还没有识别结果就去问，系统会一直不回
        guard overlay.analysis != nil else { return nil }
        let subjects = await overlay.subjects
        guard !subjects.isEmpty else { return nil }
        return try? await overlay.image(for: subjects)
    }

    func overlayView(_ overlayView: ImageAnalysisOverlayView, updatedMenuFor menu: NSMenu, for event: NSEvent, at point: CGPoint) -> NSMenu {
        guard menu.items.contains(where: { $0.tag == ImageAnalysisOverlayView.MenuTag.copySubject }) else { return menu }
        let item = NSMenuItem(title: "主体另存为…", action: #selector(saveSubject), keyEquivalent: "")
        item.target = self
        let index = menu.items.firstIndex { $0.tag == ImageAnalysisOverlayView.MenuTag.copySubject } ?? 0
        menu.insertItem(item, at: index + 1)
        return menu
    }
    @objc private func saveSubject() { onSaveSubject?() }
}
