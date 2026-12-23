import Foundation

/// 苹方等字体里「工」和部首「⼯」共用一个字形，系统生成 PDF 时常常记成部首，搜索和招聘系统就匹配不到“工作”。
/// 只改文字映射表（ToUnicode），以增量方式追加在文件末尾，版面不受影响。
enum PDFTextRepair {
    /// 有兼容分解的部首由系统换算，其余按字形对应
    private static let shapes: [UInt32: UInt32] = {
        let pairs = "⺠民⻁虎⻄西⻅见⻆角⻉贝⻋车⻑長⻓长⻔门⻘青⻙韦⻚页⻛风⻜飞⻝食⻢马⻣骨⻤鬼⻥鱼⻦鸟⻧卤⻨麦⻩黄⻪黾⻬齐⻭歯⻮齿⻯龍⻰龙⻱龜⻲亀⺟母⻳龟⺩王⺽臼"
        var result: [UInt32: UInt32] = [:]
        let scalars = Array(pairs.unicodeScalars)
        for index in stride(from: 0, to: scalars.count - 1, by: 2) { result[scalars[index].value] = scalars[index + 1].value }
        return result
    }()

    static func plain(_ value: UInt32) -> UInt32 {
        guard (0x2E80...0x2FDF).contains(value) || (0xF900...0xFAFF).contains(value), let scalar = UnicodeScalar(value) else { return value }
        if let known = shapes[value] { return known }
        let mapped = String(scalar).precomposedStringWithCompatibilityMapping.unicodeScalars
        return mapped.count == 1 ? mapped.first!.value : value
    }

    static func plain(_ text: String) -> String {
        String(String.UnicodeScalarView(text.unicodeScalars.map { UnicodeScalar(plain($0.value)) ?? $0 }))
    }

