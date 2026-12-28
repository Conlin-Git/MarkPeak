import Foundation

/// CSV / TSV。始终保留原文，修改时只重写被改的字段，其他行一个字节都不动：
/// 引号写法、空行、行尾和末尾有没有换行都与原来一样
struct DelimitedText: Sendable {
    private(set) var bytes: [UInt8]
    /// 每条记录的起点，最后再放一个总长度。带引号的字段可以跨行，所以记录数不等于行数
    private(set) var starts: [Int]
    let separator: UInt8
    /// 最宽的一行有几列
    private(set) var columns: Int

    private static let quote = UInt8(ascii: "\""), lf: UInt8 = 10, cr: UInt8 = 13
    /// 传给网页时字段之间、记录之间用这两个控制字符分隔。内容里碰巧有它们时写成 escape 加数字，与 sheet.js 一致
    private static let unit: UInt8 = 0x1f, record: UInt8 = 0x1e, escape: UInt8 = 0x1d

    var count: Int { starts.count - 1 }
    var text: String { String(decoding: bytes, as: UTF8.self) }
    var separatorName: String { [9: "制表符分隔", 44: "逗号分隔", 59: "分号分隔", 124: "竖线分隔"][separator] ?? "" }

    init(_ text: String, tabs: Bool = false) {
        bytes = Array(text.utf8)
        // Excel 约定首行可以写 sep=; 指定分隔符，这一行照常显示和保留
        let head = bytes.prefix(6)
        if head.count >= 5, String(decoding: head.prefix(4), as: UTF8.self).lowercased() == "sep=", head.count == 5 || head.last! <= Self.cr { separator = bytes[4] } else {
            separator = Self.detect(bytes, tabs: tabs)
        }
        (starts, columns) = Self.scan(bytes, separator)
    }

    // MARK: 解析

    /// 看前面几十行按哪种符号切出来的列数最多且最一致
    private static func detect(_ bytes: [UInt8], tabs: Bool) -> UInt8 {
        let sample = Array(bytes.prefix(64 * 1024)), cut = sample.count < bytes.count
        var best: (score: Double, separator: UInt8) = (0, tabs ? 9 : 44)
        var quotedBest: (score: Double, separator: UInt8)?
        var tabAgreement = 0.0
        let checkQuotedTabs = tabs && sample.contains(quote) && sample.contains(9)
        for separator in tabs ? [9, 44, 59, 124] : [44, 9, 59, 124] as [UInt8] {
            let starts = scan(sample, separator).0
            var widths: [Int: Int] = [:], rows = 0
            var quotedTab = false, bareTab = false
            for index in 0..<min(50, max(0, starts.count - (cut ? 2 : 1))) {
                // 空记录不参与评分，CRLF 和单字节换行的权重应一致。
                guard sample[starts[index]] != cr, sample[starts[index]] != lf else { continue }
                let fields = ranges(sample, starts[index], separator).fields
                if checkQuotedTabs, separator != 9, !bareTab {
                    for field in fields where sample[field].contains(9) {
                        let raw = sample[field]
                        if raw.first == quote, let end = closing(raw), end == raw.endIndex - 1 { quotedTab = true }
                        else { bareTab = true; break }
                    }
                }
                widths[fields.count, default: 0] += 1
                rows += 1
            }
            guard rows > 0, let (width, agreed) = widths.filter({ $0.key > 1 }).max(by: { ($0.value, $0.key) < ($1.value, $1.key) }) else { continue }
            let agreement = Double(agreed) / Double(rows)
            let score = agreement + Double(min(width, 50)) / 1000
            // TSV 末尾缺列仍是有效的制表符记录。按含制表符的记录占比与其他候选比较，
            // 避免每行都有的千分位逗号把金额拆成多列。
            if tabs, separator == 9 {
                tabAgreement = Double(rows - widths[1, default: 0]) / Double(rows)
                if tabAgreement == 1 && !checkQuotedTabs { return separator }
            } else if quotedTab && !bareTab {
                // 所有制表符都在完整的引号字段内。仍需比较其余候选，例如分号表里的小数逗号。
                if score > (quotedBest?.score ?? 0) { quotedBest = (score, separator) }
                continue
            } else if agreement <= tabAgreement { continue }
            if score > best.score { best = (score, separator) }
        }
        return quotedBest?.separator ?? best.separator
    }

