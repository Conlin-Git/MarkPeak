import AppKit
import VisionKit

/// 可缩放、平移的图片。文稿视图的 1 点等于图片的 1 像素，缩放交给滚动视图
@MainActor
final class ImageCanvas: NSView {
    /// 与窗口大小无关的取景：相对“适应窗口”的倍数，和画面中心在图片里的位置
    struct Viewport: Equatable { var zoom = 1.0, x = 0.5, y = 0.5 }

    let picture = CanvasPicture()
    private let scroll = CanvasScroll()
    private let checker = CheckerView()
    private(set) var pixels = CGSize.zero
    private(set) var fits = true
    /// 缩放或平移后调用
    var onMove: (() -> Void)?

    override init(frame: NSRect) {
        super.init(frame: frame)
        let clip = CenteringClip()
        clip.drawsBackground = false
        clip.postsBoundsChangedNotifications = true
        scroll.contentView = clip
        scroll.drawsBackground = false
        scroll.hasVerticalScroller = true
        scroll.hasHorizontalScroller = true
        scroll.autohidesScrollers = true
        scroll.scrollerStyle = .overlay
        scroll.allowsMagnification = true
        scroll.maxMagnification = 32
        scroll.documentView = picture
        scroll.onZoom = { [weak self] in self?.fits = false }
        checker.isHidden = true
        addSubview(checker)
        addSubview(scroll)
        NotificationCenter.default.addObserver(self, selector: #selector(moved), name: NSView.boundsDidChangeNotification, object: clip)
        NotificationCenter.default.addObserver(self, selector: #selector(pinched), name: NSScrollView.willStartLiveMagnifyNotification, object: scroll)
        picture.onDoubleClick = { [weak self] point in self?.toggleFit(at: point) }
    }
    required init?(coder: NSCoder) { fatalError("init(coder:) 未使用") }

    private var density: CGFloat { window?.backingScaleFactor ?? NSScreen.main?.backingScaleFactor ?? 2 }

    /// 换成更清晰的同一张图时保持位置，换图时回到适应窗口
    func show(_ image: CGImage, size: CGSize, alpha: Bool, keepsView: Bool) {
        picture.image = NSImage(cgImage: image, size: size)
        checker.isHidden = !alpha
        if size != pixels || !keepsView {
            pixels = size
            picture.frame = NSRect(origin: .zero, size: size)
            fits = true
        }
        if fits { fit() }
        placeChecker()
    }

    override func layout() {
        super.layout()
        scroll.frame = bounds
        if fits { fit() }
        placeChecker()
    }
    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        needsLayout = true
    }

    // MARK: 缩放

    /// 大图缩到窗口内，不把图片放大到超过实际像素；很小的图标放大一倍
    var fitScale: CGFloat {
        guard pixels.width > 0, pixels.height > 0, bounds.width > 40, bounds.height > 40 else { return 1 }
        let room = min((bounds.width - 24) / pixels.width, (bounds.height - 24) / pixels.height)
        return min(room, max(pixels.width, pixels.height) <= 256 ? 1 : 1 / density)
    }
    /// 1 表示图片像素与屏幕像素一一对应
    var scale: CGFloat {
        get { scroll.magnification * density }
        set { zoom(to: newValue / density) }
    }

    func fit() {
        guard bounds.width > 40, pixels.width > 0 else { return }
        fits = true
        scroll.minMagnification = min(fitScale, 1 / density) / 4
        scroll.magnification = fitScale
        moved()
    }
    func actualSize(at point: NSPoint? = nil) { zoom(to: 1 / density, at: point) }
    func zoom(by factor: CGFloat, at point: NSPoint? = nil) { zoom(to: scroll.magnification * factor, at: point) }
    private func zoom(to value: CGFloat, at point: NSPoint? = nil) {
        fits = false
        let clip = scroll.contentView.bounds
        scroll.setMagnification(min(scroll.maxMagnification, max(scroll.minMagnification, value)), centeredAt: point ?? NSPoint(x: clip.midX, y: clip.midY))
        moved()
    }
    private func toggleFit(at point: NSPoint) { if fits && abs(scale - 1) > 0.01 { actualSize(at: point) } else { fit() } }

    var viewport: Viewport {
        get {
            let clip = scroll.contentView.bounds
            guard pixels.width > 0, pixels.height > 0 else { return Viewport() }
            return Viewport(zoom: scroll.magnification / fitScale, x: clip.midX / pixels.width, y: clip.midY / pixels.height)
        }
        set {
            fits = abs(newValue.zoom - 1) < 0.001
            scroll.minMagnification = min(fitScale, 1 / density) / 4
            scroll.magnification = newValue.zoom * fitScale
            let size = scroll.contentView.bounds.size
            scroll.contentView.scroll(to: scroll.contentView.constrainBoundsRect(NSRect(origin: NSPoint(x: newValue.x * pixels.width - size.width / 2, y: newValue.y * pixels.height - size.height / 2), size: size)).origin)
            scroll.reflectScrolledClipView(scroll.contentView)
        }
    }

    @objc private func pinched() { fits = false }
    @objc private func moved() {
        placeChecker()
        picture.window?.invalidateCursorRects(for: picture)
        onMove?()
    }

    /// 图片在画布上的可见范围
    var visiblePicture: NSRect { picture.convert(picture.bounds, to: self).intersection(bounds) }
    private func placeChecker() {
        guard !checker.isHidden else { return }
        checker.frame = visiblePicture
    }
}

private final class CanvasScroll: NSScrollView {
    var onZoom: (() -> Void)?

