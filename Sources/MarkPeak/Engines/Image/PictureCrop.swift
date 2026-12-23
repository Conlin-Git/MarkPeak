import CoreGraphics
import Foundation
import ImageIO
import UniformTypeIdentifiers

/// Word 和富文本粘贴不支持在框里裁切，也不支持任意角度旋转。
/// 按网页（markpeak.js 的 photoCover、fitImage）同样的参数生成一张图，效果与页面一致
enum PictureCrop {
    /// 形象照的取景：照片始终铺满相框，转动后也不露角
    struct Photo: Equatable {
        enum Shape: String, CaseIterable, Identifiable {
            case rect, rounded, square, circle
            var id: String { rawValue }
            var title: String {
                switch self {
                case .rect: return "矩形"
                case .rounded: return "圆角"
                case .square: return "方形"
                case .circle: return "圆形"
                }
            }
            /// 高与宽之比
            var tall: Double { self == .rect || self == .rounded ? 7.0 / 5 : 1 }
        }

        var zoom = 1.0
        var turn = 0.0
        /// 取景位置，百分比，50 为居中
        var x = 50.0
        var y = 50.0
        var shape = Shape.rect

        init(zoom: Double = 1, turn: Double = 0, x: Double = 50, y: Double = 50, shape: Shape = .rect) {
            (self.zoom, self.turn, self.x, self.y, self.shape) = (zoom, turn, x, y, shape)
        }

        /// 网页写在图片地址后面的「缩放,角度,横向,纵向,形状」
        init?(_ text: String) {
            let parts = text.components(separatedBy: ",")
            let numbers = parts.prefix(4).compactMap(Double.init).filter(\.isFinite)
            guard parts.count == 5, numbers.count == 4, let shape = Shape(rawValue: parts[4]) else { return nil }
            self.init(zoom: min(5, max(1, numbers[0])), turn: numbers[1], x: min(100, max(0, numbers[2])), y: min(100, max(0, numbers[3])), shape: shape)
        }
    }

    static func render(_ url: URL, photo: Photo) -> (data: Data, ext: String)? {
        guard let image = load(url, limit: 2400) else { return nil }
        let width = 640.0, height = (width * photo.shape.tall).rounded()
        let tall = photo.shape.tall, ratio = Double(image.height) / Double(image.width)
        let angle = photo.turn * .pi / 180, cosine = abs(cos(angle)), sine = abs(sin(angle))
        let need = (x: cosine + tall * sine, y: sine + tall * cosine)
        let across = max(need.x, need.y / ratio) * photo.zoom, down = across * ratio
        let shift = (x: (across - need.x) * (0.5 - photo.x / 100), y: (down - need.y) * (0.5 - photo.y / 100))
        let clear = photo.shape == .rounded || photo.shape == .circle
        guard let context = canvas(width, height, clear: clear) else { return nil }
        let frame = CGRect(x: 0, y: 0, width: width, height: height)
        if clear {
            let radius = photo.shape == .circle ? width / 2 : width / 10
            context.addPath(CGPath(roundedRect: frame, cornerWidth: radius, cornerHeight: radius, transform: nil))
            context.clip()
        }
        // 网页的纵轴向下，这里向上，角度和纵向位移取反
        context.translateBy(x: width / 2, y: height / 2)
        context.rotate(by: -angle)
        context.translateBy(x: shift.x * width, y: -shift.y * width)
        context.draw(image, in: CGRect(x: -across * width / 2, y: -down * width / 2, width: across * width, height: down * width))
        return encode(context, clear: clear)
    }

    static func render(_ url: URL, turn: Double) -> (data: Data, ext: String)? {
        guard turn.isFinite, let image = load(url, limit: 3000) else { return nil }
        let angle = turn * .pi / 180, width = Double(image.width), height = Double(image.height)
        let size = (x: (width * abs(cos(angle)) + height * abs(sin(angle))).rounded(), y: (width * abs(sin(angle)) + height * abs(cos(angle))).rounded())
        // 直角旋转没有空角，照片仍存成 JPEG
        let clear = turn.truncatingRemainder(dividingBy: 90) != 0 || image.alphaInfo != .none && image.alphaInfo != .noneSkipLast && image.alphaInfo != .noneSkipFirst
        guard let context = canvas(size.x, size.y, clear: clear) else { return nil }
        context.translateBy(x: size.x / 2, y: size.y / 2)
        context.rotate(by: -angle)
        context.draw(image, in: CGRect(x: -width / 2, y: -height / 2, width: width, height: height))
        return encode(context, clear: clear)
    }

