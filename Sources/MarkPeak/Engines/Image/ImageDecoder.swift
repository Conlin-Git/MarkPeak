import CoreGraphics
import ImageIO
import UniformTypeIdentifiers

struct PictureInfo: Equatable, Sendable {
    var type: UTType?
    /// 按拍摄方向转正后的像素
    var size: CGSize
    var orientation = 1
    var page = 0
    var pages = 1
    var isAnimated = false
    var isHDR = false
    /// 按 HDR 解码。在不支持的屏幕上系统会把它整体压暗，所以那时仍用普通画面
    var showsHDR = false
    var isRaw = false
    var isVector = false
    /// 图标文件里的多页是同一图案的不同尺寸
    var isIcon: Bool { type == .icns || type == .ico }
}

/// 一张可以显示的图片。大图先是缩小的预览，full 为 false
final class LoadedPicture: @unchecked Sendable {
    let url: URL
    /// 实际读取的文件：.livp 是解包出来的图片，其余与 url 相同
    let content: URL
    let live: LivePair?
    let image: CGImage
    let info: PictureInfo
    let isFull: Bool
    /// 读取时文件的修改时间，覆盖原图前用来判断有没有被别的应用改过
    let modified: Date?

    init(url: URL, content: URL, live: LivePair?, image: CGImage, info: PictureInfo, isFull: Bool, modified: Date? = nil) {
        (self.url, self.content, self.live, self.image, self.info, self.isFull, self.modified) = (url, content, live, image, info, isFull, modified)
    }
}

enum ImageDecoder {
    /// 预览图的长边，够铺满常见窗口
    static let previewLimit = 2560

    static func load(_ url: URL, page: Int? = nil, hdr: Bool = false) -> LoadedPicture? {
        var content = url, live: LivePair?
        if url.pathExtension.lowercased() == "livp", let pair = try? LivePair.unpack(url) {
            (content, live) = (pair.still, pair)
        } else { live = LivePair.beside(url) }
        let modified = date(content)
        guard let source = CGImageSourceCreateWithURL(content as CFURL, [kCGImageSourceShouldCache: false] as CFDictionary) else { return nil }
        var info = info(source, page: page)
        info.showsHDR = info.isHDR && hdr
        guard info.size.width > 0, info.size.height > 0 else { return nil }
        let small = !info.isRaw && max(info.size.width, info.size.height) <= Double(previewLimit)
        if small, let image = full(source, info) { return LoadedPicture(url: url, content: content, live: live, image: image, info: info, isFull: true, modified: modified) }
        let quick = info.isRaw ? RawPreview.image(content, orientation: info.orientation, limit: previewLimit) : nil
        guard let image = quick ?? preview(source, info) ?? full(source, info) else { return nil }
        return LoadedPicture(url: url, content: content, live: live, image: image, info: info, isFull: false, modified: modified)
    }

    static func date(_ url: URL) -> Date? { (try? FileManager.default.attributesOfItem(atPath: url.path))?[.modificationDate] as? Date }

    static func info(_ source: CGImageSource, page: Int? = nil) -> PictureInfo {
        let count = CGImageSourceGetCount(source), type = (CGImageSourceGetType(source) as String?).flatMap { UTType($0) }
        func properties(_ index: Int) -> [CFString: Any] { CGImageSourceCopyPropertiesAtIndex(source, index, nil) as? [CFString: Any] ?? [:] }
        func size(_ values: [CFString: Any]) -> CGSize { CGSize(width: values[kCGImagePropertyPixelWidth] as? Double ?? 0, height: values[kCGImagePropertyPixelHeight] as? Double ?? 0) }
        let isIcon = type == .icns || type == .ico
        // 图标默认显示最大的
        let index = page.map { min(max(0, $0), max(0, count - 1)) } ?? (isIcon ? (0..<count).max { size(properties($0)).width < size(properties($1)).width } ?? 0 : CGImageSourceGetPrimaryImageIndex(source))
        let values = properties(index)
        var info = PictureInfo(type: type, size: size(values), page: index, pages: max(1, count))
        info.orientation = values[kCGImagePropertyOrientation] as? Int ?? 1
        if info.orientation > 4 { info.size = CGSize(width: info.size.height, height: info.size.width) }
        info.isRaw = type?.conforms(to: .rawImage) == true
        info.isAnimated = count > 1 && [kCGImagePropertyGIFDictionary, kCGImagePropertyPNGDictionary, kCGImagePropertyWebPDictionary, kCGImagePropertyHEICSDictionary].contains { key in
            (values[key] as? [CFString: Any])?.keys.contains { ($0 as String).contains("DelayTime") } == true
        }
        info.isHDR = gainMaps(source, index).isEmpty == false || (values[kCGImagePropertyProfileName] as? String).map { $0.contains("PQ") || $0.contains("HLG") } == true
        return info
    }

