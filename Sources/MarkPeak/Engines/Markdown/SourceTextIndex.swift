import Foundation

/// 使用 NSTextStorage 的 UTF-16 坐标。编辑时重读受影响的行，单独记录 Markdown 分隔符。
final class SourceTextIndex {
    private struct Marker: Equatable {
        var line: Int
        let character: unichar
        let count: Int
        let canOpen: Bool
        let canClose: Bool
    }
    struct Fence {
        let open: NSRange
        let close: NSRange?
    }
    static let highlightLimit = 400_000
    private static let frontStyle = try! NSRegularExpression(
        pattern: #"\A---[ \t]*\n[\s\S]*?\n(?:---|\.\.\.)[ \t]*$"#, options: .anchorsMatchLines)

    private(set) var starts: [Int] = [0]
    private(set) var length = 0
    private(set) var revision: UInt64 = 0
    private var markers: [Marker] = []
    private var fences: [(open: Int, close: Int?)] = []
    // ICU 的多行锚点识别多种换行，现有 Markdown 正则中的 [^\n] 只在 LF 截止。
    // 两种边界不一致时，行内链接和围栏均可能跨越 TextKit 的物理行。
    private var wholeLineHighlight = false
    private static let alternateLineBreak = try! NSRegularExpression(pattern: #"\r(?!\n)|[\u000B\u000C\u0085\u2028\u2029]"#)
    private(set) var codeStyles: [NSRange] = []
    private(set) var frontStyle: NSRange?

    func line(at position: Int) -> Int {
        var low = 0, high = starts.count - 1
        while low < high {
            let mid = (low + high + 1) / 2
            if starts[mid] <= position { low = mid } else { high = mid - 1 }
        }
        return low
    }

    func fence(at position: Int, in text: NSString) -> Fence? {
        let current = line(at: position)
        var low = 0, high = fences.count
        while low < high {
            let mid = (low + high) / 2
            if fences[mid].open <= current { low = mid + 1 } else { high = mid }
        }
        guard low > 0 else { return nil }
        let pair = fences[low - 1]
        let open = text.lineRange(for: NSRange(location: starts[pair.open], length: 0))
        guard let end = pair.close else { return Fence(open: open, close: nil) }
        guard current <= end else { return nil }
        var bodyEnd = 0, lineEnd = 0
        let start = starts[end]
        text.getLineStart(nil, end: &lineEnd, contentsEnd: &bodyEnd, for: NSRange(location: start, length: 0))
        return position <= bodyEnd ? Fence(open: open, close: NSRange(location: start, length: lineEnd - start)) : nil
    }

    func rebuild(_ text: NSString) {
        revision &+= 1
        starts = []
        markers = []
        readLines(of: text, from: 0, to: text.length, includeEnd: true, firstLine: 0, starts: &starts, markers: &markers)
        length = text.length
        wholeLineHighlight = length <= Self.highlightLimit && Self.hasAlternateBreak(in: text, range: NSRange(location: 0, length: length))
        rebuildFences()
        rebuildStyles(text)
    }

    /// NSTextStorageDelegate 提供的 editedRange 位于修改后的文本。
    func update(_ text: NSString, editedRange: NSRange, delta: Int) -> NSRange {
        let oldLength = length
        let oldCount = editedRange.length - delta
        guard oldCount >= 0, oldLength + delta == text.length, editedRange.location >= 0,
              NSMaxRange(editedRange) <= text.length, editedRange.location + oldCount <= oldLength else {
            rebuild(text)
            return NSRange(location: 0, length: text.length)
        }
        // 检查编辑的两侧，覆盖一次删除把 CRLF 拆成独立 CR 的情况。
        let nearbyStart = max(0, editedRange.location - 1)
        let nearbyEnd = min(text.length, NSMaxRange(editedRange) + 1)
        let nearby = NSRange(location: nearbyStart, length: nearbyEnd - nearbyStart)
        // 已有特殊换行的文稿，只有改动换行时才重做全文，普通输入只处理所在的一段
        if text.length <= Self.highlightLimit,
           oldLength > Self.highlightLimit || (wholeLineHighlight ? Self.hasLineBreak(in: text, range: editedRange) : Self.hasAlternateBreak(in: text, range: nearby)) {
            rebuild(text)
            return NSRange(location: 0, length: text.length)
        }
        revision &+= 1
        let oldEnd = editedRange.location + oldCount
        // 两端各纳入一个字符，覆盖编辑边界处 CR 和 LF 的合并或拆分。
        let first = line(at: max(0, editedRange.location - 1))
        let after = line(at: min(oldLength, oldEnd + 1)) + 1
        let firstOffset = starts[first]
        let endOffset = (after < starts.count ? starts[after] : oldLength) + delta
        var newStarts: [Int] = []
        var newMarkers: [Marker] = []
        readLines(of: text, from: firstOffset, to: endOffset, includeEnd: after == starts.count,
                  firstLine: first, starts: &newStarts, markers: &newMarkers)

        let oldTouched = line(at: editedRange.location)...line(at: oldEnd)
        let lo = markerIndex(at: first), hi = markerIndex(at: after)
        let oldMarkers = markers[lo..<hi]
        let touchedBoundary = oldMarkers.contains { oldTouched.contains($0.line) }
        let changedMarkers = !oldMarkers.elementsEqual(newMarkers)
        let lineDelta = newStarts.count - (after - first)
        if lineDelta != 0, wholeLineHighlight, text.length <= Self.highlightLimit {
            rebuild(text)
            return NSRange(location: 0, length: text.length)
        }
        starts.replaceSubrange(first..<after, with: newStarts)
        if delta != 0 {
            for i in first + newStarts.count..<starts.count { starts[i] += delta }
        }
        length = text.length
        if changedMarkers || lineDelta != 0 {
            markers.replaceSubrange(lo..<hi, with: newMarkers)
            if lineDelta != 0 {
                for i in lo + newMarkers.count..<markers.count { markers[i].line += lineDelta }
            }
            rebuildFences()
        }
        let full = NSRange(location: 0, length: length)
        if (oldLength <= Self.highlightLimit) != (length <= Self.highlightLimit) {
            rebuildStyles(text)
            return full
        }
        var dirty = NSRange(location: firstOffset, length: endOffset - firstOffset)
        guard length <= Self.highlightLimit else { return dirty }

        // 普通输入只移动已有代码块的 UTF-16 边界。
        func projected(_ range: NSRange) -> NSRange {
            let start = range.location <= editedRange.location ? range.location : max(editedRange.location, range.location + delta)
            let end = NSMaxRange(range)
            let newEnd = end < editedRange.location ? end : (end >= oldEnd ? end + delta : NSMaxRange(editedRange))
            return NSRange(location: start, length: max(0, newEnd - start))
        }
        if delta != 0 {
            for i in codeStyles.indices { codeStyles[i] = projected(codeStyles[i]) }
            frontStyle = frontStyle.map(projected)
        }
        let newTouched = line(at: editedRange.location)...line(at: NSMaxRange(editedRange))
        if touchedBoundary || changedMarkers || newMarkers.contains(where: { newTouched.contains($0.line) }) {
            let oldCode = codeStyles
            let oldFront = frontStyle
            rebuildStyles(text)
            // 修改分隔符可能改变后文样式，重新着色边界发生变化的块。
            for range in Set(oldCode).symmetricDifference(codeStyles) { dirty = NSUnionRange(dirty, range) }
            if frontStyle != oldFront {
                for range in [oldFront, frontStyle].compactMap({ $0 }) { dirty = NSUnionRange(dirty, range) }
            }
        }
        // 行内格式最多跨到下一个 LF，两端都扩到 LF 就和重做全文的结果一致
        if wholeLineHighlight {
            let before = text.range(of: "\n", options: [.literal, .backwards], range: NSRange(location: 0, length: dirty.location))
            let start = before.location == NSNotFound ? 0 : NSMaxRange(before)
            let end = NSMaxRange(dirty)
            let after = text.range(of: "\n", options: .literal, range: NSRange(location: max(start, end - 1), length: length - max(start, end - 1)))
            dirty = NSRange(location: start, length: (after.location == NSNotFound ? length : NSMaxRange(after)) - start)
        }
        return NSIntersectionRange(dirty, full)
    }

    private func markerIndex(at line: Int) -> Int {
        var low = 0, high = markers.count
        while low < high {
            let mid = (low + high) / 2
            if markers[mid].line < line { low = mid + 1 } else { high = mid }
        }
        return low
    }

    private func readLines(of text: NSString, from start: Int, to end: Int, includeEnd: Bool, firstLine: Int,
                           starts: inout [Int], markers: inout [Marker]) {
        var offset = start
        var endedInNewline = start == text.length
        while offset < end {
            var lineEnd = 0, bodyEnd = 0
            text.getLineStart(nil, end: &lineEnd, contentsEnd: &bodyEnd, for: NSRange(location: offset, length: 0))
            let line = firstLine + starts.count
            starts.append(offset)
            if let marker = Self.marker(text, line: line, start: offset, end: bodyEnd) { markers.append(marker) }
            endedInNewline = bodyEnd < lineEnd
            offset = lineEnd
        }
        if includeEnd && endedInNewline { starts.append(end) }
    }

    private static func marker(_ text: NSString, line: Int, start: Int, end: Int) -> Marker? {
        var i = start
        while i < end && i - start < 3 && text.character(at: i) == 32 { i += 1 }
        guard end - i >= 3 else { return nil }
        let c = text.character(at: i)
        guard c == 96 || c == 126 || c == 45 || c == 46 else { return nil }
        let begin = i
        while i < end && text.character(at: i) == c { i += 1 }
        let count = i - begin
        guard count >= 3 else { return nil }
        if c == 45 || c == 46 {
            guard begin == start, count == 3 else { return nil }
        }
        let tail = text.substring(with: NSRange(location: i, length: end - i))
        return Marker(line: line, character: c, count: count, canOpen: c != 96 || !tail.contains("`"),
                      canClose: tail.utf16.allSatisfy { $0 == 32 || $0 == 9 })
    }

    private func rebuildFences() {
        fences.removeAll(keepingCapacity: true)
        var open: Marker?
        for marker in markers where marker.character == 96 || marker.character == 126 {
            if let current = open {
                if current.character == marker.character, marker.count >= current.count, marker.canClose {
                    fences.append((current.line, marker.line))
                    open = nil
                }
            } else if marker.canOpen { open = marker }
        }
        if let open { fences.append((open.line, nil)) }
    }

    private static func hasLineBreak(in text: NSString, range: NSRange) -> Bool {
        text.rangeOfCharacter(from: .newlines, range: range).location != NSNotFound
    }

    private static func hasAlternateBreak(in text: NSString, range: NSRange) -> Bool {
        alternateLineBreak.firstMatch(in: text as String, options: .withTransparentBounds, range: range) != nil
    }

    private func rebuildStyles(_ text: NSString) {
        codeStyles = []
        frontStyle = nil
        guard length <= Self.highlightLimit else { return }
        codeStyles = fences.map { fence in
            let start = starts[fence.open]
            var end = length
            if let close = fence.close {
                text.getLineStart(nil, end: nil, contentsEnd: &end, for: NSRange(location: starts[close], length: 0))
            }
            return NSRange(location: start, length: end - start)
        }
        if markers.first?.line == 0, markers.first?.character == 45 {
            frontStyle = Self.frontStyle.firstMatch(in: text as String, range: NSRange(location: 0, length: length))?.range
        }
    }
}
