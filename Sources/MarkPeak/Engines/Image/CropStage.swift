import AppKit

/// 裁切时的画面：照片按参数实时旋转拉直，上面盖可拖动的裁切框
@MainActor
final class CropStage: NSView {
    var edit = PictureCrop.Edit() { didSet { if edit != oldValue { place() } } }
    var ratio: Double?
    var onCrop: ((CGRect) -> Void)?
    private let source: CGSize
    private let board = CALayer(), picture = CALayer()
    private let frameView = CropFrame()
    private var dragging: (edges: CropBox.Edges, start: CGRect, from: NSPoint)?

    init(image: CGImage, source: CGSize, edit: PictureCrop.Edit) {
        self.source = source
        self.edit = edit
        super.init(frame: .zero)
        wantsLayer = true
        board.masksToBounds = true
        picture.contents = image
        picture.wantsExtendedDynamicRangeContent = true
        picture.contentsGravity = .resize
        board.addSublayer(picture)
        layer?.addSublayer(board)
        frameView.autoresizingMask = [.width, .height]
        addSubview(frameView)
    }
    required init?(coder: NSCoder) { fatalError("init(coder:) 未使用") }

    override var acceptsFirstResponder: Bool { false }
    override func layout() {
        super.layout()
        frameView.frame = bounds
        place()
    }

    private var boardFrame: NSRect {
        let size = edit.board(source)
        guard size.width > 0, size.height > 0, bounds.width > 80, bounds.height > 80 else { return .zero }
        let scale = min((bounds.width - 60) / size.width, (bounds.height - 60) / size.height, 4)
        return NSRect(x: (bounds.width - size.width * scale) / 2, y: (bounds.height - size.height * scale) / 2, width: size.width * scale, height: size.height * scale)
    }

    private func place() {
        let frame = boardFrame
        guard frame.width > 0 else { return }
        let size = edit.board(source), scale = frame.width / size.width, zoom = edit.cover(size)
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        board.frame = frame
        board.backgroundColor = PictureCrop.hasAlpha(picture.contents as! CGImage) ? CheckerView.pattern(dark: effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua).cgColor : nil
        picture.setAffineTransform(.identity)
        picture.bounds = CGRect(x: 0, y: 0, width: source.width * scale, height: source.height * scale)
        picture.position = CGPoint(x: frame.width / 2, y: frame.height / 2)
        picture.setAffineTransform(CGAffineTransform(rotationAngle: -(Double(edit.quarter) * 90 + edit.straighten) * .pi / 180).scaledBy(x: edit.mirrored ? -zoom : zoom, y: zoom))
        CATransaction.commit()
        frameView.show(NSRect(x: frame.minX + edit.crop.minX * frame.width, y: frame.maxY - edit.crop.maxY * frame.height, width: edit.crop.width * frame.width, height: edit.crop.height * frame.height), in: frame)
    }

    override func mouseDown(with event: NSEvent) {
        let point = convert(event.locationInWindow, from: nil)
        guard let edges = frameView.edges(at: point) else { return }
        dragging = (edges, edit.crop, point)
    }
    override func mouseDragged(with event: NSEvent) {
        guard let dragging else { return }
        let point = convert(event.locationInWindow, from: nil), frame = boardFrame
        let move = CGSize(width: (point.x - dragging.from.x) / frame.width, height: (dragging.from.y - point.y) / frame.height)
        onCrop?(CropBox.drag(dragging.start, dragging.edges, by: move, ratio: ratio, board: edit.board(source)))
    }
    override func mouseUp(with event: NSEvent) { dragging = nil }
}

private final class CropFrame: NSView {
    private var box = NSRect.zero, area = NSRect.zero

    override func hitTest(_ point: NSPoint) -> NSView? { nil }
    func show(_ box: NSRect, in area: NSRect) {
        (self.box, self.area) = (box, area)
        needsDisplay = true
        window?.invalidateCursorRects(for: self)
    }

    /// 边和角各留 10 点的抓取范围，框内整体移动
    func edges(at point: NSPoint) -> CropBox.Edges? {
        guard box.insetBy(dx: -10, dy: -10).contains(point) else { return nil }
        var edges: CropBox.Edges = []
        if abs(point.x - box.minX) <= 10 { edges.insert(.left) } else if abs(point.x - box.maxX) <= 10 { edges.insert(.right) }
        if abs(point.y - box.maxY) <= 10 { edges.insert(.top) } else if abs(point.y - box.minY) <= 10 { edges.insert(.bottom) }
        return edges
    }

    override func resetCursorRects() {
        addCursorRect(box.insetBy(dx: 10, dy: 10), cursor: .openHand)
        for x in [box.minX, box.maxX] { addCursorRect(NSRect(x: x - 10, y: box.minY + 10, width: 20, height: max(0, box.height - 20)), cursor: .resizeLeftRight) }
        for y in [box.minY, box.maxY] { addCursorRect(NSRect(x: box.minX + 10, y: y - 10, width: max(0, box.width - 20), height: 20), cursor: .resizeUpDown) }
        for x in [box.minX, box.maxX] { for y in [box.minY, box.maxY] { addCursorRect(NSRect(x: x - 10, y: y - 10, width: 20, height: 20), cursor: .crosshair) } }
    }

    override func draw(_ dirty: NSRect) {
        guard box.width > 0 else { return }
        let shade = NSBezierPath(rect: area.insetBy(dx: -1, dy: -1))
        shade.appendRect(box)
        shade.windingRule = .evenOdd
        NSColor.black.withAlphaComponent(0.5).setFill()
        shade.fill()
        NSColor.white.withAlphaComponent(0.35).setStroke()
        let grid = NSBezierPath()
        for step in 1...2 {
            let x = (box.minX + box.width * CGFloat(step) / 3).rounded() + 0.5, y = (box.minY + box.height * CGFloat(step) / 3).rounded() + 0.5
            grid.move(to: NSPoint(x: x, y: box.minY)); grid.line(to: NSPoint(x: x, y: box.maxY))
            grid.move(to: NSPoint(x: box.minX, y: y)); grid.line(to: NSPoint(x: box.maxX, y: y))
        }
        grid.lineWidth = 1
        grid.stroke()
        NSColor.white.setStroke()
        let border = NSBezierPath(rect: box.insetBy(dx: 0.5, dy: 0.5))
        border.lineWidth = 1
        border.stroke()
        // 四角的粗线提示可以拖动
        let corners = NSBezierPath(), length = min(18, box.width / 3, box.height / 3)
        for (x, dx) in [(box.minX, 1.0), (box.maxX, -1)] {
            for (y, dy) in [(box.minY, 1.0), (box.maxY, -1)] {
                corners.move(to: NSPoint(x: x + dx * length, y: y)); corners.line(to: NSPoint(x: x, y: y)); corners.line(to: NSPoint(x: x, y: y + dy * length))
            }
        }
        corners.lineWidth = 3
        corners.stroke()
    }
}