    /// 字段结束的位置。开头的引号没有配对时按普通文字处理，免得一个多余的引号吞掉后面所有行
    @inline(__always)
    private static func end(_ p: UnsafeBufferPointer<UInt8>, _ start: Int, _ separator: UInt8) -> (Int, quoted: Bool) {
        var at = start, quoted = false
        if at < p.count, p[at] == quote {
            var inside = at + 1
            while inside < p.count {
                if p[inside] == quote {
                    if inside + 1 < p.count, p[inside + 1] == quote { inside += 2; continue }
                    quoted = true
                    at = inside + 1
                    break
                }
                inside += 1
            }
        }
        while at < p.count, p[at] != separator, p[at] != lf, p[at] != cr { at += 1 }
        return (at, quoted)
    }

    /// 换行之后的位置
    @inline(__always)
    private static func next(_ p: UnsafeBufferPointer<UInt8>, _ at: Int) -> Int {
        at + (p[at] == cr && at + 1 < p.count && p[at + 1] == lf ? 2 : 1)
    }

    private static func scan(_ bytes: [UInt8], _ separator: UInt8) -> ([Int], Int) {
        bytes.withUnsafeBufferPointer { p in
            var starts = [0], widest = 1, width = 1, at = 0
            starts.reserveCapacity(p.count / 40 + 2)
            while at < p.count {
                at = end(p, at, separator).0
                if at < p.count, p[at] == separator {
                    width += 1
                    at += 1
                    if at < p.count { continue }
                } else if at < p.count { at = next(p, at) }
                starts.append(at)
                widest = max(widest, width)
                width = 1
            }
            return (starts, widest)
        }
    }

    /// 一条记录里每个字段的范围，以及行尾换行符的范围
    private static func ranges(_ bytes: [UInt8], _ start: Int, _ separator: UInt8) -> (fields: [Range<Int>], ending: Range<Int>) {
        bytes.withUnsafeBufferPointer { p in
            var fields: [Range<Int>] = [], at = start
            while true {
                let stop = end(p, at, separator).0
                fields.append(at..<stop)
                guard stop < p.count else { return (fields, stop..<stop) }
                guard p[stop] == separator else { return (fields, stop..<next(p, stop)) }
                at = stop + 1
            }
        }
    }

    private static func value(_ raw: ArraySlice<UInt8>) -> [UInt8] {
        guard raw.first == quote, let close = closing(raw) else { return Array(raw) }
        var output: [UInt8] = [], at = raw.startIndex + 1
        output.reserveCapacity(raw.count)
        while at < close {
            output.append(raw[at])
            at += raw[at] == quote ? 2 : 1
        }
        return output + raw[(close + 1)...]
    }
    private static func closing(_ raw: ArraySlice<UInt8>) -> Int? {
        var at = raw.startIndex + 1
        while at < raw.endIndex {
            if raw[at] == quote {
                guard at + 1 < raw.endIndex, raw[at + 1] == quote else { return at }
                at += 1
            }
            at += 1
        }
        return nil
    }

    func fields(_ row: Int) -> [String] {
        Self.ranges(bytes, starts[row], separator).fields.map { String(decoding: Self.value(bytes[$0]), as: UTF8.self) }
    }

