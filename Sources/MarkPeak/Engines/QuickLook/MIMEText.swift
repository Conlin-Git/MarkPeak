import Foundation

/// 邮件、名片、日程共用的编码处理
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
