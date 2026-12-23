import AppKit
import SwiftUI

/// 全部字形的网格。只画露出来的几行，几万个字形也不会占内存
struct GlyphGrid: NSViewRepresentable {
    let face: FontFile.Face

    func makeNSView(context: Context) -> NSScrollView {
        let scroll = NSScrollView()
        scroll.hasVerticalScroller = true
        scroll.drawsBackground = false
        scroll.documentView = GlyphGridView()
        return scroll
    }

    func updateNSView(_ scroll: NSScrollView, context: Context) {
        guard let grid = scroll.documentView as? GlyphGridView, grid.face?.id != face.id else { return }
        grid.show(face)
    }
}

final class GlyphGridView: NSView {
    static let cell = NSSize(width: 76, height: 86)
    private static let inset: CGFloat = 10
    private(set) var face: FontFile.Face?
    private var characters: [UInt32] = []
    private var loading: Task<Void, Never>?

    override var isFlipped: Bool { true }

    private var columns: Int { max(1, Int((bounds.width - Self.inset * 2) / Self.cell.width)) }

    func show(_ face: FontFile.Face) {
        self.face = face
        characters = []
        scroll(.zero)
        fit()
        needsDisplay = true
        loading?.cancel()
        loading = Task { [weak self] in
            let characters = await Task.detached { face.characters() }.value
            guard !Task.isCancelled, let self else { return }
            self.characters = characters
            self.needsDisplay = true
        }
    }

    // 宽度跟着窗口走，高度按行数算
    override func viewDidMoveToSuperview() {
        super.viewDidMoveToSuperview()
        superview?.postsFrameChangedNotifications = true
        NotificationCenter.default.removeObserver(self)
        if let superview { NotificationCenter.default.addObserver(self, selector: #selector(fit), name: NSView.frameDidChangeNotification, object: superview) }
        fit()
    }

    @objc private func fit() {
        guard let superview, let face else { return }
        let top = columns * Int(visibleRect.minY / Self.cell.height)
        let old = columns
        setFrameSize(NSSize(width: superview.bounds.width, height: frame.height))
        let rows = (face.glyphCount + columns - 1) / columns
        setFrameSize(NSSize(width: superview.bounds.width, height: max(superview.bounds.height, CGFloat(rows) * Self.cell.height + Self.inset * 2)))
        // 列数变了之后仍停在原来的字形附近
        if columns != old { scroll(NSPoint(x: 0, y: CGFloat(top / columns) * Self.cell.height)) }
        needsDisplay = true
    }

    override func draw(_ dirtyRect: NSRect) {
        guard let face, let context = NSGraphicsContext.current?.cgContext else { return }
        let columns = columns, width = (bounds.width - Self.inset * 2) / CGFloat(columns), height = Self.cell.height
        let first = max(0, Int((dirtyRect.minY - Self.inset) / height)) * columns
        let last = min(face.glyphCount, (Int((dirtyRect.maxY - Self.inset) / height) + 1) * columns)
        guard first < last else { return }
        let ascent = CTFontGetAscent(face.font), line = ascent + CTFontGetDescent(face.font)
        // 行高特别大的字体整体缩小，保证落在格子里
        let area = height - 24, base = min(1, area / max(1, line))
        let label: [NSAttributedString.Key: Any] = [.font: NSFont.monospacedDigitSystemFont(ofSize: 9, weight: .regular), .foregroundColor: NSColor.tertiaryLabelColor]
        for index in first..<last {
            var glyph = CGGlyph(index), advance = CGSize.zero
            var box = CTFontGetBoundingRectsForGlyphs(face.font, .default, &glyph, nil, 1)
            CTFontGetAdvancesForGlyphs(face.font, .default, &glyph, &advance, 1)
            let x = Self.inset + CGFloat(index % columns) * width, y = Self.inset + CGFloat(index / columns) * height
            if box.width > 0.5, box.height > 0.5 {
                let scale = min(base, (width - 8) / box.width, area / box.height)
                box = box.applying(CGAffineTransform(scaleX: scale, y: scale))
                // 横向按字宽居中，纵向对齐基线；超出格子的再挪回来
                let baseline = min(max(y + 4 + (area - line * base) / 2 + ascent * base, y + 4 + box.maxY), y + 4 + area + box.minY)
                let left = min(max(x + (width - advance.width * scale) / 2, x + 4 - box.minX), x + width - 4 - box.maxX)
                context.saveGState()
                context.translateBy(x: left, y: baseline)
                context.scaleBy(x: scale, y: -scale)
                context.textMatrix = .identity
                context.setFillColor(NSColor.labelColor.cgColor)
                var origin = CGPoint.zero
                CTFontDrawGlyphs(face.font, &glyph, &origin, 1, context)
                context.restoreGState()
            }
            let character = characters.indices.contains(index) ? characters[index] : 0
            let text = (character > 0 ? String(format: "U+%04X", character) : "#\(index)") as NSString
            text.draw(at: NSPoint(x: x + (width - text.size(withAttributes: label).width) / 2, y: y + height - 18), withAttributes: label)
        }
    }
}
