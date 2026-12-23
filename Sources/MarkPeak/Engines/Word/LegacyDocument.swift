import AppKit

/// 旧格式（doc、rtf、rtfd）：系统能读，转成网页显示
enum LegacyDocument {
    struct Content: Sendable {
        var html: String
        /// 正文里的图片，网页按 data-picture 的序号来取
        var images: [(data: Data, mime: String)] = []
    }

    /// 读不了、有密码或没有文字时返回 nil，交给系统预览
    static func read(_ url: URL) -> Content? {
        guard let type = type(of: url) else { return nil }
        guard let text = try? NSMutableAttributedString(url: url, options: [.documentType: type], documentAttributes: nil), text.length > 0 else { return nil }
        var content = Content(html: "")
        // 转网页时系统会丢掉图片，先换成记号，转完再放回去
        let mark = "picture-\(UUID().uuidString)-"
        text.enumerateAttribute(.attachment, in: NSRange(location: 0, length: text.length), options: .reverse) { value, range, _ in
            guard let attachment = value as? NSTextAttachment else { return }
            let data = attachment.fileWrapper?.regularFileContents ?? attachment.contents
            guard let data, let picture = picture(data) else { text.deleteCharacters(in: range); return }
            text.replaceCharacters(in: range, with: "\(mark)\(content.images.count);")
            content.images.append(picture)
        }
        guard let data = try? text.data(from: NSRange(location: 0, length: text.length), documentAttributes: [.documentType: NSAttributedString.DocumentType.html, .characterEncoding: String.Encoding.utf8.rawValue]) else { return nil }
        content.html = String(decoding: data, as: UTF8.self).replacingOccurrences(of: "\(mark)(\\d+);", with: "<img data-picture=\"$1\">", options: .regularExpression)
        return content
    }

    /// 网页能直接显示的原样给，其余（TIFF、PICT 等）转成 PNG
    private static func picture(_ data: Data) -> (Data, String)? {
        if data.starts(with: [0x89, 0x50, 0x4e, 0x47]) { return (data, "image/png") }
        if data.starts(with: [0xff, 0xd8, 0xff]) { return (data, "image/jpeg") }
        if data.starts(with: Array("GIF8".utf8)) { return (data, "image/gif") }
        guard let tiff = NSImage(data: data)?.tiffRepresentation, let png = NSBitmapImageRep(data: tiff)?.representation(using: .png, properties: [:]) else { return nil }
        return (png, "image/png")
    }

    /// 按文件头判断：扩展名是 .doc 的文件里常见 RTF 和网页
    static func type(of url: URL) -> NSAttributedString.DocumentType? {
        if url.pathExtension.lowercased() == "rtfd" { return .rtfd }
        let head = FileKindRouter.head(of: url, count: 1024)
        if head.starts(with: Array("{\\rtf".utf8)) { return .rtf }
        guard head.starts(with: [0xd0, 0xcf, 0x11, 0xe0]) else { return nil }
        // 正文头通常在第一个扇区，其中的加密标记为真时系统会读出乱码
        if head.count > 524, head[512] == 0xec, head[513] == 0xa5, head[523] & 1 != 0 { return nil }
        return .docFormat
    }
}