    /// 结构和预期不同时原样返回，不冒险改坏文件
    static func repair(_ data: Data) -> Data {
        guard let text = String(data: data, encoding: .isoLatin1) else { return data }
        let string = text as NSString // 每个字节对应一个 UTF-16 单元，位置就是文件偏移
        let tail = string.range(of: "startxref", options: .backwards)
        let trailer = string.range(of: "trailer", options: .backwards)
        guard tail.location != NSNotFound, trailer.location != NSNotFound, trailer.location < tail.location,
              let previous = Int(string.substring(from: NSMaxRange(tail)).components(separatedBy: .newlines).map { $0.trimmingCharacters(in: .whitespaces) }.first { !$0.isEmpty } ?? ""),
              string.range(of: "xref", options: [.anchored], range: NSRange(location: min(previous, string.length), length: max(0, string.length - previous))).location != NSNotFound
        else { return data }
        let dictionary = string.substring(with: NSRange(location: NSMaxRange(trailer), length: tail.location - NSMaxRange(trailer))).trimmingCharacters(in: .whitespacesAndNewlines)
        guard dictionary.hasPrefix("<<"), dictionary.hasSuffix(">>"), !dictionary.contains("/Prev") else { return data }

        let offsets = objects(in: string, table: previous)
        var numbers: Set<Int> = []
        each(#"/ToUnicode\s+(\d+)\s+0\s+R"#, in: text) { numbers.insert(Int(string.substring(with: $0.range(at: 1))) ?? 0) }
        var output = data
        var entries: [(number: Int, offset: Int)] = []
        for number in numbers.sorted() {
            guard let offset = offsets[number], let map = stream(in: string, data: data, at: offset) else { continue }
            let fixed = rewrite(map)
            guard fixed != map else { continue }
            if output.last != 0x0A { output.append(0x0A) }
            entries.append((number, output.count))
            output.append(Data("\(number) 0 obj\n<< /Length \(fixed.utf8.count) >>\nstream\n\(fixed)\nendstream\nendobj\n".utf8))
        }
        guard !entries.isEmpty else { return data }
        let table = output.count
        var appendix = "xref\n"
        for entry in entries { appendix += "\(entry.number) 1\n" + String(format: "%010d 00000 n \n", entry.offset) }
        appendix += "trailer\n" + dictionary.dropLast(2) + " /Prev \(previous) >>\nstartxref\n\(table)\n%%EOF\n"
        output.append(Data(appendix.utf8))
        return output
    }

    private static func each(_ pattern: String, in text: String, _ body: (NSTextCheckingResult) -> Void) {
        let regex = try! NSRegularExpression(pattern: pattern)
        regex.enumerateMatches(in: text, range: NSRange(location: 0, length: (text as NSString).length)) { match, _, _ in if let match { body(match) } }
    }

    private static func objects(in string: NSString, table: Int) -> [Int: Int] {
        var result: [Int: Int] = [:]
        var position = table
        func line() -> String? {
            guard position < string.length else { return nil }
            let range = string.lineRange(for: NSRange(location: position, length: 0))
            position = NSMaxRange(range)
            return string.substring(with: range).trimmingCharacters(in: .whitespacesAndNewlines)
        }
        guard line() == "xref" else { return [:] }
        while let header = line(), !header.hasPrefix("trailer") {
            let parts = header.split(separator: " ").compactMap { Int($0) }
            guard parts.count == 2, parts[1] >= 0, parts[1] < 10_000_000 else { return result }
            for number in parts[0]..<(parts[0] + parts[1]) {
                guard let entry = line() else { return result }
                let fields = entry.split(separator: " ")
                if fields.count == 3, fields[2] == "n", let offset = Int(fields[0]) { result[number] = offset }
            }
        }
        return result
    }

    private static func stream(in string: NSString, data: Data, at offset: Int) -> String? {
        guard offset < string.length else { return nil }
        let start = string.range(of: "stream", range: NSRange(location: offset, length: string.length - offset))
        guard start.location != NSNotFound, start.location - offset < 400 else { return nil }
        var begin = NSMaxRange(start)
        while begin < data.count, data[begin] == 0x0D || data[begin] == 0x0A { begin += 1; if data[begin - 1] == 0x0A { break } }
        let end = string.range(of: "endstream", range: NSRange(location: begin, length: string.length - begin))
        guard end.location != NSNotFound else { return nil }
        let raw = data.subdata(in: begin..<end.location)
        let head = string.substring(with: NSRange(location: offset, length: start.location - offset))
        guard head.contains("FlateDecode") else { return head.contains("/Filter") ? nil : String(data: raw, encoding: .isoLatin1) }
        // zlib 数据前有两个字节的头，Foundation 只接受裸的 deflate
        guard raw.count > 6, let plain = try? (raw.dropFirst(2) as NSData).decompressed(using: .zlib) as Data else { return nil }
        return String(data: plain, encoding: .isoLatin1)
    }

    /// 处理 bfchar 的 <码><字> 和 bfrange 的 <起><止><字>
    static func rewrite(_ map: String) -> String {
        func fix(_ hex: String) -> String {
            guard hex.count % 4 == 0 else { return hex }
            var result = ""
            var rest = Substring(hex)
            while !rest.isEmpty {
                let unit = rest.prefix(4)
                rest = rest.dropFirst(4)
                guard let value = UInt32(unit, radix: 16) else { return hex }
                let fixed = plain(value)
                result += fixed == value || fixed > 0xFFFF ? String(unit) : String(format: "%04x", fixed)
            }
            return result
        }
        var result: [String] = []
        var inRange = false
        for line in map.components(separatedBy: "\n") {
            if line.hasSuffix("beginbfrange") { inRange = true } else if line.hasPrefix("endbfrange") { inRange = false }
            let parts = line.components(separatedBy: CharacterSet(charactersIn: "<>")).filter { !$0.trimmingCharacters(in: .whitespaces).isEmpty }
            let isEntry = line.hasPrefix("<") && !line.contains("[") && parts.allSatisfy { $0.allSatisfy(\.isHexDigit) }
            var fixed = line
            if isEntry, !inRange, parts.count == 2 {
                fixed = "<\(parts[0])><\(fix(parts[1]))>"
            } else if isEntry, inRange, parts.count == 3, let low = Int(parts[0], radix: 16), let high = Int(parts[1], radix: 16), let first = UInt32(parts[2], radix: 16),
                      parts[2].count == 4, high >= low, high - low < 256 {
                let values = (0...UInt32(high - low)).map { first + $0 }
                if values.contains(where: { plain($0) != $0 }) {
                    fixed = values.count == 1 ? "<\(parts[0])><\(parts[1])><\(fix(parts[2]))>"
                        : "<\(parts[0])><\(parts[1])>[" + values.map { "<" + fix(String(format: "%04x", $0)) + ">" }.joined() + "]"
                }
            }
            result.append(fixed)
        }
        return result.joined(separator: "\n")
    }
}
