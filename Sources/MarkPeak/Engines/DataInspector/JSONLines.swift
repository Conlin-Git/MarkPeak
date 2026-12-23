import Foundation

/// 保留键的顺序和数字的原样写法
indirect enum JSONValue: Sendable {
    case object([(key: String, value: JSONValue)]), array([JSONValue]), string(String), number(String), bool(Bool), null

    struct Problem: Error { let message: String }

    static func parse(_ data: Data) throws -> JSONValue { try data.withUnsafeBytes { try parse($0) } }
    static func parse(_ bytes: UnsafeRawBufferPointer) throws -> JSONValue {
        var parser = Parser(bytes: bytes)
        return try parser.document()
    }

    var type: String {
        switch self {
        case .object: return "对象"
        case .array: return "数组"
        case .string: return "字符串"
        case .number: return "数字"
        case .bool: return "布尔"
        case .null: return "空"
        }
    }
    /// 一行内的写法，超过 limit 就截断
    func text(limit: Int = .max) -> String {
        var output = ""
        write(&output, limit: limit)
        return output.utf8.count > limit ? String(output.prefix(limit)) + "…" : output
    }
    /// 表格里直接显示字符串内容，不带引号
    func plain(limit: Int = .max) -> String { if case .string(let text) = self { return text }; return text(limit: limit) }

    private func write(_ output: inout String, limit: Int) {
        guard output.utf8.count <= limit else { return }
        switch self {
        case .object(let items):
            output += "{"
            for (index, item) in items.enumerated() where output.utf8.count <= limit { output += (index > 0 ? ", " : "") + Self.quoted(item.key) + ": "; item.value.write(&output, limit: limit) }
            output += "}"
        case .array(let items):
            output += "["
            for (index, item) in items.enumerated() where output.utf8.count <= limit { if index > 0 { output += ", " }; item.write(&output, limit: limit) }
            output += "]"
        case .string(let text): output += Self.quoted(text)
        case .number(let text): output += text
        case .bool(let value): output += value ? "true" : "false"
        case .null: output += "null"
        }
    }
    private static func quoted(_ text: String) -> String {
        var output = "\""
        for scalar in text.unicodeScalars {
            switch scalar {
            case "\"": output += "\\\""
            case "\\": output += "\\\\"
            case "\n": output += "\\n"
            case "\r": output += "\\r"
            case "\t": output += "\\t"
            case _ where scalar.value < 32: output += String(format: "\\u%04x", scalar.value)
            default: output.unicodeScalars.append(scalar)
            }
        }
        return output + "\""
    }

    private struct Parser {
        let bytes: UnsafeRawBufferPointer
        var at = 0

        private func fail(_ message: String) -> Problem { Problem(message: message + "（第 \(min(at, bytes.count) + 1) 字节）") }
        private var now: UInt8? { at < bytes.count ? bytes[at] : nil }
        private mutating func space() { while let byte = now, byte == 32 || byte == 9 || byte == 13 || byte == 10 { at += 1 } }

        mutating func document() throws -> JSONValue {
            let result = try value(0)
            space()
            if at < bytes.count { throw fail("结尾有多余的内容") }
            return result
        }
        private mutating func value(_ depth: Int) throws -> JSONValue {
            guard depth < 400 else { throw fail("嵌套太深") }
            space()
            guard let byte = now else { throw fail("内容不完整") }
            switch byte {
            case UInt8(ascii: "{"):
                var items: [(key: String, value: JSONValue)] = []
                at += 1; space()
                if now == UInt8(ascii: "}") { at += 1; return .object([]) }
                while true {
                    space()
                    guard now == UInt8(ascii: "\"") else { throw fail("这里应该是带双引号的键") }
                    let key = try string(); space()
                    guard now == UInt8(ascii: ":") else { throw fail("键后面缺少冒号") }
                    at += 1
                    items.append((key, try value(depth + 1))); space()
                    guard now != nil else { throw fail("大括号没有闭合") }
                    if now == UInt8(ascii: ",") { at += 1; continue }
                    guard now == UInt8(ascii: "}") else { throw fail("缺少逗号或右大括号") }
                    at += 1
                    return .object(items)
                }
            case UInt8(ascii: "["):
                var items: [JSONValue] = []
                at += 1; space()
                if now == UInt8(ascii: "]") { at += 1; return .array([]) }
                while true {
                    items.append(try value(depth + 1)); space()
                    guard now != nil else { throw fail("方括号没有闭合") }
                    if now == UInt8(ascii: ",") { at += 1; continue }
                    guard now == UInt8(ascii: "]") else { throw fail("缺少逗号或右方括号") }
                    at += 1
                    return .array(items)
                }
            case UInt8(ascii: "\""): return .string(try string())
            case UInt8(ascii: "t"): try word("true"); return .bool(true)
            case UInt8(ascii: "f"): try word("false"); return .bool(false)
            case UInt8(ascii: "n"): try word("null"); return .null
            default: return .number(try number())
            }
        }
        private mutating func word(_ text: StaticString) throws {
            guard at + text.utf8CodeUnitCount <= bytes.count, memcmp(bytes.baseAddress! + at, text.utf8Start, text.utf8CodeUnitCount) == 0 else { throw fail("不认识的值") }
            at += text.utf8CodeUnitCount
        }
        private mutating func string() throws -> String {
            at += 1
            let start = at
            // 没有转义的字符串直接整段取
            while let byte = now, byte != UInt8(ascii: "\""), byte != UInt8(ascii: "\\"), byte >= 32 { at += 1 }
            if now == UInt8(ascii: "\"") { at += 1; return String(decoding: bytes[start..<(at - 1)], as: UTF8.self) }
            var units = [UInt8](bytes[start..<at])
            while let byte = now {
                at += 1
                switch byte {
                case UInt8(ascii: "\""): return String(decoding: units, as: UTF8.self)
                case UInt8(ascii: "\\"):
                    guard let escape = now else { throw fail("字符串没有闭合") }
                    at += 1
                    switch escape {
                    case UInt8(ascii: "\""), UInt8(ascii: "\\"), UInt8(ascii: "/"): units.append(escape)
                    case UInt8(ascii: "b"): units.append(8)
                    case UInt8(ascii: "f"): units.append(12)
                    case UInt8(ascii: "n"): units.append(10)
                    case UInt8(ascii: "r"): units.append(13)
                    case UInt8(ascii: "t"): units.append(9)
                    case UInt8(ascii: "u"):
                        var code = UInt32(try hex())
                        if (0xD800..<0xDC00).contains(code), at + 1 < bytes.count, bytes[at] == UInt8(ascii: "\\"), bytes[at + 1] == UInt8(ascii: "u") {
                            at += 2
                            let low = UInt32(try hex())
                            if (0xDC00..<0xE000).contains(low) { code = 0x10000 + (code - 0xD800) << 10 + (low - 0xDC00) } else { units += Array("\u{FFFD}".utf8); code = low }
                        }
                        units += Array(String(Character(Unicode.Scalar(code) ?? "\u{FFFD}")).utf8)
                    default: throw fail("字符串里的转义不正确")
                    }
                case 0..<32: throw fail("字符串里有未转义的控制字符")
                default: units.append(byte)
                }
            }
            throw fail("字符串没有闭合")
        }
        private mutating func hex() throws -> UInt16 {
            guard at + 4 <= bytes.count, let value = UInt16(String(decoding: bytes[at..<(at + 4)], as: UTF8.self), radix: 16), bytes[at] != UInt8(ascii: "+") else { throw fail("\\u 后面应该是四位十六进制") }
            at += 4
            return value
        }
        private mutating func number() throws -> String {
            let start = at
            func digit() -> Bool { now.map { (48...57).contains($0) } == true }
            if now == UInt8(ascii: "-") { at += 1 }
            guard digit() else { at = start; throw fail("不认识的值") }
            if now == 48 { at += 1 } else { while digit() { at += 1 } }
            if now == UInt8(ascii: ".") { at += 1; guard digit() else { throw fail("小数点后面缺少数字") }; while digit() { at += 1 } }
            if let byte = now, byte | 32 == UInt8(ascii: "e") {
                at += 1
                if now == UInt8(ascii: "+") || now == UInt8(ascii: "-") { at += 1 }
                guard digit() else { throw fail("指数缺少数字") }
                while digit() { at += 1 }
            }
            return String(decoding: bytes[start..<at], as: UTF8.self)
        }
    }
}

