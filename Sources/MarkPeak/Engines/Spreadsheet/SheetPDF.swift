import AppKit
import CoreText

/// 把表格画成分页的 PDF：整张表缩到纸宽，标题行每页重复。
/// 用网页打印几万行的表格要好几分钟，这里在后台直接画
struct SheetPDF: @unchecked Sendable {
    struct Style: Decodable {
        struct Line: Decodable { var style: String, color: String? }
        var bold: Bool?, italic: Bool?, underline: Bool?, strike: Bool?, wrap: Bool?, number: Bool?
        var size: Double?, font: String?, color: String?, fill: String?, align: String?, valign: String?
        var border: [String: Line]?
    }
    /// 个别样式读不出来时按普通样式显示，不影响其他样式和序号
    private struct Readable: Decodable {
        let style: Style
        init(from decoder: Decoder) { style = (try? Style(from: decoder)) ?? Style() }
    }
    private struct Look { let attributes: [NSAttributedString.Key: Any], style: Style, height: CGFloat }
    private struct Merge { let row: Int, column: Int, height: Int, width: Int }

    private static let paper = CGSize(width: 595, height: 842), margin: CGFloat = 32, pad: CGFloat = 4
    private let widths: [CGFloat], heights: [CGFloat], head: Int
    private let rows: [Substring], looks: [Substring], styles: [Look], merges: [Merge]

    init?(_ info: [String: Any]) {
        guard let widths = info["widths"] as? [NSNumber], !widths.isEmpty, let heights = info["heights"] as? [NSNumber], !heights.isEmpty,
              let text = info["text"] as? String, let looks = info["looks"] as? String else { return nil }
        // 网页里是像素，纸面是磅
        self.widths = widths.map { CGFloat($0.doubleValue) * 0.75 }
        self.heights = heights.map { CGFloat($0.doubleValue) * 0.75 }
        head = min(heights.count, max(0, (info["head"] as? NSNumber)?.intValue ?? 0))
        rows = text.split(separator: "\u{1e}", omittingEmptySubsequences: false)
        self.looks = looks.split(separator: ";", omittingEmptySubsequences: false)
        let decoded = (try? JSONDecoder().decode([Readable].self, from: Data((info["styles"] as? String ?? "[]").utf8))) ?? []
        styles = decoded.map { Self.look($0.style) } + [Self.look(Style())]
        merges = (info["merges"] as? [[NSNumber]] ?? []).filter { $0.count == 4 }.map { Merge(row: $0[0].intValue, column: $0[1].intValue, height: $0[2].intValue, width: $0[3].intValue) }
        guard rows.count == heights.count, self.looks.count == rows.count else { return nil }
    }

    private static func color(_ hex: String?) -> CGColor? {
        guard let hex, hex.count == 7, let value = UInt32(hex.dropFirst(), radix: 16) else { return nil }
        return NSColor(hex: value).cgColor
    }

    private static func look(_ style: Style) -> Look {
        let size = min(72, max(4, style.size ?? 9.75))
        var font = style.font.flatMap { NSFont(name: $0, size: size) } ?? .systemFont(ofSize: size)
        if style.bold == true { font = NSFontManager.shared.convert(font, toHaveTrait: .boldFontMask) }
        if style.italic == true { font = NSFontManager.shared.convert(font, toHaveTrait: .italicFontMask) }
        var attributes: [NSAttributedString.Key: Any] = [.init(kCTFontAttributeName as String): font, .init(kCTForegroundColorAttributeName as String): color(style.color) ?? CGColor(gray: 0, alpha: 1)]
        if style.underline == true { attributes[.init(kCTUnderlineStyleAttributeName as String)] = CTUnderlineStyle.single.rawValue }
        return Look(attributes: attributes, style: style, height: ceil(font.ascender - font.descender + 2))
    }

    /// 一格里排好的文字。放不下的折行，跨页时按完整的文字行拆分
    private func lines(_ text: Substring, _ look: Look, width: CGFloat) -> [CTLine] {
        guard !text.isEmpty else { return [] }
        if look.style.number == true, let font = look.attributes[.init(kCTFontAttributeName as String)] as? NSFont {
            // 数字断成两行会看错，放不下就缩小
            let line = CTLineCreateWithAttributedString(NSAttributedString(string: String(text), attributes: look.attributes)), wide = CTLineGetTypographicBounds(line, nil, nil, nil)
            guard wide > width else { return [line] }
            let small = look.attributes.merging([.init(kCTFontAttributeName as String): NSFont(descriptor: font.fontDescriptor, size: font.pointSize * width / wide * 0.99) ?? font]) { $1 }
            return [CTLineCreateWithAttributedString(NSAttributedString(string: String(text), attributes: small))]
        }
        var result: [CTLine] = []
        for part in text.split(separator: "\n", omittingEmptySubsequences: false) {
            let string = NSAttributedString(string: String(part), attributes: look.attributes)
            let line = CTLineCreateWithAttributedString(string)
            if CTLineGetTypographicBounds(line, nil, nil, nil) <= width { result.append(line); continue }
            let setter = CTTypesetterCreateWithAttributedString(string)
            var start = 0
            while start < string.length {
                let count = max(1, CTTypesetterSuggestLineBreak(setter, start, width))
                result.append(CTTypesetterCreateLine(setter, CFRange(location: start, length: count)))
                start += count
            }
        }
        return result
    }

