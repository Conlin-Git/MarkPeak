import AppKit
import PDFKit

/// 批注的种类和写法，都是标准 PDF 批注，其他阅读器能显示
enum PDFMarkup: String, CaseIterable {
    case highlight, underline, strikeOut, note

    var title: String {
        switch self {
        case .highlight: return "高亮"
        case .underline: return "下划线"
        case .strikeOut: return "删除线"
        case .note: return "文字批注"
        }
    }

    static let colors: [NSColor] = [
        NSColor(srgbRed: 1, green: 0.84, blue: 0.2, alpha: 1), NSColor(srgbRed: 0.5, green: 0.85, blue: 0.45, alpha: 1),
        NSColor(srgbRed: 0.45, green: 0.75, blue: 1, alpha: 1), NSColor(srgbRed: 1, green: 0.6, blue: 0.75, alpha: 1), NSColor(srgbRed: 0.9, green: 0.22, blue: 0.2, alpha: 1),
    ]
    var defaultColor: NSColor { self == .highlight || self == .note ? Self.colors[0] : Self.colors[4] }

    private var subtype: PDFAnnotationSubtype {
        switch self {
        case .highlight: return .highlight
        case .underline: return .underline
        case .strikeOut: return .strikeOut
        case .note: return .text
        }
    }

    /// 选中的文字每页一条批注，跨行时一条里包含多段，删除时一次删掉
    func annotations(for selection: PDFSelection) -> [(PDFAnnotation, PDFPage)] {
        var lines: [(page: PDFPage, rects: [CGRect], turn: Int?)] = []
        for line in selection.selectionsByLine() {
            for page in line.pages {
                let rect = line.bounds(for: page)
                guard rect.width > 0.5, rect.height > 0.5 else { continue }
                if !lines.contains(where: { $0.page === page }) { lines.append((page, [], nil)) }
                let index = lines.firstIndex { $0.page === page }!
                lines[index].rects.append(rect)
                if lines[index].turn == nil { lines[index].turn = Self.direction(line, on: page) }
            }
        }
        return lines.map { page, rects, turn in
            let area = rects.dropFirst().reduce(rects[0]) { $0.union($1) }
            let annotation = PDFAnnotation(bounds: area, forType: subtype, withProperties: nil)
            annotation.color = defaultColor
            let turn = turn ?? page.rotation
            annotation.quadrilateralPoints = rects.flatMap { Self.corners(self == .underline ? Self.lifted($0, turn: turn) : $0, turn: turn) }.map { NSValue(point: NSPoint(x: $0.x - area.minX, y: $0.y - area.minY)) }
            return (annotation, page)
        }
    }

    /// 文字在页面坐标里的走向：0 向右，90 向上，180 向左，270 向下。横放的页面里文字常常是竖着写的，和页面的旋转角度不一定一致。
    /// 只有一个字时看不出来，返回 nil
    static func direction(_ line: PDFSelection, on page: PDFPage) -> Int? {
        guard line.numberOfTextRanges(on: page) > 0 else { return nil }
        let range = line.range(at: 0, on: page)
        // characterBounds 对斜放的文字给的是文字自己的坐标，用选区的范围才对
        guard range.length > 1, let first = page.selection(for: NSRange(location: range.location, length: 1))?.bounds(for: page),
              let last = page.selection(for: NSRange(location: NSMaxRange(range) - 1, length: 1))?.bounds(for: page) else { return nil }
        let dx = last.midX - first.midX, dy = last.midY - first.midY
        guard max(abs(dx), abs(dy)) > 0.5 else { return nil }
        return abs(dx) >= abs(dy) ? (dx > 0 ? 0 : 180) : (dy > 0 ? 90 : 270)
    }

    /// PDFKit 画下划线时总是往上挪一个线宽，文字倒置或竖放时会落到批注范围外被裁掉，先把底边往里收
    private static func lifted(_ rect: CGRect, turn: Int) -> CGRect {
        switch turn {
        case 90: return CGRect(x: rect.minX, y: rect.minY, width: rect.width * 0.95, height: rect.height)
        case 180: return CGRect(x: rect.minX, y: rect.minY, width: rect.width, height: rect.height * 0.85)
        case 270: return CGRect(x: rect.minX + rect.width * 0.05, y: rect.minY, width: rect.width * 0.95, height: rect.height)
        default: return rect
        }
    }

