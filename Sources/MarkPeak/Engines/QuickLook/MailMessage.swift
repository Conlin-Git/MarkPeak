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