    /// 交给网页显示的内容，网页不用再解析一遍引号
    func packed(_ rows: Range<Int>? = nil) -> Data {
        let rows = rows ?? 0..<count
        var output: [UInt8] = []
        let from = starts[rows.lowerBound], length = starts[rows.upperBound] - from
        output.reserveCapacity(length)
        bytes.withUnsafeBufferPointer { p in
            let special = length > 0 && (Self.escape...Self.unit).contains { memchr(p.baseAddress! + from, Int32($0), length) != nil }
            for row in rows {
                if row > rows.lowerBound { output.append(Self.record) }
                var at = starts[row]
                while true {
                    let (stop, quoted) = Self.end(p, at, separator)
                    if special {
                        for byte in quoted ? Self.value(bytes[at..<stop]) : Array(p[at..<stop]) { if (Self.escape...Self.unit).contains(byte) { output += [Self.escape, UInt8(ascii: "0") + byte - Self.escape] } else { output.append(byte) } }
                    } else if quoted { output.append(contentsOf: Self.value(bytes[at..<stop])) } else { output.append(contentsOf: UnsafeBufferPointer(rebasing: p[at..<stop])) }
                    guard stop < p.count, p[stop] == separator else { break }
                    output.append(Self.unit)
                    at = stop + 1
                }
            }
        }
        return Data(output)
    }

    // MARK: 修改

    private func encoded(_ value: String, quoted: Bool) -> [UInt8] {
        let raw = Array(value.utf8)
        guard quoted || raw.contains(where: { $0 == separator || $0 == Self.quote || $0 == Self.lf || $0 == Self.cr }) else { return raw }
        return [Self.quote] + raw.flatMap { $0 == Self.quote ? [$0, $0] : [$0] } + [Self.quote]
    }

    /// 新行沿用文件里的换行符
    private var newline: [UInt8] {
        for row in 0..<min(count, 20) {
            let ending = Self.ranges(bytes, starts[row], separator).ending
            if !ending.isEmpty { return Array(bytes[ending]) }
        }
        return [Self.lf]
    }
    private var endsWithNewline: Bool { bytes.last == Self.lf || bytes.last == Self.cr }
    private func blank(_ width: Int) -> [UInt8] { Array(repeating: separator, count: max(0, width - 1)) }

    struct Edit { let row: Int, column: Int, value: String }

    /// 修改一个普通字段时只移动受影响的行偏移量。涉及引号、清空、新增行列时仍做完整解析。
    private mutating func replaceSimpleField(_ edit: Edit) -> Bool {
        guard (0..<count).contains(edit.row), !edit.value.isEmpty else { return false }
        let fields = Self.ranges(bytes, starts[edit.row], separator).fields
        guard fields.indices.contains(edit.column) else { return false }
        let range = fields[edit.column]
        let replacement = encoded(edit.value, quoted: false)
        guard replacement.first != Self.quote, !bytes[range].contains(Self.quote) else { return false }
        let delta = replacement.count - range.count
        bytes.replaceSubrange(range, with: replacement)
        if delta != 0 {
            for index in (edit.row + 1)..<starts.count { starts[index] += delta }
        }
        return true
    }

    /// 一次写入一批单元格。超出范围时补齐空行和分隔符
    mutating func set(_ edits: [Edit]) {
        if edits.count == 1, replaceSimpleField(edits[0]) { return }
        guard let last = edits.map(\.row).max() else { return }
        if last >= count { append(last + 1 - count) }
        var output: [UInt8] = [], copied = 0
        output.reserveCapacity(bytes.count + 64)
        for (row, changes) in Dictionary(grouping: edits, by: \.row).sorted(by: { $0.key < $1.key }) {
            let (ranges, ending) = Self.ranges(bytes, starts[row], separator)
            var fields = ranges.map { Array(bytes[$0]) }
            for change in changes {
                while fields.count <= change.column { fields.append([]) }
                let old = fields[change.column]
                fields[change.column] = encoded(change.value, quoted: old.first == Self.quote && Self.closing(old[...]) != nil)
            }
            output += bytes[copied..<starts[row]]
            // 末行没有换行时，唯一的字段清空后要以 "" 表示，否则重开会少一行。
            if ending.isEmpty, fields.count == 1, fields[0].isEmpty { output += [Self.quote, Self.quote] }
            output += fields.joined(separator: [separator])
            copied = ending.lowerBound
        }
        output += bytes[copied...]
        replace(output)
    }