    /// 已按拍摄方向转正
    private static func load(_ url: URL, limit: Int) -> CGImage? {
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil) else { return nil }
        return CGImageSourceCreateThumbnailAtIndex(source, 0, [kCGImageSourceCreateThumbnailFromImageAlways: true, kCGImageSourceCreateThumbnailWithTransform: true,
                                                               kCGImageSourceThumbnailMaxPixelSize: limit] as CFDictionary)
    }

    private static func canvas(_ width: Double, _ height: Double, clear: Bool) -> CGContext? {
        guard let space = CGColorSpace(name: CGColorSpace.sRGB),
              let context = CGContext(data: nil, width: max(1, Int(width)), height: max(1, Int(height)), bitsPerComponent: 8, bytesPerRow: 0, space: space,
                                      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
        context.interpolationQuality = .high
        if !clear {
            context.setFillColor(CGColor(red: 1, green: 1, blue: 1, alpha: 1))
            context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        }
        return context
    }

    private static func encode(_ context: CGContext, clear: Bool) -> (data: Data, ext: String)? {
        guard let image = context.makeImage() else { return nil }
        let data = NSMutableData()
        let type = clear ? UTType.png : UTType.jpeg
        guard let target = CGImageDestinationCreateWithData(data, type.identifier as CFString, 1, nil) else { return nil }
        CGImageDestinationAddImage(target, image, [kCGImageDestinationLossyCompressionQuality: 0.92] as CFDictionary)
        return CGImageDestinationFinalize(target) ? (data as Data, clear ? "png" : "jpeg") : nil
    }
}

// MARK: - 看图时的编辑

extension PictureCrop {
    /// 依次为翻转、直角旋转、拉直、裁切、缩放。只记参数，保存时从原图一次画成
    struct Edit: Equatable, Sendable {
        var mirrored = false
        /// 顺时针 90° 的次数
        var quarter = 0
        /// 顺时针角度，-45…45。照片随之放大，始终铺满画面不露角
        var straighten = 0.0
        /// 裁切框占旋转后画面的比例，原点在左上角
        var crop = CGRect(x: 0, y: 0, width: 1, height: 1)
        /// 输出像素，nil 为裁切后的原有像素
        var size: CGSize?

        var isIdentity: Bool { self == Edit() }
        /// 只改方向，不动像素
        var isOrientationOnly: Bool { straighten == 0 && size == nil && crop == Edit().crop }

        /// 旋转后、裁切前的画面大小
        func board(_ source: CGSize) -> CGSize { quarter % 2 == 0 ? source : CGSize(width: source.height, height: source.width) }

        func cover(_ board: CGSize) -> Double {
            let angle = abs(straighten) * .pi / 180
            guard angle > 0, board.width > 0, board.height > 0 else { return 1 }
            return max((board.width * cos(angle) + board.height * sin(angle)) / board.width, (board.width * sin(angle) + board.height * cos(angle)) / board.height)
        }

        /// 裁切框对齐到整像素
        func frame(_ board: CGSize) -> CGRect {
            func span(_ from: Double, _ to: Double, _ length: Double) -> (Double, Double) {
                let start = min(length - 1, max(0, (from * length).rounded()))
                return (start, max(1, min(length, (to * length).rounded()) - start))
            }
            let x = span(crop.minX, crop.maxX, board.width), y = span(crop.minY, crop.maxY, board.height)
            return CGRect(x: x.0, y: y.0, width: x.1, height: y.1)
        }

        /// 不缩放时的输出像素。拉直放大的部分不多算
        func natural(_ source: CGSize) -> CGSize {
            let board = board(source), frame = frame(board), zoom = cover(board)
            return CGSize(width: max(1, (frame.width / zoom).rounded()), height: max(1, (frame.height / zoom).rounded()))
        }

        func output(_ source: CGSize) -> CGSize { size ?? natural(source) }

