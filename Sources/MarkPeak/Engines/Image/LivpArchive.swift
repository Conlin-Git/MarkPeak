import Compression
import Foundation

/// 只认存储和 deflate 两种方式的最小 zip 读取器，用来拆 .livp
struct LivpArchive {
    struct Entry {
        let name: String
        let method: Int
        let packed: Int
        let size: Int
        fileprivate let header: Int
    }

    let entries: [Entry]
    private let data: Data

    init(_ url: URL) throws {
        data = try Data(contentsOf: url, options: .alwaysMapped)
        let data = data
        func number(_ offset: Int, _ bytes: Int) -> Int? {
            guard offset >= 0, offset + bytes <= data.count else { return nil }
            return (0..<bytes).reduce(0) { $0 | Int(data[data.startIndex + offset + $1]) << (8 * $1) }
        }
        // 目录的位置写在文件末尾，后面最多跟 64 KB 注释
        let tail = max(0, data.count - 65_557)
        guard data.count >= 22, let end = stride(from: data.count - 22, through: tail, by: -1).first(where: { number($0, 4) == 0x0605_4b50 }),
              let count = number(end + 10, 2), var at = number(end + 16, 4) else { throw CocoaError(.fileReadCorruptFile) }
        var found: [Entry] = []
        for _ in 0..<count {
            guard number(at, 4) == 0x0201_4b50, let method = number(at + 10, 2), let packed = number(at + 20, 4), let size = number(at + 24, 4), let length = number(at + 28, 2),
                  let extra = number(at + 30, 2), let comment = number(at + 32, 2), let header = number(at + 42, 4), at + 46 + length <= data.count else { throw CocoaError(.fileReadCorruptFile) }
            let name = data[data.startIndex + at + 46..<data.startIndex + at + 46 + length]
            found.append(Entry(name: String(decoding: name, as: UTF8.self), method: method, packed: packed, size: size, header: header))
            at += 46 + length + extra + comment
        }
        entries = found
    }

    /// 边解边写，实际大小超过目录里写的就停下
    func extract(_ entry: Entry, to target: URL) throws {
        func number(_ offset: Int) throws -> Int {
            guard offset + 2 <= data.count else { throw CocoaError(.fileReadCorruptFile) }
            return Int(data[data.startIndex + offset]) | Int(data[data.startIndex + offset + 1]) << 8
        }
        let start = entry.header + 30 + (try number(entry.header + 26)) + (try number(entry.header + 28))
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
