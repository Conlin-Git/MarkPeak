import CoreGraphics
import Foundation
import ImageIO

/// 相机写在 RAW 里的 JPEG 预览。系统第一次冲洗 RAW 可能要两三秒，先用它出图。
/// DNG、NEF、ARW、CR2、ORF 都是 TIFF 结构，RAF 的位置写在文件头里，其余格式交给系统
enum RawPreview {
    static func image(_ url: URL, orientation: Int, limit: Int) -> CGImage? {
        guard let data = try? Data(contentsOf: url, options: .alwaysMapped), let range = locate(data),
              let source = CGImageSourceCreateWithData(data.subdata(in: range) as CFData, nil),
              let image = CGImageSourceCreateThumbnailAtIndex(source, 0, [kCGImageSourceCreateThumbnailFromImageAlways: true, kCGImageSourceThumbnailMaxPixelSize: limit, kCGImageSourceShouldCacheImmediately: true] as CFDictionary),
              max(image.width, image.height) >= 640 else { return nil }
        return PictureCrop.apply(.init(), to: image, orientation: orientation)
    }

    /// 最大的一张预览在文件里的位置
    static func locate(_ data: Data) -> Range<Int>? {
        guard data.count > 100 else { return nil }
        func valid(_ start: Int, _ length: Int) -> Range<Int>? {
            guard start > 0, length > 1024, start <= data.count - length, data[start] == 0xFF, data[start + 1] == 0xD8 else { return nil }
            return start..<start + length
        }
        if data.starts(with: Data("FUJIFILM".utf8)) {
            func big(_ at: Int) -> Int { (0..<4).reduce(0) { $0 << 8 | Int(data[at + $1]) } }
            return valid(big(84), big(88))
        }
        let little = data[0] == 0x49
        guard data[0] == data[1], little || data[0] == 0x4D else { return nil }
        func number(_ at: Int, _ bytes: Int) -> Int {
            guard at >= 0, at + bytes <= data.count else { return 0 }
            return (0..<bytes).reduce(0) { $0 | Int(data[at + $1]) << (8 * (little ? $1 : bytes - 1 - $1)) }
        }
        var queue = [number(4, 4)], seen: Set<Int> = [], best: Range<Int>?
        while let at = queue.popLast(), seen.count < 32 {
            guard at > 0, seen.insert(at).inserted else { continue }
            var fields: [Int: Int] = [:]
            let count = min(number(at, 2), 512)
            for index in 0..<count {
                let entry = at + 2 + index * 12, tag = number(entry, 2), amount = number(entry + 4, 4)
                if tag == 330 { // 子目录
                    queue += amount == 1 ? [number(entry + 8, 4)] : (0..<min(amount, 8)).map { number(number(entry + 8, 4) + $0 * 4, 4) }
                } else if amount == 1 { fields[tag] = number(entry + 8, number(entry + 2, 2) == 3 ? 2 : 4) }
            }
            queue.append(number(at + 2 + count * 12, 4))
            // 原始数据也可能用 JPEG 压缩，按色彩类型排除
            let isPicture = ![32803, 34892].contains(fields[262] ?? 0)
            for (start, length) in [(fields[513], fields[514]), isPicture && [6, 7].contains(fields[259] ?? 0) ? (fields[273], fields[279]) : (nil, nil)] {
                if let start, let length, let found = valid(start, length), found.count > best?.count ?? 0 { best = found }
            }
        }
        return best
    }
}