/// 每行一个 JSON。只记每行的起点，用到时才解析；空行跳过
final class JSONLines: @unchecked Sendable {
    struct Problem: Sendable { let row: Int; let line: Int; let message: String }

    private let data: Data
    /// 每个非空行的字节范围和行号
    private let spans: [(start: Int, end: Int, line: Int)]
    var count: Int { spans.count }

    convenience init(_ url: URL) throws { self.init(data: try Data(contentsOf: url, options: .mappedIfSafe)) }

    init(data: Data) {
        var spans: [(start: Int, end: Int, line: Int)] = []
        data.withUnsafeBytes { (raw: UnsafeRawBufferPointer) in
            guard let base = raw.baseAddress else { return }
            var at = raw.starts(with: [0xEF, 0xBB, 0xBF]) ? 3 : 0, line = 1
            while at < raw.count {
                let stop = memchr(base + at, 10, raw.count - at).map { base.distance(to: UnsafeRawPointer($0)) } ?? raw.count
                var start = at, end = stop
                while start < end, raw[start] == 32 || raw[start] == 9 || raw[start] == 13 { start += 1 }
                while end > start, raw[end - 1] == 32 || raw[end - 1] == 9 || raw[end - 1] == 13 { end -= 1 }
                if end > start { spans.append((start, end, line)) }
                at = stop + 1
                line += 1
            }
        }
        (self.data, self.spans) = (data, spans)
    }

