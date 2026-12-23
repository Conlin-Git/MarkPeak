// 生成 AnyPeak 应用图标：银白底板 + 三张错开的磨砂卡片（天蓝＝文档、薄荷绿＝表格、珊瑚橙＝照片）+ 中央玻璃取景窗里的双峰。
// 用法：swift scripts/make-icon.swift Resources
//   输出 AppIcon.icns、AppIcon.png（macOS 15 及更早）和 AppIcon.icon（macOS 26 的分层图标，由 build.sh 编译成 Assets.car）
import AppKit

func rgb(_ hex: UInt32, _ alpha: CGFloat = 1) -> CGColor {
    CGColor(srgbRed: CGFloat((hex >> 16) & 0xFF) / 255, green: CGFloat((hex >> 8) & 0xFF) / 255, blue: CGFloat(hex & 0xFF) / 255, alpha: alpha)
}
let space = CGColorSpace(name: CGColorSpace.sRGB)!
func gradient(_ colors: [CGColor], _ stops: [CGFloat]) -> CGGradient { CGGradient(colorsSpace: space, colors: colors as CFArray, locations: stops)! }

/// 坐标以底板为准：824 × 824，原点在左上
struct Canvas {
    let context: CGContext

    func rounded(_ rect: CGRect, _ radius: CGFloat) -> CGPath { CGPath(roundedRect: rect, cornerWidth: radius, cornerHeight: radius, transform: nil) }
    func fill(_ path: CGPath, _ colors: [CGColor], from: CGPoint, to: CGPoint) {
        context.saveGState()
        context.addPath(path); context.clip()
        context.drawLinearGradient(gradient(colors, [0, 1]), start: from, end: to, options: [.drawsBeforeStartLocation, .drawsAfterEndLocation])
        context.restoreGState()
    }

    func plate() {
        let rect = CGRect(x: 0, y: 0, width: 824, height: 824), path = rounded(rect, 185)
        context.saveGState()
        context.setShadow(offset: CGSize(width: 0, height: -10 * scale), blur: 28 * scale, color: rgb(0x1B2A44, 0.28))
        context.addPath(path); context.setFillColor(rgb(0xF3F5F9)); context.fillPath()
        context.restoreGState()
        fill(path, [rgb(0xFFFFFF), rgb(0xDDE3EC)], from: .zero, to: CGPoint(x: 0, y: 824))
        context.addPath(rounded(rect.insetBy(dx: 1.5, dy: 1.5), 183.5)); context.setStrokeColor(rgb(0xFFFFFF, 0.9)); context.setLineWidth(3); context.strokePath()
    }

    func card(_ center: CGPoint, _ angle: CGFloat, _ top: UInt32, _ bottom: UInt32, marks: (CGContext) -> Void) {
        context.saveGState()
        context.translateBy(x: center.x, y: center.y)
        context.rotate(by: angle * .pi / 180)
        let rect = CGRect(x: -165, y: -215, width: 330, height: 430), path = rounded(rect, 54)
        context.saveGState()
        context.setShadow(offset: CGSize(width: 0, height: -12 * scale), blur: 30 * scale, color: rgb(bottom, 0.42))
        context.addPath(path); context.setFillColor(rgb(bottom, 0.9)); context.fillPath()
        context.restoreGState()
        fill(path, [rgb(top, 0.96), rgb(bottom, 0.94)], from: CGPoint(x: 0, y: rect.minY), to: CGPoint(x: 0, y: rect.maxY))
        context.addPath(rounded(rect.insetBy(dx: 2, dy: 2), 52)); context.setStrokeColor(rgb(0xFFFFFF, 0.5)); context.setLineWidth(3); context.strokePath()
        context.setStrokeColor(rgb(0xFFFFFF, 0.92)); context.setFillColor(rgb(0xFFFFFF, 0.92)); context.setLineWidth(17); context.setLineCap(.round); context.setLineJoin(.round)
        marks(context)
        context.restoreGState()
    }
    func document() {
        card(CGPoint(x: 252, y: 398), -15, 0x7CC6FF, 0x2F8BF2) { c in
            for (y, width) in [(CGFloat(-158), CGFloat(150)), (-112, 210), (-66, 120)] { c.move(to: CGPoint(x: -112, y: y)); c.addLine(to: CGPoint(x: -112 + width, y: y)) }
            c.strokePath()
        }
    }
    func sheet() {
        card(CGPoint(x: 412, y: 356), 0, 0x7FE8C6, 0x24BE94) { c in
            c.setLineWidth(13)
            c.addPath(rounded(CGRect(x: -104, y: -170, width: 208, height: 128), 20))
            c.move(to: CGPoint(x: -104, y: -106)); c.addLine(to: CGPoint(x: 104, y: -106))
            for x in [CGFloat(-35), 35] { c.move(to: CGPoint(x: x, y: -170)); c.addLine(to: CGPoint(x: x, y: -42)) }
            c.strokePath()
        }
    }
    func photo() {
        card(CGPoint(x: 572, y: 398), 15, 0xFFB08A, 0xF76B52) { c in
            // 左半边被中间的卡片挡住，图案放在露出来的右侧
            c.fillEllipse(in: CGRect(x: 62, y: -178, width: 50, height: 50))
            c.move(to: CGPoint(x: -10, y: -44)); c.addLine(to: CGPoint(x: 38, y: -106)); c.addLine(to: CGPoint(x: 68, y: -70)); c.addLine(to: CGPoint(x: 84, y: -88)); c.addLine(to: CGPoint(x: 116, y: -44))
            c.strokePath()
        }
    }