    /// 按文字方向的左上、右上、左下、右下排列，下划线据此贴着文字的底边走
    static func corners(_ rect: CGRect, turn: Int) -> [CGPoint] {
        let points = [CGPoint(x: rect.minX, y: rect.maxY), CGPoint(x: rect.maxX, y: rect.maxY), CGPoint(x: rect.maxX, y: rect.minY), CGPoint(x: rect.minX, y: rect.minY)]
        let first = 4 - (turn / 90 % 4 + 4) % 4
        let clockwise = (0..<4).map { points[(first + $0) % 4] }
        return [clockwise[0], clockwise[1], clockwise[3], clockwise[2]]
    }

    static func note(at point: CGPoint, on page: PDFPage) -> PDFAnnotation {
        let size = CGSize(width: 24, height: 24), limit = page.bounds(for: .cropBox)
        let rect = PDFGeometry.moved(CGRect(x: point.x - 12, y: point.y - 12, width: size.width, height: size.height), by: .zero, within: limit)
        let annotation = PDFAnnotation(bounds: rect, forType: .text, withProperties: nil)
        annotation.iconType = .note
        annotation.color = PDFMarkup.note.defaultColor
        annotation.contents = ""
        return annotation
    }
}

extension PDFAnnotation {
    var isStamp: Bool { type == "Stamp" }
    /// 本应用放上去的签名和印章，1.9.0 起都带着这句说明，存盘再打开也在。文件里原有的图章不算
    var isSignature: Bool { isStamp && contents == SignatureStamp.mark }
    var isNote: Bool { type == "Text" }
    /// 由我们管理的批注：能选中、改颜色、写说明和删除。链接和表单仍由系统处理
    var isMarkup: Bool { ["Highlight", "Underline", "StrikeOut", "Squiggly", "Text"].contains(type ?? "") }

    /// 点在批注上。高亮跨行时只算有颜色的部分
    func covers(_ point: CGPoint) -> Bool {
        guard bounds.insetBy(dx: -1, dy: -1).contains(point) else { return false }
        guard let quads = quadrilateralPoints, quads.count >= 4 else { return true }
        return stride(from: 0, to: quads.count - 3, by: 4).contains { start in
            let points = quads[start..<start + 4].map(\.pointValue)
            let xs = points.map(\.x), ys = points.map(\.y)
            return CGRect(x: bounds.minX + xs.min()!, y: bounds.minY + ys.min()!, width: xs.max()! - xs.min()!, height: ys.max()! - ys.min()!).insetBy(dx: -1, dy: -1).contains(point)
        }
    }
}

/// 页面坐标里的移动和缩放
enum PDFGeometry {
    static func moved(_ rect: CGRect, by delta: CGPoint, within limit: CGRect) -> CGRect {
        var result = rect.offsetBy(dx: delta.x, dy: delta.y)
        result.origin.x = max(limit.minX, min(result.minX, limit.maxX - result.width))
        result.origin.y = max(limit.minY, min(result.minY, limit.maxY - result.height))
        return result
    }

    /// 拖一个角缩放，对角不动，保持比例，不超出页面。corner 的 x、y 为 true 表示右侧、上侧
    static func resized(_ rect: CGRect, corner: (x: Bool, y: Bool), to point: CGPoint, within limit: CGRect, minimum: CGFloat = 14) -> CGRect {
        let anchor = CGPoint(x: corner.x ? rect.minX : rect.maxX, y: corner.y ? rect.minY : rect.maxY)
        let room = CGSize(width: corner.x ? limit.maxX - anchor.x : anchor.x - limit.minX, height: corner.y ? limit.maxY - anchor.y : anchor.y - limit.minY)
        let wanted = max((corner.x ? point.x - anchor.x : anchor.x - point.x) / rect.width, (corner.y ? point.y - anchor.y : anchor.y - point.y) / rect.height)
        let scale = max(minimum / min(rect.width, rect.height), min(wanted, room.width / rect.width, room.height / rect.height))
        let size = CGSize(width: rect.width * scale, height: rect.height * scale)
        return CGRect(x: corner.x ? anchor.x : anchor.x - size.width, y: corner.y ? anchor.y : anchor.y - size.height, width: size.width, height: size.height)
    }

    /// 在 limit 内按比例放进 size，居中于 center。页面横躺时宽高互换
    static func placed(_ size: CGSize, turn: Int, at center: CGPoint, within limit: CGRect) -> CGRect {
        let shown = turn % 180 == 0 ? limit.size : CGSize(width: limit.height, height: limit.width)
        let scale = min(min(170, shown.width * 0.4) / size.width, min(110, shown.height * 0.3) / size.height)
        var fitted = CGSize(width: size.width * scale, height: size.height * scale)
        if turn % 180 != 0 { fitted = CGSize(width: fitted.height, height: fitted.width) }
        return moved(CGRect(x: center.x - fitted.width / 2, y: center.y - fitted.height / 2, width: fitted.width, height: fitted.height), by: .zero, within: limit)
    }
}
