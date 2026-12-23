import AppKit
import UniformTypeIdentifiers

/// 按格式设置默认打开方式。改之前记下原来的应用，可以改回去
@MainActor
final class DefaultApps: ObservableObject {
    struct Group: Identifiable {
        let kind: FileKind
        let title: String
        let types: [UTType]
        var id: String { kind.rawValue }
    }

    static let groups: [Group] = [
        Group(kind: .markdown, title: "Markdown", types: [.markdownText]),
        group(.plainText, "文本与代码", ["txt", "json", "yaml", "xml", "log", "toml", "ini"]),
        group(.pdf, "PDF", ["pdf"]),
        group(.image, "图片", ["png", "jpg", "heic", "webp", "gif", "tiff", "bmp", "avif", "svg", "psd", "dng", "livp"]),
        group(.spreadsheet, "表格", ["xlsx", "xls", "csv", "tsv"]),
        group(.word, "Word", ["docx", "doc", "rtf"]),
        group(.media, "音视频", ["mp4", "mov", "m4v", "mp3", "m4a", "wav", "flac"]),
        group(.archive, "压缩包", ["zip", "tar", "gz", "tgz", "7z"]),
        group(.webDocument, "电子书与网页归档", ["epub", "webarchive", "mhtml"]),
        group(.structuredData, "数据文件", ["plist", "sqlite", "jsonl"]),
    ]
    private static func group(_ kind: FileKind, _ title: String, _ extensions: [String]) -> Group {
        var seen = Set<UTType>()
        return Group(kind: kind, title: title, types: extensions.compactMap { UTType(filenameExtension: $0) }.filter { !$0.isDynamic && seen.insert($0).inserted })
    }

    private static let previousKey = "previousDefaultApps"
    @Published private(set) var busy: String?

    static func isOwn(_ app: URL?) -> Bool {
        app?.resolvingSymlinksInPath().standardizedFileURL == Bundle.main.bundleURL.resolvingSymlinksInPath().standardizedFileURL
    }
    /// 这一组的第一个类型现在由谁打开
    func current(_ group: Group) -> URL? { group.types.first.flatMap { NSWorkspace.shared.urlForApplication(toOpen: $0) } }
    func owns(_ group: Group) -> Bool { !group.types.isEmpty && group.types.allSatisfy { Self.isOwn(NSWorkspace.shared.urlForApplication(toOpen: $0)) } }
    func canRestore(_ group: Group) -> Bool { owns(group) && group.types.contains { Self.previousApp($0) != nil } }
    /// 原来的应用已经删掉就不再提供改回
    private static func previousApp(_ type: UTType) -> String? { previous[type.identifier].flatMap { FileManager.default.fileExists(atPath: $0) ? $0 : nil } }

    private static var previous: [String: String] {
        get { UserDefaults.standard.dictionary(forKey: previousKey) as? [String: String] ?? [:] }
        set { UserDefaults.standard.set(newValue, forKey: previousKey) }
    }

    func take(_ group: Group) async throws {
        busy = group.id
        defer { busy = nil }
        for type in group.types {
            let old = NSWorkspace.shared.urlForApplication(toOpen: type)
            guard !Self.isOwn(old) else { continue }
            if let old { Self.previous[type.identifier] = old.path }
            try await NSWorkspace.shared.setDefaultApplication(at: Bundle.main.bundleURL, toOpen: type)
        }
    }

    func restore(_ group: Group) async throws {
        busy = group.id
        defer { busy = nil }
        for type in group.types {
            guard let path = Self.previousApp(type) else { continue }
            try await NSWorkspace.shared.setDefaultApplication(at: URL(fileURLWithPath: path), toOpen: type)
            Self.previous[type.identifier] = nil
        }
    }
}
