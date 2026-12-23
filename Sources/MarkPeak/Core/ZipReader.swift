import Compression
import Foundation

/// 只读取 zip 里的个别文件：docx、pptx 和实况照片 .livp 都是 zip。支持不压缩和 deflate 两种
struct ZipReader {
    struct Entry { let name: String; let method: UInt16; let packed: Int; let size: Int; let offset: Int }
    private let data: Data
    let entries: [Entry]
    /// 单个文件解开后的上限，防止压缩炸弹
    static let limit = 200 * 1024 * 1024

    init?(_ url: URL) {
        guard let data = try? Data(contentsOf: url, options: .alwaysMapped) else { return nil }
        self.init(data: data)
    }

    init?(data: Data) {
        let data = data.startIndex == 0 ? data : Data(data)
        func u16(_ at: Int) -> Int { Int(data[at]) | Int(data[at + 1]) << 8 }
        func u32(_ at: Int) -> Int { u16(at) | u16(at + 2) << 16 }
        // 目录结束标记在文件末尾，后面最多跟 64 KB 注释
        guard data.count >= 22 else { return nil }
        var end = data.count - 22
        let floor = max(0, end - 65_535)
        while end >= floor, u32(end) != 0x0605_4b50 { end -= 1 }
        guard end >= floor else { return nil }
        var at = u32(end + 16), entries: [Entry] = []
        for _ in 0..<u16(end + 10) {
            guard at >= 0, at + 46 <= data.count, u32(at) == 0x0201_4b50 else { break }
            let nameLength = u16(at + 28), extra = u16(at + 30), comment = u16(at + 32)
            guard at + 46 + nameLength <= data.count else { break }
            entries.append(Entry(name: String(decoding: data[(at + 46)..<(at + 46 + nameLength)], as: UTF8.self), method: UInt16(u16(at + 10)),
                                 packed: u32(at + 20), size: u32(at + 24), offset: u32(at + 42)))
            at += 46 + nameLength + extra + comment
        }
        self.data = data
        self.entries = entries
    }

    func read(_ name: String) -> Data? { entries.first { $0.name == name }.flatMap(read) }

    func read(_ entry: Entry) -> Data? {
        func u16(_ at: Int) -> Int { Int(data[at]) | Int(data[at + 1]) << 8 }
        guard entry.size <= Self.limit, entry.offset + 30 <= data.count else { return nil }
        let start = entry.offset + 30 + u16(entry.offset + 26) + u16(entry.offset + 28)
        guard start + entry.packed <= data.count else { return nil }
        let packed = data[start..<(start + entry.packed)]
        if entry.method == 0 { return Data(packed) }
        guard entry.method == 8 else { return nil }
        if entry.size == 0 { return Data() }
        var output = Data(count: entry.size)
        let written = output.withUnsafeMutableBytes { target in
            packed.withUnsafeBytes { source in
                compression_decode_buffer(target.bindMemory(to: UInt8.self).baseAddress!, entry.size, source.bindMemory(to: UInt8.self).baseAddress!, entry.packed, nil, COMPRESSION_ZLIB)
            }
        }
        return written == entry.size ? output : nil
    }

    /// 边解边写，实际大小超过目录里写的就停下
    func extract(_ entry: Entry, to target: URL) throws {
        func number(_ offset: Int) throws -> Int {
            guard offset + 2 <= data.count else { throw CocoaError(.fileReadCorruptFile) }
            return Int(data[data.startIndex + offset]) | Int(data[data.startIndex + offset + 1]) << 8
        }
        let start = entry.offset + 30 + (try number(entry.offset + 26)) + (try number(entry.offset + 28))
        guard start + entry.packed <= data.count else { throw CocoaError(.fileReadCorruptFile) }
        let packed = data[data.startIndex + start..<data.startIndex + start + entry.packed]
        guard FileManager.default.createFile(atPath: target.path, contents: nil) else { throw CocoaError(.fileWriteUnknown) }
        let file = try FileHandle(forWritingTo: target)
        defer { try? file.close() }
        switch entry.method {
        case 0: try file.write(contentsOf: packed)
        case 8:
            var offset = packed.startIndex, written = 0
            let filter = try InputFilter(.decompress, using: .zlib) { (length: Int) -> Data? in
                let next = min(packed.endIndex, offset + length)
                defer { offset = next }
                return offset < next ? packed[offset..<next] : nil
            }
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
