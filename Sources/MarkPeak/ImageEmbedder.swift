import Foundation
import UniformTypeIdentifiers

/// 把 HTML 里引用的本地图片（file://）内嵌为 data URI，复制和导出后图片不丢失。
enum ImageEmbedder {
    private static let pattern = try! NSRegularExpression(
        pattern: #"(<img\b[^>]*?\bsrc\s*=\s*)(["'])(file://[^"']+)\2"#, options: [.caseInsensitive])
    private static let maxBytes = 20 * 1024 * 1024

    static func embedLocalImages(in html: String) -> String {
        let ns = html as NSString
        let matches = pattern.matches(in: html, range: NSRange(location: 0, length: ns.length))
        guard !matches.isEmpty else { return html }
        var cache: [String: String] = [:]
        let result = NSMutableString(string: html)
        for match in matches.reversed() {
            let raw = ns.substring(with: match.range(at: 3))
            let dataURI: String
            if let cached = cache[raw] {
                dataURI = cached
            } else {
                guard let uri = makeDataURI(raw) else { continue }
                cache[raw] = uri
                dataURI = uri
            }
            result.replaceCharacters(in: match.range(at: 3), with: dataURI)
        }
        return result as String
    }

    private static func makeDataURI(_ raw: String) -> String? {
        let unescaped = raw.replacingOccurrences(of: "&amp;", with: "&")
        guard let url = URL(string: unescaped), url.isFileURL,
              let size = (try? url.resourceValues(forKeys: [.fileSizeKey]))?.fileSize, size <= maxBytes,
              let data = try? Data(contentsOf: url) else { return nil }
        let mime = UTType(filenameExtension: url.pathExtension)?.preferredMIMEType ?? "application/octet-stream"
        return "data:\(mime);base64,\(data.base64EncodedString())"
    }
}
