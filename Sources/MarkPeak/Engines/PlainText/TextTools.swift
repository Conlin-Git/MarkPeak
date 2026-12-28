import Foundation

/// 纯文本里的查找。正则按多行匹配，非法表达式返回 nil
enum TextSearch {
    static let limit = 5_000

    static func matches(_ query: String, in text: String, matchCase: Bool, regex: Bool) -> [NSRange]? {
        guard !query.isEmpty else { return [] }
        var options: NSRegularExpression.Options = [.anchorsMatchLines]
        if !matchCase { options.insert(.caseInsensitive) }
        guard let expression = try? NSRegularExpression(pattern: regex ? query : NSRegularExpression.escapedPattern(for: query), options: options) else { return nil }
        var found: [NSRange] = []
        expression.enumerateMatches(in: text, range: NSRange(location: 0, length: (text as NSString).length)) { match, _, stop in
            guard let range = match?.range, range.length > 0 else { return }
            found.append(range)
            if found.count >= limit { stop.pointee = true }
        }
        return found
    }

    /// 正则替换支持 $1，普通替换按原文
    static func replacement(_ template: String, query: String, for range: NSRange, in text: String, matchCase: Bool, regex: Bool) -> String? {
        guard regex else { return template }
        guard let expression = try? NSRegularExpression(pattern: query, options: matchCase ? [.anchorsMatchLines] : [.anchorsMatchLines, .caseInsensitive]) else { return nil }
        // 和查找时一样从全文匹配，不能把命中位置当成行首，或截掉前面的回顾断言。
        var replacement: String?
        expression.enumerateMatches(in: text, range: NSRange(location: 0, length: (text as NSString).length)) { match, _, stop in
            guard let match, match.range.location >= range.location else { return }
            stop.pointee = true
            if match.range == range { replacement = expression.replacementString(for: match, in: text, offset: 0, template: template) }
        }
        return replacement
    }

    static func replaceAll(_ query: String, with template: String, in text: String, matchCase: Bool, regex: Bool) -> (text: String, count: Int)? {
        guard let expression = try? NSRegularExpression(pattern: regex ? query : NSRegularExpression.escapedPattern(for: query),
                                                        options: matchCase ? [.anchorsMatchLines] : [.anchorsMatchLines, .caseInsensitive]) else { return nil }
        let source = text as NSString
        let all = NSRange(location: 0, length: source.length)
        if !regex {
            let result = NSMutableString(string: text)
            let count = expression.replaceMatches(in: result, range: all, withTemplate: NSRegularExpression.escapedTemplate(for: template))
            return (result as String, count)
        }
        // 只替换查找会高亮的非空命中，遍历全文，不受导航条数上限影响。
        let result = NSMutableString(capacity: source.length)
        var copied = 0, count = 0
        expression.enumerateMatches(in: text, range: all) { match, _, _ in
            guard let match, match.range.length > 0 else { return }
            result.append(source.substring(with: NSRange(location: copied, length: match.range.location - copied)))
            result.append(expression.replacementString(for: match, in: text, offset: 0, template: template))
            copied = NSMaxRange(match.range)
            count += 1
        }
        result.append(source.substring(from: copied))
        return (result as String, count)
    }
}

/// JSON 的校验、排版和压缩。只重排空白，不经过解析再输出：键的顺序、数字精度和转义写法保持不变
enum JSONText {
    struct Problem: Error, Equatable {
        let line: Int
        let message: String
    }

    static func check(_ text: String) -> Problem? {
        var parser = Parser(text)
        do { try parser.document(); return nil } catch let problem as Problem { return problem } catch { return Problem(line: 1, message: "无法解析") }
    }

    static func format(_ text: String, indent: Int = 2) throws -> String { try rewrite(text, indent: indent) }
    static func minify(_ text: String) throws -> String { try rewrite(text, indent: nil) }

    private static func rewrite(_ text: String, indent: Int?) throws -> String {
        if let problem = check(text) { throw problem }
        var out: [UInt8] = []
        out.reserveCapacity(text.utf8.count * 2)
        let bytes = Array(text.utf8)
        var depth = 0, index = 0
        func line() {
            guard let indent else { return }
            out.append(10)
            out.append(contentsOf: repeatElement(32, count: depth * indent))
        }
        while index < bytes.count {
            let byte = bytes[index]
            switch byte {
            case 32, 9, 10, 13: break
            case UInt8(ascii: "\""):
                let start = index
                index += 1
                while bytes[index] != UInt8(ascii: "\"") { index += bytes[index] == UInt8(ascii: "\\") ? 2 : 1 }
                out.append(contentsOf: bytes[start...index])
            case UInt8(ascii: "{"), UInt8(ascii: "["):
                var next = index + 1
                while [32, 9, 10, 13].contains(bytes[next]) { next += 1 }
                out.append(byte)
                if bytes[next] == byte + 2 { out.append(bytes[next]); index = next } else { depth += 1; line() }
            case UInt8(ascii: "}"), UInt8(ascii: "]"): depth -= 1; line(); out.append(byte)
            case UInt8(ascii: ","): out.append(byte); line()
            case UInt8(ascii: ":"): out.append(byte); if indent != nil { out.append(32) }
            default: out.append(byte)
            }
            index += 1
        }
        if indent != nil, text.hasSuffix("\n") { out.append(10) }
        return String(decoding: out, as: UTF8.self)
    }

