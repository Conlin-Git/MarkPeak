import AppKit
import CoreImage
import CoreImage.CIFilterBuiltins
import ImageIO
import PDFKit
import UniformTypeIdentifiers

/// 手写的一笔：位置和落笔时间
struct InkStroke {
    struct Point { let place: CGPoint; let time: TimeInterval }
    var points: [Point]
}

/// 把手写轨迹变成平滑的笔画。随笔速变化时写得快则细，写得慢则粗
enum Ink {
    static func path(_ strokes: [InkStroke], width: CGFloat, varies: Bool) -> CGPath {
        let result = CGMutablePath()
        for stroke in strokes {
            let samples = smooth(stroke.points, width: width, varies: varies)
            guard let first = samples.first else { continue }
            if !varies {
                let line = CGMutablePath()
                line.move(to: first.place)
                // 只点了一下也要留下一个点
                if samples.count == 1 { line.addLine(to: CGPoint(x: first.place.x + 0.01, y: first.place.y)) }
                for sample in samples.dropFirst() { line.addLine(to: sample.place) }
                result.addPath(line.copy(strokingWithWidth: width, lineCap: .round, lineJoin: .round, miterLimit: 1))
                continue
            }
            // 相邻两点之间是一段梯形，每个点补一个圆，方向一致，叠在一起没有缝
            for (index, sample) in samples.enumerated() {
                let radius = sample.width / 2
                result.addEllipse(in: CGRect(x: sample.place.x - radius, y: sample.place.y - radius, width: radius * 2, height: radius * 2))
                guard index > 0 else { continue }
                let last = samples[index - 1], dx = sample.place.x - last.place.x, dy = sample.place.y - last.place.y, length = hypot(dx, dy)
                guard length > 0.001 else { continue }
                let normal = CGPoint(x: -dy / length, y: dx / length), before = last.width / 2
                result.move(to: CGPoint(x: last.place.x - normal.x * before, y: last.place.y - normal.y * before))
                result.addLine(to: CGPoint(x: sample.place.x - normal.x * radius, y: sample.place.y - normal.y * radius))
                result.addLine(to: CGPoint(x: sample.place.x + normal.x * radius, y: sample.place.y + normal.y * radius))
                result.addLine(to: CGPoint(x: last.place.x + normal.x * before, y: last.place.y + normal.y * before))
                result.closeSubpath()
            }
        }
        return result
    }

    /// 以相邻点的中点为端点、原来的点为控制点连成二次贝塞尔曲线，再按约 1.5 点的间距取样
    static func smooth(_ raw: [InkStroke.Point], width: CGFloat, varies: Bool) -> [(place: CGPoint, width: CGFloat)] {
        var points: [InkStroke.Point] = []
        for point in raw where points.last.map({ hypot($0.place.x - point.place.x, $0.place.y - point.place.y) >= 1 }) ?? true { points.append(point) }
        guard let first = points.first else { return [] }
        var current = width
        func thickness(_ a: InkStroke.Point, _ b: InkStroke.Point) -> CGFloat {
            guard varies else { return width }
            let speed = hypot(b.place.x - a.place.x, b.place.y - a.place.y) / max(0.004, b.time - a.time)
            let target = width * (1.35 - 0.95 * min(1, speed / 1100))
            current += (target - current) * 0.3 // 粗细渐变，不跳
            return current
        }
        guard points.count > 1 else { return [(first.place, width)] }
        var result: [(place: CGPoint, width: CGFloat)] = [(first.place, thickness(first, points[1]))]
        var start = first.place
        for index in 1..<points.count {
            let control = points[index].place, isLast = index == points.count - 1
            let end = isLast ? control : CGPoint(x: (control.x + points[index + 1].place.x) / 2, y: (control.y + points[index + 1].place.y) / 2)
            let from = result[result.count - 1].width, to = thickness(points[index - 1], points[index])
            let steps = max(1, Int((hypot(control.x - start.x, control.y - start.y) + hypot(end.x - control.x, end.y - control.y)) / 1.5))
            for step in 1...steps {
                let t = CGFloat(step) / CGFloat(steps), u = 1 - t
                result.append((CGPoint(x: u * u * start.x + 2 * u * t * control.x + t * t * end.x, y: u * u * start.y + 2 * u * t * control.y + t * t * end.y), from + (to - from) * t))
            }
            start = end
        }
        return result
    }

