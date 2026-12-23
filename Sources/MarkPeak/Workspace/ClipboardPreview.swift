import AppKit
import UniformTypeIdentifiers

/// ⇧⌘V：不用先存文件，直接看剪贴板里的内容。
/// 文字开成未保存的文稿，关闭时照常询问；图片、PDF 等放进缓存目录打开，一天后清理
@MainActor
enum ClipboardPreview {
    enum Content: Equatable {
        case text(String, UTType)
        case file(Data, String)
        case existing([URL])
    }

    static func open(_ pasteboard: NSPasteboard = .general) {
        guard let content = read(pasteboard) else {
            let alert = NSAlert()
            alert.messageText = "剪贴板里没有能预览的内容"
            alert.informativeText = "支持文字、JSON、Markdown、Base64、图片、PDF 和文件。"
            NSApp.activate()
            alert.runModal()
            return
        }
        do { try show(content) } catch { NSApp.activate(); NSAlert(error: error).runModal() }
    }

    static func show(_ content: Content) throws {
        NSApp.activate()
        let window = NSApp.mainWindow
        switch content {
        case .existing(let urls): urls.prefix(10).forEach { Workspace.open($0, beside: window) }
        case .file(let data, let ext):
            let url = try folder().appendingPathComponent("剪贴板 \(stamp()).\(ext)")
            try data.write(to: url)
            Workspace.open(url, beside: window)
        case .text(let text, let type):
            EditableTextDocument.useTemplate(text, type: type)
            let controller = NSDocumentController.shared
            let document: NSDocument
            do { document = try controller.makeUntitledDocument(ofType: type.identifier) } catch {
                // 没有被取走的内容会跑到下一篇新文稿里
                _ = EditableTextDocument.blank()
                throw error
            }
            controller.addDocument(document)
            document.makeWindowControllers()
            document.showWindows()
        }
    }

    nonisolated static func read(_ pasteboard: NSPasteboard) -> Content? {
        if let urls = pasteboard.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL], !urls.isEmpty { return .existing(urls) }
        if let data = pasteboard.data(forType: .pdf) { return .file(data, "pdf") }
        // 从网页复制图片时常常还带着图片地址，优先看图
        if let data = pasteboard.data(forType: .png) { return .file(data, "png") }
        if let data = pasteboard.data(forType: .tiff), let png = NSBitmapImageRep(data: data)?.representation(using: .png, properties: [:]) { return .file(png, "png") }
        guard let text = pasteboard.string(forType: .string), !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
        return classify(text)
    }

    nonisolated static func classify(_ text: String) -> Content {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if let first = trimmed.first, "{[".contains(first), let formatted = try? JSONText.format(trimmed) { return .text(formatted + "\n", .json) }
        if let (data, ext) = decodeBase64(trimmed) {
            if ext == "txt", let decoded = String(data: data, encoding: .utf8) { return classify(decoded) }
            return .file(data, ext)
        }
        if looksLikeMarkdown(trimmed) { return .text(text, .markdownText) }
        if trimmed.hasPrefix("<"), trimmed.hasSuffix(">"), trimmed.range(of: #"^<(!doctype html|html|\?xml|svg|[a-z][\w-]*[\s>])"#, options: [.regularExpression, .caseInsensitive]) != nil {
            return .text(text, trimmed.range(of: #"^<\?xml|^<svg"#, options: [.regularExpression, .caseInsensitive]) != nil ? .xml : .html)
        }
        return .text(text, .plainText)
    }

    /// 只在足够像的时候才当 Base64：带 data: 前缀，或者长度、字符都符合且解出来是认识的内容
    nonisolated static func decodeBase64(_ text: String) -> (Data, String)? {
        var body = text
        var hinted: String?
        if let range = text.range(of: #"^data:([\w.+/-]+)?(;[\w=-]+)*;base64,"#, options: .regularExpression) {
            // data:;base64, 没写类型时按内容判断
            let mime = text[range].dropFirst(5).split(separator: ";", omittingEmptySubsequences: false).first.map(String.init) ?? ""
            hinted = mime.isEmpty ? "" : UTType(mimeType: mime)?.preferredFilenameExtension ?? "bin"
            body = String(text[range.upperBound...])
        }
        let compact = body.filter { !$0.isWhitespace }
        guard compact.count >= (hinted == nil ? 24 : 4), compact.count % 4 != 1, compact.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber || "+/=-_".contains($0)) }) else { return nil }
        let standard = compact.replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
        guard let data = Data(base64Encoded: standard.padding(toLength: (standard.count + 3) / 4 * 4, withPad: "=", startingAt: 0)), !data.isEmpty else { return nil }
        if let hinted, !hinted.isEmpty { return (data, hinted) }
        let head = [UInt8](data.prefix(512))
        switch FileKindRouter.sniff(head) {
        case .pdf: return (data, "pdf")
        case .image: return (data, head.starts(with: [0xFF, 0xD8]) ? "jpg" : head.starts(with: Array("GIF8".utf8)) ? "gif" : head.starts(with: [0x89, 0x50]) ? "png" : head.starts(with: Array("RIFF".utf8)) ? "webp" : "tiff")
        case .archive: return (data, head.starts(with: [0x50, 0x4B]) ? "zip" : "gz")
        case .plainText:
            // 普通单词也可能是合法的 Base64，解出来要是通顺的文字才算
            guard let decoded = String(data: data, encoding: .utf8), decoded.unicodeScalars.allSatisfy({ $0.value >= 32 || [9, 10, 13].contains($0.value) }) else { return nil }
            return (data, "txt")
        default: return nil
        }
    }

    nonisolated static func looksLikeMarkdown(_ text: String) -> Bool {
        let patterns = [#"(?m)^#{1,6} \S"#, #"(?m)^```"#, #"(?m)^\s*[-*+] \[[ xX]\] "#, #"\[[^\]\n]+\]\([^)\s]+\)"#, #"(?m)^\|.+\|\s*\n\|[\s:|-]+\|"#, #"\*\*[^*\n]+\*\*"#, #"(?m)^> \S"#, #"(?m)\A(?:[-*+] \S.*\n?){2,}\z"#]
        return patterns.contains { text.range(of: $0, options: .regularExpression) != nil }
    }

    // MARK: 缓存

    nonisolated static func folder() throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("AnyPeak 剪贴板", isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }
    nonisolated static func clean(olderThan age: TimeInterval = 86_400) {
        guard let folder = try? folder(), let items = try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: [.contentModificationDateKey]) else { return }
        for item in items where ((try? item.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate ?? .distantPast).timeIntervalSinceNow < -age { try? FileManager.default.removeItem(at: item) }
    }
    private static func stamp() -> String {
        let format = DateFormatter()
        format.locale = Locale(identifier: "en_US_POSIX")
        format.dateFormat = "yyyy-MM-dd HH.mm.ss.SSS"
        return format.string(from: Date())
    }
}
