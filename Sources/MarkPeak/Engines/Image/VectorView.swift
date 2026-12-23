import AppKit
import WebKit

/// SVG：放在 <img> 里显示，脚本和外部引用都不会执行或加载
@MainActor
final class VectorView: NSView {
    private(set) var natural = CGSize.zero
    private(set) var scale: CGFloat = 1
    private(set) var fits = true
    var onMove: (() -> Void)?
    var onPress: (() -> Void)?
    private var web: WKWebView?
    private var grabbed: NSPoint?

    private nonisolated static let style = """
    <!doctype html><meta charset="utf-8"><style>html,body{margin:0;height:100%}body{display:flex;overflow:auto}
    img{margin:auto;display:block;flex:none}
    .grid{--a:#fff;--b:#e5e5e5;background:repeating-conic-gradient(var(--b) 0 25%,var(--a) 0 50%) 0 0/16px 16px}
    @media(prefers-color-scheme:dark){.grid{--a:#474747;--b:#363636}}</style>
    """

    private static func open(_ url: URL, grid: Bool) async -> (WKWebView, CGSize)? {
        guard let size = try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize, size < 80 << 20 else { return nil }
        let handler = FileSchemeHandler()
        let token = handler.register(.provider { path in
            if path.isEmpty { return (Data((style + "<img class=\"\(grid ? "grid" : "")\" src=\"picture.svg\">").utf8), "text/html") }
            guard path == "picture.svg", let data = try? Data(contentsOf: url) else { return nil }
            return (data, "image/svg+xml")
        }, policy: FileSchemeHandler.documentPolicy)
        let web = await OfflineWebView.make(handler: handler, scripts: false)
        web.setValue(false, forKey: "drawsBackground")
        web.load(URLRequest(url: FileSchemeHandler.url(token)))
        // 内容不许运行脚本，这里等图片解码完再取尺寸
        let probe = "const i=document.querySelector('img');if(!i)return null;await i.decode();return [i.naturalWidth,i.naturalHeight]"
        for _ in 0..<200 where !Task.isCancelled {
            if !web.isLoading, let found = try? await web.callAsyncJavaScript(probe, contentWorld: .defaultClient) as? [Double], found.count == 2, found[0] > 0, found[1] > 0 {
                return (web, CGSize(width: found[0], height: found[1]))
            }
            try? await Task.sleep(for: .milliseconds(25))
        }
        return nil
    }

    func load(_ url: URL) async -> Bool {
        guard let (web, size) = await Self.open(url, grid: true) else { return false }
        self.web?.removeFromSuperview()
        natural = size
        self.web = web
        web.frame = bounds
        web.autoresizingMask = [.width, .height]
        web.unregisterDraggedTypes() // 拖进来的文件由窗口处理
        addSubview(web)
        fit()
        return true
    }

    /// 转成位图，长边 1024–4096
    static func rasterize(_ url: URL) async -> CGImage? {
        guard let (web, size) = await open(url, grid: false) else { return nil }
        let long = max(size.width, size.height), factor = min(4096, max(1024, long * 2)) / long
        let target = CGSize(width: max(1, (size.width * factor).rounded()), height: max(1, (size.height * factor).rounded()))
        web.frame = CGRect(origin: .zero, size: target)
        _ = try? await web.callAsyncJavaScript("const i=document.querySelector('img');i.style.width=w+'px';i.style.height=h+'px'", arguments: ["w": target.width, "h": target.height], contentWorld: .defaultClient)
        let options = WKSnapshotConfiguration()
        options.rect = CGRect(origin: .zero, size: target)
        guard let shot = try? await web.takeSnapshot(configuration: options), let image = shot.cgImage(forProposedRect: nil, context: nil, hints: nil),
              let context = CGContext(data: nil, width: Int(target.width), height: Int(target.height), bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
        context.interpolationQuality = .high
        context.draw(image, in: CGRect(origin: .zero, size: target))
        return context.makeImage()
    }

    // MARK: 缩放和平移

    private var fitScale: CGFloat {
        guard natural.width > 0, bounds.width > 40, bounds.height > 40 else { return 1 }
        return min((bounds.width - 24) / natural.width, (bounds.height - 24) / natural.height, max(1, 320 / max(natural.width, natural.height)))
    }
    func fit() { set(fitScale); fits = true }
    func zoom(to value: CGFloat) { set(value); fits = false }

    private func set(_ value: CGFloat, around point: NSPoint? = nil) {
        let old = scale
        scale = min(64, max(0.02, value))
        let at = point ?? NSPoint(x: bounds.midX, y: bounds.midY)
        web?.callAsyncJavaScript("const e=document.scrollingElement,x=e.scrollLeft+px,y=e.scrollTop+py,i=document.querySelector('img');i.style.width=w+'px';i.style.height=h+'px';e.scrollLeft=x*k-px;e.scrollTop=y*k-py",
                                 arguments: ["w": natural.width * scale, "h": natural.height * scale, "k": scale / old, "px": at.x, "py": bounds.height - at.y], in: nil, in: .defaultClient, completionHandler: nil)
        onMove?()
    }

    override func layout() {
        super.layout()
        if fits, natural.width > 0 { fit() }
    }

    /// 网页不接收任何事件，缩放和拖动都在这里处理
    override func hitTest(_ point: NSPoint) -> NSView? { super.hitTest(point) == nil ? nil : self }
    override func magnify(with event: NSEvent) {
        set(scale * (1 + event.magnification), around: convert(event.locationInWindow, from: nil))
        fits = false
    }
    override func scrollWheel(with event: NSEvent) {
        if event.hasPreciseScrollingDeltas, !event.modifierFlags.contains(.command) { pan(-event.scrollingDeltaX, -event.scrollingDeltaY); return }
        let step = event.hasPreciseScrollingDeltas ? event.scrollingDeltaY / 100 : max(-1, min(1, event.scrollingDeltaY)) * 0.12
        set(scale * exp(step), around: convert(event.locationInWindow, from: nil))
        fits = false
    }
    override func mouseDown(with event: NSEvent) {
        onPress?()
        if event.clickCount == 2 { fits ? zoom(to: 1) : fit(); return }
        grabbed = event.locationInWindow
    }
    override func mouseDragged(with event: NSEvent) {
        guard let last = grabbed else { return }
        grabbed = event.locationInWindow
        pan(last.x - event.locationInWindow.x, event.locationInWindow.y - last.y)
    }
    override func mouseUp(with event: NSEvent) { grabbed = nil }
    private func pan(_ x: CGFloat, _ y: CGFloat) {
        web?.callAsyncJavaScript("document.scrollingElement.scrollBy(x,y)", arguments: ["x": x, "y": y], in: nil, in: .defaultClient, completionHandler: nil)
    }
}
