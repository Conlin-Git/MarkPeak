import Foundation

/// 电子书：读目录和章节顺序，正文按需从 zip 里取
final class EpubBook: Sendable {
    struct Entry: Sendable, Identifiable, Equatable {
        let id: Int
        let title: String
        let depth: Int
        /// 对应的章节，nil 表示只是分组标题
        let chapter: Int?
        let fragment: String
    }
    enum Problem: LocalizedError {
        case damaged, protected
        var errorDescription: String? { self == .protected ? "这本电子书有版权保护，只能在购买它的应用里阅读。" : "电子书已损坏，或不是标准的 EPUB。" }
    }

    let title: String
    let author: String
    /// 每一章在书里的路径
    let chapters: [String]
    let contents: [Entry]
    private let zip: ZipFile
    private let items: [String: ZipFile.Item]
    private let types: [String: String]

    init(_ url: URL) throws {
        guard let zip = ZipFile(url) else { throw Problem.damaged }
        let items = Dictionary(zip.items.map { (String(data: $0.name, encoding: .utf8) ?? String(data: $0.name, encoding: EditableTextDocument.chinese) ?? "", $0) }, uniquingKeysWith: { first, _ in first })
        (self.zip, self.items) = (zip, items)
        func read(_ path: String) -> Data? { Self.item(path, items).flatMap { zip.read($0) } }

        guard let container = read("META-INF/container.xml").flatMap(Self.xml),
              let root = Self.nodes(container, "rootfile").first?.attribute(forName: "full-path")?.stringValue,
              let package = read(root).flatMap(Self.xml) else { throw Problem.damaged }
        let base = (root as NSString).deletingLastPathComponent
        func text(_ name: String) -> String { Self.nodes(package, name).first?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines) ?? "" }
        (title, author) = (text("title"), Self.nodes(package, "creator").compactMap(\.stringValue).joined(separator: "、"))

        var manifest: [String: (path: String, type: String, properties: String)] = [:]
        for node in Self.nodes(package, "item") {
            guard let id = node.attribute(forName: "id")?.stringValue, let href = node.attribute(forName: "href")?.stringValue else { continue }
            manifest[id] = (Self.resolve(href, base: base).path, node.attribute(forName: "media-type")?.stringValue ?? "", node.attribute(forName: "properties")?.stringValue ?? "")
        }
        types = Dictionary(manifest.values.map { ($0.path, $0.type) }, uniquingKeysWith: { first, _ in first })
        let chapters = Self.nodes(package, "itemref").compactMap { $0.attribute(forName: "idref")?.stringValue.flatMap { manifest[$0]?.path } }.filter { Self.item($0, items) != nil }
        guard !chapters.isEmpty else { throw Problem.damaged }
        // 字体混淆也写在这个文件里，正文被加密才是真的有版权保护
        if let rights = read("META-INF/encryption.xml").flatMap(Self.xml) {
            let locked = Set(Self.nodes(rights, "CipherReference").compactMap { $0.attribute(forName: "URI")?.stringValue?.removingPercentEncoding })
            if chapters.contains(where: locked.contains) { throw Problem.protected }
        }
        self.chapters = chapters

