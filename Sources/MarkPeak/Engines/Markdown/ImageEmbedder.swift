import Foundation
import ImageIO
import UniformTypeIdentifiers

/// 复制和导出共用同一套 URL 替换规则。文件导出直接写入各段，不在内存组装含所有图片的 HTML。
enum ImageEmbedder {
    private static let pattern = try! NSRegularExpression(
        pattern: #"(<img\b[^>]*?\bsrc\s*=\s*)(["'])(file://(?:(?!\2)[\s\S])+)\2"#, options: [.caseInsensitive])
    private static let maxBytes = 20 * 1024 * 1024
    // 除最后一块外，原始字节数是 3 的倍数，分块 Base64 串可直接拼接。
    private static let chunkSize = 48 * 1024

    static func clipboardHTML(_ html: String) -> Data {
        var data = Data()
        writeEmbeddedHTML(html, write: { data.append($0) }, position: { UInt64(data.count) },
                          rewind: { data.removeSubrange(Int($0)..<data.count) }) { range in
            let destination = data.count
            data.count += range.count
            // 扩展后直接复制已有字节，避免 Data 切片共享底层存储触发整段复制。
            data.withUnsafeMutableBytes { (buffer: UnsafeMutableRawBufferPointer) in
                guard let base = buffer.baseAddress else { return }
                base.advanced(by: destination).copyMemory(from: base.advanced(by: Int(range.lowerBound)),
                                                          byteCount: range.count)
            }
        }
        return data
    }

    /// originals：图片绝对地址对应的原始写法。无法内嵌的图片写回原地址，不带出本机路径
    static func writePage(header: String, body: String, footer: String, originals: [String: String] = [:], to url: URL) throws {
        try writeAtomically(to: url) { file in
            try file.write(contentsOf: Data(header.utf8))
            try writeEmbeddedHTML(body, originals: originals, write: { try file.write(contentsOf: $0) }, position: { try file.offset() },
                                  rewind: { offset in
                                      try file.truncate(atOffset: offset)
                                      try file.seek(toOffset: offset)
                                  }) { range in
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
    private static func writeEmbeddedHTML(_ html: String, originals: [String: String] = [:], write: (Data) throws -> Void,
                                          position: () throws -> UInt64,
                                          rewind: (UInt64) throws -> Void,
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
            let original = originals[raw.replacingOccurrences(of: "&amp;", with: "&")].map {
                $0.replacingOccurrences(of: "&", with: "&amp;").replacingOccurrences(of: "\"", with: "&quot;")
            } ?? raw
            try autoreleasepool {
                if let previous = locations[raw] {
                    try writePrefix(upTo: range.location)
                    try copy(previous)
                } else if let image = openImage(raw) {
                    defer { try? image.file.close() }
                    try writePrefix(upTo: range.location)
                    let start = try position()
                    try write(Data("data:\(image.mime);base64,".utf8))
                    if try writeBase64(image.file, size: image.size, write: write) {
                        locations[raw] = start..<(try position())
                    } else {
                        // 文件可能在读取期间变动。撤销残缺的 URI，保留原链接。
                        try rewind(start)
                        try write(Data(original.utf8))
                    }
                } else {
                    guard original != raw else { return }
                    try writePrefix(upTo: range.location)
                    try write(Data(original.utf8))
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
            try autoreleasepool {
                try file.seek(toOffset: source)
                let count = min(chunkSize, Int(range.upperBound - source))
                guard let bytes = try file.read(upToCount: count), !bytes.isEmpty else { throw CocoaError(.fileReadCorruptFile) }
                try file.seek(toOffset: destination)
                try file.write(contentsOf: bytes)
                source += UInt64(bytes.count)
                destination += UInt64(bytes.count)
            }
        }
    }

    private static func openImage(_ raw: String) -> (file: FileHandle, size: Int, mime: String)? {
        let unescaped = raw.replacingOccurrences(of: "&amp;", with: "&")
        if let crop = unescaped.range(of: "#mp-") {
            if let image = openCropped(String(unescaped[..<crop.lowerBound]), String(unescaped[crop.upperBound...])) { return image }
            return openImage(String(unescaped[..<crop.lowerBound]))
        }
        guard let url = URL(string: unescaped), url.isFileURL,
              let values = try? url.resolvingSymlinksInPath().resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey]),
              values.isRegularFile == true, let size = values.fileSize, size <= maxBytes,
              let type = imageType(of: url),
              let file = try? FileHandle(forReadingFrom: url) else { return nil }
        return (file, size, type.preferredMIMEType ?? "application/octet-stream")
    }

    /// 旋转过的图片和形象照：地址后面带着参数，先按参数生成一张再内嵌
    private static func openCropped(_ address: String, _ options: String) -> (file: FileHandle, size: Int, mime: String)? {
        guard let url = URL(string: address), url.isFileURL, imageType(of: url) != nil,
              let size = try? url.resolvingSymlinksInPath().resourceValues(forKeys: [.fileSizeKey]).fileSize, size <= maxBytes else { return nil }
        let parts = options.components(separatedBy: "=")
        guard parts.count == 2 else { return nil }
        let result = parts[0] == "photo" ? PictureCrop.Photo(parts[1]).flatMap { PictureCrop.render(url, photo: $0) }
            : Double(parts[1]).flatMap { PictureCrop.render(url, turn: $0) }
        guard let result else { return nil }
        let temporary = FileManager.default.temporaryDirectory.appendingPathComponent("markpeak-\(UUID().uuidString)")
        guard (try? result.data.write(to: temporary)) != nil else { return nil }
        // 打开后就删掉文件名，读完自动释放
        defer { try? FileManager.default.removeItem(at: temporary) }
        guard let file = try? FileHandle(forReadingFrom: temporary) else { return nil }
        return (file, result.data.count, "image/\(result.ext)")
    }

    /// 只内嵌图片。文稿里的 <img> 可以指向任何本地文件，导出后再分享会带出文件内容。
    /// 扩展名按符号链接最终指向的文件判断，扩展名看不出时由 ImageIO 识别内容。
    private static func imageType(of url: URL) -> UTType? {
        let target = url.resolvingSymlinksInPath()
        if let type = UTType(filenameExtension: target.pathExtension), type.conforms(to: .image) { return type }
        guard let image = CGImageSourceCreateWithURL(target as CFURL, nil), CGImageSourceGetCount(image) > 0,
              let identifier = CGImageSourceGetType(image) as String?,
              let type = UTType(identifier), type.conforms(to: .image) else { return nil }
        return type
    }

    private static func writeBase64(_ file: FileHandle, size: Int, write: (Data) throws -> Void) rethrows -> Bool {
        for offset in stride(from: 0, to: size, by: chunkSize) {
            let count = min(chunkSize, size - offset)
            let complete = try autoreleasepool {
                guard var bytes = try? file.read(upToCount: count), !bytes.isEmpty else { return false }
                while bytes.count < count {
                    guard let part = try? file.read(upToCount: count - bytes.count), !part.isEmpty else { return false }
                    bytes.append(part)
                }
                try write(bytes.base64EncodedData())
                return true
            }
            if !complete { return false }
        }
        do {
            return try file.read(upToCount: 1)?.isEmpty ?? true
        } catch {
            return false
        }
    }
}
