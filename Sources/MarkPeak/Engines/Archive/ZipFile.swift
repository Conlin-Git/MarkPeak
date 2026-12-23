import Compression
import Foundation

/// 直接读 zip 的中央目录：libarchive 不给出压缩后的大小，电子书也要按路径随机取文件
final class ZipFile: @unchecked Sendable {
    struct Item: Sendable {
        let name: Data
        let method: UInt16
        let packed: Int64
        let size: Int64
        let offset: Int64
        let encrypted: Bool
    }

    private let file: Int32
    private(set) var items: [Item] = []

    init?(_ url: URL) {
        file = open(url.path, O_RDONLY | O_CLOEXEC)
        guard file >= 0, let found = directory() else { return nil } // deinit 负责关闭
        items = found
    }
    deinit { if file >= 0 { close(file) } }

    private func bytes(at offset: Int64, count: Int) -> Data? {
        guard offset >= 0, count >= 0 else { return nil }
        var data = Data(count: count)
        let got = data.withUnsafeMutableBytes { pread(file, $0.baseAddress, count, offset) }
        return got == count ? data : nil
    }

    private func directory() -> [Item]? {
        let length = Int64(lseek(file, 0, SEEK_END))
        let tail = Int(min(length, 65_557))
        guard tail >= 22, let end = bytes(at: length - Int64(tail), count: tail),
              let at = stride(from: tail - 22, through: 0, by: -1).first(where: { end.little($0, 4) == 0x0605_4b50 }) else { return nil }
        let place = length - Int64(tail) + Int64(at)
        var size = Int64(end.little(at + 12, 4)), start = Int64(end.little(at + 16, 4)), stop = place
        // 超过 4 GB 或 65535 项时，真正的位置在 zip64 记录里
        if let locator = bytes(at: place - 20, count: 20), locator.little(0, 4) == 0x0706_4b50,
           let record = bytes(at: Int64(truncatingIfNeeded: locator.little(8, 8)), count: 56), record.little(0, 4) == 0x0606_4b50 {
            size = Int64(truncatingIfNeeded: record.little(40, 8))
            start = Int64(truncatingIfNeeded: record.little(48, 8))
            stop = Int64(truncatingIfNeeded: locator.little(8, 8))
        }
        // 这些数字都是压缩包自己写的。先确认在文件范围内，后面的加减才不会溢出；目录上限约合 170 万个文件
        guard size >= 0, size <= min(length, 256 << 20), start >= 0, start <= length else { return nil }
        // 自解压文件前面多出一段程序，记录的位置要整体后移
        let shift = max(0, stop - size - start)
        guard let table = bytes(at: start + shift, count: Int(size)) else { return nil }
        var found: [Item] = [], index = 0
        while index + 46 <= table.count, table.little(index, 4) == 0x0201_4b50 {
            let name = Int(table.little(index + 28, 2)), extra = Int(table.little(index + 30, 2)), comment = Int(table.little(index + 32, 2))
            guard index + 46 + name + extra <= table.count else { break }
            var packed = table.little(index + 20, 4), full = table.little(index + 24, 4), offset = table.little(index + 42, 4)
            var at = index + 46 + name
            while at + 4 <= index + 46 + name + extra {
                let length = Int(table.little(at + 2, 2)), limit = min(at + 4 + length, index + 46 + name + extra)
                if table.little(at, 2) == 1 {
                    var field = at + 4
                    func take(_ value: inout UInt64) {
                        guard value == 0xFFFF_FFFF, field + 8 <= limit else { return }
                        value = table.little(field, 8)
                        field += 8
                    }
                    take(&full); take(&packed); take(&offset)
                }
                at += 4 + length
            }
            found.append(Item(name: table.subdata(in: (index + 46)..<(index + 46 + name)), method: UInt16(table.little(index + 10, 2)), packed: Int64(clamping: packed), size: Int64(clamping: full),
                              offset: Int64(clamping: offset).addingReportingOverflow(shift).partialValue, encrypted: table.little(index + 8, 2) & 1 == 1))
            index += 46 + name + extra + comment
        }
        return found
    }

    /// 取出一个文件。只支持电子书会用到的存储和 deflate，超过上限不解
    func read(_ item: Item, limit: Int = 256 << 20) -> Data? {
        guard !item.encrypted, item.size <= limit, item.packed <= limit, let head = bytes(at: item.offset, count: 30), head.little(0, 4) == 0x0403_4b50,
              let packed = bytes(at: item.offset + 30 + Int64(head.little(26, 2) + head.little(28, 2)), count: Int(item.packed)) else { return nil }
        if item.method == 0 { return packed }
        guard item.method == 8 else { return nil }
        guard item.size > 0 else { return Data() }
        guard item.packed > 0 else { return nil }
        var output = Data(count: Int(item.size))
        let count = output.withUnsafeMutableBytes { target in
            packed.withUnsafeBytes { source in
                compression_decode_buffer(target.bindMemory(to: UInt8.self).baseAddress!, target.count, source.bindMemory(to: UInt8.self).baseAddress!, source.count, nil, COMPRESSION_ZLIB)
            }
        }
        return count == output.count ? output : nil
    }
}

extension Data {
    /// 小端整数。越界的字节按 0
    func little(_ offset: Int, _ count: Int) -> UInt64 {
        var value: UInt64 = 0
        for index in 0..<count where offset + index >= 0 && offset + index < self.count { value |= UInt64(self[startIndex + offset + index]) << (8 * UInt64(index)) }
        return value
    }
}