        // EPUB 3 用 nav，EPUB 2 用 ncx
        let places = Dictionary(chapters.enumerated().map { ($1, $0) }, uniquingKeysWith: { first, _ in first })
        var found: [Entry] = []
        func add(_ title: String, _ href: String?, base: String, depth: Int) {
            let target = href.map { Self.resolve($0, base: base) }
            let clean = title.split(whereSeparator: \.isWhitespace).joined(separator: " ")
            if !clean.isEmpty { found.append(Entry(id: found.count, title: clean, depth: depth, chapter: target.flatMap { places[$0.path] }, fragment: target?.fragment ?? "")) }
        }
        if let nav = manifest.values.first(where: { $0.properties.split(separator: " ").contains("nav") }), let page = read(nav.path).flatMap(Self.xml) {
            let folder = (nav.path as NSString).deletingLastPathComponent
            func list(_ node: XMLElement, _ depth: Int) {
                for item in Self.children(node, "li") {
                    guard depth < 12 else { return }
                    let label = Self.children(item, "a").first ?? Self.children(item, "span").first
                    if let label { add(label.stringValue ?? "", label.attribute(forName: "href")?.stringValue, base: folder, depth: depth) }
                    Self.children(item, "ol").forEach { list($0, depth + 1) }
                }
            }
            let navs = Self.nodes(page, "nav")
            let toc = navs.first { $0.attributes?.contains { $0.localName == "type" && $0.stringValue == "toc" } == true } ?? navs.first
            toc.map { Self.children($0, "ol").forEach { list($0, 0) } }
        }
        if found.isEmpty, let ncx = manifest.values.first(where: { $0.type == "application/x-dtbncx+xml" }), let page = read(ncx.path).flatMap(Self.xml) {
            let folder = (ncx.path as NSString).deletingLastPathComponent
            func points(_ node: XMLElement, _ depth: Int) {
                for point in Self.children(node, "navPoint") where depth < 12 {
                    let label = Self.children(point, "navLabel").first.flatMap { Self.children($0, "text").first?.stringValue } ?? ""
                    add(label, Self.children(point, "content").first?.attribute(forName: "src")?.stringValue, base: folder, depth: depth)
                    points(point, depth + 1)
                }
            }
            Self.nodes(page, "navMap").first.map { points($0, 0) }
        }
        // 没有目录就按章节列出来
        contents = found.isEmpty ? chapters.indices.map { Entry(id: $0, title: "第 \($0 + 1) 节", depth: 0, chapter: $0, fragment: "") } : found
    }

    /// 目录里没有单独列出的章节，用它前面最近的标题
    func title(of chapter: Int) -> String {
        let nearest = contents.compactMap(\.chapter).filter { $0 <= chapter }.max()
        return contents.first { $0.chapter != nil && $0.chapter == nearest }?.title ?? title
    }

    func data(_ path: String) -> Data? { Self.item(path, items).flatMap { zip.read($0) } }

    func content(_ path: String, strict: Bool) -> (data: Data, mime: String)? {
        guard let data = data(path) else { return nil }
        let type = types[path] ?? FileSchemeHandler.mime(URL(fileURLWithPath: "/" + path))
        guard type.contains("html") else { return (data, type) }
        return strict ? (data, "application/xhtml+xml") : (XHTML.loosen(data), "text/html; charset=utf-8")
    }

    /// 全书查找用的纯文字
    func text(_ chapter: Int) -> String { data(chapters[chapter]).map(XHTML.text) ?? "" }

    // MARK: 解析

    /// 有些书的清单和实际文件名大小写不一致
    private static func item(_ path: String, _ items: [String: ZipFile.Item]) -> ZipFile.Item? {
        items[path] ?? items.first { $0.key.caseInsensitiveCompare(path) == .orderedSame }?.value
    }

    /// 不读外部实体，书里的 XML 不能借此访问别的文件或网络
    static func xml(_ data: Data) -> XMLDocument? {
        (try? XMLDocument(data: data, options: [.nodeLoadExternalEntitiesNever])) ?? (try? XMLDocument(data: data, options: [.nodeLoadExternalEntitiesNever, .documentTidyXML]))
    }
    private static func nodes(_ document: XMLDocument, _ name: String) -> [XMLElement] { ((try? document.nodes(forXPath: "//*[local-name()='\(name)']")) ?? []).compactMap { $0 as? XMLElement } }
    private static func children(_ node: XMLElement, _ name: String) -> [XMLElement] { (node.children ?? []).compactMap { $0 as? XMLElement }.filter { $0.localName == name } }

    /// 相对路径换成书里的完整路径，跳出去的 .. 忽略
    static func resolve(_ href: String, base: String) -> (path: String, fragment: String) {
        let parts = href.split(separator: "#", maxSplits: 1, omittingEmptySubsequences: false)
        let path = String(parts[0]).removingPercentEncoding ?? String(parts[0])
        var result = path.hasPrefix("/") ? [] : base.split(separator: "/").map(String.init)
        for part in path.split(separator: "/") where part != "." { if part == ".." { _ = result.popLast() } else { result.append(String(part)) } }
        return (result.joined(separator: "/"), parts.count > 1 ? String(parts[1]).removingPercentEncoding ?? String(parts[1]) : "")
    }
}

enum XHTML {
    /// 章节大多是 UTF-8，也有 UTF-16 和国标编码的
    static func decode(_ data: Data) -> String {
        // UTF-16 开头有字节序标记，或者 < 旁边是一个零字节
        for (start, encoding) in [([0xff, 0xfe], .utf16LittleEndian), ([0x3c, 0], .utf16LittleEndian), ([0xfe, 0xff], .utf16BigEndian), ([0, 0x3c], .utf16BigEndian)] as [([UInt8], String.Encoding)] where data.starts(with: start) {
            if let text = String(data: data, encoding: encoding) { return text }
        }
        if let text = String(data: data, encoding: .utf8) { return text }
        // 国标的文字按 UTF-8 读几乎全坏；只坏几处的是有损坏的 UTF-8，照旧显示能读的部分
        let text = String(decoding: data, as: UTF8.self), wide = text.unicodeScalars.filter { !$0.isASCII }
        guard wide.filter({ $0 == "\u{fffd}" }).count * 2 > wide.count else { return text }
        return String(data: data, encoding: EditableTextDocument.chinese) ?? text
    }

    /// 严格解析失败的 XHTML 按普通网页显示。自闭合的标签在普通网页里会吞掉后面的内容，先补全
    static func loosen(_ data: Data) -> Data {
        Data(decode(data).replacingOccurrences(of: #"<(title|script|style|a|div|span|p|i|b|em|strong|h[1-6]|td|th|li|ul|ol|iframe|textarea)(\s[^<>]*?)?/>"#, with: "<$1$2></$1>", options: [.regularExpression, .caseInsensitive]).utf8)
    }

    static func text(_ data: Data) -> String {
        var text = decode(data)
        for (pattern, replacement) in [(#"(?is)<(head|script|style)\b.*?</\1>"#, " "), (#"(?s)<!--.*?-->"#, ""), (#"</?(p|div|br|li|h[1-6]|tr|td|section)\b[^>]*>"#, "\n"), (#"<[^>]+>"#, "")] {
            text = text.replacingOccurrences(of: pattern, with: replacement, options: [.regularExpression])
        }
        for (name, value) in [("&nbsp;", " "), ("&lt;", "<"), ("&gt;", ">"), ("&quot;", "\""), ("&#160;", " "), ("&amp;", "&")] { text = text.replacingOccurrences(of: name, with: value) }
        return text
    }
}
