import Foundation

enum ArchiveError: LocalizedError, Equatable {
    case unreadable(String)
    case passwordRequired
    case wrongPassword
    case encryptionUnsupported
    case tooLarge(Int64)
    case missing

    var errorDescription: String? {
        switch self {
        case .unreadable(let detail): return detail
        case .passwordRequired: return "需要密码"
        case .wrongPassword: return "密码不正确"
        case .encryptionUnsupported: return "系统解压组件不支持这种格式的加密，请用原来的压缩软件打开。"
        case .tooLarge(let size): return "解压后超过 \(size.formatted(.byteCount(style: .file)))"
        case .missing: return "压缩包已被改动，请关闭后重新打开。"
        }
    }
}

struct ArchiveEntry: Sendable {
    enum Kind: Sendable, Equatable { case file, folder, symlink(String), hardlink([String]) }
    /// 在压缩包里的顺序，取文件时按它定位
    let index: Int
    /// 去掉了 .. 和开头的 /，只会落在解压目录里
    let path: [String]
    let kind: Kind
    /// 单个 gz 等格式事先不知道大小
    let size: Int64?
    var packed: Int64?
    let modified: Date?
    let permissions: mode_t
    let encrypted: Bool
    /// 原始路径想跳出解压目录
    let escapes: Bool
}

struct ArchiveListing: @unchecked Sendable {
    var entries: [ArchiveEntry]
    let format: String
    /// 只压缩了一个文件（.csv.gz），没有目录
    let single: Bool
    /// 列目录时文件的大小和修改时间。文件变了，条目的顺序就对不上了
    let stamp: [FileAttributeKey: AnyHashable]
    /// 读到一半出错时，前面的内容仍然可用
    let problem: String?
    var isEncrypted: Bool { entries.contains(where: \.encrypted) }
    /// 系统组件只会解 zip 的加密，7z 和 rar 输了密码也没用
    var acceptsPassword: Bool { format.hasPrefix("ZIP") }
}

struct ArchiveReport: Sendable {
    var written = 0
    var bytes: Int64 = 0
    /// 指向目录外面或找不到目标的链接，没有创建
    var links = 0
    var failures: [String] = []
}

enum ArchiveReader {
    // MARK: 顺序读取

    /// 打开压缩包逐项访问，visit 返回 false 时停止。整个过程在同一个线程上
    private static func walk(_ url: URL, single: Bool = false, password: String?, _ visit: (Int, LibArchive.Handle, LibArchive.Entry) throws -> Bool) throws -> (format: String, problem: String?) {
        try LibArchive.withUTF8 {
            guard let archive = LibArchive.new() else { throw CocoaError(.fileReadUnknown) }
            defer { _ = LibArchive.free(archive) }
            LibArchive.enable(archive, single: single)
            if let password, !password.isEmpty {
                _ = LibArchive.passphrase(archive, password)
                // Windows 上的中文密码按国标编码
                if var bytes = password.data(using: EditableTextDocument.chinese), bytes != Data(password.utf8) {
                    bytes.append(0)
                    bytes.withUnsafeBytes { _ = LibArchive.passphrase(archive, $0.bindMemory(to: CChar.self).baseAddress!) }
                }
            }
            guard LibArchive.open(archive, url.path, 256 << 10) == LibArchive.ok else { throw failure(archive, encrypted: false, password: password) }
            var index = 0, format = "", problem: String?
            while true {
                try Task.checkCancellation()
                var entry: LibArchive.Entry?
                let code = LibArchive.next(archive, &entry)
                if code == LibArchive.end { break }
                guard code >= LibArchive.warning, let entry else {
                    let error = failure(archive, encrypted: false, password: password)
                    if index == 0 { throw error }
                    problem = error.localizedDescription
                    break
                }
                if index == 0 {
                    // 任何文件都能被当成“未压缩的单个文件”，这种不算压缩包
                    if LibArchive.format(archive) == LibArchive.rawFormat, LibArchive.filter(archive, 0) == 0 { throw ArchiveError.unreadable("不是能识别的压缩包，或文件已损坏。") }
                    format = LibArchive.formatName(archive).map { String(cString: $0) } ?? ""
                }
                guard try visit(index, archive, entry) else { break }
                index += 1
            }
            return (format, problem)
        }
    }

    private static func failure(_ archive: LibArchive.Handle, encrypted: Bool, password: String?) -> ArchiveError {
        let message = LibArchive.message(archive).map { String(cString: $0) } ?? ""
        let lower = message.lowercased()
        if lower.contains("passphrase") { return password == nil ? .passwordRequired : .wrongPassword }
        if lower.contains("encrypt") || lower.contains("crypto") { return .encryptionUnsupported }
        // 旧式 zip 加密只校验一个字节，密码错了也可能开始解压，最后才对不上
        if encrypted { return password == nil ? .passwordRequired : .wrongPassword }
        return .unreadable("压缩包已损坏或不完整。" + (message.isEmpty ? "" : "（\(message)）"))
    }

