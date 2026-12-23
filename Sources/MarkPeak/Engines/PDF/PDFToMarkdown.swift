import AppKit
import PDFKit

/// 把 PDF 的文字整理成 Markdown 草稿：按字号认标题，把排版折断的行接回段落
enum PDFToMarkdown {
    /// 一行文字和它在画面上的位置，纵轴向上
    struct Line {
        var text: String
        var frame: CGRect
        /// 行高代表字号，差一点不影响判断
        var size: CGFloat { frame.height }
    }

    static func lines(_ page: PDFPage) -> [Line] {
        guard page.numberOfCharacters > 0, let all = page.selection(for: NSRange(location: 0, length: page.numberOfCharacters)) else { return [] }
        let upright = page.transform(for: .cropBox) // 横放的页面换成读者看到的方向
        return all.selectionsByLine().compactMap { line in
            let text = PDFTextRepair.plain(line.string ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            return text.isEmpty ? nil : Line(text: text, frame: line.bounds(for: page).applying(upright))
        }
    }

    static func markdown(_ pages: [[Line]]) -> String {
        let all = pages.flatMap { $0 }
        guard !all.isEmpty else { return "" }
        func rounded(_ size: CGFloat) -> CGFloat { (size * 2).rounded() / 2 }
        var weights: [CGFloat: Int] = [:]
        for line in all { weights[rounded(line.size), default: 0] += line.text.count }
        let body = weights.max { ($0.value, $1.key) < ($1.value, $0.key) }!.key, least = body * 1.15
        // 比正文明显大的字号，从大到小依次是一到三级标题。相差不到一成的算同一级
        var levels: [CGFloat] = []
        for size in Set(all.map(\.size).filter { $0 >= least }.map(rounded)).sorted(by: >) where levels.last.map({ size < $0 * 0.9 }) ?? true { levels.append(size) }
        func level(_ line: Line) -> Int? {
            guard line.size >= least, line.text.count <= 80 else { return nil }
            return min(3, (levels.firstIndex { line.size > $0 * 0.9 } ?? levels.count - 1) + 1)
        }

        var blocks: [(text: String, level: Int?)] = []
        for page in pages {
            let plain = page.filter { level($0) == nil }
            let left = plain.map(\.frame.minX).min() ?? 0, right = plain.map(\.frame.maxX).max() ?? 0
            var previous: Line?
            for line in page {
                defer { previous = line }
                let heading = level(line)
                if let last = previous, blocks[blocks.count - 1].level == heading, continues(last, line, heading: heading != nil, left: left, right: right) {
                    blocks[blocks.count - 1].text = joined(blocks[blocks.count - 1].text, line.text)
                } else { blocks.append((line.text, heading)) }
            }
        }
        var output = "", inList = false
        for block in blocks {
            let list = block.level == nil && starts(block.text)
            let text = block.level.map { String(repeating: "#", count: $0) + " " + escaped(block.text) } ?? item(block.text)
            guard !text.isEmpty else { continue }
            if !output.isEmpty { output += list && inList ? "\n" : "\n\n" }
            output += text
            inList = list
        }
        return output + "\n"
    }

    /// 上一行写到了版心右边才算被折断；隔得远、首行缩进或另起一项的都是新段落
    private static func continues(_ last: Line, _ line: Line, heading: Bool, left: CGFloat, right: CGFloat) -> Bool {
        let gap = last.frame.minY - line.frame.maxY, size = min(last.size, line.size)
        guard abs(last.size - line.size) < size * 0.15, gap < size * 0.9, gap > -size, !starts(line.text) else { return false }
        return heading || (last.frame.maxX > right - size * 2.5 && line.frame.minX < left + size * 1.2)
    }

    private static let bullets = Set("•●○◦▪■□–·")
    private static let numbered = try! NSRegularExpression(pattern: #"^(\d{1,3})[.、)）]\s*(?=\D)"#)
    private static func starts(_ text: String) -> Bool {
        text.first.map(bullets.contains) == true || numbered.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)) != nil
    }

    private static func item(_ text: String) -> String {
        if let first = text.first, bullets.contains(first) {
            let rest = text.dropFirst().trimmingCharacters(in: .whitespaces)
            return rest.isEmpty ? "" : "- " + escaped(rest)
        }
        if let match = numbered.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)), let range = Range(match.range, in: text), let number = Range(match.range(at: 1), in: text) {
            return "\(text[number]). " + escaped(String(text[range.upperBound...]))
        }
        return escaped(text)
    }

    private static func joined(_ first: String, _ second: String) -> String {
        guard let end = first.unicodeScalars.last, let start = second.unicodeScalars.first else { return first + second }
        // 英文单词在行尾用连字符断开
        if end == "-", CharacterSet.lowercaseLetters.contains(start), first.dropLast().last?.isLetter == true { return first.dropLast() + second }
        return end.value > 0x2E7F || start.value > 0x2E7F ? first + second : first + " " + second
    }

    /// 原文里恰好是 Markdown 标记的字符按原样显示
    private static func escaped(_ text: String) -> String {
        var result = ""
        for character in text {
            if "\\`*_<[".contains(character) { result.append("\\") }
            result.append(character)
        }
        if let first = result.first, "#>+-=~|".contains(first) { result = "\\" + result }
        return result
    }
}
