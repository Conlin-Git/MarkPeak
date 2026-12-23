import Foundation
import UniformTypeIdentifiers

/// 邮件、名片、日程和网页存档共用的编码处理
enum MIMEText {
    static func encoding(_ charset: String) -> String.Encoding? {
        switch charset.lowercased() {
        // 声明成 ASCII 或没说清的常常带着中文，交给自动识别
        case "", "us-ascii", "ascii", "unknown-8bit", "x-unknown", "default_charset": return nil
        case "gb2312", "gbk", "x-gbk", "cp936", "gb18030", "gb_2312-80": return EditableTextDocument.chinese
        case let name:
            let value = CFStringConvertIANACharSetNameToEncoding(name as CFString)
            return value == kCFStringEncodingInvalidId ? nil : String.Encoding(rawValue: CFStringConvertEncodingToNSStringEncoding(value))
        }
    }

    static func string(_ data: Data, charset: String? = nil) -> String {
        guard !data.isEmpty else { return "" }
        let declared = charset.flatMap(encoding)
        for encoding in [declared, .utf8, declared == nil ? EditableTextDocument.chinese : nil].compactMap({ $0 }) {
            if let text = String(data: data, encoding: encoding) { return text.hasPrefix("\u{FEFF}") ? String(text.dropFirst()) : text }
        }
        // 个别坏字节不影响其余文字
        var text: NSString?
        let options: [StringEncodingDetectionOptionsKey: Any] = [.suggestedEncodingsKey: [(declared ?? .utf8).rawValue], .useOnlySuggestedEncodingsKey: true, .allowLossyKey: true]
        _ = NSString.stringEncoding(for: data, encodingOptions: options, convertedString: &text, usedLossyConversion: nil)
        return text as String? ?? String(decoding: data, as: UTF8.self)
    }

    /// 跳过换行和杂字符，缺少补位的也能解
    static func base64(_ data: Data) -> Data {
        var result = [UInt8]()
        result.reserveCapacity(data.count / 4 * 3)
        var buffer: UInt32 = 0, bits = 0
        for byte in [UInt8](data) {
            let value: UInt32
            switch byte {
            case 65...90: value = UInt32(byte) - 65
            case 97...122: value = UInt32(byte) - 71
            case 48...57: value = UInt32(byte) + 4
            case 43, 45: value = 62
            case 47, 95: value = 63
            case 61: (buffer, bits) = (0, 0); continue
            default: continue
            }
            buffer = buffer << 6 | value
            bits += 6
            if bits >= 8 {
                bits -= 8
                result.append(UInt8(truncatingIfNeeded: buffer >> UInt32(bits)))
            }
        }
        return Data(result)
    }

    static func quotedPrintable(_ data: Data, header: Bool = false) -> Data {
        let bytes = [UInt8](data)
        var result = Data(capacity: bytes.count)
        var index = 0
        func hex(_ byte: UInt8) -> UInt8? { Character(UnicodeScalar(byte)).hexDigitValue.map(UInt8.init) }
        while index < bytes.count {
            let byte = bytes[index]
            index += 1
            if header, byte == 95 { result.append(32); continue }
            guard byte == 61 else { result.append(byte); continue }
            if index + 1 < bytes.count, let high = hex(bytes[index]), let low = hex(bytes[index + 1]) {
                result.append(high << 4 | low)
                index += 2
                continue
            }
            // 行尾的等号表示下一行接着写
            var end = index
            while end < bytes.count, [9, 13, 32].contains(bytes[end]) { end += 1 }
            if end == bytes.count || bytes[end] == 10 { index = min(bytes.count, end + 1) } else { result.append(byte) }
        }
        return result
    }

    private static let word = try! NSRegularExpression(pattern: #"=\?([^?\s]+)\?([bBqQ])\?([^?]*)\?="#)

    /// RFC 2047 编码词。相邻的两段可能把一个汉字拆开，同一编码的先接成一段再解
    static func words(_ text: String) -> String {
        let source = text as NSString
        var result = "", pending = Data(), charset = "", end = 0
        func flush() {
            result += string(pending, charset: charset)
            pending = Data()
        }
        for match in word.matches(in: text, range: NSRange(location: 0, length: source.length)) {
            let gap = source.substring(with: NSRange(location: end, length: match.range.location - end))
            let name = source.substring(with: match.range(at: 1)).components(separatedBy: "*")[0].lowercased()
            let joined = end > 0 && gap.allSatisfy(\.isWhitespace)
            if !joined || name != charset { flush() }
            if !joined { result += gap }
            charset = name
            let body = Data(source.substring(with: match.range(at: 3)).utf8)
            pending += source.substring(with: match.range(at: 2)).lowercased() == "b" ? base64(body) : quotedPrintable(body, header: true)
            end = NSMaxRange(match.range)
        }
        flush()
        return result + source.substring(from: end)
    }
}

/// 邮件和网页存档（mhtml）里的一段。附件只留原始数据的切片，用到时再解码
struct MIMEPart: Sendable {
    private(set) var headers: [String: String] = [:]
    private(set) var type = "text/plain"
    private var params: [String: String] = [:]
    private var disposition: (kind: String, params: [String: String]) = ("", [:])
    private(set) var children: [MIMEPart] = []
    private let body: Data

    var charset: String? { params["charset"] }
    var contentID: String? { headers["content-id"]?.trimmingCharacters(in: CharacterSet(charactersIn: "<> \t")) }
    /// 去掉各层 multipart，只留有内容的段
    var leaves: [MIMEPart] { children.isEmpty ? [self] : children.flatMap(\.leaves) }

