import Foundation
import UniformTypeIdentifiers

/// 复制和导出共用同一套 URL 替换规则。文件导出直接写入各段，不在内存组装含所有图片的 HTML。
enum ImageEmbedder {
    private static let pattern = try! NSRegularExpression(
        pattern: #"(<img\b[^>]*?\bsrc\s*=\s*)(["'])(file://[^"']+)\2"#, options: [.caseInsensitive])
    private static let maxBytes = 20 * 1024 * 1024
    // 除最后一块外，原始字节数是 3 的倍数，分块 Base64 串可直接拼接。
    private static let chunkSize = 48 * 1024

    static func clipboardHTML(_ html: String) -> Data {
        var data = Data()
        writeEmbeddedHTML(html, write: { data.append($0) }, position: { UInt64(data.count) }) { range in
            data.append(data[Int(range.lowerBound)..<Int(range.upperBound)])
        }
        return data
    }

    static func writePage(header: String, body: String, footer: String, to url: URL) throws {
        try writeAtomically(to: url) { file in
            try file.write(contentsOf: Data(header.utf8))
            try writeEmbeddedHTML(body, write: { try file.write(contentsOf: $0) }, position: { try file.offset() }) { range in
                try copyBytes(range, within: file)
            }
            try file.write(contentsOf: Data(footer.utf8))
        }
    }

    /// 成功关闭临时文件后才替换目标。读图失败时照旧保留原 URL；磁盘写入失败则保留原文件。
    static func writeAtomically(to url: URL, _ write: (FileHandle) throws -> Void) throws {
        let manager = FileManager.default
        let temporary = url.deletingLastPathComponent().appendingPathComponent(".markpeak-\(UUID().uuidString).tmp")
        try Data().write(to: temporary, options: .withoutOverwriting)
        defer { try? manager.removeItem(at: temporary) }
        let file = try FileHandle(forUpdating: temporary)
        do {
            try write(file)
            try file.close()
        } catch {
            try? file.close()
            throw error
        }
        var isDirectory: ObjCBool = false
        if manager.fileExists(atPath: url.path, isDirectory: &isDirectory) {
            guard !isDirectory.boolValue else { throw CocoaError(.fileWriteInvalidFileName) }
            _ = try manager.replaceItemAt(url, withItemAt: temporary)
        } else {
            try manager.moveItem(at: temporary, to: url)
        }
    }

    /// 重复引用直接复用已经输出的 URI 字节。导出只记录位置，图片本身不会留在内存里。
    private static func writeEmbeddedHTML(_ html: String, write: (Data) throws -> Void,
                                          position: () throws -> UInt64,
                                          copy: (Range<UInt64>) throws -> Void) rethrows {
        let ns = html as NSString
        let matches = pattern.matches(in: html, range: NSRange(location: 0, length: ns.length))
        guard !matches.isEmpty else {
            try write(Data(html.utf8))
            return
        }

        var locations: [String: Range<UInt64>] = [:]
        var cursor = 0
        for match in matches {
            let range = match.range(at: 3)
            let raw = ns.substring(with: range)
            try autoreleasepool {
                if let previous = locations[raw] {
                    try writePrefix(upTo: range.location)
                    try copy(previous)
                } else if let (data, mime) = loadImage(raw) {
                    try writePrefix(upTo: range.location)
                    let start = try position()
                    try write(Data("data:\(mime);base64,".utf8))
                    for offset in stride(from: 0, to: data.count, by: chunkSize) {
                        let end = min(offset + chunkSize, data.count)
                        try write(data[offset..<end].base64EncodedData())
                    }
                    locations[raw] = start..<(try position())
                } else {
                    return
                }
                cursor = NSMaxRange(range)
            }
        }
        try writePrefix(upTo: ns.length)

        func writePrefix(upTo end: Int) throws {
            guard end > cursor else { return }
            try write(Data(ns.substring(with: NSRange(location: cursor, length: end - cursor)).utf8))
        }
    }

    private static func copyBytes(_ range: Range<UInt64>, within file: FileHandle) throws {
        var source = range.lowerBound
        var destination = try file.offset()
        while source < range.upperBound {
            try file.seek(toOffset: source)
            let count = min(chunkSize, Int(range.upperBound - source))
            guard let bytes = try file.read(upToCount: count), !bytes.isEmpty else { throw CocoaError(.fileReadCorruptFile) }
            try file.seek(toOffset: destination)
            try file.write(contentsOf: bytes)
            source += UInt64(bytes.count)
            destination += UInt64(bytes.count)
        }
    }

    private static func loadImage(_ raw: String) -> (Data, String)? {
        let unescaped = raw.replacingOccurrences(of: "&amp;", with: "&")
        guard let url = URL(string: unescaped), url.isFileURL,
              let size = (try? url.resourceValues(forKeys: [.fileSizeKey]))?.fileSize, size <= maxBytes,
              let data = try? Data(contentsOf: url), data.count <= maxBytes else { return nil }
        let mime = UTType(filenameExtension: url.pathExtension)?.preferredMIMEType ?? "application/octet-stream"
        return (data, mime)
    }
}
