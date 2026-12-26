import CoreGraphics
import Foundation
import ImageIO
import UniformTypeIdentifiers

enum PictureFormat: String, CaseIterable, Identifiable, Sendable {
    case jpeg, png, heic, avif, tiff, gif, bmp, webp
    var id: String { rawValue }

    var title: String {
        switch self {
        case .jpeg: return "JPG"
        case .webp: return "WebP"
        default: return rawValue.uppercased()
        }
    }
    var type: UTType {
        switch self {
        case .jpeg: return .jpeg
        case .png: return .png
        case .heic: return .heic
        case .avif: return UTType("public.avif") ?? UTType(importedAs: "public.avif")
        case .tiff: return .tiff
        case .gif: return .gif
        case .bmp: return .bmp
        case .webp: return .webP
        }
    }
    var ext: String { self == .jpeg ? "jpg" : rawValue }
    var isLossy: Bool { [.jpeg, .heic, .avif, .webp].contains(self) }
    var keepsAlpha: Bool { self != .jpeg && self != .bmp }
    /// 系统能不能写这种格式。macOS 26 仍不能写 WebP，以后支持了会自动可用
    var isWritable: Bool { Self.writable.contains(type.identifier) }
    private static let writable = Set(CGImageDestinationCopyTypeIdentifiers() as? [String] ?? [])

    init?(_ type: UTType?) {
        guard let type, let match = Self.allCases.first(where: { $0.type == type }) else { return nil }
        self = match
    }
}

/// 按编辑参数从原图生成文件，保留拍摄信息、色彩空间和 HDR 增益图
enum PictureWriter {
    struct Failure: LocalizedError {
        let errorDescription: String?
        static let read = Failure(errorDescription: "无法读取原图，没有写入任何内容。")
        static let write = Failure(errorDescription: "无法生成图片，原文件没有改动。")
        static func unsupported(_ format: PictureFormat) -> Failure { Failure(errorDescription: "系统不能写 \(format.title) 格式，请改存 HEIC、AVIF 或 PNG。") }
    }