    init(_ data: Data, depth: Int = 0) {
        // 头和正文以第一个空行分开
        var start = data.startIndex, lines: [Data] = []
        while start < data.endIndex {
            let end = data[start...].firstIndex(of: 10) ?? data.endIndex
            var line = data[start..<end]
            if line.last == 13 { line = line.dropLast() }
            start = min(data.endIndex, end + 1)
            if line.isEmpty { break }
            if line.first == 32 || line.first == 9, !lines.isEmpty { lines[lines.count - 1] += [32] + line.drop { $0 == 32 || $0 == 9 } } else { lines.append(Data(line)) }
        }
        body = data[start...]
        for line in lines {
            guard let colon = line.firstIndex(of: 58) else { continue }
            let name = String(decoding: line[..<colon], as: UTF8.self).lowercased()
            if headers[name] == nil { headers[name] = MIMEText.string(line[(colon + 1)...]).trimmingCharacters(in: .whitespaces) }
        }
        if let value = headers["content-type"] {
            let (kind, params) = Self.fields(value)
            if kind.contains("/") { type = kind }
            self.params = params
        }
        if let value = headers["content-disposition"] { disposition = Self.fields(value) }
        if type.hasPrefix("multipart/"), depth < 30, let boundary = params["boundary"], !boundary.isEmpty {
            children = Self.split(body, boundary).map { MIMEPart($0, depth: depth + 1) }
        }
    }

    var isAttachment: Bool { disposition.kind == "attachment" || fileName != nil }

    var fileName: String? {
        guard let name = disposition.params["filename"] ?? params["name"] else { return nil }
        return MIMEText.words(name)
    }

    func defaultName(_ number: Int) -> String {
        switch type {
        case "message/rfc822": return (MIMEPart(body).headers["subject"].map(MIMEText.words) ?? "邮件 \(number)") + ".eml"
        case "text/calendar": return "日程邀请.ics"
        default:
            return ["附件 \(number)", UTType(mimeType: type)?.preferredFilenameExtension].compactMap { $0 }.joined(separator: ".")
        }
    }

    var decoded: Data {
        switch headers["content-transfer-encoding"]?.lowercased().trimmingCharacters(in: .whitespaces) {
        case "base64": return MIMEText.base64(body)
        case "quoted-printable": return MIMEText.quotedPrintable(body)
        default: return Data(body)
        }
    }

    var text: String {
        let data = decoded
        var charset = params["charset"]
        if charset == nil, type == "text/html" {
            let head = String(decoding: data.prefix(2048), as: UTF8.self)
            charset = head.range(of: #"charset\s*=\s*["']?[\w-]+"#, options: [.regularExpression, .caseInsensitive]).map { head[$0].components(separatedBy: CharacterSet(charactersIn: "=\"' ")).last ?? "" }
        }
        return MIMEText.string(data, charset: charset).replacingOccurrences(of: "\r\n", with: "\n")
    }

    private static func split(_ data: Data, _ boundary: String) -> [Data] {
        let mark = Data("--\(boundary)".utf8)
        var parts: [Data] = [], start: Data.Index?, from = data.startIndex
        while let found = data.range(of: mark, in: from..<data.endIndex) {
            from = found.upperBound
            guard found.lowerBound == data.startIndex || data[found.lowerBound - 1] == 10 else { continue }
            let tail = data[from...].prefix(2)
            let last = tail.elementsEqual([45, 45])
            // 另一个更长的分隔符恰好以它开头时不算
            guard last || tail.isEmpty || [10, 13, 32, 9].contains(tail.first!) else { continue }
            if let start {
                var end = found.lowerBound - 1
                if end > start, data[end - 1] == 13 { end -= 1 }
                parts.append(data[start..<max(start, end)])
            }
            if last { return parts }
            start = data[from...].firstIndex(of: 10).map { $0 + 1 } ?? data.endIndex
        }
        if let start { parts.append(data[start...]) } // 邮件被截断，没有结束标记
        return parts
    }

    /// 「类型; 参数=值」，含 RFC 2231 的分段和编码参数
    private static func fields(_ header: String) -> (kind: String, params: [String: String]) {
        var items = [""], quoted = false
        for character in header {
            if character == "\"" { quoted.toggle() }
            if character == ";", !quoted { items.append("") } else { items[items.count - 1].append(character) }
        }
        var params: [String: String] = [:], pieces: [String: [Int: (value: String, encoded: Bool)]] = [:]
        for item in items.dropFirst() {
            guard let equal = item.firstIndex(of: "=") else { continue }
            let key = item[..<equal].trimmingCharacters(in: .whitespaces).lowercased()
            let value = item[item.index(after: equal)...].trimmingCharacters(in: .whitespaces).trimmingCharacters(in: CharacterSet(charactersIn: "\""))
            let names = key.split(separator: "*", omittingEmptySubsequences: false)
            guard names.count > 1 else { if params[key] == nil { params[key] = value }; continue }
            pieces[String(names[0]), default: [:]][Int(names[1]) ?? 0] = (value, key.hasSuffix("*"))
        }
        for (key, parts) in pieces {
            var data = Data(), charset: String?
            for (index, part) in parts.sorted(by: { $0.key < $1.key }) {
                var value = part.value
                if index == 0, part.encoded, value.filter({ $0 == "'" }).count >= 2 {
                    let head = value.split(separator: "'", maxSplits: 2, omittingEmptySubsequences: false)
                    (charset, value) = (String(head[0]), String(head[2]))
                }
                data += part.encoded ? percentDecoded(value) : Data(value.utf8)
            }
            params[key] = MIMEText.string(data, charset: charset)
        }
        return (items[0].trimmingCharacters(in: .whitespaces).lowercased(), params)
    }

    private static func percentDecoded(_ text: String) -> Data { MIMEText.quotedPrintable(Data(text.replacingOccurrences(of: "=", with: "=3D").replacingOccurrences(of: "%", with: "=").utf8)) }
}