    static let window = CGRect(x: 212, y: 352, width: 400, height: 346)
    func lens() {
        let rect = Self.window, path = rounded(rect, 104)
        context.saveGState()
        context.setShadow(offset: CGSize(width: 0, height: -20 * scale), blur: 46 * scale, color: rgb(0x15233F, 0.38))
        context.addPath(path); context.setFillColor(rgb(0xFFFFFF, 0.9)); context.fillPath()
        context.restoreGState()
        // 玻璃：上亮下透，边缘一圈高光，底部留一抹环境色
        fill(path, [rgb(0xFFFFFF, 0.9), rgb(0xE4EDFB, 0.74)], from: CGPoint(x: 0, y: rect.minY), to: CGPoint(x: 0, y: rect.maxY))
        context.saveGState()
        context.addPath(path); context.clip()
        context.drawRadialGradient(gradient([rgb(0xFFFFFF, 0.95), rgb(0xFFFFFF, 0)], [0, 1]), startCenter: CGPoint(x: rect.minX + 110, y: rect.minY + 30), startRadius: 0, endCenter: CGPoint(x: rect.minX + 110, y: rect.minY + 30), endRadius: 250, options: [])
        context.drawRadialGradient(gradient([rgb(0x8FC4FF, 0.42), rgb(0x8FC4FF, 0)], [0, 1]), startCenter: CGPoint(x: rect.midX, y: rect.maxY + 60), startRadius: 0, endCenter: CGPoint(x: rect.midX, y: rect.maxY + 60), endRadius: 260, options: [])
        context.restoreGState()
        context.addPath(rounded(rect.insetBy(dx: 3.5, dy: 3.5), 100.5)); context.setStrokeColor(rgb(0xFFFFFF)); context.setLineWidth(7); context.strokePath()
        context.addPath(rounded(rect.insetBy(dx: 9, dy: 9), 95)); context.setStrokeColor(rgb(0x7E9CC8, 0.35)); context.setLineWidth(2.5); context.strokePath()
    }
    func peak() {
        let path = CGMutablePath()
        path.move(to: CGPoint(x: 284, y: 604)); path.addLine(to: CGPoint(x: 384, y: 448)); path.addLine(to: CGPoint(x: 440, y: 534)); path.addLine(to: CGPoint(x: 474, y: 486)); path.addLine(to: CGPoint(x: 546, y: 604))
        let line = path.copy(strokingWithWidth: 34, lineCap: .round, lineJoin: .round, miterLimit: 10)
        fill(line, [rgb(0x2D63C8), rgb(0x14305F)], from: CGPoint(x: 0, y: 440), to: CGPoint(x: 0, y: 620))
    }
    var scale: CGFloat { abs(context.ctm.a) }
}