    static func gainMaps(_ source: CGImageSource, _ index: Int) -> [(type: CFString, info: [CFString: Any])] {
        var types = [kCGImageAuxiliaryDataTypeHDRGainMap]
        if #available(macOS 15, *) { types.append(kCGImageAuxiliaryDataTypeISOGainMap) }
        return types.compactMap { type in (CGImageSourceCopyAuxiliaryDataInfoAtIndex(source, index, type) as? [CFString: Any]).map { (type, $0) } }
    }

    static func preview(_ source: CGImageSource, _ info: PictureInfo, limit: Int = previewLimit) -> CGImage? {
        var options: [CFString: Any] = [kCGImageSourceCreateThumbnailWithTransform: true, kCGImageSourceThumbnailMaxPixelSize: limit, kCGImageSourceShouldCacheImmediately: true,
                                        // RAW 冲洗较慢，文件里有预览图就用预览图
                                        info.isRaw ? kCGImageSourceCreateThumbnailFromImageIfAbsent : kCGImageSourceCreateThumbnailFromImageAlways: true]
        if info.showsHDR { options[kCGImageSourceDecodeRequest] = kCGImageSourceDecodeToHDR }
        return CGImageSourceCreateThumbnailAtIndex(source, info.page, options as CFDictionary)
    }

    /// 全分辨率，已转正
    static func full(_ source: CGImageSource, _ info: PictureInfo) -> CGImage? {
        var options: [CFString: Any] = [kCGImageSourceShouldCacheImmediately: true]
        if info.showsHDR { options[kCGImageSourceDecodeRequest] = kCGImageSourceDecodeToHDR }
        return CGImageSourceCreateImageAtIndex(source, info.page, options as CFDictionary).flatMap { PictureCrop.apply(.init(), to: $0, orientation: info.orientation) }
    }

    static func full(_ picture: LoadedPicture) -> CGImage? {
        CGImageSourceCreateWithURL(picture.content as CFURL, [kCGImageSourceShouldCache: false] as CFDictionary).flatMap { full($0, picture.info) }
    }
}

/// 同一文件夹里的图片，与访达按名称排序的顺序相同
enum FolderPictures {
    static func list(beside url: URL) -> [URL] {
        let folder = url.deletingLastPathComponent()
        let items = (try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles])) ?? []
        return items.filter { FileKindRouter.kind(named: $0.lastPathComponent) == .image }.sorted { $0.lastPathComponent.localizedStandardCompare($1.lastPathComponent) == .orderedAscending }
    }

    static func index(of url: URL, in list: [URL]) -> Int? {
        let name = url.lastPathComponent
        return list.firstIndex { $0.lastPathComponent == name }
    }

    /// 列这些文件夹会弹出系统的访问授权，等用户切图时再列
    static func asksPermission(_ url: URL, home: URL = FileManager.default.homeDirectoryForCurrentUser) -> Bool {
        let path = url.deletingLastPathComponent().resolvingSymlinksInPath().path, root = home.resolvingSymlinksInPath().path
        return path.hasPrefix("/Volumes/") || ["Desktop", "Documents", "Downloads", "Library/Mobile Documents", "Library/CloudStorage"].contains { (path + "/").hasPrefix(root + "/" + $0 + "/") }
    }
}
