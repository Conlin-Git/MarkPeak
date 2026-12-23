import Foundation
import UniformTypeIdentifiers

/// 文件由哪个引擎打开
enum FileKind: String, CaseIterable, Sendable {
    case markdown, plainText
    case pdf, image, spreadsheet, word, media, archive, webDocument, structuredData
    case quickLook

    var title: String {
        switch self {
        case .markdown: return "Markdown"
        case .plainText: return "文本与代码"
        case .pdf: return "PDF"
        case .image: return "图片"
        case .spreadsheet: return "表格"
        case .word: return "Word"
        case .media: return "音视频"
        case .archive: return "压缩包"
        case .webDocument: return "网页与电子书"
        case .structuredData: return "数据"
        case .quickLook: return "其他"
        }
    }

    var symbol: String {
        switch self {
        case .markdown: return "doc.richtext"
        case .plainText: return "doc.plaintext"
        case .pdf: return "doc.viewfinder"
        case .image: return "photo"
        case .spreadsheet: return "tablecells"
        case .word: return "doc.text"
        case .media: return "play.rectangle"
        case .archive: return "archivebox"
        case .webDocument: return "globe"
        case .structuredData: return "cylinder.split.1x2"
        case .quickLook: return "doc"
        }
    }

    /// 能直接当文本编辑保存的种类
    var isText: Bool { self == .markdown || self == .plainText }
}

/// 侧栏的分类筛选
enum FileCategory: String, CaseIterable, Identifiable, Sendable {
    case all, documents, tables, images, others
    var id: String { rawValue }
    var title: String {
        switch self {
        case .all: return "全部"
        case .documents: return "文档"
        case .tables: return "表格"
        case .images: return "图片"
        case .others: return "媒体/压缩包"
        }
    }

    func contains(_ kind: FileKind) -> Bool {
        switch self {
        case .all: return true
        case .documents: return [.markdown, .plainText, .pdf, .word, .webDocument, .quickLook].contains(kind)
        case .tables: return [.spreadsheet, .structuredData].contains(kind)
        case .images: return kind == .image
        case .others: return kind == .media || kind == .archive
        }
    }
}

/// 先看扩展名，有歧义或不认识时看文件头，最后看系统登记的类型
enum FileKindRouter {
    static let extensions: [FileKind: Set<String>] = [
        .markdown: ["md", "markdown", "mdown", "mkd", "mkdn"],
        .plainText: ["txt", "text", "json", "json5", "jsonc", "yaml", "yml", "xml", "toml", "ini", "cfg", "conf", "config", "env", "properties", "log", "diff", "patch",
                     "swift", "m", "mm", "h", "hpp", "c", "cc", "cpp", "cs", "java", "kt", "kts", "scala", "groovy", "gradle", "go", "rs", "rb", "php", "pl", "lua", "r", "jl", "dart",
                     "py", "js", "mjs", "cjs", "jsx", "ts", "tsx", "vue", "svelte", "css", "scss", "sass", "less", "sh", "bash", "zsh", "fish", "ps1", "bat", "sql", "graphql", "proto",
                     "dockerfile", "makefile", "cmake", "tex", "srt", "vtt", "ass", "lrc", "gitignore", "gitattributes", "editorconfig", "lock", "strings", "entitlements", "pbxproj"],
        .pdf: ["pdf"],
        .image: ["png", "jpg", "jpeg", "heic", "heif", "livp", "webp", "gif", "svg", "tif", "tiff", "bmp", "avif", "psd", "ico", "icns", "dng", "cr2", "cr3", "nef", "arw", "raf", "orf", "rw2"],
        .spreadsheet: ["xlsx", "xlsm", "xlsb", "xls", "ods", "csv", "tsv"],
        .word: ["docx", "docm", "doc", "rtf", "rtfd"],
        .media: ["mp4", "mov", "m4v", "mp3", "m4a", "wav", "flac", "aac", "aif", "aiff", "caf"],
        .archive: ["zip", "tar", "gz", "tgz", "7z", "bz2", "tbz", "xz", "txz", "rar"],
        .webDocument: ["html", "htm", "xhtml", "webarchive", "mhtml", "mht", "epub"],
        .structuredData: ["plist", "sqlite", "sqlite3", "db", "db3", "jsonl", "ndjson"],
        .quickLook: ["pptx", "ppt", "key", "pages", "numbers", "ttf", "otf", "ttc", "woff", "woff2", "eml", "ics", "vcf", "usdz", "obj", "stl", "mkv", "webm", "avi", "wmv", "flv"],
    ]
    private static let byExtension: [String: FileKind] = extensions.reduce(into: [:]) { table, item in item.value.forEach { table[$0] = item.key } }
    /// 没有扩展名但通常是文本的文件
    private static let textNames: Set<String> = ["makefile", "dockerfile", "license", "readme", "changelog", "gemfile", "podfile", "procfile", "rakefile", "vagrantfile"]
    /// 系统和应用都放不了、只能交给其他播放器的视频
    static let externalMedia: Set<String> = ["mkv", "webm", "avi", "wmv", "flv"]