    /// 先写到临时文件，成功后再替换，失败时原文件不受影响
    static func replace(_ target: URL, expected: FileRevision? = nil, _ write: (URL) throws -> Bool) throws {
        let folder = try FileManager.default.url(for: .itemReplacementDirectory, in: .userDomainMask, appropriateFor: target, create: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let temporary = folder.appendingPathComponent(target.lastPathComponent)
        guard try write(temporary) else { throw Failure.write }
        try expected?.check(target)
        if FileManager.default.fileExists(atPath: target.path) { _ = try FileManager.default.replaceItemAt(target, withItemAt: temporary) }
        else { try FileManager.default.moveItem(at: temporary, to: target) }
    }

    /// quality 为 nil 时表示写回原文件：能无损就无损
    static func write(_ content: URL, info: PictureInfo, edit: PictureCrop.Edit, format: PictureFormat, quality: Double?, to target: URL, expected: FileRevision? = nil) throws {
        let data = try encode(content, info: info, edit: edit, format: format, quality: quality)
        try replace(target, expected: expected) { try data.write(to: $0); return true }
    }

    static func encode(_ content: URL, info: PictureInfo, edit: PictureCrop.Edit, format: PictureFormat, quality: Double?) throws -> Data {
        guard format.isWritable else { throw Failure.unsupported(format) }
        guard let source = CGImageSourceCreateWithURL(content as CFURL, [kCGImageSourceShouldCache: false] as CFDictionary) else { throw Failure.read }
        let same = info.type == format.type
        if same, quality == nil, edit.isOrientationOnly, info.pages == 1, format == .jpeg || format == .heic, let data = reoriented(source, info, edit) { return data }

        let frames = same && format == .gif ? Array(0..<info.pages) : same && format == .tiff && info.pages > 1 ? Array(0..<info.pages) : [info.page]
        let data = NSMutableData()
        guard let output = CGImageDestinationCreateWithData(data, format.type.identifier as CFString, frames.count, nil) else { throw Failure.write }
        if format == .gif, let container = CGImageSourceCopyProperties(source, nil) as? [CFString: Any], let gif = container[kCGImagePropertyGIFDictionary] {
            CGImageDestinationSetProperties(output, [kCGImagePropertyGIFDictionary: gif] as CFDictionary)
        }
        for index in frames {
            // 多页文件只改当前页，其余原样搬过去
            if format == .tiff, index != info.page { CGImageDestinationAddImageFromSource(output, source, index, nil); continue }
            try autoreleasepool {
                guard let original = CGImageSourceCreateImageAtIndex(source, index, nil) else { throw Failure.read }
                guard var image = PictureCrop.apply(edit, to: original, orientation: info.orientation) else { throw Failure.write }
                if !format.keepsAlpha { image = PictureCrop.flattened(image) ?? image }
                CGImageDestinationAddImage(output, image, properties(source, index, image, format, quality ?? 0.95) as CFDictionary)
                if [.jpeg, .heic].contains(format) { addGainMaps(source, index, info, edit, to: output) }
            }
        }
        guard CGImageDestinationFinalize(output) else { throw Failure.write }
        return data as Data
    }

    /// 只改方向标记，像素、增益图和拍摄信息原样保留
    private static func reoriented(_ source: CGImageSource, _ info: PictureInfo, _ edit: PictureCrop.Edit) -> Data? {
        let data = NSMutableData(), options = [kCGImageDestinationOrientation: edit.orientation(from: info.orientation)] as CFDictionary
        guard let type = info.type, let output = CGImageDestinationCreateWithData(data, type.identifier as CFString, 1, nil),
              CGImageDestinationCopyImageSource(output, source, options, nil), let check = CGImageSourceCreateWithData(data, nil) else { return nil }
        return ImageDecoder.info(check).orientation == edit.orientation(from: info.orientation) ? data as Data : nil
    }

    /// 沿用原图的拍摄信息，方向和尺寸改成新图的
    private static func properties(_ source: CGImageSource, _ index: Int, _ image: CGImage, _ format: PictureFormat, _ quality: Double) -> [CFString: Any] {
        var values = CGImageSourceCopyPropertiesAtIndex(source, index, nil) as? [CFString: Any] ?? [:]
        for key in [kCGImagePropertyPixelWidth, kCGImagePropertyPixelHeight, kCGImagePropertyDepth, kCGImagePropertyColorModel, kCGImagePropertyProfileName, kCGImagePropertyHasAlpha, kCGImagePropertyIsIndexed, kCGImagePropertyIsFloat] { values[key] = nil }
        values[kCGImagePropertyOrientation] = 1
        if var tiff = values[kCGImagePropertyTIFFDictionary] as? [CFString: Any] {
            tiff[kCGImagePropertyTIFFOrientation] = 1
            tiff[kCGImagePropertyTIFFCompression] = nil
            values[kCGImagePropertyTIFFDictionary] = tiff
        }
        if format == .tiff {
            var tiff = values[kCGImagePropertyTIFFDictionary] as? [CFString: Any] ?? [:]
            tiff[kCGImagePropertyTIFFCompression] = 5 // LZW
            values[kCGImagePropertyTIFFDictionary] = tiff
        }
        if var exif = values[kCGImagePropertyExifDictionary] as? [CFString: Any] {
            exif[kCGImagePropertyExifPixelXDimension] = image.width
            exif[kCGImagePropertyExifPixelYDimension] = image.height
            values[kCGImagePropertyExifDictionary] = exif
        }
        if format.isLossy { values[kCGImageDestinationLossyCompressionQuality] = quality }
        return values
    }

    /// 增益图记录 HDR 亮度，要和画面做同样的旋转裁切，否则高光会错位
    private static func addGainMaps(_ source: CGImageSource, _ index: Int, _ info: PictureInfo, _ edit: PictureCrop.Edit, to output: CGImageDestination) {
        var turn = edit
        turn.size = nil
        for (type, map) in ImageDecoder.gainMaps(source, index) {
            guard let bytes = map[kCGImageAuxiliaryDataInfoData] as? Data, var about = map[kCGImageAuxiliaryDataInfoDataDescription] as? [CFString: Any],
                  let width = about["Width" as CFString] as? Int, let height = about["Height" as CFString] as? Int, let row = about["BytesPerRow" as CFString] as? Int,
                  (about["PixelFormat" as CFString] as? NSNumber)?.uint32Value == 0x4C30_3038, // 单通道 8 位
                  let provider = CGDataProvider(data: bytes as CFData),
                  let gray = CGImage(width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 8, bytesPerRow: row, space: CGColorSpaceCreateDeviceGray(), bitmapInfo: [], provider: provider, decode: nil, shouldInterpolate: true, intent: .defaultIntent),
                  let turned = PictureCrop.apply(turn, to: gray, orientation: info.orientation), let pixels = turned.dataProvider?.data as Data? else { continue }
            (about["Width" as CFString], about["Height" as CFString], about["BytesPerRow" as CFString]) = (turned.width, turned.height, turned.bytesPerRow)
            about["Orientation" as CFString] = nil
            var changed = map
            changed[kCGImageAuxiliaryDataInfoData] = pixels as CFData
            changed[kCGImageAuxiliaryDataInfoDataDescription] = about as CFDictionary
            CGImageDestinationAddAuxiliaryDataInfo(output, type, changed as CFDictionary)
        }
    }
}
