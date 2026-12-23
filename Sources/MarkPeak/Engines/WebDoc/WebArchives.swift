import Foundation

/// webarchive 和 mhtml 里的网页：所有内容按原来的网址存着。
/// 显示时换成本地地址，路径里保留原网址的结构，网页和样式表里的相对路径不用改就能对上
struct SavedPage: Sendable {
    struct Resource: Sendable { let data: Data; let mime: String; let charset: String? }

    /// 首页的路径，形如 https/example.com/a/index.html
    let main: String
    private var resources: [String: Resource] = [:]
    /// 去掉查询参数后的路径 → 完整路径
    private var plain: [String: String] = [:]
    private let origin: String

    private init(main: String) {
        self.main = main
        origin = main.split(separator: "/", omittingEmptySubsequences: false).prefix(2).joined(separator: "/")
    }

    private mutating func add(_ key: String, _ resource: Resource) {
        if resources[key] == nil { resources[key] = resource }
        let bare = String(key.prefix { $0 != "?" })
        if plain[bare] == nil { plain[bare] = key }
    }

    /// 网址 → 路径。cid: 是 mhtml 里按编号引用的部分
    static func key(_ address: String) -> String? {
        let address = String(address.prefix { $0 != "#" })
        if address.lowercased().hasPrefix("cid:") { return "cid/" + (String(address.dropFirst(4)).removingPercentEncoding ?? String(address.dropFirst(4))) }
        guard let range = address.range(of: "://") else { return nil }
        let rest = address[range.upperBound...], host = rest.prefix { $0 != "/" && $0 != "?" }, path = rest.dropFirst(host.count)
        let decoded = String(path).removingPercentEncoding ?? String(path)
        return address[..<range.lowerBound].lowercased() + "/" + (host.isEmpty ? "-" : host.lowercased()) + (path.isEmpty ? "/" : path.first == "/" ? decoded : "/" + decoded)
    }

    /// 路径 → 原网址，点链接时交给浏览器
    func address(_ path: String) -> String? {
        let full = path.hasPrefix("http/") || path.hasPrefix("https/") ? path : origin + "/" + path
        // 只认网页地址，httpx: 之类会打开别的应用
        guard let slash = full.firstIndex(of: "/"), ["http", "https"].contains(full[..<slash]) else { return nil }
        return full[..<slash] + "://" + full[full.index(after: slash)...]
    }

    private func find(_ path: String) -> Resource? {
        for candidate in [path, origin + "/" + path] {
            if let found = resources[candidate] ?? plain[candidate].flatMap({ resources[$0] }) { return found }
        }
        return nil
    }

    func contains(_ path: String) -> Bool { find(path) != nil }

    /// 取一个资源。网页和样式表里的绝对网址改成本地路径
    func content(_ path: String, token: String) -> (data: Data, mime: String)? {
        guard let resource = find(path) else { return nil }
        guard ["text/html", "application/xhtml+xml", "text/css", "image/svg+xml"].contains(resource.mime) else { return (resource.data, resource.mime) }
        var text = Self.decode(resource)
        text = rewrite(text, token: token)
        return (Data(text.utf8), resource.mime + "; charset=utf-8")
    }

    private static func decode(_ resource: Resource) -> String {
        var name = resource.charset
        if name == nil {
            // 没写编码时看网页自己的声明
            let head = String(decoding: resource.data.prefix(2_048), as: UTF8.self)
            if let range = head.range(of: #"charset\s*=\s*["']?[\w-]+"#, options: [.regularExpression, .caseInsensitive]) {
                name = head[range].split(whereSeparator: { "=\"' ".contains($0) }).last.map(String.init)
            }
        }
        if let name {
            let encoding = CFStringConvertIANACharSetNameToEncoding(name as CFString)
            if encoding != kCFStringEncodingInvalidId, let text = String(data: resource.data, encoding: .init(rawValue: CFStringConvertEncodingToNSStringEncoding(encoding))) { return text }
        }
        return String(data: resource.data, encoding: .utf8) ?? String(data: resource.data, encoding: EditableTextDocument.chinese) ?? String(decoding: resource.data, as: UTF8.self)
    }