    /// 裁掉空白，存成矢量 PDF，放大后仍清晰
    static func pdf(_ path: CGPath, color: CGColor) -> Data? {
        guard !path.isEmpty else { return nil }
        let area = path.boundingBoxOfPath.insetBy(dx: -3, dy: -3)
        var box = CGRect(origin: .zero, size: area.size)
        let data = NSMutableData()
        guard let consumer = CGDataConsumer(data: data), let context = CGContext(consumer: consumer, mediaBox: &box, nil) else { return nil }
        context.beginPDFPage(nil)
        context.translateBy(x: -area.minX, y: -area.minY)
        context.addPath(path)
        context.setFillColor(color)
        context.fillPath()
        context.endPDFPage()
        context.closePDF()
        return data as Data
    }
}

/// 签名照、印章照去白底
enum SignatureImage {
    /// 已按拍摄方向转正，长边不超过 1600 像素
    static func load(_ url: URL) -> CGImage? {
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil) else { return nil }
        return CGImageSourceCreateThumbnailAtIndex(source, 0, [kCGImageSourceCreateThumbnailFromImageAlways: true, kCGImageSourceCreateThumbnailWithTransform: true,
                                                               kCGImageSourceThumbnailMaxPixelSize: 1600] as CFDictionary)
    }

    /// 先除以估计的纸面亮度，消掉阴影和偏色，再按颜色深浅换成透明度，最后裁掉四周空白。
    /// strength 0…1，越大去得越干净，也越容易丢掉浅色笔画
    static func removingPaper(_ image: CGImage, strength: Double) -> CGImage? {
        // 按文件里的数值直接计算，不转成线性亮度，否则浅灰阴影会显得很重
        let context = CIContext(options: [.workingColorSpace: NSNull()])
        let input = CIImage(cgImage: image, options: [.colorSpace: NSNull()]).composited(over: CIImage(color: .white).cropped(to: CGRect(x: 0, y: 0, width: image.width, height: image.height)))
        let area = input.extent
        let side = max(area.width, area.height)
        // 纸面亮度变化平缓，缩小后取局部最亮处即可，笔画会被周围的纸盖掉
        let shrink = min(1, 200 / side)
        let small = input.clampedToExtent().transformed(by: CGAffineTransform(scaleX: shrink, y: shrink)).cropped(to: CGRect(x: 0, y: 0, width: (area.width * shrink).rounded(.up), height: (area.height * shrink).rounded(.up)))
        let brightest = CIFilter.morphologyMaximum()
        brightest.inputImage = small.clampedToExtent()
        brightest.radius = 14
        guard let paper = brightest.outputImage?.applyingGaussianBlur(sigma: 8).transformed(by: CGAffineTransform(scaleX: 1 / shrink, y: 1 / shrink)).cropped(to: area) else { return nil }
        let divide = CIFilter.divideBlendMode()
        divide.inputImage = paper
        divide.backgroundImage = input
        let darkest = CIFilter.minimumComponent()
        darkest.inputImage = divide.outputImage
        // 透明度 = (1 - 最暗分量 - 底) × 倍数。红色印章的绿、蓝分量很低，也能完整保留
        let floor = 0.06 + 0.34 * min(1, max(0, strength)), gain = 1 / max(0.12, 0.62 - floor)
        guard let clean = divide.outputImage, let mask = darkest.outputImage?.applyingFilter("CIColorMatrix", parameters: [
            "inputRVector": CIVector(x: -gain, y: 0, z: 0, w: 0), "inputGVector": CIVector(x: 0, y: -gain, z: 0, w: 0), "inputBVector": CIVector(x: 0, y: 0, z: -gain, w: 0),
            "inputBiasVector": CIVector(x: (1 - floor) * gain, y: (1 - floor) * gain, z: (1 - floor) * gain, w: 0),
        ]).applyingFilter("CIColorClamp") else { return nil }
        let blend = CIFilter.blendWithMask()
        blend.inputImage = clean
        blend.backgroundImage = CIImage.empty()
        blend.maskImage = mask
        guard let result = blend.outputImage?.cropped(to: area), let output = context.createCGImage(result, from: area, format: .RGBA8, colorSpace: CGColorSpace(name: CGColorSpace.sRGB)) else { return nil }
        return trimmed(output)
    }

    /// 裁到有内容的范围，全是空白时返回 nil
    static func trimmed(_ image: CGImage) -> CGImage? {
        let width = image.width, height = image.height
        guard let space = CGColorSpace(name: CGColorSpace.sRGB),
              let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4, space: space, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
        context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
        guard let bytes = context.data?.assumingMemoryBound(to: UInt8.self) else { return nil }
        // 一行里至少有几个明显的像素才算内容，忽略零星噪点
        var rows = [Int](repeating: 0, count: height), columns = [Int](repeating: 0, count: width)
        for y in 0..<height { for x in 0..<width where bytes[(y * width + x) * 4 + 3] > 60 { rows[y] += 1; columns[x] += 1 } }
        let need = 2
        guard let top = rows.firstIndex(where: { $0 >= need }), let bottom = rows.lastIndex(where: { $0 >= need }),
              let left = columns.firstIndex(where: { $0 >= need }), let right = columns.lastIndex(where: { $0 >= need }) else { return nil }
        let area = CGRect(x: left, y: top, width: right - left + 1, height: bottom - top + 1).insetBy(dx: -4, dy: -4).intersection(CGRect(x: 0, y: 0, width: width, height: height))
        return context.makeImage()?.cropping(to: area)
    }

    static func png(_ image: CGImage) -> Data? {
        let data = NSMutableData()
        guard let target = CGImageDestinationCreateWithData(data, UTType.png.identifier as CFString, 1, nil) else { return nil }
        CGImageDestinationAddImage(target, image, nil)
        return CGImageDestinationFinalize(target) ? data as Data : nil
    }
}