    // MARK: 列目录

    static func list(_ url: URL, progress: (Int) -> Void = { _ in }) throws -> ArchiveListing {
        let stamp = stamp(url)
        struct Raw { let index: Int; let name: Data; let kind: mode_t; let link: Data?; let hard: Data?; let size: Int64?; let date: Date?; let permissions: mode_t; let encrypted: Bool }
        func data(_ text: UnsafePointer<CChar>?) -> Data? { text.map { Data(bytes: $0, count: strlen($0)) } }
        var raws: [Raw] = [], single = false
        func collect(_ index: Int, _ archive: LibArchive.Handle, _ entry: LibArchive.Entry) -> Bool {
            if index == 0 { single = LibArchive.format(archive) == LibArchive.rawFormat }
            raws.append(Raw(index: index, name: data(LibArchive.path(entry)) ?? data(LibArchive.pathUTF8(entry)) ?? Data("未命名 \(index + 1)".utf8), kind: LibArchive.type(entry),
                            link: data(LibArchive.symlink(entry)), hard: data(LibArchive.hardlink(entry)), size: LibArchive.hasSize(entry) != 0 ? LibArchive.size(entry) : nil,
                            date: LibArchive.hasDate(entry) != 0 ? Date(timeIntervalSince1970: TimeInterval(LibArchive.date(entry))) : nil,
                            permissions: LibArchive.permissions(entry), encrypted: LibArchive.encrypted(entry) != 0))
            if index % 2_000 == 1_999 { progress(index + 1) }
            return true
        }
        var result = try walk(url, password: nil, collect)
        // 开头是一串零的文件压缩后会被当成空的 tar
        if raws.isEmpty, ["gz", "bz2", "xz"].contains(url.pathExtension.lowercased()) { result = try walk(url, single: true, password: nil, collect) }
        let decode = decoder(for: raws.map(\.name))
        let zip = url.pathExtension.lowercased() == "zip" || result.format.hasPrefix("ZIP") ? ZipFile(url) : nil
        // libarchive 按文件在压缩包里的位置遍历，与中央目录的顺序可能不同
        let packed = zip.map { $0.items.sorted { $0.offset < $1.offset } }.flatMap { $0.count == raws.count ? $0 : nil }
        let entries = raws.enumerated().map { place, raw -> ArchiveEntry in
            let (path, escapes) = single ? ([contentName(url)], false) : components(decode(raw.name))
            let kind: ArchiveEntry.Kind
            if let hard = raw.hard { kind = .hardlink(components(decode(hard)).path) }
            else if raw.kind == S_IFLNK { kind = .symlink(raw.link.map(decode) ?? "") }
            else if raw.kind == S_IFDIR || raw.name.last == UInt8(ascii: "/") { kind = .folder }
            else { kind = .file }
            return ArchiveEntry(index: raw.index, path: path, kind: kind, size: raw.size ?? (single ? gzipSize(url) : nil), packed: packed?[place].packed ?? (single ? fileSize(url) : nil),
                                modified: raw.date, permissions: raw.permissions, encrypted: raw.encrypted, escapes: escapes)
        }
        return ArchiveListing(entries: entries, format: single ? "单个压缩文件" : result.format, single: single, stamp: stamp, problem: result.problem)
    }

    /// 路径拆成目录名，去掉会跳出目录的部分
    static func components(_ name: String) -> (path: [String], escapes: Bool) {
        // 早期 Windows 工具用反斜杠分隔
        let parts = (name.contains("/") ? name : name.replacingOccurrences(of: "\\", with: "/")).split(separator: "/", omittingEmptySubsequences: true).map(String.init)
        return (parts.filter { $0 != "." && $0 != ".." }, name.hasPrefix("/") || parts.contains(".."))
    }

    /// 没有标记编码的文件名：先当 UTF-8，不行就按国标码，再试繁体和日文
    static func decoder(for names: [Data]) -> (Data) -> String {
        let legacy = names.filter { String(data: $0, encoding: .utf8) == nil }
        let candidates = [EditableTextDocument.chinese] + [CFStringEncodings.big5, .dosJapanese].map { String.Encoding(rawValue: CFStringConvertEncodingToNSStringEncoding(CFStringEncoding($0.rawValue))) }
        let encoding = legacy.isEmpty ? nil : candidates.first { encoding in legacy.allSatisfy { String(data: $0, encoding: encoding) != nil } }
        return { name in String(data: name, encoding: .utf8) ?? encoding.flatMap { String(data: name, encoding: $0) } ?? String(decoding: name, as: UTF8.self) }
    }

