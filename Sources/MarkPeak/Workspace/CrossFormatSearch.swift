import Foundation
import PDFKit

/// 各种格式里能搜索的文字，按行、页或幻灯片分段
enum SearchableText {
    struct Part: Sendable { let target: OpenTarget; let label: String; let text: String }

    static let sizeLimit = 5 * 1024 * 1024
    static let documentLimit = 200 * 1024 * 1024

    static func canSearch(_ kind: FileKind, _ url: URL) -> Bool {
        switch kind {
        case .markdown, .plainText, .pdf: return true
        case .spreadsheet: return ["csv", "tsv"].contains(url.pathExtension.lowercased())
        case .webDocument: return ["html", "htm", "xhtml"].contains(url.pathExtension.lowercased())
        case .structuredData: return ["jsonl", "ndjson"].contains(url.pathExtension.lowercased())
        case .word: return url.pathExtension.lowercased() == "docx"
        case .quickLook: return url.pathExtension.lowercased() == "pptx"
        default: return false
        }
    }

    /// PDF、Word 和 PPT 要解析，结果按修改时间缓存
    static func parts(_ url: URL, kind: FileKind) -> [Part] {
        if let cached = TextCache.shared.value(url) { return cached }
        let parts: [Part]
        switch kind {
        case .pdf: parts = pdf(url)
        case .word: parts = paragraphs(url, entries: { $0 == "word/document.xml" }, break: "w:p", text: "w:t").map { Part(target: .page(0), label: "", text: $0.text) }
        case .quickLook: parts = paragraphs(url, entries: { $0.hasPrefix("ppt/slides/slide") && $0.hasSuffix(".xml") }, break: "a:p", text: "a:t")
            .map { Part(target: .page($0.number - 1), label: "第 \($0.number) 张", text: $0.text) }
        default: return []
        }
        TextCache.shared.store(parts, for: url)
        return parts
    }

    private static func pdf(_ url: URL) -> [Part] {
        guard let size = try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize, size <= documentLimit, let document = PDFDocument(url: url), !document.isLocked else { return [] }
        return (0..<document.pageCount).compactMap { index in
            guard !Task.isCancelled else { return nil }
            return autoreleasepool { // 系统生成的 PDF 常把「工」记成同形的部首「⼯」，还原后才搜得到
                document.page(at: index)?.string.map { Part(target: .page(index), label: "第 \(index + 1) 页", text: PDFTextRepair.plain($0)) } }
        }
    }

    private static func paragraphs(_ url: URL, entries: (String) -> Bool, break tag: String, text: String) -> [(number: Int, text: String)] {
        guard let size = try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize, size <= documentLimit, let zip = ZipReader(url) else { return [] }
        return zip.entries.filter { entries($0.name) }.map { entry in (Int(entry.name.filter(\.isNumber)) ?? 1, entry) }.sorted { $0.0 < $1.0 }.flatMap { number, entry -> [(number: Int, text: String)] in
            guard !Task.isCancelled, let data = zip.read(entry) else { return [] }
            let reader = OfficeTextReader(paragraph: tag, text: text)
            let parser = XMLParser(data: data)
            parser.delegate = reader
            parser.shouldResolveExternalEntities = false
            parser.parse()
            return reader.paragraphs.map { (number, $0) }
        }
    }
}

private final class OfficeTextReader: NSObject, XMLParserDelegate {
    private let paragraph: String, text: String
    private(set) var paragraphs: [String] = []
    private var current = ""
    private var inside = false
    init(paragraph: String, text: String) { (self.paragraph, self.text) = (paragraph, text) }
    func parser(_ parser: XMLParser, didStartElement name: String, namespaceURI: String?, qualifiedName: String?, attributes: [String: String]) {
        if name == text { inside = true } else if name.hasSuffix(":tab") || name.hasSuffix(":br") { current += " " }
    }
    func parser(_ parser: XMLParser, foundCharacters string: String) { if inside { current += string } }
    func parser(_ parser: XMLParser, didEndElement name: String, namespaceURI: String?, qualifiedName: String?) {
        if name == text { inside = false }
        guard name == paragraph else { return }
        if !current.trimmingCharacters(in: .whitespaces).isEmpty { paragraphs.append(current) }
        current = ""
    }
}

/// 解析过的正文。总量超过上限时丢掉最早用过的
final class TextCache: @unchecked Sendable {
    static let shared = TextCache()
    static let limit = 64 * 1024 * 1024
    private struct Entry { let stamp: Date?; let size: Int; let parts: [SearchableText.Part]; let bytes: Int; var used: UInt64 }
    private let lock = NSLock()
    private var entries: [String: Entry] = [:]
    private var total = 0
    private var clock: UInt64 = 0

    private static func stamp(_ url: URL) -> (Date?, Int) {
        var url = url
        url.removeAllCachedResourceValues()
        let values = try? url.resourceValues(forKeys: [.contentModificationDateKey, .fileSizeKey])
        return (values?.contentModificationDate, values?.fileSize ?? 0)
    }

    func value(_ url: URL) -> [SearchableText.Part]? {
        let (date, size) = Self.stamp(url)
        return lock.withLock {
            guard var entry = entries[url.path], entry.stamp == date, entry.size == size else { return nil }
            clock += 1
            entry.used = clock
            entries[url.path] = entry
            return entry.parts
        }
    }

    func store(_ parts: [SearchableText.Part], for url: URL) {
        guard !Task.isCancelled else { return }
        let (date, size) = Self.stamp(url)
        let bytes = parts.reduce(64) { $0 + $1.text.utf8.count + 48 }
        // 单独一份就超过上限，存进去会把其他的都挤掉，自己也留不住
        guard bytes <= Self.limit else { return }
        lock.withLock {
            clock += 1
            total += bytes - (entries[url.path]?.bytes ?? 0)
            entries[url.path] = Entry(stamp: date, size: size, parts: parts, bytes: bytes, used: clock)
            while total > Self.limit, let oldest = entries.min(by: { $0.value.used < $1.value.used }) { total -= oldest.value.bytes; entries[oldest.key] = nil }
        }
    }

    /// 侧栏显示后在后台先解析一遍，第一次搜索就能很快出结果
    static func warm(_ files: [FolderFile]) async {
        let heavy = files.filter { [.pdf, .word, .quickLook].contains($0.kind) && SearchableText.canSearch($0.kind, $0.url) }.prefix(600)
        await withTaskGroup(of: Void.self) { group in
            var next = heavy.makeIterator()
            for _ in 0..<3 { if let file = next.next() { group.addTask(priority: .utility) { _ = SearchableText.parts(file.url, kind: file.kind) } } }
            while await group.next() != nil {
                guard !Task.isCancelled, let file = next.next() else { continue }
                group.addTask(priority: .utility) { _ = SearchableText.parts(file.url, kind: file.kind) }
            }
        }
    }
}