    func line(_ row: Int) -> Int { spans[row].line }
    func raw(_ row: Int, limit: Int = .max) -> String {
        let span = spans[row]
        return data.withUnsafeBytes { String(decoding: $0[span.start..<min(span.end, span.start + min(limit, span.end - span.start))], as: UTF8.self) }
    }
    func value(_ row: Int) -> Result<JSONValue, JSONValue.Problem> {
        let span = spans[row]
        return data.withUnsafeBytes { bytes in
            do { return .success(try JSONValue.parse(UnsafeRawBufferPointer(rebasing: bytes[span.start..<span.end]))) } catch { return .failure(error as? JSONValue.Problem ?? JSONValue.Problem(message: "无法解析")) }
        }
    }

    /// 分块并行处理，结果按行的顺序拼回去
    private func scan<T: Sendable>(_ work: @Sendable @escaping (Range<Int>) -> [T]) -> [T] {
        let size = 2_000, blocks = (count + size - 1) / size
        let parts = Parts<T>(blocks)
        DispatchQueue.concurrentPerform(iterations: blocks) { block in
            parts.set(block, work((block * size)..<min(self.count, (block + 1) * size)))
        }
        return parts.all
    }
    private final class Parts<T>: @unchecked Sendable {
        private let lock = NSLock()
        private var items: [[T]]
        init(_ count: Int) { items = Array(repeating: [], count: count) }
        func set(_ index: Int, _ value: [T]) { if !value.isEmpty { lock.withLock { items[index] = value } } }
        var all: [T] { items.flatMap { $0 } }
    }

    /// 解析不了的行
    func problems() -> [Problem] {
        scan { rows in rows.compactMap { row in if case .failure(let problem) = self.value(row) { return Problem(row: row, line: self.line(row), message: problem.message) }; return nil } }
    }

    /// 包含关键字的行，不分大小写
    func rows(containing query: String) -> [Int] {
        scan { rows in rows.filter { self.raw($0).range(of: query, options: .caseInsensitive) != nil } }
    }

    /// 表格的列：前几百行出现过的键，按出现顺序
    func columns(sample: Int = 500, limit: Int = 80) -> [String] {
        var seen: Set<String> = [], names: [String] = []
        for row in 0..<min(sample, count) {
            guard case .success(.object(let items)) = value(row) else { continue }
            for item in items where names.count < limit && seen.insert(item.key).inserted { names.append(item.key) }
        }
        return names
    }
}