    /// report.csv.gz → report.csv
    static func contentName(_ url: URL) -> String {
        let name = url.deletingPathExtension().lastPathComponent
        return ["tgz", "tbz", "txz"].contains(url.pathExtension.lowercased()) ? name + ".tar" : name
    }

    /// gzip 末尾记着原始大小（对 4 GB 取余，只用来显示和提醒）
    private static func gzipSize(_ url: URL) -> Int64? {
        guard let file = try? FileHandle(forReadingFrom: url) else { return nil }
        defer { try? file.close() }
        guard (try? file.read(upToCount: 2)) == Data([0x1F, 0x8B]), let end = try? file.seekToEnd(), end >= 18, (try? file.seek(toOffset: end - 4)) != nil,
              let tail = try? file.read(upToCount: 4) else { return nil }
        return Int64(tail.little(0, 4))
    }
    private static func stamp(_ url: URL) -> [FileAttributeKey: AnyHashable] {
        let all = (try? FileManager.default.attributesOfItem(atPath: url.resolvingSymlinksInPath().path)) ?? [:]
        return all.filter { [.size, .modificationDate, .systemFileNumber].contains($0.key) }.compactMapValues { $0 as? AnyHashable }
    }
    private static func fileSize(_ url: URL) -> Int64? { (try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize).map(Int64.init) }

    // MARK: 解压

    /// plan 是条目序号到相对路径的对应，写进 folder。folder 必须是刚建的空目录：写文件时里面没有任何链接，链接最后才建，所以怎么写都出不去
    static func extract(_ url: URL, _ plan: [Int: [String]], listing: ArchiveListing, into folder: URL, password: String?, limit: Int64, progress: (Int64) -> Void = { _ in }) throws -> ArchiveReport {
        let entries = listing.entries
        var report = ArchiveReport(), left = plan
        var links: [(URL, String)] = [], copies: [(URL, [String])] = [], folders: [(URL, ArchiveEntry)] = [], made: Set<String> = [], written: [Int: URL] = [:]
        let mark = quarantine(url)
        let manager = FileManager.default

        func prepare(_ target: URL) throws {
            let parent = target.deletingLastPathComponent().path
            if made.insert(parent).inserted { try manager.createDirectory(atPath: parent, withIntermediateDirectories: true) }
        }
        if left.isEmpty { return report }
        guard stamp(url) == listing.stamp else { throw ArchiveError.missing }
        let result = try walk(url, single: listing.single, password: password) { index, archive, header in
            guard let relative = left.removeValue(forKey: index), entries.indices.contains(index), !relative.isEmpty else { return !left.isEmpty }
            let entry = entries[index], target = relative.reduce(folder) { $0.appendingPathComponent($1) }
            do {
                switch entry.kind {
                case .folder:
                    try manager.createDirectory(at: target, withIntermediateDirectories: true)
                    folders.append((target, entry))
                case .symlink(let destination): try prepare(target); links.append((target, destination))
                case .hardlink(let source): try prepare(target); copies.append((target, source))
                case .file:
                    try prepare(target)
                    written[index] = try write(archive, entry: entry, sparse: LibArchive.sparseCount(header) > 0, to: target, report: &report, limit: limit, password: password, progress: progress)
                    if let mark { setQuarantine(mark, on: written[index]!) }
                    report.written += 1
                }
            } catch ArchiveError.unreadable(let detail) { report.failures.append("\(relative.joined(separator: "/"))：\(detail)") } // 坏了一个文件，其余的照常解
            catch let error as CocoaError { report.failures.append("\(relative.joined(separator: "/"))：\(error.localizedDescription)") }
            catch let error as POSIXError { report.failures.append("\(relative.joined(separator: "/"))：\(error.localizedDescription)") }
            return !left.isEmpty
        }
        if !left.isEmpty, let problem = result.problem { report.failures.append(problem) }
        if report.written == 0, folders.isEmpty, links.isEmpty, copies.isEmpty { throw report.failures.first.map(ArchiveError.unreadable) ?? .missing }

        // 硬链接：复制已经解出来的那份。磁盘支持克隆时不占空间，不支持的（如 U 盘）每份都要实际写一遍，算进总量
        let byPath = Dictionary(written.map { (entries[$0.key].path, $0.value) }, uniquingKeysWith: { $1 })
        let clones = (try? folder.resourceValues(forKeys: [.volumeSupportsFileCloningKey]).volumeSupportsFileCloning) == true
        for (target, source) in copies {
            try Task.checkCancellation()
            guard let from = byPath[source] else { report.links += 1; continue }
            let size = clones ? 0 : fileSize(from) ?? 0
            guard size <= limit - report.bytes else { throw ArchiveError.tooLarge(limit) }
            guard (try? manager.copyItem(at: from, to: target)) != nil else { report.links += 1; continue }
            report.written += 1
            report.bytes += size
        }
        for (target, destination) in links where symlink(destination, target.path) != 0 { report.links += 1 }
        // 全部建好后再看每个链接实际通向哪里，绕几层都算得准
        let root = folder.resolvingSymlinksInPath().path
        for (target, _) in links {
            guard let real = realpath(target.path, nil) else { if unlink(target.path) == 0 { report.links += 1 }; continue }
            defer { free(real) }
            let path = String(cString: real)
            if path.hasPrefix(canonical(root) + "/") { report.written += 1 } else { unlink(target.path); report.links += 1 }
        }
        for (target, entry) in folders.reversed() {
            chmod(target.path, entry.permissions & 0o777 | 0o700)
            if let date = entry.modified { try? manager.setAttributes([.modificationDate: date], ofItemAtPath: target.path) }
        }
        return report
    }