    private struct Cell { let column: Int, look: Look, lines: [CTLine], merge: Merge? }

    private func cells(_ row: Int, _ covered: Set<Int>, _ corners: [Int: Merge]) -> [Cell] {
        let texts = rows[row].split(separator: "\u{1f}", omittingEmptySubsequences: false), numbers = looks[row].split(separator: ",", omittingEmptySubsequences: false)
        return widths.indices.compactMap { column in
            guard !covered.contains(column) else { return nil }
            let look = numbers.indices.contains(column) ? Int(numbers[column]).flatMap { styles.indices.contains($0) ? styles[$0] : nil } ?? styles.last! : styles.last!
            let merge = corners[column], width = widths[column..<min(widths.count, column + (merge?.width ?? 1))].reduce(0, +)
            // 列比留白还窄时宽度会是负数，数字就缩小不了，只露出后几位
            return Cell(column: column, look: look, lines: lines(texts.indices.contains(column) ? texts[column] : "", look, width: max(1, width - Self.pad * 2)), merge: merge)
        }
    }

    func draw(title: String) throws -> Data {
        let total = widths.reduce(0, +), landscape = total > (Self.paper.width - Self.margin * 2) * 1.15
        let size = landscape ? CGSize(width: Self.paper.height, height: Self.paper.width) : Self.paper
        let scale = min(1, (size.width - Self.margin * 2) / total), room = (size.height - Self.margin * 2) / scale
        var box = CGRect(origin: .zero, size: size)
        let data = NSMutableData()
        guard let consumer = CGDataConsumer(data: data), let context = CGContext(consumer: consumer, mediaBox: &box, [kCGPDFContextTitle: title, kCGPDFContextCreator: AppBrand.displayName] as CFDictionary) else { throw OfficePage.Failure(message: "无法生成 PDF。") }
        var left: [CGFloat] = [0]
        for width in widths { left.append(left.last! + width) }
        let byRow = Dictionary(grouping: merges, by: \.row)

        // 合并区域跨行时，被盖住的格子不画
        var covered: [Int: Set<Int>] = [:]
        for merge in merges { for row in merge.row..<min(rows.count, merge.row + merge.height) { covered[row, default: []].formUnion((merge.column..<merge.column + merge.width).filter { row != merge.row || $0 != merge.column }) } }
        func layout(_ row: Int) -> (cells: [Cell], height: CGFloat) {
            let corners = Dictionary((byRow[row] ?? []).map { ($0.column, $0) }, uniquingKeysWith: { first, _ in first })
            let cells = cells(row, covered[row] ?? [], corners)
            let needed = cells.map { cell in
                let end = min(heights.count, row + (cell.merge?.height ?? 1))
                let extra = end > row + 1 ? heights[(row + 1)..<end].reduce(0, +) : 0
                return CGFloat(cell.lines.count) * cell.look.height + 6 - extra
            }.max() ?? 0
            return (cells, max(min(room * 0.9, max(18, heights[row])), needed))
        }

        var y: CGFloat = 0, started = false
        func begin() {
            context.beginPDFPage(nil)
            // 原点移到左上角，向下为正
            context.translateBy(x: Self.margin, y: size.height - Self.margin)
            context.scaleBy(x: scale, y: -scale)
            context.textMatrix = CGAffineTransform(scaleX: 1, y: -1)
            y = 0
            started = true
        }
        /// 把连在一起的几行画出来
        func place(_ first: Int, _ block: [(cells: [Cell], height: CGFloat)]) {
            var tops: [CGFloat] = [y]
            for row in block { tops.append(tops.last! + row.height) }
            for (index, row) in block.enumerated() {
                for cell in row.cells {
                    let right = left[min(widths.count, cell.column + (cell.merge?.width ?? 1))], bottom = tops[min(block.count, index + (cell.merge?.height ?? 1))]
                    paint(cell, CGRect(x: left[cell.column], y: tops[index], width: right - left[cell.column], height: bottom - tops[index]), context)
                }
            }
            // 边框最后画，才不会被旁边格子的底色盖住
            for (index, row) in block.enumerated() { for cell in row.cells { if let border = cell.look.style.border, !border.isEmpty {
                let right = left[min(widths.count, cell.column + (cell.merge?.width ?? 1))], bottom = tops[min(block.count, index + (cell.merge?.height ?? 1))]
                frame(border, CGRect(x: left[cell.column], y: tops[index], width: right - left[cell.column], height: bottom - tops[index]), context)
            } } }
            y = tops.last!
        }

        let heading = (0..<(merges.contains { $0.row < head && $0.row + $0.height > head } ? 0 : head)).map(layout)
        let headingHeight = heading.map(\.height).reduce(0, +), repeats = headingHeight < room * 0.4
        func nextPage(_ row: Int) {
            if started { context.endPDFPage() }
            begin()
            if repeats, row >= heading.count { place(0, heading) }
        }

        // 单行超过一页时，各列独立记录进度。短列只画一次，续页保留列宽、边框和表头。
        func placeLongRow(_ row: Int, _ cells: [Cell]) throws {
            var offsets = Array(repeating: 0, count: cells.count)
            while true {
                try Task.checkCancellation()
                var height: CGFloat = 18, more = false
                let fragment = cells.enumerated().map { index, cell in
                    let start = offsets[index]
                    let capacity = max(1, Int((room - y - 6) / cell.look.height))
                    let end = min(cell.lines.count, start + capacity)
                    offsets[index] = end
                    if end < cell.lines.count { more = true }
                    height = max(height, CGFloat(end - start) * cell.look.height + 6)
                    return Cell(column: cell.column, look: cell.look, lines: Array(cell.lines[start..<end]), merge: cell.merge)
                }
                place(row, [(fragment, height)])
                if !more { break }
                nextPage(row)
            }
        }

        var row = 0
        while row < rows.count {
            try autoreleasepool {
                try Task.checkCancellation()
                // 合并区域尽量不拆到两页
                var end = row + 1, scan = row
                while scan < end { for merge in byRow[scan] ?? [] { end = min(rows.count, max(end, merge.row + merge.height)) }; scan += 1 }
                var block = (row..<end).map(layout)
                let available = room - (repeats && row >= heading.count ? headingHeight : 0)
                if block.map(\.height).reduce(0, +) > available {
                    let cells = block[0].cells
                    let fullHeight = cells.map { CGFloat($0.lines.count) * $0.look.height + 6 }.max() ?? 0
                    block = [(cells, max(fullHeight, block[0].height))]
                    end = row + 1
                }
                if !started || y + block.map(\.height).reduce(0, +) > room { nextPage(row) }
                if block.count == 1, block[0].height > room - y {
                    try placeLongRow(row, block[0].cells)
                } else { place(row, block) }
                row = end
            }
        }
        context.endPDFPage()
        context.closePDF()
        return data as Data
    }

