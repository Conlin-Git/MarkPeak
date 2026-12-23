import Foundation

/// 按行对比，改动的行再标出具体改了哪些字
enum TextDiff {
    struct Side: Equatable, Sendable {
        /// 从 1 开始的行号
        let number: Int
        let text: String
        /// 与另一侧不同的部分
        var changes: [Range<Int>] = []
    }
    struct Row: Identifiable, Equatable, Sendable {
        let id: Int
        let left: Side?
        let right: Side?
        let changed: Bool
    }

    static func rows(_ left: String, _ right: String) -> [Row] {
        let a = lines(left), b = lines(right)
        var rows: [Row] = []
        func add(_ i: Int?, _ j: Int?, _ changed: Bool) {
            var old = i.map { Side(number: $0 + 1, text: a[$0]) }, new = j.map { Side(number: $0 + 1, text: b[$0]) }
            if changed, let i, let j { (old!.changes, new!.changes) = inline(a[i], b[j]) }
            rows.append(Row(id: rows.count, left: old, right: new, changed: changed))
        }
        var i = 0, j = 0
        for (x, y) in matches(a, b) + [(a.count, b.count)] {
            // 两个匹配行之间的部分逐行配对
            while i < x || j < y { add(i < x ? i : nil, j < y ? j : nil, true); if i < x { i += 1 }; if j < y { j += 1 } }
            if x < a.count, y < b.count { add(x, y, false); i = x + 1; j = y + 1 }
        }
        return rows
    }

    private static func lines(_ text: String) -> [String] {
        var lines = text.replacingOccurrences(of: "\r\n", with: "\n").components(separatedBy: "\n")
        if lines.last == "" { lines.removeLast() }
        return lines
    }

    /// 相同行的位置，两侧都递增
    static func matches(_ a: [String], _ b: [String]) -> [(Int, Int)] {
        var ids: [String: Int] = [:]
        func number(_ lines: [String]) -> [Int] { lines.map { line in ids[line] ?? { let id = ids.count; ids[line] = id; return id }() } }
        let x = number(a), y = number(b)
        var result: [(Int, Int)] = []
        solve(x, y, 0..<x.count, 0..<y.count, &result)
        return result
    }

    private static func solve(_ a: [Int], _ b: [Int], _ left: Range<Int>, _ right: Range<Int>, _ out: inout [(Int, Int)]) {
        var (low, high, start, end) = (left.lowerBound, left.upperBound, right.lowerBound, right.upperBound)
        while low < high, start < end, a[low] == b[start] { out.append((low, start)); low += 1; start += 1 }
        var tail: [(Int, Int)] = []
        while low < high, start < end, a[high - 1] == b[end - 1] { high -= 1; end -= 1; tail.append((high, end)) }
        defer { out.append(contentsOf: tail.reversed()) }
        guard low < high, start < end else { return }
        // 差异很大的长文件直接算最短编辑会很慢，先用两侧都只出现一次的行分段
        if (high - low) + (end - start) > 1_500 {
            let anchors = unique(a, b, low..<high, start..<end)
            if !anchors.isEmpty {
                for (x, y) in anchors + [(high, end)] {
                    solve(a, b, low..<x, start..<y, &out)
                    if x < high, y < end { out.append((x, y)) }
                    (low, start) = (min(high, x + 1), min(end, y + 1))
                }
                return
            }
            if (high - low) + (end - start) > 12_000 { return }
        }
        let difference = Array(b[start..<end]).difference(from: Array(a[low..<high]))
        let removed = Set(difference.removals.compactMap { if case .remove(let offset, _, _) = $0 { return offset }; return nil })
        let inserted = Set(difference.insertions.compactMap { if case .insert(let offset, _, _) = $0 { return offset }; return nil })
        var j = 0
        for i in 0..<(high - low) where !removed.contains(i) {
            while inserted.contains(j) { j += 1 }
            out.append((low + i, start + j))
            j += 1
        }
    }

    private static func unique(_ a: [Int], _ b: [Int], _ left: Range<Int>, _ right: Range<Int>) -> [(Int, Int)] {
        var count: [Int: (Int, Int, Int)] = [:]
        for i in left { count[a[i], default: (0, 0, 0)].0 += 1 }
        for j in right { let old = count[b[j], default: (0, 0, 0)]; count[b[j]] = (old.0, old.1 + 1, j) }
        let pairs = left.compactMap { i -> (Int, Int)? in count[a[i]].flatMap { $0.0 == 1 && $0.1 == 1 ? (i, $0.2) : nil } }
        // 取右侧位置的最长递增序列
        var tops: [Int] = [], previous = [Int](repeating: -1, count: pairs.count)
        for (index, pair) in pairs.enumerated() {
            var low = 0, high = tops.count
            while low < high { let middle = (low + high) / 2; if pairs[tops[middle]].1 < pair.1 { low = middle + 1 } else { high = middle } }
            if low > 0 { previous[index] = tops[low - 1] }
            if low == tops.count { tops.append(index) } else { tops[low] = index }
        }
        var chain: [(Int, Int)] = [], at = tops.last ?? -1
        while at >= 0 { chain.append(pairs[at]); at = previous[at] }
        return chain.reversed()
    }

    /// 一行内的差别。英文按词、中文按字。整行都不同时不逐字标
    static func inline(_ a: String, _ b: String) -> ([Range<Int>], [Range<Int>]) {
        guard a.utf16.count <= 2_000, b.utf16.count <= 2_000 else { return ([], []) }
        let x = tokens(a), y = tokens(b)
        let difference = y.map(\.text).difference(from: x.map(\.text))
        let removed = difference.removals.compactMap { change -> Int? in if case .remove(let offset, _, _) = change { return offset }; return nil }
        let inserted = difference.insertions.compactMap { change -> Int? in if case .insert(let offset, _, _) = change { return offset }; return nil }
        let gone = Set(removed)
        let kept = x.enumerated().filter { !gone.contains($0.offset) && !$0.element.text.allSatisfy(\.isWhitespace) }.count
        guard kept > 0 else { return ([], []) }
        func merge(_ indexes: [Int], _ tokens: [(text: String, range: Range<Int>)]) -> [Range<Int>] {
            indexes.sorted().reduce(into: []) { ranges, index in
                let range = tokens[index].range
                if let last = ranges.last, last.upperBound == range.lowerBound { ranges[ranges.count - 1] = last.lowerBound..<range.upperBound } else { ranges.append(range) }
            }
        }
        return (merge(removed, x), merge(inserted, y))
    }

    /// 位置按 UTF-16 计
    private static func tokens(_ line: String) -> [(text: String, range: Range<Int>)] {
        var result: [(text: String, range: Range<Int>)] = []
        var at = 0
        for character in line {
            let size = character.utf16.count
            let word = character.isASCII && (character.isLetter || character.isNumber || character == "_")
            if word, let last = result.last, last.range.upperBound == at, let end = last.text.last, end.isASCII, end.isLetter || end.isNumber || end == "_" {
                result[result.count - 1] = (last.text + String(character), last.range.lowerBound..<(at + size))
            } else { result.append((String(character), at..<(at + size))) }
            at += size
        }
        return result
    }
}