    /// 鼠标滚轮和 ⌘ 滚动缩放，触控板双指滚动平移
    override func scrollWheel(with event: NSEvent) {
        guard !event.hasPreciseScrollingDeltas || event.modifierFlags.contains(.command) else { super.scrollWheel(with: event); return }
        let step = event.hasPreciseScrollingDeltas ? event.scrollingDeltaY / 100 : max(-1, min(1, event.scrollingDeltaY)) * 0.12
        guard step != 0, let document = documentView else { return }
        onZoom?()
        setMagnification(min(maxMagnification, max(minMagnification, magnification * exp(step))), centeredAt: document.convert(event.locationInWindow, from: nil))
    }
    /// 方向键和空格留给切图和播放
    override func keyDown(with event: NSEvent) { nextResponder?.keyDown(with: event) }
}

private final class CenteringClip: NSClipView {
    override func constrainBoundsRect(_ proposed: NSRect) -> NSRect {
        var rect = super.constrainBoundsRect(proposed)
        guard let document = documentView?.frame else { return rect }
        if document.width < rect.width { rect.origin.x = (document.width - rect.width) / 2 }
        if document.height < rect.height { rect.origin.y = (document.height - rect.height) / 2 }
        return rect
    }
}

final class CanvasPicture: NSImageView {
    var onPress: (() -> Void)?
    var onDoubleClick: ((NSPoint) -> Void)?
    private var grabbed: NSPoint?

    override init(frame: NSRect) {
        super.init(frame: frame)
        imageScaling = .scaleAxesIndependently
        imageFrameStyle = .none
        animates = false
        preferredImageDynamicRange = .high
        setAccessibilityLabel("图片")
    }
    required init?(coder: NSCoder) { fatalError("init(coder:) 未使用") }

    private var pannable: Bool { visibleRect.width < bounds.width - 1 || visibleRect.height < bounds.height - 1 }
    override func resetCursorRects() { if pannable { addCursorRect(visibleRect, cursor: grabbed == nil ? .openHand : .closedHand) } }

    override func mouseDown(with event: NSEvent) {
        onPress?()
        if event.clickCount == 2 { onDoubleClick?(convert(event.locationInWindow, from: nil)); return }
        grabbed = event.locationInWindow
    }
    override func mouseDragged(with event: NSEvent) {
        guard let last = grabbed, pannable, let scroll = enclosingScrollView else { return }
        NSCursor.closedHand.set()
        let clip = scroll.contentView, point = event.locationInWindow, scale = scroll.magnification
        grabbed = point
        let down: CGFloat = clip.isFlipped ? 1 : -1
        var target = clip.bounds
        target.origin.x -= (point.x - last.x) / scale
        target.origin.y += (point.y - last.y) / scale * down
        clip.scroll(to: clip.constrainBoundsRect(target).origin)
        scroll.reflectScrolledClipView(clip)
    }
    override func mouseUp(with event: NSEvent) {
        grabbed = nil
        window?.invalidateCursorRects(for: self)
    }
}

/// 透明部分的棋盘格，格子大小不随图片缩放
final class CheckerView: NSView {
    override var isFlipped: Bool { true }
    override func hitTest(_ point: NSPoint) -> NSView? { nil }
    override func draw(_ dirty: NSRect) { Self.pattern(dark: effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua).setFill(); bounds.fill() }

    static func pattern(dark: Bool) -> NSColor { dark ? darkPattern : lightPattern }
    private static let lightPattern = make(1, 0.9), darkPattern = make(0.28, 0.21)
    private static func make(_ first: CGFloat, _ second: CGFloat) -> NSColor {
        NSColor(patternImage: NSImage(size: NSSize(width: 16, height: 16), flipped: true) { rect in
            NSColor(white: first, alpha: 1).setFill()
            rect.fill()
            NSColor(white: second, alpha: 1).setFill()
            NSRect(x: 0, y: 0, width: 8, height: 8).fill()
            NSRect(x: 8, y: 8, width: 8, height: 8).fill()
            return true
        })
    }
}