    /// 末尾有没有换行与原来一样
    private mutating func append(_ rows: Int) {
        let newline = newline, trailing = endsWithNewline, line = blank(columns)
        if !bytes.isEmpty, !trailing { bytes += newline }
        for index in 0..<rows {
            bytes += line
            if trailing || index < rows - 1 { bytes += newline }
        }
        replace(bytes)
    }

    mutating func insertRows(at row: Int, count rows: Int) {
        guard row < count else {
            let open = !endsWithNewline
            append(rows)
            // 只有一列时空行就是一个换行符，末尾不补上就等于没有这一行
            if columns == 1, open { replace(bytes + newline) }
            return
        }
        let line = blank(columns) + newline
        bytes.insert(contentsOf: Array(repeating: line, count: rows).joined(), at: starts[row])
        replace(bytes)
    }

    mutating func deleteRows(_ rows: Range<Int>) {
        let rows = rows.clamped(to: 0..<count)
        guard !rows.isEmpty else { return }
        var lower = starts[rows.lowerBound]
        // 末尾本来没有换行，删掉最后一行后也不留。前一行是空行时要留着，空行只有这个换行符
        if rows.upperBound == count, rows.lowerBound > 0, !endsWithNewline {
            let previous = starts[rows.lowerBound - 1], end = Self.ranges(bytes, previous, separator).ending.lowerBound
            if end > previous { lower = end }
        }
        bytes.removeSubrange(lower..<starts[rows.upperBound])
        replace(bytes)
    }

    mutating func insertColumns(at column: Int, count added: Int) {
        rewrite { fields in
            guard column <= fields.count else { return }
            fields.insert(contentsOf: Array(repeating: [], count: added), at: column)
        }
    }

    mutating func deleteColumns(_ removed: Range<Int>) {
        rewrite { fields in fields.removeSubrange(removed.clamped(to: 0..<fields.count)) }
    }

    /// 逐行增减字段，没改的字段保持原来的写法。空行不动
    private mutating func rewrite(_ change: (inout [ArraySlice<UInt8>]) -> Void) {
        var output: [UInt8] = []
        output.reserveCapacity(bytes.count + count)
        for row in 0..<count {
            let (ranges, ending) = Self.ranges(bytes, starts[row], separator)
            var fields = ranges.map { bytes[$0] }
            if fields.count > 1 || !fields[0].isEmpty || columns == 1 { change(&fields) }
            if ending.isEmpty, fields.isEmpty || (fields.count == 1 && fields[0].isEmpty) { output += [Self.quote, Self.quote] }
            for (index, field) in fields.enumerated() {
                if index > 0 { output.append(separator) }
                output += field
            }
            output += bytes[ending]
        }
        replace(output)
    }

    private mutating func replace(_ output: [UInt8]) {
        bytes = output
        (starts, columns) = Self.scan(bytes, separator)
    }

    // MARK: 比较

    /// 从 old 变成现在这样，要把哪几行换成哪几行。撤销和外部修改后只更新这一段
    func difference(from old: DelimitedText) -> (removed: Range<Int>, inserted: Range<Int>) {
        func same(_ a: Int, _ b: Int) -> Bool { bytes[starts[a]..<starts[a + 1]] == old.bytes[old.starts[b]..<old.starts[b + 1]] }
        let limit = min(count, old.count)
        var head = 0, tail = 0
        while head < limit, same(head, head) { head += 1 }
        while tail < limit - head, same(count - 1 - tail, old.count - 1 - tail) { tail += 1 }
        return (head..<old.count - tail, head..<count - tail)
    }
}