/// 常用签名，存在应用自己的 Application Support 目录。签名属于敏感内容，目录只允许本人读取
@MainActor
final class SignatureStore: ObservableObject {
    static let shared = SignatureStore(folder: FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        .appendingPathComponent(Bundle.main.bundleIdentifier ?? "com.conlin.MarkPeak", isDirectory: true).appendingPathComponent("Signatures", isDirectory: true))

    @Published private(set) var items: [URL] = []
    private let folder: URL

    init(folder: URL) {
        self.folder = folder
        reload()
    }

    private func reload() {
        let found = (try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil, options: .skipsHiddenFiles)) ?? []
        items = found.filter { ["pdf", "png"].contains($0.pathExtension) }.sorted { $0.lastPathComponent > $1.lastPathComponent }
    }

    @discardableResult
    func add(_ data: Data, ext: String) throws -> URL {
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let url = folder.appendingPathComponent(String(format: "%013.0f", Date().timeIntervalSince1970 * 1000) + "-" + UUID().uuidString.prefix(8) + "." + ext)
        try data.write(to: url, options: .atomic)
        reload()
        return url
    }

    func remove(_ url: URL) {
        try? FileManager.default.removeItem(at: url)
        reload()
    }
}

/// 把签名变成标准的印章批注
enum SignatureStamp {
    private static var holder = 0
    /// 写在批注说明里，用来认出自己的签名。改掉的话，以前放的就认不出了
    static let mark = "签名"

    /// 先在一页临时文档里画出外观再读回来，得到带外观流的普通印章批注，和重新打开的文件里的一样。
    /// 直接在子类里画的话，MediaBox 原点不在 0 的页面写盘后位置会错。turn 是页面的旋转角度，让签名对读者保持正立
    static func make(_ url: URL, turn: Int) -> PDFAnnotation? {
        guard let image = NSImage(contentsOf: url), image.size.width > 0, image.size.height > 0 else { return nil }
        let sideways = turn % 180 != 0
        let size = sideways ? CGSize(width: image.size.height, height: image.size.width) : image.size
        let box = CGRect(origin: .zero, size: size)
        let draft = PDFDocument(), page = PDFPage()
        page.setBounds(box, for: .mediaBox)
        draft.insert(page, at: 0)
        page.addAnnotation(Artwork(image, size: image.size, turn: turn, bounds: box))
        guard let data = draft.dataRepresentation(), let ready = PDFDocument(data: data), let host = ready.page(at: 0), let stamp = host.annotations.first(where: \.isStamp) else { return nil }
        host.removeAnnotation(stamp)
        // 外观流在 ready 里，要和批注同时存在
        objc_setAssociatedObject(stamp, &holder, ready, .OBJC_ASSOCIATION_RETAIN)
        stamp.contents = mark
        return stamp
    }

    private final class Artwork: PDFAnnotation {
        private let image: NSImage, size: CGSize, turn: Int
        init(_ image: NSImage, size: CGSize, turn: Int, bounds: CGRect) {
            (self.image, self.size, self.turn) = (image, size, turn)
            super.init(bounds: bounds, forType: .stamp, withProperties: nil)
        }
        required init?(coder: NSCoder) { fatalError("init(coder:) 未使用") }

        override func draw(with box: PDFDisplayBox, in context: CGContext) {
            context.saveGState()
            context.translateBy(x: bounds.midX, y: bounds.midY)
            context.rotate(by: CGFloat(turn) * .pi / 180)
            NSGraphicsContext.saveGraphicsState()
            NSGraphicsContext.current = NSGraphicsContext(cgContext: context, flipped: false)
            image.draw(in: CGRect(x: -size.width / 2, y: -size.height / 2, width: size.width, height: size.height))
            NSGraphicsContext.restoreGraphicsState()
            context.restoreGState()
        }
    }
}
