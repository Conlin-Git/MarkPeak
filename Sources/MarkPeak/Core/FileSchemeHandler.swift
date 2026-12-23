import Foundation
import UniformTypeIdentifiers
import WebKit

/// 网页通过 anypeak-file://<令牌>/<路径> 直接读取原始字节，不经过 Base64。
/// 只能读到登记过的文件或目录，令牌随机生成，会话结束时注销
final class FileSchemeHandler: NSObject, WKURLSchemeHandler {
    static let scheme = "anypeak-file"
    /// 禁止一切外部请求：文件里的追踪图片、远程脚本都加载不了
    static let policy = "default-src 'none'; script-src anypeak-file: file: 'unsafe-inline' 'unsafe-eval' blob:; style-src anypeak-file: file: 'unsafe-inline'; img-src anypeak-file: file: data: blob:; font-src anypeak-file: file: data: blob:; media-src anypeak-file: file: data: blob:; connect-src anypeak-file: blob: data:; worker-src blob:; frame-src 'none'; object-src 'none'; base-uri 'none'; form-action 'none'"
    /// 来自文件的网页连脚本也不运行，也用不到 file: 地址
    static let documentPolicy = policy.replacingOccurrences(of: "script-src anypeak-file: file: 'unsafe-inline' 'unsafe-eval' blob:", with: "script-src 'none'").replacingOccurrences(of: "connect-src anypeak-file: blob: data:", with: "connect-src 'none'").replacingOccurrences(of: " file:", with: "")

    enum Source {
        /// 单个文件，忽略路径
        case file(URL)
        /// 目录：只允许读取其中的文件
        case folder(URL)
        /// 由调用方按路径给出内容，用于压缩包里的电子书等
        case provider(@Sendable (String) -> (data: Data, mime: String)?)
    }

    private let lock = NSLock()
    private var sources: [String: (source: Source, policy: String)] = [:]
    /// 还没结束的请求，网页取消后从这里去掉
    private var active: Set<ObjectIdentifier> = []

    func register(_ source: Source, policy: String = FileSchemeHandler.policy) -> String {
        let token = UUID().uuidString.lowercased()
        lock.withLock { sources[token] = (source, policy) }
        return token
    }
    func unregister(_ token: String) { lock.withLock { sources[token] = nil } }
    static func url(_ token: String, _ path: String = "") -> URL {
        var parts = URLComponents()
        parts.scheme = scheme
        parts.host = token
        parts.path = "/" + path
        return parts.url!
    }

    static func mime(_ url: URL) -> String {
        let type = UTType(filenameExtension: url.pathExtension)?.preferredMIMEType ?? "application/octet-stream"
        return type.hasPrefix("text/") && !type.contains("charset") && url.pathExtension.lowercased() == "txt" ? type + "; charset=utf-8" : type
    }

    /// 解析后的路径仍在目录内才返回
    static func resolve(_ path: String, in folder: URL) -> URL? {
        let root = folder.resolvingSymlinksInPath().standardizedFileURL
        let target = root.appendingPathComponent(path).resolvingSymlinksInPath().standardizedFileURL
        return target.path == root.path || target.path.hasPrefix(root.path + "/") ? target : nil
    }

    func webView(_ webView: WKWebView, start task: any WKURLSchemeTask) {
        let id = ObjectIdentifier(task)
        guard let url = task.request.url, let token = url.host, let entry = lock.withLock({ sources[token] }) else {
            task.didFailWithError(URLError(.fileDoesNotExist))
            return
        }
        lock.withLock { _ = active.insert(id) }
        let path = String(url.path.drop { $0 == "/" })
        let range = task.request.value(forHTTPHeaderField: "Range")
        DispatchQueue.global(qos: .userInitiated).async {
            var headers = ["Content-Security-Policy": entry.policy, "Access-Control-Allow-Origin": "*", "Cache-Control": "no-store", "X-Content-Type-Options": "nosniff"]
            func finish(_ status: Int, _ mime: String, length: Int, send: ((Data) -> Bool) -> Bool) {
                headers["Content-Type"] = mime
                headers["Content-Length"] = String(length)
                let response = HTTPURLResponse(url: url, statusCode: status, httpVersion: "HTTP/1.1", headerFields: headers)!
                guard self.deliver(id, { task.didReceive(response) }) else { return }
                let whole = send { data in self.deliver(id) { task.didReceive(data) } }
                // 读到一半文件变短了，不能让网页当成完整的内容
                _ = self.deliver(id, last: true) { whole ? task.didFinish() : task.didFailWithError(URLError(.networkConnectionLost)) }
            }
            let file: URL?
            switch entry.source {
            case .file(let url): file = url
            case .folder(let folder): file = Self.resolve(path, in: folder)
            case .provider(let provide):
                guard let item = provide(path) else { finish(404, "text/plain", length: 0) { _ in true }; return }
                finish(200, item.mime, length: item.data.count) { $0(item.data) }
                return
            }
            // 只读普通文件：打开管道会一直等下去
            var info = stat()
            guard let file, stat(file.path, &info) == 0, info.st_mode & S_IFMT == S_IFREG, let handle = try? FileHandle(forReadingFrom: file), let size = try? handle.seekToEnd() else { finish(404, "text/plain", length: 0) { _ in true }; return }
            defer { try? handle.close() }
            var start: UInt64 = 0, end = size
            var status = 200
            if let range, range.hasPrefix("bytes="), size > 0 {
                let parts = range.dropFirst(6).split(separator: "-", omittingEmptySubsequences: false)
                if let from = parts.first.flatMap({ UInt64($0) }), from < size {
                    start = from
                    if parts.count > 1, let to = UInt64(parts[1]) {
                        guard to >= from else {
                            headers["Content-Range"] = "bytes */\(size)"
                            finish(416, "text/plain", length: 0) { _ in true }
                            return
                        }
                        end = to < size ? to + 1 : size
                    }
                    status = 206
                    headers["Content-Range"] = "bytes \(start)-\(end - 1)/\(size)"
                }
            }
            headers["Accept-Ranges"] = "bytes"
            finish(status, Self.mime(file), length: Int(end - start)) { send in
                try? handle.seek(toOffset: start)
                var left = Int(end - start)
                while left > 0 {
                    let more = autoreleasepool { () -> Bool in
                        guard let chunk = try? handle.read(upToCount: min(left, 1 << 20)), !chunk.isEmpty else { return false }
                        left -= chunk.count
                        return send(chunk)
                    }
                    if !more { return false }
                }
                return true
            }
        }
    }

    func webView(_ webView: WKWebView, stop task: any WKURLSchemeTask) { lock.withLock { _ = active.remove(ObjectIdentifier(task)) } }

    /// 网页已经取消的请求不能再回传，否则 WebKit 会抛异常
    private func deliver(_ id: ObjectIdentifier, last: Bool = false, _ work: @escaping () -> Void) -> Bool {
        DispatchQueue.main.sync {
            guard lock.withLock({ last ? active.remove(id) != nil : active.contains(id) }) else { return false }
            work()
            return true
        }
    }
}
