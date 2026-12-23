import CoreGraphics
import Foundation
import ImageIO

/// 拍摄信息面板的内容。位置只显示经纬度，不联网查地名
enum PictureDetails {
    struct Group: Identifiable, Equatable {
        let title: String
        let rows: [Row]
        var id: String { title }
    }
    struct Row: Identifiable, Equatable {
        let name: String
        let value: String
        var id: String { name }
    }

    static func groups(_ content: URL, info: PictureInfo) -> [Group] {
        guard let source = CGImageSourceCreateWithURL(content as CFURL, nil), let values = CGImageSourceCopyPropertiesAtIndex(source, info.page, nil) as? [CFString: Any] else { return [] }
        return groups(values, info: info)
    }

    static func groups(_ values: [CFString: Any], info: PictureInfo) -> [Group] {
        func part(_ key: CFString) -> [CFString: Any] { values[key] as? [CFString: Any] ?? [:] }
        let exif = part(kCGImagePropertyExifDictionary), tiff = part(kCGImagePropertyTIFFDictionary), gps = part(kCGImagePropertyGPSDictionary)
        func text(_ value: Any?) -> String? { (value as? String)?.trimmingCharacters(in: .whitespacesAndNewlines.union(.controlCharacters)).nonEmpty }
        func number(_ value: Any?) -> Double? { (value as? NSNumber)?.doubleValue }
        func rows(_ items: [(String, String?)]) -> [Row] { items.compactMap { name, value in value.map { Row(name: name, value: $0) } } }

        let make = text(tiff[kCGImagePropertyTIFFMake]), model = text(tiff[kCGImagePropertyTIFFModel])
        let camera = [make.flatMap { maker in model?.lowercased().hasPrefix(maker.lowercased()) == true ? nil : maker }, model].compactMap { $0 }.joined(separator: " ").nonEmpty
        let focal = number(exif[kCGImagePropertyExifFocalLength]).map { "\(plain($0)) mm" }
        let equivalent = number(exif[kCGImagePropertyExifFocalLenIn35mmFilm]).flatMap { $0 > 0 ? "（等效 \(plain($0)) mm）" : nil }
        let speeds = (exif[kCGImagePropertyExifISOSpeedRatings] as? [NSNumber])?.first
        let shooting = rows([
            ("时间", text(exif[kCGImagePropertyExifDateTimeOriginal] ?? tiff[kCGImagePropertyTIFFDateTime]).map(date)),
            ("相机", camera),
            ("镜头", text(exif[kCGImagePropertyExifLensModel])),
            ("焦距", focal.map { $0 + (equivalent ?? "") }),
            ("光圈", number(exif[kCGImagePropertyExifFNumber]).map { "ƒ/\(plain($0))" }),
            ("快门", number(exif[kCGImagePropertyExifExposureTime]).map(shutter)),
            ("ISO", speeds.map(\.stringValue)),
            ("曝光补偿", number(exif[kCGImagePropertyExifExposureBiasValue]).flatMap { abs($0) < 0.01 ? nil : ($0 > 0 ? "+" : "") + plain($0) + " EV" }),
        ])

        let pixels = info.size.width * info.size.height / 10_000
        // 横着存的竖拍照片：按看到的方向写宽高
        let turned = ((values[kCGImagePropertyOrientation] as? NSNumber)?.intValue ?? 1) >= 5
        let picture = rows([
            ("尺寸", "\(Int(turned ? info.size.height : info.size.width)) × \(Int(turned ? info.size.width : info.size.height))"),
            ("像素", pixels >= 100 ? "\(Int(pixels.rounded())) 万" : nil),
            ("格式", info.type.map { ($0.preferredFilenameExtension ?? $0.identifier).uppercased() }),
            ("色彩", text(values[kCGImagePropertyProfileName]) ?? text(values[kCGImagePropertyColorModel])),
            ("位深", number(values[kCGImagePropertyDepth]).map { "\(Int($0)) 位" }),
            ("分辨率", number(values[kCGImagePropertyDPIWidth]).map { "\(Int($0.rounded())) DPI" }),
            ("动态范围", info.isHDR ? "HDR" : nil),
            (info.isAnimated ? "帧数" : "页数", info.pages > 1 ? "\(info.pages)" : nil),
        ])

        func degree(_ value: CFString, _ side: CFString) -> String? {
            guard let amount = number(gps[value]), let mark = text(gps[side]) else { return nil }
            return String(format: "%.5f° %@", amount, mark)
        }
        let below = (gps[kCGImagePropertyGPSAltitudeRef] as? NSNumber)?.intValue == 1
        let place = rows([
            ("纬度", degree(kCGImagePropertyGPSLatitude, kCGImagePropertyGPSLatitudeRef)),
            ("经度", degree(kCGImagePropertyGPSLongitude, kCGImagePropertyGPSLongitudeRef)),
            ("海拔", number(gps[kCGImagePropertyGPSAltitude]).map { "\(below ? "-" : "")\(plain($0, digits: 0)) 米" }),
        ])
        return [Group(title: "拍摄", rows: shooting), Group(title: "图片", rows: picture), Group(title: "位置", rows: place)].filter { !$0.rows.isEmpty }
    }

    static func shutter(_ seconds: Double) -> String {
        seconds > 0 && seconds < 0.4 ? "1/\(Int((1 / seconds).rounded())) 秒" : "\(plain(seconds)) 秒"
    }

    /// EXIF 的时间不带时区，原样换个写法
    private static func date(_ value: String) -> String {
        let parts = value.split(separator: " ")
        return parts.count == 2 ? parts[0].replacingOccurrences(of: ":", with: "-") + " " + parts[1] : value
    }

    private static func plain(_ value: Double, digits: Int = 2) -> String { value.formatted(.number.precision(.fractionLength(0...digits)).grouping(.never)) }
}

private extension String { var nonEmpty: String? { isEmpty ? nil : self } }
