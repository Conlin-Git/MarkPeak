import Foundation

/// 日程和名片文件共用的行格式：名称;参数=值:内容，长行会折成多行
struct ContentLine: Sendable {
    var group: String?
    var name: String
    var params: [String: [String]] = [:]
    var raw: String

    /// 去掉转义后的内容
    var text: String { Self.unescape(raw) }

    /// 按没有转义的分隔符切开，如姓名和地址的各个部分
    func parts(_ separator: Character = ";") -> [String] {
        var parts = [""], escaped = false
        for character in raw {
            if character == separator, !escaped { parts.append(""); continue }
            parts[parts.count - 1].append(character)
            escaped = character == "\\" && !escaped
        }
        return parts.map(Self.unescape)
    }

    private static func unescape(_ text: String) -> String {
        guard text.contains("\\") else { return text }
        var result = "", escaped = false
        for character in text {
            if escaped {
                result.append(character == "n" || character == "N" ? "\n" : character)
                escaped = false
            } else if character == "\\" { escaped = true } else { result.append(character) }
        }
        return result
    }

    static func parse(_ data: Data) -> [ContentLine] {
        var data = data
        if data.starts(with: [0xFF, 0xFE]) || data.starts(with: [0xFE, 0xFF]) { data = String(data: data, encoding: .utf16).map { Data($0.utf8) } ?? data }
        return MIMEText.string(unfold(data)).split(separator: "\n", omittingEmptySubsequences: true).compactMap { ContentLine(String($0)) }
    }

    /// 在字节上接回折行：有的软件会从一个汉字中间折断，先转成文字就乱了
    private static func unfold(_ data: Data) -> Data {
        var result = Data(capacity: data.count)
        var quoted = false, base64 = false
        for var line in data.split(separator: 10, omittingEmptySubsequences: false) {
            if line.last == 13 { line = line.dropLast() }
            if !result.isEmpty {
                if quoted, result.last == 61 {
                    // 名片 2.1 的 quoted-printable 用行尾等号续行，不缩进
                    result.removeLast()
                    result += line.first == 32 || line.first == 9 ? line.dropFirst() : line
                    continue
                }
                if line.first == 32 || line.first == 9 { result += line.dropFirst(); continue }
                if base64, !line.isEmpty, !line.contains(58) { result += line; continue }
                result.append(10)
            }
            let head = String(decoding: line.prefix { $0 != 58 }, as: UTF8.self).uppercased()
            quoted = head.contains("QUOTED-PRINTABLE")
            base64 = head.contains("BASE64")
            result += line
        }
        return result
    }

    init?(_ line: String) {
        // 参数值可以加引号，引号里的冒号和分号不算分隔
        var fields = [""], quoted = false, value: Substring?
        for index in line.indices {
            let character = line[index]
            if character == "\"" { quoted.toggle() } else if character == ":", !quoted { value = line[line.index(after: index)...]; break } else if character == ";", !quoted { fields.append("") } else { fields[fields.count - 1].append(character == "," && !quoted ? "\u{0}" : character) }
        }
        guard let value else { return nil }
        let path = fields[0].split(separator: ".")
        guard let last = path.last else { return nil }
        name = last.uppercased()
        group = path.count > 1 ? path[0].lowercased() : nil
        for field in fields.dropFirst() where !field.isEmpty {
            let pair = field.split(separator: "=", maxSplits: 1).map(String.init)
            // 名片 2.1 直接写 CELL、BASE64，没有参数名
            let bare = pair.count == 1
            let key = !bare ? pair[0].uppercased() : ["QUOTED-PRINTABLE", "BASE64", "8BIT", "7BIT"].contains(field.uppercased()) ? "ENCODING" : "TYPE"
            params[key, default: []] += (bare ? field : pair[1]).split(separator: "\u{0}").map { $0.replacingOccurrences(of: "^n", with: "\n").replacingOccurrences(of: "^'", with: "\"").replacingOccurrences(of: "^^", with: "^") }
        }
        raw = String(value)
        if params["ENCODING"]?.first?.uppercased() == "QUOTED-PRINTABLE" {
            raw = MIMEText.string(MIMEText.quotedPrintable(Data(raw.utf8)), charset: params["CHARSET"]?.first)
        }
    }
}
