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

    /// 返回图中有没有可选的文字或二维码
    func read(_ image: CGImage) async -> Bool {
        guard let analysis = try? await analyzer.analyze(image, orientation: .up, configuration: .init([.text, .machineReadableCode])), !Task.isCancelled else { return false }
        overlay.analysis = analysis
        overlay.setContentsRectNeedsUpdate()
        return analysis.hasResults(for: [.text, .machineReadableCode])
    }

    var transcript: String { overlay.analysis?.transcript ?? "" }

    func subject() async -> NSImage? {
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