        mutating func turnRight() {
            quarter = (quarter + 1) % 4
            crop = CGRect(x: 1 - crop.maxY, y: crop.minX, width: crop.height, height: crop.width)
            size = size.map { CGSize(width: $0.height, height: $0.width) }
        }
        mutating func turnLeft() { for _ in 0..<3 { turnRight() } }

        mutating func flipHorizontal() {
            mirrored.toggle()
            quarter = (4 - quarter) % 4
            straighten = straighten == 0 ? 0 : -straighten
            crop.origin.x = 1 - crop.maxX
        }
        mutating func flipVertical() {
            flipHorizontal()
            turnRight()
            turnRight()
        }

        /// 重新裁切后，已设的缩放按同样倍数保留
        func rescaled(from old: Edit, source: CGSize) -> Edit {
            var result = self
            result.size = old.size.map { size in
                let factor = size.width / old.natural(source).width, plain = natural(source)
                return CGSize(width: max(1, (plain.width * factor).rounded()), height: max(1, (plain.height * factor).rounded()))
            }
            return result
        }

        /// 与拍摄方向（EXIF 1…8）合并，从未转正的原图一步画到位
        func after(orientation: Int) -> Edit {
            let base = Self.orientations[(1...8).contains(orientation) ? orientation - 1 : 0]
            var result = self
            result.mirrored = mirrored != base.mirrored
            result.quarter = ((mirrored ? quarter - base.quarter : quarter + base.quarter) + 4) % 4
            return result
        }

        /// 只改方向时等价的 EXIF 方向
        func orientation(from original: Int) -> Int {
            let merged = after(orientation: original)
            return Self.orientations.firstIndex { $0.mirrored == merged.mirrored && $0.quarter == merged.quarter }! + 1
        }

        private static let orientations: [(mirrored: Bool, quarter: Int)] =
            [(false, 0), (true, 0), (false, 2), (true, 2), (true, 3), (false, 1), (true, 1), (false, 3)]
    }

    /// scale：image 是缩小的预览图时，它与原图之比
    static func apply(_ edit: Edit, to image: CGImage, orientation: Int = 1, scale: Double = 1) -> CGImage? {
        let turn = edit.after(orientation: orientation)
        guard !turn.isIdentity else { return image }
        let raw = CGSize(width: image.width, height: image.height), board = turn.board(raw)
        let frame = turn.frame(board), zoom = turn.cover(board)
        let output = edit.size.map { CGSize(width: max(1, ($0.width * scale).rounded()), height: max(1, ($0.height * scale).rounded())) } ?? turn.natural(raw)
        guard let context = canvas(like: image, output) else { return nil }
        // 像素一一对应时不插值，保证旋转和裁切不改动颜色
        context.interpolationQuality = turn.straighten == 0 && output == frame.size ? .none : .high
        context.scaleBy(x: output.width / frame.width, y: output.height / frame.height)
        // 裁切框的纵轴向下，画布向上
        context.translateBy(x: board.width / 2 - frame.minX, y: board.height / 2 - (board.height - frame.maxY))
        context.rotate(by: -turn.straighten * .pi / 180)
        let (cosine, sine) = [(1.0, 0.0), (0, -1), (-1, 0), (0, 1)][turn.quarter]
        context.concatenate(CGAffineTransform(a: cosine, b: sine, c: -sine, d: cosine, tx: 0, ty: 0))
        context.scaleBy(x: turn.mirrored ? -zoom : zoom, y: zoom)
        context.draw(image, in: CGRect(x: -raw.width / 2, y: -raw.height / 2, width: raw.width, height: raw.height))
        return context.makeImage()
    }

    static func hasAlpha(_ image: CGImage) -> Bool { ![.none, .noneSkipFirst, .noneSkipLast].contains(image.alphaInfo) }