func image(_ size: Int, _ draw: (Canvas) -> Void) -> CGImage {
    let context = CGContext(data: nil, width: size, height: size, bitsPerComponent: 8, bytesPerRow: 0, space: space, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
    context.interpolationQuality = .high
    let unit = CGFloat(size) / 1024
    context.translateBy(x: 0, y: CGFloat(size)); context.scaleBy(x: unit, y: -unit)
    context.translateBy(x: 100, y: 100)
    draw(Canvas(context: context))
    return context.makeImage()!
}
func write(_ image: CGImage, _ url: URL) throws { try NSBitmapImageRep(cgImage: image).representation(using: .png, properties: [:])!.write(to: url) }

let folder = URL(fileURLWithPath: CommandLine.arguments.count > 1 ? CommandLine.arguments[1] : "Resources", isDirectory: true)
let manager = FileManager.default
let set = manager.temporaryDirectory.appendingPathComponent("AppIcon-\(UUID().uuidString).iconset")
try manager.createDirectory(at: set, withIntermediateDirectories: true)
defer { try? manager.removeItem(at: set) }
let whole: (Canvas) -> Void = { $0.plate(); $0.document(); $0.photo(); $0.sheet(); $0.lens(); $0.peak() }
// 256 和 512 的单倍图与上一档的双倍图完全相同，系统会按像素选用，不重复存
for (points, factor) in [(16, 1), (16, 2), (32, 1), (32, 2), (128, 1), (128, 2), (256, 2), (512, 2)] {
    try write(image(points * factor, whole), set.appendingPathComponent("icon_\(points)x\(points)\(factor == 2 ? "@2x" : "").png"))
}
let tool = Process()
tool.executableURL = URL(fileURLWithPath: "/usr/bin/iconutil")
tool.arguments = ["-c", "icns", set.path, "-o", folder.appendingPathComponent("AppIcon.icns").path]
try tool.run()
tool.waitUntilExit()
guard tool.terminationStatus == 0 else { exit(1) }
try write(image(1024, whole), folder.appendingPathComponent("AppIcon.png"))

// macOS 26：图层用 SVG，编译后体积只有位图的零头。画布就是底板本身，圆角、高光和阴影由系统加
let bundle = folder.appendingPathComponent("AppIcon.icon", isDirectory: true), assets = bundle.appendingPathComponent("Assets", isDirectory: true)
try? manager.removeItem(at: bundle)
try manager.createDirectory(at: assets, withIntermediateDirectories: true)
func svg(_ body: String, _ top: String, _ bottom: String, y: (Int, Int)) -> String {
    """
    <svg xmlns="http://www.w3.org/2000/svg" width="1024" height="1024" viewBox="0 0 824 824"><defs><linearGradient id="g" gradientUnits="userSpaceOnUse" x1="0" y1="\(y.0)" x2="0" y2="\(y.1)"><stop offset="0" stop-color="\(top)"/><stop offset="1" stop-color="\(bottom)"/></linearGradient></defs>\(body)</svg>
    """
}
func card(_ x: Int, _ y: Int, _ angle: Int, _ marks: String, width: Int = 17) -> String {
    "<g transform=\"translate(\(x) \(y)) rotate(\(angle))\"><rect x=\"-165\" y=\"-215\" width=\"330\" height=\"430\" rx=\"54\" fill=\"url(#g)\"/><g fill=\"none\" stroke=\"#fff\" stroke-width=\"\(width)\" stroke-linecap=\"round\" stroke-linejoin=\"round\">\(marks)</g></g>"
}
let lens = Canvas.window
let layers = [
    "peak": svg("<path d=\"M284 604L384 448L440 534L474 486L546 604\" fill=\"none\" stroke=\"url(#g)\" stroke-width=\"34\" stroke-linecap=\"round\" stroke-linejoin=\"round\"/>", "#2D63C8", "#14305F", y: (440, 620)),
    "lens": svg("<rect x=\"\(Int(lens.minX))\" y=\"\(Int(lens.minY))\" width=\"\(Int(lens.width))\" height=\"\(Int(lens.height))\" rx=\"104\" fill=\"url(#g)\" fill-opacity=\"0.8\"/>", "#FFFFFF", "#E8F0FC", y: (352, 698)),
    "document": svg(card(252, 398, -15, "<path d=\"M-112 -158h150M-112 -112h210M-112 -66h120\"/>"), "#7CC6FF", "#2F8BF2", y: (-215, 215)),
    "sheet": svg(card(412, 356, 0, "<rect x=\"-104\" y=\"-170\" width=\"208\" height=\"128\" rx=\"20\"/><path d=\"M-104 -106h208M-35 -170v128M35 -170v128\"/>", width: 13), "#7FE8C6", "#24BE94", y: (-215, 215)),
    "photo": svg(card(572, 398, 15, "<circle cx=\"87\" cy=\"-153\" r=\"25\" fill=\"#fff\" stroke=\"none\"/><path d=\"M-10 -44L38 -106L68 -70L84 -88L116 -44\"/>"), "#FFB08A", "#F76B52", y: (-215, 215)),
]
for (name, text) in layers { try text.write(to: assets.appendingPathComponent(name + ".svg"), atomically: true, encoding: .utf8) }
func group(_ names: [String], translucency: Double, dark: String? = nil) -> [String: Any] {
    ["layers": names.map { name -> [String: Any] in
        var layer: [String: Any] = ["image-name": name + ".svg", "name": name, "glass": true]
        // 深色底板上换成浅色线条
        if let dark { layer["fill-specializations"] = [["value": "none"], ["appearance": "dark", "value": ["solid": dark]]] as [[String: Any]] }
        return layer
    }, "shadow": ["kind": "neutral", "opacity": 0.5] as [String: Any], "translucency": ["enabled": true, "value": translucency] as [String: Any], "specular": true]
}
let icon: [String: Any] = [
    "fill": ["linear-gradient": ["extended-srgb:1.00000,1.00000,1.00000,1.00000", "extended-srgb:0.86700,0.89000,0.92500,1.00000"]],
    // 前面的组显示在上层
    "groups": [group(["peak"], translucency: 0.1, dark: "extended-srgb:0.16000,0.42000,0.93000,1.00000"), group(["lens"], translucency: 0.45), group(["sheet", "photo", "document"], translucency: 0.3)],
    "supported-platforms": ["squares": ["macOS"]],
]
try JSONSerialization.data(withJSONObject: icon, options: [.prettyPrinted, .sortedKeys]).write(to: bundle.appendingPathComponent("icon.json"))
