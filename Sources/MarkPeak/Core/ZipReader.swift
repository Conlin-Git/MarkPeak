import Compression
import Foundation

/// 只读取 zip 里的个别文件：docx、pptx 和实况照片 .livp 都是 zip。支持不压缩和 deflate 两种
struct ZipReader {
    struct Entry { let name: String; let method: UInt16; let packed: Int; let size: Int; let offset: Int }
    private let length: Int
    /// 从某个位置起读多少字节，超出文件时返回 nil
    private let bytes: @Sendable (Int, Int) -> Data?
    let entries: [Entry]
    /// 单个文件解开后的上限，防止压缩炸弹
    static let limit = 200 * 1024 * 1024

    /// 用到哪段读哪段，不映射整个文件：外置盘或网络盘中途断开时，访问映射的内容会直接崩溃
    init?(_ url: URL) {
        guard let file = try? FileHandle(forReadingFrom: url), let length = try? file.seekToEnd() else { return nil }
        self.init(length: Int(length)) { offset, count in
            var data = Data(count: count)
            let got = data.withUnsafeMutableBytes { pread(file.fileDescriptor, $0.baseAddress, count, off_t(offset)) }
            return got == count ? data : nil
        }
    }

    init?(data: Data) { self.init(length: data.count) { data.subdata(in: (data.startIndex + $0)..<(data.startIndex + $0 + $1)) } }

    private init?(length: Int, source: @escaping @Sendable (Int, Int) -> Data?) {
        let bytes: @Sendable (Int, Int) -> Data? = { $0 >= 0 && $1 >= 0 && $0 + $1 <= length ? source($0, $1) : nil }
        (self.length, self.bytes) = (length, bytes)
        // 目录结束标记在文件末尾，后面最多跟 64 KB 注释
        let tail = min(length, 22 + 65_535)
        guard tail >= 22, let last = bytes(length - tail, tail),
              let end = stride(from: tail - 22, through: 0, by: -1).first(where: { last.little($0, 4) == 0x0605_4b50 }) else { return nil }
        let start = Int(last.little(end + 16, 4)), table = bytes(start, min(length - tail + end - start, 64 << 20)) ?? Data()
        var at = 0, entries: [Entry] = []
        for _ in 0..<last.little(end + 10, 2) {
            guard at + 46 <= table.count, table.little(at, 4) == 0x0201_4b50 else { break }
            let nameLength = Int(table.little(at + 28, 2)), extra = Int(table.little(at + 30, 2)), comment = Int(table.little(at + 32, 2))
            guard at + 46 + nameLength <= table.count else { break }
            entries.append(Entry(name: String(decoding: table[(at + 46)..<(at + 46 + nameLength)], as: UTF8.self), method: UInt16(table.little(at + 10, 2)),
                                 packed: Int(table.little(at + 20, 4)), size: Int(table.little(at + 24, 4)), offset: Int(table.little(at + 42, 4))))
            at += 46 + nameLength + extra + comment
        }
        self.entries = entries
    }

    /// 压缩内容的起点。文件自己的头部里，文件名和附加信息的长度可能与目录里的不同
    private func start(_ entry: Entry) -> Int? { bytes(entry.offset, 30).map { entry.offset + 30 + Int($0.little(26, 2) + $0.little(28, 2)) } }

    func read(_ name: String) -> Data? { entries.first { $0.name == name }.flatMap(read) }

    func read(_ entry: Entry) -> Data? {
        guard entry.size <= Self.limit, let packed = start(entry).flatMap({ bytes($0, entry.packed) }) else { return nil }
        if entry.method == 0 { return packed }
        guard entry.method == 8 else { return nil }
        if entry.size == 0 { return Data() }
        guard entry.packed > 0 else { return nil }
        var output = Data(count: entry.size)
        let written = output.withUnsafeMutableBytes { target in
            packed.withUnsafeBytes { source in
                compression_decode_buffer(target.bindMemory(to: UInt8.self).baseAddress!, entry.size, source.bindMemory(to: UInt8.self).baseAddress!, entry.packed, nil, COMPRESSION_ZLIB)
            }
        }
        return written == entry.size ? output : nil
    }

    /// 边解边写，实际大小超过目录里写的就停下。不占内存，上限比 read 宽，实况照片的视频可以有 300 MB
    func extract(_ entry: Entry, to target: URL, limit: Int = 300 << 20) throws {
        guard (entry.method == 0 ? entry.packed : entry.size) <= limit else { throw CocoaError(.fileReadTooLarge) }
        guard let start = start(entry), start + entry.packed <= length else { throw CocoaError(.fileReadCorruptFile) }
        let end = start + entry.packed
        var offset = start
        func next(_ count: Int) -> Data? {
            let from = offset
            offset = min(end, from + count)
            return from < offset ? bytes(from, offset - from) : nil
        }
        guard FileManager.default.createFile(atPath: target.path, contents: nil) else { throw CocoaError(.fileWriteUnknown) }
        let file = try FileHandle(forWritingTo: target)
        defer { try? file.close() }
        switch entry.method {
        case 0:
            while offset < end {
                guard let chunk = next(1 << 20) else { throw CocoaError(.fileReadCorruptFile) }
                try file.write(contentsOf: chunk)
            }
        case 8:
            var written = 0
            let filter = try InputFilter(.decompress, using: .zlib) { next($0) }
            while let chunk = try filter.readData(ofLength: 1 << 18), !chunk.isEmpty {
                written += chunk.count
                guard written <= entry.size else { throw CocoaError(.fileReadCorruptFile) }
                try file.write(contentsOf: chunk)
            }
            guard written == entry.size else { throw CocoaError(.fileReadCorruptFile) }
        default: throw CocoaError(.fileReadCorruptFile)
        }
    }
}
