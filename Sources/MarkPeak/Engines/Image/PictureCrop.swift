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
