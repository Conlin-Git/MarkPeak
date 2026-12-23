import Foundation
import UniformTypeIdentifiers

/// 一封 .eml 邮件
struct MailMessage: Sendable {
    struct Attachment: Identifiable, Sendable {
        let id: Int
        let name: String
        let size: Int
        let part: MIMEPart
    }

    var subject = ""
    var from = "", to = "", cc = ""
    var date = ""
    var text: String?
    /// 正文里的 cid: 图片换成了 cid/<编号>，由 images 提供
    var html: String?
    var images: [Int: MIMEPart] = [:]
    var attachments: [Attachment] = []
    /// 正文引用了网上的图片，打开时不会加载
    var hasRemoteImages = false

    init?(_ data: Data) {
        let root = MIMEPart(data)
        guard ["from", "to", "subject", "date", "received", "content-type"].contains(where: { root.headers[$0] != nil }) else { return nil }
        subject = MIMEText.words(root.headers["subject"] ?? "")
        from = Self.people(root.headers["from"])
        to = Self.people(root.headers["to"])
        cc = Self.people(root.headers["cc"])
        date = root.headers["date"].map(Self.localDate) ?? ""

        var body = Body()
        body.collect(root, alternative: false)
        text = body.text.isEmpty ? nil : body.text.joined(separator: "\n\n")
        var used: Set<Int> = []
        if body.hasHTML {
            var source = body.html.joined(separator: "\n")
            for (index, part) in body.files.enumerated() {
                guard let id = part.headers["content-id"]?.trimmingCharacters(in: CharacterSet(charactersIn: "<> \t")), !id.isEmpty else { continue }
                var found = false
                for form in Set([id, id.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? id]) where source.range(of: "cid:" + form, options: .caseInsensitive) != nil {
                    source = source.replacingOccurrences(of: "cid:" + form, with: "cid/\(index)", options: .caseInsensitive)
                    found = true
                }
                if found, part.type.hasPrefix("image/") { images[index] = part; used.insert(index) }
            }
            html = source
            hasRemoteImages = source.range(of: #"(src|background)\s*=\s*["']?\s*(https?:)?//|url\(\s*["']?\s*(https?:)?//"#, options: [.regularExpression, .caseInsensitive]) != nil
        }
        attachments = body.files.enumerated().filter { !used.contains($0.offset) }.map { index, part in
            Attachment(id: index, name: part.fileName ?? part.defaultName(index + 1), size: part.decoded.count, part: part)
        }
    }

    static func open(_ url: URL) -> MailMessage? { (try? Data(contentsOf: url, options: .mappedIfSafe)).flatMap(MailMessage.init) }

    /// 按 multipart 的结构分出正文和附件
    private struct Body {
        var text: [String] = []
        var html: [String] = []
        var hasHTML = false
        var files: [MIMEPart] = []

        mutating func collect(_ part: MIMEPart, alternative: Bool) {
            if part.type.hasPrefix("multipart/"), !part.children.isEmpty {
                for child in part.children { collect(child, alternative: part.type == "multipart/alternative" || alternative && part.type != "multipart/mixed") }
            } else if part.isAttachment || !["text/plain", "text/html"].contains(part.type) {
                files.append(part)
            } else if part.type == "text/html" {
                hasHTML = true
                html.append(part.text)
            } else {
                text.append(part.text)
                // 与 HTML 并列的纯文本（如邮件列表的落款）也要在 HTML 里出现；二选一的那份不用
                if !alternative { html.append("<div style=\"white-space:pre-wrap\">\(MailMessage.escape(part.text))</div>") }
            }
        }
    }

    static func escape(_ text: String) -> String {
        text.replacingOccurrences(of: "&", with: "&amp;").replacingOccurrences(of: "<", with: "&lt;").replacingOccurrences(of: ">", with: "&gt;")
    }

    /// 收发件人：先按逗号分开再解码，名字里可能编码着逗号。地址始终显示，便于识别冒名邮件
    static func people(_ header: String?) -> String {
        var items = [""], quoted = false, angle = false
        for character in header ?? "" {
            switch character {
            case "\"": quoted.toggle()
            case "<" where !quoted: angle = true
            case ">" where !quoted: angle = false
            case "," where !quoted && !angle: items.append(""); continue
            default: break
            }
            items[items.count - 1].append(character)
        }
        return items.map { item in
            let item = item.trimmingCharacters(in: .whitespaces)
            guard let open = item.lastIndex(of: "<") else { return MIMEText.words(item) }
            let name = MIMEText.words(item[..<open].trimmingCharacters(in: CharacterSet(charactersIn: "\" \t"))).replacingOccurrences(of: "\\\"", with: "\"")
            let address = item[open...].trimmingCharacters(in: CharacterSet(charactersIn: "<> "))
            return name.isEmpty || name == address ? address : "\(name) <\(address)>"
        }.filter { !$0.isEmpty }.joined(separator: "，")
    }

    static func localDate(_ header: String) -> String {
        let clean = header.replacingOccurrences(of: #"\([^)]*\)|^\s*[A-Za-z]{3,9}\s*,"#, with: "", options: .regularExpression).split(whereSeparator: \.isWhitespace).joined(separator: " ")
        let parser = DateFormatter()
        parser.locale = Locale(identifier: "en_US_POSIX")
        for format in ["d MMM yyyy HH:mm:ss Z", "d MMM yyyy HH:mm Z", "d MMM yyyy HH:mm:ss zzz", "d MMM yyyy HH:mm:ss"] {
            parser.dateFormat = format
            guard let date = parser.date(from: clean) else { continue }
            let shown = DateFormatter()
            shown.locale = Locale(identifier: "zh_CN")
            shown.dateFormat = "yyyy年M月d日 EEE HH:mm"
            return shown.string(from: date)
        }
        return header
    }
}

/// 邮件里的一段。附件只留原始数据的切片，用到时再解码
struct MIMEPart: Sendable {
    private(set) var headers: [String: String] = [:]
    private(set) var type = "text/plain"
    private var params: [String: String] = [:]
    private var disposition: (kind: String, params: [String: String]) = ("", [:])
    private(set) var children: [MIMEPart] = []
    private let body: Data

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