    /// 严格按 RFC 8259，出错时给出行号
    private struct Parser {
        let bytes: [UInt8]
        var index = 0
        init(_ text: String) { bytes = Array(text.utf8) }

        func fail(_ message: String) -> Problem {
            var line = 1
            // JSON 字符串允许真正的 Unicode 分行符，提示必须与编辑器行号一致。
            let prefix = String(decoding: bytes.prefix(index), as: UTF8.self) as NSString
            prefix.eachLineStart(upTo: prefix.length) { _ in line += 1 }
            return Problem(line: line, message: message)
        }
        mutating func space() { while index < bytes.count, [32, 9, 10, 13].contains(bytes[index]) { index += 1 } }
        mutating func document() throws {
            try value(0)
            space()
            if index < bytes.count { throw fail("结尾有多余的内容") }
        }
        mutating func value(_ depth: Int) throws {
            guard depth < 2_000 else { throw fail("嵌套太深") }
            space()
            guard index < bytes.count else { throw fail("内容不完整") }
            switch bytes[index] {
            case UInt8(ascii: "{"):
                index += 1; space()
                if index < bytes.count, bytes[index] == UInt8(ascii: "}") { index += 1; return }
                while true {
                    space()
                    guard index < bytes.count, bytes[index] == UInt8(ascii: "\"") else { throw fail("这里应该是带双引号的键") }
                    try string(); space()
                    guard index < bytes.count, bytes[index] == UInt8(ascii: ":") else { throw fail("键后面缺少冒号") }
                    index += 1
                    try value(depth + 1); space()
                    guard index < bytes.count else { throw fail("大括号没有闭合") }
                    if bytes[index] == UInt8(ascii: ",") { index += 1; continue }
                    guard bytes[index] == UInt8(ascii: "}") else { throw fail("缺少逗号或右大括号") }
                    index += 1; return
                }
            case UInt8(ascii: "["):
                index += 1; space()
                if index < bytes.count, bytes[index] == UInt8(ascii: "]") { index += 1; return }
                while true {
                    try value(depth + 1); space()
                    guard index < bytes.count else { throw fail("方括号没有闭合") }
                    if bytes[index] == UInt8(ascii: ",") { index += 1; continue }
                    guard bytes[index] == UInt8(ascii: "]") else { throw fail("缺少逗号或右方括号") }
                    index += 1; return
                }
            case UInt8(ascii: "\""): try string()
            case UInt8(ascii: "t"): try word("true")
            case UInt8(ascii: "f"): try word("false")
            case UInt8(ascii: "n"): try word("null")
            default: try number()
            }
        }
        mutating func word(_ text: String) throws {
            guard bytes[index...].starts(with: text.utf8) else { throw fail("不认识的值") }
            index += text.utf8.count
        }
        mutating func string() throws {
            index += 1
            while index < bytes.count {
                switch bytes[index] {
                case UInt8(ascii: "\""): index += 1; return
                case UInt8(ascii: "\\"):
                    index += 1
                    guard index < bytes.count, "\"\\/bfnrtu".utf8.contains(bytes[index]) else { throw fail("字符串里的转义不正确") }
                    if bytes[index] == UInt8(ascii: "u") {
                        guard index + 4 < bytes.count, bytes[(index + 1)...(index + 4)].allSatisfy({ Character(UnicodeScalar($0)).isHexDigit }) else { throw fail("\\u 后面应该是四位十六进制") }
                        index += 4
                    }
                    index += 1
                case 0..<32: throw fail("字符串没有闭合，或含有未转义的换行")
                default: index += 1
                }
            }
            throw fail("字符串没有闭合")
        }
        mutating func number() throws {
            let start = index
            func digits() -> Bool { index < bytes.count && (48...57).contains(bytes[index]) }
            if index < bytes.count, bytes[index] == UInt8(ascii: "-") { index += 1 }
            guard digits() else { index = start; throw fail("不认识的值") }
            if bytes[index] == 48 { index += 1 } else { while digits() { index += 1 } }
            if index < bytes.count, bytes[index] == UInt8(ascii: ".") { index += 1; guard digits() else { throw fail("小数点后面缺少数字") }; while digits() { index += 1 } }
            if index < bytes.count, bytes[index] | 32 == UInt8(ascii: "e") {
                index += 1
                if index < bytes.count, bytes[index] == UInt8(ascii: "+") || bytes[index] == UInt8(ascii: "-") { index += 1 }
                guard digits() else { throw fail("指数缺少数字") }
                while digits() { index += 1 }
            }
        }
    }
}