    static func kind(of url: URL) -> FileKind {
        let ext = url.pathExtension.lowercased()
        let known = byExtension[ext]
        switch ext {
        case "db", "key", "ts", "doc", "xls":
            // 同一个扩展名有几种用途：看文件头
            let head = head(of: url)
            if ext == "db" { return head.starts(with: Array("SQLite format 3".utf8)) ? .structuredData : .quickLook }
            if ext == "key" { return head.starts(with: Array("-----BEGIN".utf8)) ? .plainText : .quickLook }
            if ext == "ts" { return head.first == 0x47 && head.count > 188 && head[188] == 0x47 ? .quickLook : .plainText }
            return known ?? .quickLook
        default: break
        }
        if let known { return known }
        if ext.isEmpty || ext.count > 12, textNames.contains(url.lastPathComponent.lowercased()) { return .plainText }
        if let type = UTType(filenameExtension: ext), !type.isDynamic, let kind = kind(of: type) { return kind }
        return sniff(head(of: url)) ?? .quickLook
    }

    /// 只凭名称判断，列目录时不读文件。认不出时返回 nil
    static func kind(named name: String) -> FileKind? {
        let ext = (name as NSString).pathExtension.lowercased()
        return byExtension[ext] ?? (textNames.contains(name.lowercased()) ? .plainText : nil)
    }

    static func kind(of type: UTType) -> FileKind? {
        if type.conforms(to: .pdf) { return .pdf }
        if type.conforms(to: .image) { return .image }
        if type.conforms(to: .html) || type.conforms(to: .epub) { return .webDocument }
        if type.conforms(to: .audiovisualContent) { return .media }
        if type.conforms(to: .spreadsheet) { return .spreadsheet }
        if type.conforms(to: .rtf) { return .word }
        if type.conforms(to: .text) || type.conforms(to: .sourceCode) { return .plainText }
        if type.conforms(to: .archive) { return .archive }
        return nil
    }

    static func head(of url: URL, count: Int = 512) -> [UInt8] {
        guard let file = try? FileHandle(forReadingFrom: url) else { return [] }
        defer { try? file.close() }
        return (try? file.read(upToCount: count)).map { [UInt8]($0) } ?? []
    }

    static func sniff(_ head: [UInt8]) -> FileKind? {
        guard !head.isEmpty else { return .plainText }
        func starts(_ bytes: [UInt8], at offset: Int = 0) -> Bool { head.count >= offset + bytes.count && Array(head[offset..<offset + bytes.count]) == bytes }
        func text(_ value: String, at offset: Int = 0) -> Bool { starts(Array(value.utf8), at: offset) }
        if text("%PDF-") { return .pdf }
        if starts([0x89, 0x50, 0x4E, 0x47]) || starts([0xFF, 0xD8, 0xFF]) || text("GIF8") || text("8BPS") || starts([0x49, 0x49, 0x2A, 0]) || starts([0x4D, 0x4D, 0, 0x2A])
            || (text("RIFF") && text("WEBP", at: 8)) || text("BM") && head.count > 14 && head[6...9].allSatisfy({ $0 == 0 }) { return .image }
        if text("ftyp", at: 4) {
            let brand = String(decoding: head.dropFirst(8).prefix(4), as: UTF8.self)
            return ["heic", "heix", "mif1", "msf1", "avif", "heif"].contains(brand) ? .image : .media
        }
        if text("ID3") || text("fLaC") || (text("RIFF") && text("WAVE", at: 8)) { return .media }
        if text("SQLite format 3") || text("bplist00") { return .structuredData }
        if text("{\\rtf") { return .word }
        if starts([0x50, 0x4B, 3, 4]) || starts([0x50, 0x4B, 5, 6]) || starts([0x37, 0x7A, 0xBC, 0xAF]) || starts([0x1F, 0x8B]) || text("BZh") || starts([0xFD, 0x37, 0x7A, 0x58]) || text("ustar", at: 257) { return .archive }
        // 没有空字节，去掉可能被截断的最后几个字节后是合法的 UTF-8 或国标编码
        guard !head.contains(0) || starts([0xFF, 0xFE]) || starts([0xFE, 0xFF]) else { return nil }
        let controls = head.filter { $0 < 32 && ![9, 10, 12, 13, 27].contains($0) }.count
        return controls * 50 > head.count ? nil : .plainText
    }
}