    private static func canonical(_ path: String) -> String {
        guard let real = realpath(path, nil) else { return path }
        defer { free(real) }
        return String(cString: real)
    }

    private static func write(_ archive: LibArchive.Handle, entry: ArchiveEntry, sparse: Bool, to wanted: URL, report: inout ArchiveReport, limit: Int64, password: String?, progress: (Int64) -> Void) throws -> URL {
        var target = wanted
        var file = open(target.path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
        if file < 0, errno == EEXIST {
            // 只差大小写的两个文件不能互相覆盖
            target = freeName(target.lastPathComponent, in: target.deletingLastPathComponent())
            file = open(target.path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
        }
        guard file >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        defer { close(file) }
        var buffer: UnsafeRawPointer?, count = 0, offset: Int64 = 0, end: Int64 = 0
        do {
            while true {
                try Task.checkCancellation()
                let code = LibArchive.block(archive, &buffer, &count, &offset)
                if code == LibArchive.end { break }
                guard code == LibArchive.ok || code == LibArchive.warning && !entry.encrypted else { throw failure(archive, encrypted: entry.encrypted, password: password) }
                guard let buffer, count > 0 else { continue }
                // 以实际解出的字节为准，不信压缩包自己写的大小
                guard offset >= 0, report.bytes + Int64(count) <= limit, offset <= limit else { throw ArchiveError.tooLarge(limit) }
                var done = 0
                while done < count {
                    let wrote = pwrite(file, buffer + done, count - done, offset + Int64(done))
                    guard wrote > 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
                    done += wrote
                }
                end = max(end, offset + Int64(count))
                report.bytes += Int64(count)
                progress(report.bytes)
            }
            // 末尾是空洞的稀疏文件，补足长度
            if let size = entry.size, size > end, sparse || end > 0 || size < 1 << 20 {
                guard size <= limit else { throw ArchiveError.tooLarge(limit) }
                guard ftruncate(file, size) == 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
            }
        } catch {
            unlink(target.path)
            throw error
        }
        fchmod(file, entry.permissions & 0o777 | 0o600)
        if let date = entry.modified?.timeIntervalSince1970 {
            var times = [timeval(tv_sec: Int(date), tv_usec: 0), timeval(tv_sec: Int(date), tv_usec: 0)]
            futimes(file, &times)
        }
        return target
    }

    /// 重名时加序号：报告 2.pdf
    static func freeName(_ name: String, in folder: URL) -> URL {
        let base = (name as NSString).deletingPathExtension, ext = (name as NSString).pathExtension
        var candidate = folder.appendingPathComponent(name), number = 2
        // attributesOfItem 不跟随链接，失效的链接也算占用
        while (try? FileManager.default.attributesOfItem(atPath: candidate.path)) != nil {
            candidate = folder.appendingPathComponent(ext.isEmpty ? "\(name) \(number)" : "\(base) \(number).\(ext)")
            number += 1
        }
        return candidate
    }

    // MARK: 隔离标记

    /// 从网上下载的压缩包，解出来的文件也要带上来源标记，系统才会照常检查里面的应用
    private static func quarantine(_ url: URL) -> [UInt8]? {
        let count = getxattr(url.path, "com.apple.quarantine", nil, 0, 0, 0)
        guard count > 0 else { return nil }
        var value = [UInt8](repeating: 0, count: count)
        return getxattr(url.path, "com.apple.quarantine", &value, count, 0, 0) == count ? value : nil
    }
    private static func setQuarantine(_ value: [UInt8], on url: URL) { _ = setxattr(url.path, "com.apple.quarantine", value, value.count, 0, XATTR_NOFOLLOW) }
}