    private func paint(_ cell: Cell, _ rect: CGRect, _ context: CGContext) {
        let style = cell.look.style
        if let fill = Self.color(style.fill) { context.setFillColor(fill); context.fill(rect) }
        context.setStrokeColor(CGColor(gray: 0.82, alpha: 1))
        context.setLineWidth(0.5)
        context.stroke(rect)
        guard !cell.lines.isEmpty else { return }
        context.saveGState()
        context.clip(to: rect)
        let total = CGFloat(cell.lines.count) * cell.look.height
        var top = style.valign == "top" ? rect.minY + 3 : style.valign == "bottom" ? rect.maxY - total - 3 : rect.midY - total / 2
        top = max(top, rect.minY + 1)
        for line in cell.lines {
            var ascent: CGFloat = 0
            let width = CTLineGetTypographicBounds(line, &ascent, nil, nil)
            let x = style.align == "right" ? rect.maxX - Self.pad - width : style.align?.hasPrefix("center") == true ? rect.midX - width / 2 : rect.minX + Self.pad
            context.textPosition = CGPoint(x: x, y: top + ascent + 1)
            CTLineDraw(line, context)
            if style.strike == true { context.setStrokeColor(Self.color(style.color) ?? CGColor(gray: 0, alpha: 1)); context.strokeLineSegments(between: [CGPoint(x: x, y: top + ascent * 0.7), CGPoint(x: x + width, y: top + ascent * 0.7)]) }
            top += cell.look.height
        }
        context.restoreGState()
    }

    private func frame(_ border: [String: Style.Line], _ rect: CGRect, _ context: CGContext) {
        for (side, line) in border {
            context.setStrokeColor(Self.color(line.color) ?? CGColor(gray: 0, alpha: 1))
            context.setLineWidth(line.style == "thick" || line.style == "double" ? 2 : line.style.lowercased().contains("medium") ? 1.5 : 0.75)
            context.setLineDash(phase: 0, lengths: line.style.lowercased().contains("dash") ? [3, 2] : line.style == "dotted" || line.style == "hair" ? [1, 1] : [])
            let ends = ["top": [CGPoint(x: rect.minX, y: rect.minY), CGPoint(x: rect.maxX, y: rect.minY)], "bottom": [CGPoint(x: rect.minX, y: rect.maxY), CGPoint(x: rect.maxX, y: rect.maxY)],
                        "left": [CGPoint(x: rect.minX, y: rect.minY), CGPoint(x: rect.minX, y: rect.maxY)], "right": [CGPoint(x: rect.maxX, y: rect.minY), CGPoint(x: rect.maxX, y: rect.maxY)]][side] ?? []
            context.strokeLineSegments(between: ends)
        }
        context.setLineDash(phase: 0, lengths: [])
    }
}
