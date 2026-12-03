// 生成 MarkPeak 应用图标：
// 白色圆角底板 + 低多边形冰蓝双峰「M」（半透明雪顶、锯齿雪线、明暗切面）+ 下方 </> 代码标记，寓意 Markdown 转 HTML。
// M 的坐标取自设计参考图（底板宽约 919 单位），换算到 macOS 图标网格（1024 画布内 824 底板）后整体缩放上移。
// 用法：swift scripts/make-icon.swift Resources/AppIcon.icns
import AppKit

func rgb(_ hex: UInt32, _ a: CGFloat = 1) -> NSColor {
    NSColor(srgbRed: CGFloat((hex >> 16) & 0xFF) / 255, green: CGFloat((hex >> 8) & 0xFF) / 255,
            blue: CGFloat(hex & 0xFF) / 255, alpha: a)
}

typealias P = (CGFloat, CGFloat)

func render(_ size: CGFloat) -> NSBitmapImageRep {
    let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: Int(size), pixelsHigh: Int(size), bitsPerSample: 8,
                               samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB,
                               bytesPerRow: 0, bitsPerPixel: 0)!
    NSGraphicsContext.saveGraphicsState()
    let ctx = NSGraphicsContext(bitmapImageRep: rep)!
    NSGraphicsContext.current = ctx
    let px = size / 1024
    let k: CGFloat = 824 / 919
    // M 在画布上的摆放：等比缩放 mScale，峰顶落在 mTop，水平居中
    let mScale: CGFloat = 0.84, mTop: CGFloat = 212
    // 参考图坐标（左上原点，底板左上约在 (-21, -5)）→ 1024 画布（左上原点）→ AppKit 像素坐标
    func p(_ x: CGFloat, _ y: CGFloat) -> NSPoint {
        let cx = 100 + (x + 21) * k, cy = 100 + (y + 5) * k
        let refCenterX = 100 + (442.5 + 21) * k, refApexY = 100 + (165 + 5) * k
        let X = 512 + (cx - refCenterX) * mScale, Y = mTop + (cy - refApexY) * mScale
        return NSPoint(x: X * px, y: (1024 - Y) * px)
    }
    // 1024 画布坐标（左上原点）→ AppKit 像素坐标
    func q(_ x: CGFloat, _ y: CGFloat) -> NSPoint { NSPoint(x: x * px, y: (1024 - y) * px) }
    func poly(_ pts: [P]) -> NSBezierPath {
        let path = NSBezierPath()
        path.move(to: p(pts[0].0, pts[0].1))
        pts.dropFirst().forEach { path.line(to: p($0.0, $0.1)) }
        path.close()
        return path
    }
    func facet(_ pts: [P], _ top: NSColor, _ bottom: NSColor) {
        let path = poly(pts)
        NSGradient(colors: [top, bottom])!.draw(in: path, angle: -90)
        // 同色描一圈，消除相邻切面之间的抗锯齿白缝
        path.lineWidth = 0.6 * px
        bottom.withAlphaComponent(0.35).setStroke()
        path.stroke()
    }

    // 白色圆角底板 + 柔和阴影
    let tileRect = NSRect(x: 100 * px, y: 100 * px, width: 824 * px, height: 824 * px)
    let tile = NSBezierPath(roundedRect: tileRect, xRadius: 185 * px, yRadius: 185 * px)
    NSGraphicsContext.saveGraphicsState()
    let shadow = NSShadow()
    shadow.shadowOffset = NSSize(width: 0, height: -12 * px)
    shadow.shadowBlurRadius = 30 * px
    shadow.shadowColor = rgb(0x0F172A, 0.16)
    shadow.set()
    NSColor.white.setFill()
    tile.fill()
    NSGraphicsContext.restoreGraphicsState()
    NSGradient(colors: [rgb(0xFFFFFF), rgb(0xF7F9FB)])!.draw(in: tile, angle: -90)

    // 关键点（参考图坐标）。整体以 x = c 为轴左右镜像，右峰由左峰翻转得到
    let c: CGFloat = 442.5
    func mirror(_ pt: P) -> P { (2 * c - pt.0, pt.1) }
    func mirror(_ pts: [P]) -> [P] { pts.map { mirror($0) } }
    // 每座峰以竖直山脊为轴严格等腰：外坡与内坡斜率相同（slope = 水平位移 / 垂直位移）
    let apexY: CGFloat = 165, footY: CGFloat = 648, valleyY: CGFloat = 389
    let outerFootX: CGFloat = 40, strokeW: CGFloat = 150   // 笔画水平宽度，腿与中间斜笔一致
    let slope = (c - outerFootX) / ((footY - apexY) + (valleyY - apexY))
    let apexX = outerFootX + slope * (footY - apexY)
    let lApex: P = (apexX, apexY), lFootO: P = (outerFootX, footY), lFootI: P = (outerFootX + strokeW, footY)
    let valleyTop: P = (c, valleyY), valleyBottom: P = (c, valleyY + strokeW / slope)
    let lHole: P = (apexX, footY - (apexX - outerFootX - strokeW) / slope)   // 空心三角的尖也在山脊线上

    // 雪线：三个谷点等高（snowY），两个凸起等高（bumpY）；山峰等腰，所以两齿天然等宽，凸起居中
    let snowY: CGFloat = 322, bumpY: CGFloat = 290
    let snowOuter: P = (apexX - (snowY - apexY) * slope, snowY)
    let snowRidge: P = (apexX, snowY)
    let snowInner: P = (apexX + (snowY - apexY) * slope, snowY)
    let bumpOuter: P = ((snowOuter.0 + snowRidge.0) / 2, bumpY)
    let bumpInner: P = ((snowRidge.0 + snowInner.0) / 2, bumpY)

    // 明暗分界：从雪线中心向两侧各引一条与山峰外沿平行的线，山脊下的深色楔形与大山峰相似且等腰，
    // 两侧浅蓝面成为以山脊为轴互为镜像、等宽的斜带
    let lightW = snowRidge.0 - snowOuter.0
    let legSplitY: CGFloat = 548
    let lLegRidge: P = (outerFootX + slope * (footY - legSplitY) + lightW, legSplitY)   // 左腿分界线上一点（底角折点）
    let midRidge: P = (c, snowY + (c - apexX) / slope)                                  // 中间斜笔分界线与中轴的交点

    let rApex = mirror(lApex), rFootO = mirror(lFootO), rFootI = mirror(lFootI), rHole = mirror(lHole)

    // M 轮廓裁剪，所有切面都在其中绘制
    // 中间 V 收口在底线上（与两脚齐平）
    let vCut = (valleyBottom.1 - footY) * slope
    let m = poly([lFootO, lApex, valleyTop, rApex, rFootO, rFootI, rHole, (c + vCut, footY), (c - vCut, footY), lHole, lFootI])
    NSGraphicsContext.saveGraphicsState()
    m.addClip()

    // 配色：迎光面浅青，背光面深蓝
    let light = (rgb(0x9BE2F6), rgb(0x5DC1EE))
    let light2 = (rgb(0x82D6F3), rgb(0x52B5EA))
    let mid = (rgb(0x55AEEA), rgb(0x3593DD))
    let dark = (rgb(0x469FE5), rgb(0x2B82D5))
    let base = (rgb(0x4CA8E8), rgb(0x2F8BDA))

    // 左峰各切面（右峰取其镜像，配色按迎光方向调整）
    let legOuter: [P] = [snowOuter, bumpOuter, snowRidge, lLegRidge, lFootO]
    let legInner: [P] = [snowRidge, lHole, lFootI, lLegRidge]
    let legBase: [P] = [lFootO, lLegRidge, lFootI]
    let strokeTop: [P] = [snowRidge, bumpInner, snowInner, valleyTop, midRidge]
    let strokeBottom: [P] = [snowRidge, midRidge, valleyBottom, lHole]

    // —— 左峰 ——
    facet(legOuter, light.0, light.1)
    facet(legInner, dark.0, dark.1)
    facet(legBase, base.0, base.1)
    facet(strokeTop, light2.0, light2.1)
    facet(strokeBottom, dark.0, dark.1)

    // —— 右峰 ——
    facet(mirror(strokeTop), light.0, light.1)
    facet(mirror(strokeBottom), mid.0, mid.1)
    facet(mirror(legInner), dark.0, dark.1)
    facet(mirror(legOuter), light2.0, light2.1)
    facet(mirror(legBase), base.0, base.1)

    // —— 雪顶：锯齿雪线以上，外侧白、内侧微蓝，越往上越接近纯白 ——
    let snowL = rgb(0xFFFFFF, 0.97), snowLB = rgb(0xE3F5FC, 0.95)
    let snowR = rgb(0xF4FBFE, 0.97), snowRB = rgb(0xC9ECF9, 0.95)
    let snowOuterFace: [P] = [lApex, snowOuter, bumpOuter, snowRidge]
    let snowInnerFace: [P] = [lApex, snowRidge, bumpInner, snowInner]
    facet(snowOuterFace, snowL, snowLB)
    facet(snowInnerFace, snowR, snowRB)
    facet(mirror(snowInnerFace), snowL, snowLB)
    facet(mirror(snowOuterFace), snowR, snowRB)
    NSGraphicsContext.restoreGraphicsState()

    // 山脊高光线（极淡）
    let ridge = NSBezierPath()
    ridge.move(to: p(lApex.0, lApex.1)); ridge.line(to: p(snowRidge.0, snowRidge.1))
    ridge.move(to: p(rApex.0, rApex.1)); ridge.line(to: p(mirror(snowRidge).0, snowY))
    ridge.lineWidth = 1.2 * px
    NSColor.white.withAlphaComponent(0.6).setStroke()
    ridge.stroke()

    // </> 代码标记：尖括号深藏青，斜杠品牌蓝，圆头圆角
    let codeY: CGFloat = 742, codeH: CGFloat = 52, line: CGFloat = 27
    func stroke(_ pts: [NSPoint], _ color: NSColor) {
        let path = NSBezierPath()
        path.move(to: pts[0])
        pts.dropFirst().forEach { path.line(to: $0) }
        path.lineWidth = line * px
        path.lineCapStyle = .round
        path.lineJoinStyle = .round
        NSGraphicsContext.saveGraphicsState()
        let shadow = NSShadow()
        shadow.shadowOffset = NSSize(width: 0, height: -3 * px)
        shadow.shadowBlurRadius = 8 * px
        shadow.shadowColor = rgb(0x0F172A, 0.14)
        shadow.set()
        color.setStroke()
        path.stroke()
        NSGraphicsContext.restoreGraphicsState()
    }
    let navy = rgb(0x24385A)
    stroke([q(512 - 84, codeY - codeH), q(512 - 142, codeY), q(512 - 84, codeY + codeH)], navy)
    stroke([q(512 + 84, codeY - codeH), q(512 + 142, codeY), q(512 + 84, codeY + codeH)], navy)
    stroke([q(512 + 26, codeY - codeH - 5), q(512 - 26, codeY + codeH + 5)], rgb(0x2F8BDA))

    NSGraphicsContext.restoreGraphicsState()
    return rep
}

let output = CommandLine.arguments.count > 1 ? CommandLine.arguments[1] : "AppIcon.icns"
let iconset = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("MarkPeak-\(UUID().uuidString).iconset")
try FileManager.default.createDirectory(at: iconset, withIntermediateDirectories: true)
for base in [16, 32, 128, 256, 512] {
    for scale in [1, 2] {
        let name = scale == 1 ? "icon_\(base)x\(base).png" : "icon_\(base)x\(base)@2x.png"
        try render(CGFloat(base * scale)).representation(using: .png, properties: [:])!.write(to: iconset.appendingPathComponent(name))
    }
}
try render(1024).representation(using: .png, properties: [:])!
    .write(to: URL(fileURLWithPath: output).deletingPathExtension().appendingPathExtension("png"))
let task = Process()
task.executableURL = URL(fileURLWithPath: "/usr/bin/iconutil")
task.arguments = ["-c", "icns", iconset.path, "-o", output]
try task.run(); task.waitUntilExit()
try? FileManager.default.removeItem(at: iconset)
exit(task.terminationStatus)