    private static let addresses = try! NSRegularExpression(pattern: #"(?:(?:https?|file|cid):|(?<=["'(=\s,]))//[^\s"'<>()\\]+|cid:[^\s"'<>()\\]+"#, options: .caseInsensitive)
    /// 存档里的安全策略只认原来的网站，会挡住本地地址
    private static let policies = try! NSRegularExpression(pattern: #"<meta[^>]+http-equiv\s*=\s*["']?(?:content-security-policy|refresh)\b[^>]*>"#, options: .caseInsensitive)

    private func rewrite(_ text: String, token: String) -> String {
        let text = Self.policies.stringByReplacingMatches(in: text, range: NSRange(location: 0, length: (text as NSString).length), withTemplate: "")
        let source = text as NSString
        var output = "", last = 0
        let scheme = origin.split(separator: "/").first.map(String.init) ?? "https"
        for match in Self.addresses.matches(in: text, range: NSRange(location: 0, length: source.length)) {
            let raw = source.substring(with: match.range).replacingOccurrences(of: "&amp;", with: "&")
            // 只换存档里有的，其余留着：链接要能在浏览器打开，图片等会被拦下
            guard let key = Self.key(raw.hasPrefix("//") ? scheme + ":" + raw : raw), resources[key] != nil || plain[key] != nil else { continue }
            output += source.substring(with: NSRange(location: last, length: match.range.location - last))
            let fragment = raw.firstIndex(of: "#").map { String(raw[$0...]) } ?? ""
            output += FileSchemeHandler.url(token, key).absoluteString + fragment
            last = NSMaxRange(match.range)
        }
        return output + source.substring(from: last)
    }

    // MARK: webarchive

    init?(webArchive data: Data) {
        guard let archive = (try? PropertyListSerialization.propertyList(from: data, format: nil)) as? [String: Any],
              let page = archive["WebMainResource"] as? [String: Any], let address = page["WebResourceURL"] as? String, page["WebResourceData"] is Data else { return nil }
        self.init(main: Self.key(address) ?? "https/saved.local/index.html")
        func collect(_ archive: [String: Any], depth: Int) {
            guard depth < 8 else { return }
            for item in ([archive["WebMainResource"]] + (archive["WebSubresources"] as? [Any] ?? [])).compactMap({ $0 as? [String: Any] }) {
                guard let data = item["WebResourceData"] as? Data, let address = item["WebResourceURL"] as? String, let key = depth == 0 && address == (page["WebResourceURL"] as? String) ? main : Self.key(address) else { continue }
                add(key, Resource(data: data, mime: (item["WebResourceMIMEType"] as? String ?? "application/octet-stream").lowercased(), charset: item["WebResourceTextEncodingName"] as? String))
            }
            for frame in archive["WebSubframeArchives"] as? [[String: Any]] ?? [] { collect(frame, depth: depth + 1) }
        }
        collect(archive, depth: 0)
    }

    // MARK: mhtml

    init?(mhtml data: Data) {
        let parts = MIMEPart(data.drop { $0 == 10 || $0 == 13 }).leaves
        guard let page = parts.firstIndex(where: { ["text/html", "application/xhtml+xml"].contains($0.type) }) else { return nil }
        func address(_ part: MIMEPart) -> String? { part.headers["content-location"]?.components(separatedBy: .whitespacesAndNewlines).joined() }
        let location = address(parts[page]).flatMap { $0.contains("://") ? $0 : nil } ?? "https://saved.local/index.html"
        self.init(main: Self.key(location) ?? "https/saved.local/index.html")
        let base = URL(string: location)
        for (index, part) in parts.enumerated() {
            let resource = Resource(data: part.decoded, mime: part.type, charset: part.charset)
            if index == page { add(main, resource) }
            if let id = part.contentID { add("cid/" + id, resource) }
            if let place = address(part) {
                let absolute = place.contains(":") ? place : URL(string: place, relativeTo: base)?.absoluteString
                if let key = absolute.flatMap(Self.key) { add(key, resource) }
            }
        }
    }
}