    /// 沿用原图的色彩空间和位深。索引色、CMYK 等画布不支持的转为 sRGB
    static func canvas(like image: CGImage, _ size: CGSize, opaque: Bool = false) -> CGContext? {
        let alpha = hasAlpha(image) && !opaque
        let own = image.colorSpace.flatMap { $0.supportsOutput && ($0.model == .rgb || $0.model == .monochrome && !hasAlpha(image)) ? $0 : nil }
        let space = own ?? CGColorSpace(name: CGColorSpace.sRGB)!
        let gray = space.model == .monochrome, float = image.bitmapInfo.contains(.floatComponents)
        let info = (gray ? CGImageAlphaInfo.none : alpha ? .premultipliedLast : .noneSkipLast).rawValue
        func make(_ bits: Int, _ extra: UInt32) -> CGContext? {
            CGContext(data: nil, width: Int(size.width), height: Int(size.height), bitsPerComponent: bits, bytesPerRow: 0, space: space, bitmapInfo: info | extra)
        }
        if float, let context = make(32, CGBitmapInfo.floatComponents.rawValue | CGBitmapInfo.byteOrder32Little.rawValue) { return context }
        if image.bitsPerComponent > 8, !float, let context = make(16, CGBitmapInfo.byteOrder16Little.rawValue) { return context }
        return make(8, 0)
    }

    /// 透明部分垫白，用于不支持透明的格式
    static func flattened(_ image: CGImage) -> CGImage? {
        guard hasAlpha(image) else { return image }
        let frame = CGRect(x: 0, y: 0, width: image.width, height: image.height)
        guard let context = canvas(like: image, frame.size, opaque: true) else { return nil }
        context.setFillColor(CGColor(gray: 1, alpha: 1))
        context.fill(frame)
        context.draw(image, in: frame)
        return context.makeImage()
    }
}

/// 裁切框的拖动，坐标都是占画面的比例，原点在左上角
enum CropBox {
    struct Edges: OptionSet {
        let rawValue: Int
        static let left = Self(rawValue: 1), right = Self(rawValue: 2), top = Self(rawValue: 4), bottom = Self(rawValue: 8)
    }

    /// edges 为空时整体移动。ratio 是像素宽高比，nil 为自由裁切
    static func drag(_ start: CGRect, _ edges: Edges, by move: CGSize, ratio: Double?, board: CGSize) -> CGRect {
        guard !edges.isEmpty else {
            return CGRect(x: min(1 - start.width, max(0, start.minX + move.width)), y: min(1 - start.height, max(0, start.minY + move.height)), width: start.width, height: start.height)
        }
        let least = CGSize(width: min(1, 16 / board.width), height: min(1, 16 / board.height))
        guard let ratio else {
            var (left, right, top, bottom) = (start.minX, start.maxX, start.minY, start.maxY)
            if edges.contains(.left) { left = min(right - least.width, max(0, left + move.width)) }
            if edges.contains(.right) { right = max(left + least.width, min(1, right + move.width)) }
            if edges.contains(.top) { top = min(bottom - least.height, max(0, top + move.height)) }
            if edges.contains(.bottom) { bottom = max(top + least.height, min(1, bottom + move.height)) }
            return CGRect(x: left, y: top, width: right - left, height: bottom - top)
        }
        // 固定比例：对边（角）不动，拖单边时另一方向以中线对称伸缩
        let shape = ratio * board.height / board.width
        let across = edges.contains(.left) ? -1.0 : edges.contains(.right) ? 1 : 0, down = edges.contains(.top) ? -1.0 : edges.contains(.bottom) ? 1 : 0
        let anchor = CGPoint(x: across < 0 ? start.maxX : across > 0 ? start.minX : start.midX, y: down < 0 ? start.maxY : down > 0 ? start.minY : start.midY)
        let wide = across == 0 ? 0 : start.width + move.width * across, tall = down == 0 ? 0 : (start.height + move.height * down) * shape
        let room = CGSize(width: across < 0 ? anchor.x : across > 0 ? 1 - anchor.x : 2 * min(anchor.x, 1 - anchor.x),
                          height: down < 0 ? anchor.y : down > 0 ? 1 - anchor.y : 2 * min(anchor.y, 1 - anchor.y))
        let width = min(max(wide, tall, least.width, least.height * shape), room.width, room.height * shape), height = width / shape
        return CGRect(x: across < 0 ? anchor.x - width : across > 0 ? anchor.x : anchor.x - width / 2,
                      y: down < 0 ? anchor.y - height : down > 0 ? anchor.y : anchor.y - height / 2, width: width, height: height)
    }

    /// 选定比例后，以原来的中心放一个尽量大的框
    static func fitted(_ ratio: Double, board: CGSize) -> CGRect {
        let shape = ratio * board.height / board.width
        let width = min(1, shape), height = width / shape
        return CGRect(x: (1 - width) / 2, y: (1 - height) / 2, width: width, height: height)
    }
}
