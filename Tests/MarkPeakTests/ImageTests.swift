import AppKit
import AVFoundation
import Combine
import ImageIO
import Network
import os
import WebKit
import XCTest
@testable import MarkPeak

final class ImageTests: XCTestCase {
    private typealias F = ImageFixtures
    private typealias Edit = PictureCrop.Edit
    private var folder: URL!

    override func setUpWithError() throws {
        folder = FileManager.default.temporaryDirectory.appendingPathComponent("image-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    }
    override func tearDown() { try? FileManager.default.removeItem(at: folder) }

    private func file(_ name: String) -> URL { folder.appendingPathComponent(name) }
    private func edited(_ change: (inout Edit) -> Void) -> Edit { var edit = Edit(); change(&edit); return edit }
    private func properties(_ url: URL, _ index: Int = 0) -> [CFString: Any] { CGImageSourceCreateWithURL(url as CFURL, nil).flatMap { CGImageSourceCopyPropertiesAtIndex($0, index, nil) as? [CFString: Any] } ?? [:] }
    private func image(_ url: URL, _ index: Int = 0) throws -> CGImage { try XCTUnwrap(CGImageSourceCreateWithURL(url as CFURL, nil).flatMap { CGImageSourceCreateImageAtIndex($0, index, nil) }) }
    @discardableResult
    private func export(_ source: URL, _ edit: Edit, _ format: PictureFormat, _ name: String, quality: Double? = 0.95) throws -> URL {
        let picture = try XCTUnwrap(ImageDecoder.load(source)), target = file(name)
        try PictureWriter.write(picture.content, info: picture.info, edit: edit, format: format, quality: quality, to: target)
        return target
    }

    // MARK: 几何

    func testTurnsFlipsAndCropsLandOnTheRightPixels() throws {
        let base = F.quadrants(400, 200)
        func result(_ change: (inout Edit) -> Void) throws -> (String, [Int]) {
            let image = try XCTUnwrap(PictureCrop.apply(edited(change), to: base))
            return (F.colors(image), [image.width, image.height])
        }
        XCTAssertEqual(F.colors(base), "红绿蓝黄")
        XCTAssertTrue(try result { $0.turnRight() } == ("蓝红黄绿", [200, 400]))
        XCTAssertTrue(try result { $0.turnLeft() } == ("绿黄红蓝", [200, 400]))
        XCTAssertTrue(try result { $0.flipHorizontal() } == ("绿红黄蓝", [400, 200]))
        XCTAssertTrue(try result { $0.flipVertical() } == ("蓝黄红绿", [400, 200]))
        XCTAssertTrue(try result { $0.crop = CGRect(x: 0.5, y: 0, width: 0.5, height: 0.5) } == ("绿绿绿绿", [200, 100]))
        XCTAssertTrue(try result { $0.crop = CGRect(x: 0, y: 0.5, width: 0.5, height: 0.5) } == ("蓝蓝蓝蓝", [200, 100]))
        // 先裁左上角再旋转、翻转，裁到的内容不变
        XCTAssertTrue(try result { $0.crop = CGRect(x: 0, y: 0, width: 0.5, height: 0.5); $0.turnRight(); $0.flipHorizontal(); $0.turnLeft() } == ("红红红红", [200, 100]))
        XCTAssertTrue(try result { $0.crop = CGRect(x: 0.25, y: 0, width: 0.5, height: 1); $0.size = CGSize(width: 50, height: 60) } == ("红绿蓝黄", [50, 60]))
        // 任意操作顺序都与逐步画出来的一致
        let steps: [(inout Edit) -> Void] = [{ $0.turnRight() }, { $0.flipHorizontal() }, { $0.flipVertical() }, { $0.turnLeft() }]
        for first in steps { for second in steps { for third in steps {
            let once = try XCTUnwrap(PictureCrop.apply(edited { first(&$0); second(&$0); third(&$0) }, to: base))
            let slow = try [first, second, third].reduce(base) { try XCTUnwrap(PictureCrop.apply(edited($1), to: $0)) }
            XCTAssertEqual(F.colors(once), F.colors(slow))
        } } }
    }

    func testRightAnglesKeepEveryPixel() throws {
        // 逐像素不同的图，转四次回到原样
        let context = CGContext(data: nil, width: 37, height: 23, bitsPerComponent: 8, bytesPerRow: 37 * 4, space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)!
        let bytes = context.data!.assumingMemoryBound(to: UInt8.self)
        for index in 0..<37 * 23 * 4 { bytes[index] = UInt8((index * 73 + index / 7) % 256) }
        let base = context.makeImage()!, right = edited { $0.turnRight() }
        var turned = base
        for step in 1...4 {
            turned = try XCTUnwrap(PictureCrop.apply(right, to: turned))
            if step == 1 { XCTAssertEqual(F.pixel(turned, 22, 0), F.pixel(base, 0, 0)); XCTAssertEqual(F.pixel(turned, 5, 30), F.pixel(base, 30, 17)) }
        }
        for (x, y) in [(0, 0), (36, 22), (11, 7), (36, 0), (20, 15)] { XCTAssertEqual(F.pixel(turned, x, y), F.pixel(base, x, y), "\(x),\(y)") }
        let crop = try XCTUnwrap(PictureCrop.apply(edited { $0.crop = CGRect(x: 5.0 / 37, y: 3.0 / 23, width: 10.0 / 37, height: 8.0 / 23) }, to: base))
        XCTAssertEqual([crop.width, crop.height], [10, 8])
        for (x, y) in [(0, 0), (9, 7), (4, 3)] { XCTAssertEqual(F.pixel(crop, x, y), F.pixel(base, x + 5, y + 3)) }
    }

    func testStraightenNeverShowsEmptyCorners() throws {
        let base = F.quadrants(400, 200, alpha: false)
        for angle in stride(from: -45.0, through: 45, by: 9) {
            let image = try XCTUnwrap(PictureCrop.apply(edited { $0.straighten = angle }, to: base))
            for (x, y) in [(0, 0), (image.width - 1, 0), (0, image.height - 1), (image.width - 1, image.height - 1)] {
                let pixel = F.pixel(image, x, y)
                XCTAssertGreaterThan(pixel[0...2].map(Int.init).max()!, 200, "\(angle)")
            }
        }
        // 顺时针转：右侧原本居中的分界线下移，右边中点偏向上方的绿色
        XCTAssertEqual(F.color(try XCTUnwrap(PictureCrop.apply(edited { $0.straighten = 20 }, to: base)), 0.95, 0.5), "绿")
        XCTAssertEqual(F.color(try XCTUnwrap(PictureCrop.apply(edited { $0.straighten = -20 }, to: base)), 0.95, 0.5), "黄")
        XCTAssertEqual(edited { $0.straighten = 20; $0.flipHorizontal() }.straighten, -20)
    }

    func testCropBoxStaysInsideAndKeepsRatio() {
        let board = CGSize(width: 400, height: 200), start = CGRect(x: 0.25, y: 0.25, width: 0.5, height: 0.5)
        XCTAssertEqual(CropBox.drag(start, [], by: CGSize(width: 9, height: -9), ratio: nil, board: board), CGRect(x: 0.5, y: 0, width: 0.5, height: 0.5))
        XCTAssertEqual(CropBox.drag(start, [.left, .top], by: CGSize(width: -1, height: 0.1), ratio: nil, board: board).minX, 0)
        XCTAssertGreaterThan(CropBox.drag(start, .right, by: CGSize(width: -9, height: 0), ratio: nil, board: board).width, 0)
        let edges: [CropBox.Edges] = [.left, .right, .top, .bottom, [.left, .top], [.right, .top], [.left, .bottom], [.right, .bottom]]
        for edge in edges {
            for move in [-0.9, -0.2, 0.05, 0.9] {
                let square = CropBox.fitted(1, board: board), box = CropBox.drag(square, edge, by: CGSize(width: move, height: move), ratio: 1, board: board)
                XCTAssertEqual(box.width * 400, box.height * 200, accuracy: 0.001)
                XCTAssertTrue(CGRect(x: -1e-9, y: -1e-9, width: 1 + 2e-9, height: 1 + 2e-9).contains(box), "\(edge) \(move) \(box)")
            }
        }
        XCTAssertEqual(CropBox.fitted(4, board: board), CGRect(x: 0, y: 0.25, width: 1, height: 0.5))
    }

    // MARK: 方向和元数据

    func testEveryExifOrientationDisplaysAndSavesUpright() throws {
        for orientation in 1...8 {
            // 反推出转正后是“红绿蓝黄”的原始像素
            var undo = Edit()
            for candidate in 0..<8 {
                var trial = Edit()
                if candidate >= 4 { trial.flipHorizontal() }
                for _ in 0..<candidate % 4 { trial.turnRight() }
                if let raw = PictureCrop.apply(trial, to: F.quadrants(400, 200)), let upright = PictureCrop.apply(Edit(), to: raw, orientation: orientation), F.colors(upright) == "红绿蓝黄" { undo = trial }
            }
            let raw = try XCTUnwrap(PictureCrop.apply(undo, to: F.quadrants(400, 200)))
            let url = F.write([raw], "public.jpeg", to: file("o\(orientation).jpg"), F.camera.merging([kCGImagePropertyOrientation: orientation]) { $1 })
            let picture = try XCTUnwrap(ImageDecoder.load(url))
            XCTAssertEqual(picture.info.orientation, orientation)
            XCTAssertEqual(picture.info.size, CGSize(width: 400, height: 200))
            XCTAssertEqual(F.colors(picture.image), "红绿蓝黄", "\(orientation)")
            // 系统自己转正的结果作对照
            let system = CGImageSourceCreateThumbnailAtIndex(CGImageSourceCreateWithURL(url as CFURL, nil)!, 0, [kCGImageSourceCreateThumbnailFromImageAlways: true, kCGImageSourceCreateThumbnailWithTransform: true] as CFDictionary)!
            XCTAssertEqual(F.colors(system), "红绿蓝黄")
            // 无损旋转：只改方向标记
            let turned = try export(url, edited { $0.turnRight() }, .jpeg, "t\(orientation).jpg", quality: nil)
            XCTAssertEqual(F.colors(try XCTUnwrap(ImageDecoder.load(turned)).image), "蓝红黄绿", "\(orientation)")
            XCTAssertEqual(try image(turned).width, raw.width)
        }
    }

    func testRotatedPhotoKeepsMetadataAfterCropping() throws {
        let raw = try XCTUnwrap(PictureCrop.apply(edited { $0.turnLeft() }, to: F.quadrants(400, 200, space: CGColorSpace.displayP3)))
        var values = F.camera
        values[kCGImagePropertyOrientation] = 6
        let id = UUID().uuidString
        values[kCGImagePropertyMakerAppleDictionary] = ["17": id]
        let url = F.write([raw], "public.jpeg", to: file("six.jpg"), values)
        XCTAssertEqual(F.colors(try XCTUnwrap(ImageDecoder.load(url)).image), "红绿蓝黄")
        let half = edited { $0.crop = CGRect(x: 0.5, y: 0, width: 0.5, height: 1) }
        for (format, name) in [(PictureFormat.jpeg, "c.jpg"), (.heic, "c.heic"), (.png, "c.png"), (.tiff, "c.tiff"), (.avif, "c.avif")] {
            let target = try export(url, half, format, name), out = properties(target)
            XCTAssertEqual(F.colors(try image(target)), "绿绿黄黄", name)
            XCTAssertEqual([out[kCGImagePropertyPixelWidth] as? Int, out[kCGImagePropertyPixelHeight] as? Int], [200, 200], name)
            XCTAssertEqual(out[kCGImagePropertyOrientation] as? Int ?? 1, 1, name)
            let exif = out[kCGImagePropertyExifDictionary] as? [CFString: Any], tiff = out[kCGImagePropertyTIFFDictionary] as? [CFString: Any], gps = out[kCGImagePropertyGPSDictionary] as? [CFString: Any]
            XCTAssertEqual(exif?[kCGImagePropertyExifDateTimeOriginal] as? String, "2026:05:01 08:30:00", name)
            XCTAssertEqual(exif?[kCGImagePropertyExifFNumber] as? Double ?? 0, 1.8, accuracy: 0.001, name)
            XCTAssertEqual(tiff?[kCGImagePropertyTIFFModel] as? String, "测试相机 1", name)
            XCTAssertEqual(gps?[kCGImagePropertyGPSLatitude] as? Double ?? 0, 31.2304, accuracy: 0.001, name)
            XCTAssertEqual(out[kCGImagePropertyProfileName] as? String, "Display P3", name)
            if format == .jpeg || format == .heic { XCTAssertEqual((out[kCGImagePropertyMakerAppleDictionary] as? [String: Any])?["17"] as? String, id, name) }
        }
    }

    func testGainMapFollowsTheCrop() throws {
        let url = F.write([F.quadrants(400, 200)], "public.heic", to: file("hdr.heic"), each: F.gainMap(200, 100))
        let picture = try XCTUnwrap(ImageDecoder.load(url))
        XCTAssertTrue(picture.info.isHDR)
        XCTAssertFalse(picture.info.showsHDR)
        let bright = try XCTUnwrap(ImageDecoder.load(url, hdr: true))
        XCTAssertGreaterThan(bright.image.bitsPerComponent, 8)
        XCTAssertGreaterThan(try XCTUnwrap(PictureCrop.apply(edited { $0.turnRight() }, to: bright.image)).bitsPerComponent, 8)
        func map(_ url: URL) throws -> (Int, Int, [UInt8]) {
            let source = try XCTUnwrap(CGImageSourceCreateWithURL(url as CFURL, nil)), info = try XCTUnwrap(ImageDecoder.gainMaps(source, 0).first?.info)
            let about = try XCTUnwrap(info[kCGImageAuxiliaryDataInfoDataDescription] as? [String: Any])
            return (about["Width"] as! Int, about["Height"] as! Int, [UInt8](info[kCGImageAuxiliaryDataInfoData] as! Data))
        }
        // 右半边再转 90°：上面是左下角的 220，下面是右上角的 100 —— 增益图跟着画面走
        let target = try export(url, edited { $0.crop = CGRect(x: 0.5, y: 0, width: 0.5, height: 1); $0.turnRight() }, .heic, "hdr2.heic")
        XCTAssertEqual(F.colors(try image(target)), "黄绿黄绿")
        let (width, height, bytes) = try map(target), row = bytes.count / height
        XCTAssertEqual([width, height], [100, 100])
        XCTAssertEqual(Double(bytes[row * 50 + 10]), 220, accuracy: 8)
        XCTAssertEqual(Double(bytes[row * 50 + 90]), 100, accuracy: 8)
        // 只旋转时走无损路径，增益图还在
        let turned = try export(url, edited { $0.turnRight() }, .heic, "hdr3.heic", quality: nil)
        XCTAssertEqual(try map(turned).0, 200)
        XCTAssertEqual(F.colors(try XCTUnwrap(ImageDecoder.load(turned)).image), "蓝红黄绿")
    }

    // MARK: 格式

    func testTransparencyTurnsWhiteInJPEG() throws {
        let url = F.write([F.quadrants(200, 200, alpha: true)], "public.png", to: file("a.png"))
        XCTAssertEqual(F.color(try image(url), 0.5, 0.5), "空")
        XCTAssertEqual(F.color(try image(export(url, Edit(), .jpeg, "a.jpg")), 0.5, 0.5), "白")
        XCTAssertEqual(F.color(try image(export(url, Edit(), .bmp, "a.bmp")), 0.5, 0.5), "白")
        for (format, name) in [(PictureFormat.png, "b.png"), (.heic, "b.heic"), (.tiff, "b.tiff"), (.avif, "b.avif"), (.gif, "b.gif")] {
            let target = try image(export(url, edited { $0.turnRight() }, format, name))
            XCTAssertEqual(F.colors(target), "蓝红黄绿", name)
            XCTAssertEqual(F.color(target, 0.5, 0.5), "空", name)
        }
    }

    func testUnwritableFormatsFailHonestly() throws {
        let url = F.write([F.quadrants(20, 20)], "public.png", to: file("a.png")), target = file("a.webp")
        guard !PictureFormat.webp.isWritable else { return }
        XCTAssertThrowsError(try export(url, Edit(), .webp, "a.webp")) { XCTAssertTrue($0.localizedDescription.contains("WebP")) }
        XCTAssertFalse(FileManager.default.fileExists(atPath: target.path))
    }

    func testQualityAndResizeShrinkTheFile() throws {
        let url = F.write([try image(URL(fileURLWithPath: "/System/Library/CoreServices/DefaultDesktop.heic"))], "public.jpeg", to: file("big.jpg"))
        let picture = try XCTUnwrap(ImageDecoder.load(url))
        func bytes(_ quality: Double, _ edit: Edit = Edit()) throws -> Int { try PictureWriter.encode(picture.content, info: picture.info, edit: edit, format: .jpeg, quality: quality).count }
        XCTAssertLessThan(try bytes(0.3), try bytes(0.9) / 2)
        let small = edited { $0.size = CGSize(width: 320, height: 200) }
        XCTAssertLessThan(try bytes(0.9, small), try bytes(0.9) / 10)
    }

    func testDeepColorSurvivesEditing() throws {
        let url = F.write([F.quadrants(80, 40, deep: true)], "public.png", to: file("deep.png"))
        XCTAssertEqual(properties(try export(url, edited { $0.turnRight() }, .png, "deep2.png"))[kCGImagePropertyDepth] as? Int, 16)
    }

    func testAnimationAndPagesSurviveEditing() throws {
        let frames = [F.quadrants(80, 40), PictureCrop.apply(edited { $0.flipHorizontal() }, to: F.quadrants(80, 40))!, F.quadrants(80, 40)]
        let gif = F.write(frames, "com.compuserve.gif", to: file("a.gif"), [kCGImagePropertyGIFDictionary: [kCGImagePropertyGIFDelayTime: 0.2]], global: [kCGImagePropertyGIFDictionary: [kCGImagePropertyGIFLoopCount: 0]])
        XCTAssertTrue(try XCTUnwrap(ImageDecoder.load(gif)).info.isAnimated)
        let turned = try export(gif, edited { $0.turnRight() }, .gif, "b.gif", quality: nil)
        let info = try XCTUnwrap(ImageDecoder.load(turned)).info
        XCTAssertEqual(info.pages, 3)
        XCTAssertTrue(info.isAnimated)
        XCTAssertEqual(F.colors(try image(turned, 0)), "蓝红黄绿")
        XCTAssertEqual(F.colors(try image(turned, 1)), "黄绿蓝红")
        XCTAssertEqual((properties(turned, 1)[kCGImagePropertyGIFDictionary] as? [CFString: Any])?[kCGImagePropertyGIFUnclampedDelayTime] as? Double ?? 0, 0.2, accuracy: 0.01)

        // 多页 TIFF 只改正在看的那一页
        let tiff = F.write([F.quadrants(80, 40), F.quadrants(60, 30), F.quadrants(40, 20)], "public.tiff", to: file("a.tiff"))
        let second = try XCTUnwrap(ImageDecoder.load(tiff, page: 1))
        XCTAssertEqual([second.info.page, second.info.pages], [1, 3])
        XCTAssertFalse(second.info.isAnimated)
        try PictureWriter.write(tiff, info: second.info, edit: edited { $0.turnRight() }, format: .tiff, quality: nil, to: tiff)
        XCTAssertEqual(try (0..<3).map { [try image(tiff, $0).width, try image(tiff, $0).height] }, [[80, 40], [30, 60], [40, 20]])
        XCTAssertEqual(F.colors(try image(tiff, 1)), "蓝红黄绿")
    }

    func testAllReadableFormatsOpen() throws {
        let base = F.quadrants(120, 60)
        for (type, name) in [("public.png", "a.png"), ("public.jpeg", "a.jpg"), ("public.heic", "a.heic"), ("public.avif", "a.avif"), ("public.tiff", "a.tif"), ("com.microsoft.bmp", "a.bmp"), ("com.compuserve.gif", "a.gif"), ("com.adobe.photoshop-image", "a.psd")] {
            let picture = try XCTUnwrap(ImageDecoder.load(F.write([base], type, to: file(name))), name)
            XCTAssertEqual(F.colors(picture.image), "红绿蓝黄", name)
            XCTAssertEqual(picture.info.size, CGSize(width: 120, height: 60), name)
        }
        // 图标里有多个尺寸，默认显示最大的
        let icon = try XCTUnwrap(ImageDecoder.load(F.write([F.quadrants(16, 16), F.quadrants(256, 256), F.quadrants(32, 32)], "com.apple.icns", to: file("a.icns"))))
        XCTAssertEqual(icon.info.size.width, 256)
        XCTAssertEqual(try XCTUnwrap(ImageDecoder.load(F.write([F.quadrants(16, 16), F.quadrants(64, 64)], "com.microsoft.ico", to: file("a.ico")))).info.size.width, 64)
        try Data("不是图片".utf8).write(to: file("bad.png"))
        XCTAssertNil(ImageDecoder.load(file("bad.png")))
    }

    func testLargePictureStartsWithPreview() throws {
        let url = F.write([F.quadrants(4000, 3000)], "public.heic", to: file("large.heic"))
        let start = Date(), picture = try XCTUnwrap(ImageDecoder.load(url)), took = Date().timeIntervalSince(start)
        XCTAssertFalse(picture.isFull)
        XCTAssertEqual(picture.image.width, ImageDecoder.previewLimit)
        XCTAssertEqual(picture.info.size, CGSize(width: 4000, height: 3000))
        XCTAssertEqual(try XCTUnwrap(ImageDecoder.full(picture)).width, 4000)
        XCTAssertLessThan(took, 1)
        // 预览图上的编辑与原图一致
        let edit = edited { $0.crop = CGRect(x: 0.5, y: 0.5, width: 0.5, height: 0.5); $0.size = CGSize(width: 1000, height: 750) }
        XCTAssertEqual(try XCTUnwrap(PictureCrop.apply(edit, to: picture.image, scale: 0.64)).width, 640)
    }

    func testRawPreviewIsLocated() throws {
        let jpeg = try Data(contentsOf: F.write([F.quadrants(1200, 900)], "public.jpeg", to: file("p.jpg")))
        func word(_ value: Int, _ bytes: Int) -> Data { Data((0..<bytes).map { UInt8(value >> (8 * $0) & 0xFF) }) }
        func entry(_ tag: Int, _ value: Int) -> Data { word(tag, 2) + word(4, 2) + word(1, 4) + word(value, 4) }
        // 主目录指向子目录，子目录里是预览图。偏移：头 8，主目录 8…26，子目录 26…56
        let head = Data("II".utf8) + word(42, 2) + word(8, 4)
        let main = word(1, 2) + entry(330, 26) + word(0, 4), sub = word(2, 2) + entry(513, 56) + entry(514, jpeg.count) + word(0, 4)
        let raw = head + main + sub + jpeg
        XCTAssertEqual(RawPreview.locate(raw), 56..<56 + jpeg.count)
        try raw.write(to: file("a.dng"))
        XCTAssertEqual(F.colors(try XCTUnwrap(RawPreview.image(file("a.dng"), orientation: 6, limit: 1000))), "蓝红黄绿")
        // 截断、自指的目录都不会越界或死循环
        for length in stride(from: 0, to: 60, by: 7) { XCTAssertNil(RawPreview.locate(raw.prefix(length) + Data(count: 101))) }
        XCTAssertNil(RawPreview.locate(head + word(1, 2) + entry(330, 8) + word(8, 4) + Data(count: 200)))
    }

    // MARK: 会话

    @MainActor private func wait(_ label: String, _ check: @escaping () -> Bool) async {
        for _ in 0..<500 where !check() { try? await Task.sleep(for: .milliseconds(10)) }
        XCTAssertTrue(check(), label)
    }

    @MainActor func testAnimationPlaysPausesAndFollowsEdits() async throws {
        let frames = try (0..<4).map { index in try XCTUnwrap(PictureCrop.apply(edited { for _ in 0..<index { $0.turnRight(); $0.turnRight() } }, to: F.quadrants(80, 40))) }
        let session = ImageSession(url: F.write(frames, "com.compuserve.gif", to: file("a.gif"), [kCGImagePropertyGIFDictionary: [kCGImagePropertyGIFDelayTime: 0.05]], global: [kCGImagePropertyGIFDictionary: [kCGImagePropertyGIFLoopCount: 0]]))
        await wait("打开") { session.picture != nil }
        var seen: Set<String> = []
        func current() -> String { session.stage.canvas.picture.image?.cgImage(forProposedRect: nil, context: nil, hints: nil).map(F.colors) ?? "" }
        await wait("两种画面都出现") { seen.insert(current()); return seen.isSuperset(of: ["红绿蓝黄", "黄蓝绿红"]) }
        session.togglePlaying()
        try await Task.sleep(for: .milliseconds(150))
        let still = session.stage.canvas.picture.image
        try await Task.sleep(for: .milliseconds(200))
        XCTAssertTrue(session.stage.canvas.picture.image === still)
        session.change { $0.turnRight() }
        session.togglePlaying()
        seen = []
        await wait("播放时带着旋转") { seen.insert(current()); return seen.isSuperset(of: ["蓝红黄绿", "绿黄红蓝"]) }
        XCTAssertEqual(session.size, CGSize(width: 40, height: 80))
    }

    /// 带编辑的画面在后台画，来不及时跳帧。改编辑或暂停后，画到一半的旧画面不能再冒出来
    @MainActor func testEditedFramesNeverShowUpLate() async throws {
        let base = F.quadrants(2400, 1600), frames = try (0..<6).map { index in try XCTUnwrap(PictureCrop.apply(edited { if index % 2 == 1 { $0.flipHorizontal() } }, to: base)) }
        let session = ImageSession(url: F.write(frames, "com.compuserve.gif", to: file("busy.gif"), [kCGImagePropertyGIFDictionary: [kCGImagePropertyGIFDelayTime: 0.02, kCGImagePropertyGIFUnclampedDelayTime: 0.02]], global: [kCGImagePropertyGIFDictionary: [kCGImagePropertyGIFLoopCount: 0]]))
        await wait("打开") { session.picture != nil }
        let picture = session.stage.canvas.picture
        func colors() -> String { picture.image?.cgImage(forProposedRect: nil, context: nil, hints: nil).map(F.colors) ?? "" }
        var sizes: [String] = []
        let watch = picture.publisher(for: \.image).sink { if let size = $0?.size { sizes.append("\(Int(size.width))×\(Int(size.height))") } }
        for (size, change) in [("1600×2400", { $0.turnRight() }), ("1600×1200", { $0.crop = CGRect(x: 0, y: 0, width: 1, height: 0.5) }), ("1200×1600", { $0.turnRight() })] as [(String, (inout Edit) -> Void)] {
            session.change(change)
            sizes = []
            let wanted = try Set(frames.prefix(2).map { F.colors(try XCTUnwrap(PictureCrop.apply(session.edit, to: $0))) })
            var seen: Set<String> = []
            await wait("两种画面都出现") { seen.insert(colors()); return seen.isSuperset(of: wanted) }
            XCTAssertEqual(seen, wanted)
            XCTAssertEqual(Set(sizes), [size])
        }
        session.togglePlaying()
        let still = picture.image
        try await Task.sleep(for: .milliseconds(300))
        XCTAssertTrue(picture.image === still)
        watch.cancel()
    }

    @MainActor func testRegressionEditLockedOnlyWhileSaving() async throws {
        let first = F.write([F.quadrants(1200, 800)], "public.png", to: file("1.png"))
        let session = ImageSession(url: first)
        await wait("打开") { session.canEdit }
        session.change { $0.turnRight() }
        let save = Task { try await session.overwrite() }
        await wait("开始写盘") { session.saving }
        XCTAssertFalse(session.canEdit)
        let snapshot = session.edit
        session.change { $0.turnRight() }
        XCTAssertEqual(session.edit, snapshot)
        session.undo(redo: false)
        XCTAssertEqual(session.edit, snapshot)
        try await save.value
        XCTAssertTrue(session.canEdit)
        XCTAssertEqual(session.size, CGSize(width: 800, height: 1200))
        session.change { $0.turnRight() }
        XCTAssertTrue(session.hasUnsavedChanges)
    }

    func testRegressionImageRechecksRevisionBeforeReplace() throws {
        let target = F.write([F.quadrants(600, 400)], "public.png", to: file("original.png"))
        let revision = try XCTUnwrap(FileRevision(target))
        let other = Data("external content".utf8)
        XCTAssertThrowsError(try PictureWriter.replace(target, expected: revision) { draft in
            try Data("local".utf8).write(to: draft)
            try other.write(to: target, options: .atomic)
            return true
        }) { XCTAssertTrue($0 is FileRevision.Conflict) }
        XCTAssertEqual(try Data(contentsOf: target), other)
    }

    @MainActor func testRegressionRevisitEditedNeighbour() async throws {
        let first = F.write([F.quadrants(320, 160)], "public.png", to: file("1.png"))
        try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSinceNow: -60)], ofItemAtPath: first.path)
        F.write([F.quadrants(280, 150)], "public.png", to: file("2.png"))
        let s = ImageSession(url: first)
        await wait("列表") { s.siblings.count == 2 && !s.loading }
        s.step(1)
        await wait("第二张") { s.index == 1 && !s.loading }
        F.write([F.quadrants(100, 200)], "public.png", to: first)
        s.step(-1)
        await wait("第一张") { s.index == 0 && !s.loading }
        XCTAssertEqual(s.size, CGSize(width: 100, height: 200))
    }

    @MainActor func testStepsUndoAndOverwrite() async throws {
        for (index, name) in ["1.png", "2.jpg", "10.png"].enumerated() { F.write([F.quadrants(200 + index * 20, 100)], name.hasSuffix("jpg") ? "public.jpeg" : "public.png", to: file(name)) }
        let session = ImageSession(url: file("1.png"))
        await wait("列表") { session.siblings.count == 3 && session.picture != nil }
        session.step(1)
        await wait("第二张") { session.picture?.url.lastPathComponent == "2.jpg" && !session.loading }
        session.step(1)
        await wait("第三张") { session.picture?.url.lastPathComponent == "10.png" && !session.loading }
        // 正在看的文件被删掉后，仍能接着往回看
        try FileManager.default.removeItem(at: file("10.png"))
        session.step(-1)
        await wait("退回") { session.picture?.url.lastPathComponent == "2.jpg" && !session.loading }
        session.change { $0.turnRight() }
        session.change { $0.crop = CGRect(x: 0, y: 0, width: 1, height: 0.5) }
        XCTAssertEqual(session.size, CGSize(width: 100, height: 110))
        XCTAssertTrue(session.hasUnsavedChanges && session.canOverwrite)
        session.undo(redo: false)
        XCTAssertEqual(session.size, CGSize(width: 100, height: 220))
        session.undo(redo: true)
        // 另存后原图不动，也不再算未保存
        try await session.export(to: file("copy.png"), format: .png, quality: 1)
        XCTAssertEqual(F.colors(try image(file("copy.png"))), "蓝红蓝红")
        XCTAssertEqual(try image(file("2.jpg")).width, 220)
        try await session.overwrite()
        XCTAssertFalse(session.hasUnsavedChanges)
        XCTAssertTrue(session.undoStack.isEmpty)
        XCTAssertEqual(F.colors(try image(file("2.jpg"))), "蓝红蓝红")
        XCTAssertEqual(session.picture?.info.size, CGSize(width: 100, height: 110))
    }

    // MARK: SVG

    @MainActor func testVectorIgnoresScriptsAndNeverConnects() async throws {
        let listener = try NWListener(using: .tcp, on: .any)
        let hits = OSAllocatedUnfairLock(initialState: 0)
        listener.newConnectionHandler = { connection in hits.withLock { $0 += 1 }; connection.cancel() }
        listener.start(queue: .global())
        defer { listener.cancel() }
        await wait("端口") { (listener.port?.rawValue ?? 0) > 0 }
        let address = "http://127.0.0.1:\(listener.port!.rawValue)/x.png"
        try """
        <svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 200 100" width="200" height="100" onload="this.remove()"><script>document.documentElement.remove()</script>
        <rect width="100" height="50" fill="red"/><rect x="100" width="100" height="50" fill="lime"/><rect y="50" width="100" height="50" fill="blue"/><image href="\(address)" width="9" height="9"/></svg>
        """.write(to: file("a.svg"), atomically: true, encoding: .utf8)
        let image = await VectorView.rasterize(file("a.svg"))
        XCTAssertEqual(F.colors(try XCTUnwrap(image)), "红绿蓝空")
        XCTAssertEqual(image?.width, 1024)
        // 没有内容策略的网页也要被拦截规则挡住；普通网页视图作对照，确认这个地址本来连得上
        let page = "<img src='\(address)'>"
        let offline = await OfflineWebView.make(handler: FileSchemeHandler())
        offline.loadHTMLString(page, baseURL: nil)
        try await Task.sleep(for: .milliseconds(600))
        XCTAssertEqual(hits.withLock { $0 }, 0)
        let plain = WKWebView()
        plain.loadHTMLString(page, baseURL: nil)
        await wait("对照") { hits.withLock { $0 } > 0 }
    }

    // MARK: 文件夹

    func testFolderOrderMatchesFinder() throws {
        for name in ["图10.png", "图2.png", "图1.jpg", "b.heic", "B1.gif", "说明.txt", ".隐藏.png", "clip.mov"] { try Data("x".utf8).write(to: file(name)) }
        let list = FolderPictures.list(beside: file("图2.png")).map(\.lastPathComponent)
        // 中文和字母谁在前随系统语言，组内按数字大小
        XCTAssertEqual(list.filter { $0.hasPrefix("图") }, ["图1.jpg", "图2.png", "图10.png"])
        XCTAssertEqual(list.filter { !$0.hasPrefix("图") }, ["b.heic", "B1.gif"])
        XCTAssertEqual(FolderPictures.index(of: file("图2.png"), in: FolderPictures.list(beside: file("图2.png"))), list.firstIndex(of: "图2.png"))
        let home = URL(fileURLWithPath: "/Users/someone")
        XCTAssertTrue(FolderPictures.asksPermission(home.appendingPathComponent("Downloads/a/b.png"), home: home))
        XCTAssertFalse(FolderPictures.asksPermission(home.appendingPathComponent("Work/b.png"), home: home))
    }

    // MARK: 实况照片

    func testLivpUnpacksWithoutEscapingItsFolder() async throws {
        let pair = try await F.livePair(folder, "IMG_1")
        for stored in [true, false] {
            let livp = file(stored ? "a.livp" : "b.livp")
            try F.zip([pair.still, pair.movie], to: livp, stored: stored)
            var picture: LoadedPicture? = try XCTUnwrap(ImageDecoder.load(livp))
            let live = try XCTUnwrap(picture?.live), unpacked = live.still.deletingLastPathComponent()
            XCTAssertEqual(try Data(contentsOf: live.still), try Data(contentsOf: pair.still))
            XCTAssertEqual(try Data(contentsOf: live.movie), try Data(contentsOf: pair.movie))
            XCTAssertEqual(F.colors(try XCTUnwrap(picture).image), "红绿蓝黄")
            XCTAssertEqual(picture?.url, livp)
            let matches = await live.isPaired()
            XCTAssertTrue(matches)
            withExtendedLifetime(live) { picture = nil }
            XCTAssertNotEqual(unpacked, folder)
        }
        // 用完后临时目录要删掉
        let folderLeft: URL = try { let live = try LivePair.unpack(file("a.livp")); return live.still.deletingLastPathComponent() }()
        XCTAssertFalse(FileManager.default.fileExists(atPath: folderLeft.path))
        // 路径里带 .. 的条目按扩展名落到自己的目录里
        let evil = try Data(contentsOf: file("a.livp"))
        try Data(evil.map { $0 }).replacing("IMG_1.heic", with: "../_1.heic").write(to: file("evil.livp"))
        let live = try LivePair.unpack(file("evil.livp"))
        XCTAssertEqual(live.still.lastPathComponent, "photo.heic")
        try Data(evil.prefix(evil.count / 2)).write(to: file("cut.livp"))
        XCTAssertThrowsError(try LivePair.unpack(file("cut.livp")))
        XCTAssertNil(ImageDecoder.load(file("cut.livp")))
    }

    func testNeighbourMovieAndExports() async throws {
        let pair = try await F.livePair(folder, "IMG_2"), plain = try await F.livePair(folder, "IMG_3", paired: false)
        let live = try XCTUnwrap(LivePair.beside(pair.still)), loose = try XCTUnwrap(LivePair.beside(plain.still))
        let (first, second) = (await live.isPaired(), await loose.isPaired())
        XCTAssertTrue(first)
        XCTAssertFalse(second)
        XCTAssertNil(LivePair.beside(F.write([F.quadrants(20, 20)], "public.jpeg", to: file("alone.jpg"))))
        try await LiveExport.gif(live.movie, to: file("live.gif"))
        let gif = try XCTUnwrap(ImageDecoder.load(file("live.gif")))
        XCTAssertEqual(gif.info.pages, 18)
        XCTAssertTrue(gif.info.isAnimated)
        XCTAssertEqual(F.colors(gif.image), "红绿蓝黄")
        try LiveExport.movie(live.movie, to: file("live.mov"))
        let length = try await AVURLAsset(url: file("live.mov")).load(.duration).seconds
        XCTAssertEqual(length, 1.5, accuracy: 0.05)
    }

    @MainActor func testBothPlayersWork() async throws {
        let pair = try await F.livePair(folder, "IMG_4"), plain = try await F.livePair(folder, "IMG_5", paired: false)
        let system = LivePlayer(try XCTUnwrap(LivePair.beside(pair.still))), fallback = LivePlayer(try XCTUnwrap(LivePair.beside(plain.still)))
        (system.muted, fallback.muted) = (true, true)
        let (first, second) = (await system.prepare(), await fallback.prepare())
        XCTAssertTrue(first && second)
        XCTAssertNotNil(system.system?.livePhoto)
        XCTAssertEqual(system.system?.isMuted, true)
        XCTAssertNil(fallback.system)
        XCTAssertEqual(fallback.player?.isMuted, true)
        let ended = expectation(description: "播完")
        fallback.onEnd = { ended.fulfill() }
        fallback.play()
        await fulfillment(of: [ended], timeout: 6)
        XCTAssertTrue(fallback.isHidden)
    }

    // MARK: 信息和写盘

    func testDetailsAreReadable() {
        let groups = PictureDetails.groups(F.camera, info: PictureInfo(type: .heic, size: CGSize(width: 4032, height: 3024), isHDR: true))
        let rows = Dictionary(uniqueKeysWithValues: groups.flatMap(\.rows).map { ($0.name, $0.value) })
        XCTAssertEqual(rows["时间"], "2026-05-01 08:30:00")
        XCTAssertEqual(rows["相机"], "Apple 测试相机 1")
        XCTAssertEqual(rows["焦距"], "6.86 mm（等效 24 mm）")
        XCTAssertEqual(rows["光圈"], "ƒ/1.8")
        XCTAssertEqual(rows["快门"], "1/250 秒")
        XCTAssertEqual(rows["ISO"], "64")
        XCTAssertEqual(rows["尺寸"], "4032 × 3024")
        XCTAssertEqual(rows["像素"], "1219 万")
        XCTAssertEqual(rows["纬度"], "31.23040° N")
        XCTAssertEqual(rows["动态范围"], "HDR")
        XCTAssertEqual(PictureDetails.shutter(2.5), "2.5 秒")
        XCTAssertEqual(PictureDetails.groups([:], info: PictureInfo(size: CGSize(width: 1, height: 1))).map(\.title), ["图片"])
    }

    func testFailedWriteLeavesTheOriginalAlone() throws {
        let url = F.write([F.quadrants(40, 20)], "public.jpeg", to: file("keep.jpg")), before = try Data(contentsOf: url)
        XCTAssertThrowsError(try PictureWriter.replace(url) { _ in false })
        XCTAssertThrowsError(try PictureWriter.replace(url) { try Data("半截".utf8).write(to: $0); throw CocoaError(.fileWriteOutOfSpace) })
        XCTAssertEqual(try Data(contentsOf: url), before)
        let info = try XCTUnwrap(ImageDecoder.load(url)).info
        try PictureWriter.write(url, info: info, edit: edited { $0.crop = CGRect(x: 0, y: 0, width: 0.5, height: 1) }, format: .jpeg, quality: nil, to: url)
        XCTAssertEqual(try image(url).width, 20)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: folder.path), ["keep.jpg"])
    }

    @MainActor func testMarkdownAssetsNeverOverwrite() throws {
        let document = file("文稿.md")
        let paths = try (0..<3).map { _ in try MarkdownTarget.store(Data("x".utf8), name: "图 1", ext: "png", beside: document) }
        XCTAssertEqual(paths, ["assets/图 1.png", "assets/图 1-2.png", "assets/图 1-3.png"])
        XCTAssertEqual(MarkdownTarget.path(for: file("a/b.png"), beside: document), "a/b.png")
        XCTAssertNil(MarkdownTarget.path(for: URL(fileURLWithPath: "/System/b.png"), beside: document))
    }

    @MainActor func testUndoAndRescale() {
        let source = CGSize(width: 400, height: 200)
        var edit = edited { $0.size = CGSize(width: 200, height: 100) }
        let next = edited { $0.crop = CGRect(x: 0, y: 0, width: 0.5, height: 1) }.rescaled(from: edit, source: source)
        XCTAssertEqual(next.size, CGSize(width: 100, height: 100))
        edit.turnRight()
        XCTAssertEqual(edit.output(source), CGSize(width: 100, height: 200))
    }

    // MARK: 识别文字

    private func page(_ width: Int, _ height: Int, _ lines: [(String, CGFloat, CGFloat)], size: CGFloat = 60) -> CGImage {
        let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)!
        context.setFillColor(CGColor(gray: 1, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        NSGraphicsContext.current = NSGraphicsContext(cgContext: context, flipped: false)
        for (text, x, y) in lines { (text as NSString).draw(at: NSPoint(x: x, y: CGFloat(height) - y - size), withAttributes: [.font: NSFont.systemFont(ofSize: size), .foregroundColor: NSColor.black]) }
        NSGraphicsContext.current = nil
        return context.makeImage()!
    }

    func testOnlyOversizedPicturesShrinkBeforeReading() {
        let normal = page(8064, 100, [])
        XCTAssertTrue(LiveText.fitted(normal) === normal)
        let long = LiveText.fitted(page(1000, 10_000, []))
        XCTAssertEqual([long.width, long.height], [819, 8191])
        let thin = LiveText.fitted(page(1, 9000, []))
        XCTAssertEqual([thin.width, thin.height], [1, 8191])
        XCTAssertEqual(LiveText.fitted(F.quadrants(9000, 100, deep: true)).bitsPerComponent, 16)
        XCTAssertEqual(F.colors(LiveText.fitted(F.quadrants(9000, 200))), "红绿蓝黄")
    }

    /// 长截图超过系统识别的上限，要缩小后再识别，划选的位置仍与画面一致
    @MainActor func testLongScreenshotTextIsSelectableInPlace() async throws {
        guard LiveText.isSupported else { throw XCTSkip("系统不支持实况文本") }
        let url = F.write([page(1200, 9000, [("顶部的一行文字", 100, 200), ("Bottom line 2026", 500, 8700)])], "public.png", to: file("long.png"))
        let session = ImageSession(url: url)
        // 不进窗口时系统把整张图都当作文字
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 900, height: 700), styleMask: [.titled], backing: .buffered, defer: true)
        window.isReleasedWhenClosed = false
        window.contentView = session.stage
        await wait("换成全分辨率") { session.picture?.isFull == true }
        await wait("识别") { session.hasText }
        let text = try XCTUnwrap(session.text), lines = text.transcript.split(separator: "\n").map(String.init)
        XCTAssertEqual(lines, ["顶部的一行文字", "Bottom line 2026"])
        // 叠加层的坐标从左上角算起
        func there(_ x: CGFloat, _ y: CGFloat) -> Bool { text.overlay.analysisHasText(at: CGPoint(x: x, y: y)) }
        XCTAssertTrue(there(130, 240) && there(480, 240) && there(560, 8740))
        for (x, y) in [(900, 240), (130, 4500), (130, 8740)] as [(CGFloat, CGFloat)] { XCTAssertFalse(there(x, y), "\(x),\(y)") }
    }

    /// 大图先显示预览，换成全分辨率后才识别，期间文字不会先出现再消失
    @MainActor func testLargePictureIsReadOnceAtFullSize() async throws {
        guard LiveText.isSupported else { throw XCTSkip("系统不支持实况文本") }
        let url = F.write([page(8100, 6600, [("只识别一次", 1000, 1000)], size: 300)], "public.jpeg-2000", to: file("slow.jp2"))
        let session = ImageSession(url: url)
        var states: [String] = []
        let watch = session.$hasText.removeDuplicates().sink { [weak session] in states.append("\($0) \(session?.picture?.isFull == true)") }
        await wait("识别") { session.hasText }
        try await Task.sleep(for: .seconds(1))
        XCTAssertEqual(states.dropFirst(), ["true true"])
        watch.cancel()
    }

    /// 识别完成前就点“拷贝主体”，要等结果而不是一直停在“正在识别”
    @MainActor func testSubjectWaitsForTheAnalysis() async throws {
        guard LiveText.isSupported else { throw XCTSkip("系统不支持实况文本") }
        let url = F.write([page(600, 400, [("没有主体", 50, 50)])], "public.png", to: file("early.png"))
        let session = ImageSession(url: url)
        await wait("打开") { session.picture != nil }
        XCTAssertNil(session.text?.overlay.analysis)
        let board = NSPasteboard(name: .init("anypeak-test-\(UUID().uuidString)"))
        defer { board.releaseGlobally() }
        session.copySubject(to: board)
        await wait("有结论") { ["没有识别到明显的主体", "已拷贝主体"].contains(session.shell.notice.message) }
    }

    @MainActor func testClosedSessionStopsReading() async throws {
        let url = F.write([page(600, 400, [("文字", 50, 50)])], "public.png", to: file("gone.png"))
        var session: ImageSession? = ImageSession(url: url)
        await wait("打开") { session?.picture != nil && session?.loading == false }
        try await Task.sleep(for: .milliseconds(100))
        weak let text = session?.text
        weak let old = session
        session = nil
        await wait("释放会话") { old == nil }
        try await Task.sleep(for: .milliseconds(60))
        XCTAssertNil(text)
    }

    // MARK: 覆盖原图

    @MainActor func testOverwriteStopsWhenTheFileChangedOnDisk() async throws {
        let url = F.write([F.quadrants(400, 200)], "public.png", to: file("a.png"))
        try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSinceNow: -60)], ofItemAtPath: url.path)
        let session = ImageSession(url: url)
        await wait("打开") { session.picture != nil }
        session.change { $0.crop = CGRect(x: 0, y: 0, width: 0.5, height: 1) }
        F.write([F.quadrants(80, 40)], "public.png", to: url)
        let other = try Data(contentsOf: url)
        do {
            try await session.overwrite()
            XCTFail("应当拒绝覆盖")
        } catch { XCTAssertTrue(error.localizedDescription.contains("已被其他应用修改"), error.localizedDescription) }
        XCTAssertEqual(try Data(contentsOf: url), other)
        XCTAssertTrue(session.hasUnsavedChanges)
        // 重新打开后照常覆盖，连续覆盖也不会误报
        session.discardChanges()
        session.show(url)
        await wait("重新打开") { session.picture?.info.size.width == 80 && !session.loading }
        for expected in [40, 20] {
            session.change { $0.crop = CGRect(x: 0, y: 0, width: 0.5, height: 1) }
            try await session.overwrite()
            XCTAssertEqual(try image(url).width, expected)
        }
    }

    /// 裁剪并覆盖实况照片：视频原样留着，照片里的配对标识也还在
    @MainActor func testOverwritingALivePhotoKeepsItsMovie() async throws {
        let pair = try await F.livePair(folder, "IMG_8"), movie = try Data(contentsOf: pair.movie)
        let session = ImageSession(url: pair.still)
        await wait("打开") { session.picture != nil && session.isLive }
        XCTAssertTrue(session.overwriteNote.contains("IMG_8.mov"))
        session.change { $0.crop = CGRect(x: 0, y: 0, width: 0.5, height: 1) }
        try await session.overwrite()
        XCTAssertEqual(try image(pair.still).width, 160)
        XCTAssertEqual(try Data(contentsOf: pair.movie), movie)
        let live = try XCTUnwrap(session.picture?.live), matches = await live.isPaired()
        XCTAssertTrue(matches && session.isLive)
        let player = LivePlayer(live)
        player.muted = true
        let ready = await player.prepare()
        XCTAssertTrue(ready)
        print("裁剪后", player.system == nil ? "普通播放" : "系统实况")
    }

    // MARK: SVG 转位图

    /// 转换还没完成就切到另一张 SVG，之后导出的必须是眼前这一张
    @MainActor func testVectorExportFollowsTheCurrentPicture() async throws {
        for (name, color) in [("a.svg", "red"), ("b.svg", "blue")] {
            try "<svg xmlns=\"http://www.w3.org/2000/svg\" width=\"200\" height=\"100\"><rect width=\"200\" height=\"100\" fill=\"\(color)\"/></svg>".write(to: file(name), atomically: true, encoding: .utf8)
        }
        let session = ImageSession(url: file("a.svg"))
        await wait("第一张") { session.picture?.url.lastPathComponent == "a.svg" }
        let first = Task { try await session.encode(.png, quality: 1) }
        await Task.yield()
        session.show(file("b.svg"))
        await wait("第二张") { session.picture?.url.lastPathComponent == "b.svg" }
        _ = try? await first.value
        let data = try await session.encode(.png, quality: 1), source = try XCTUnwrap(CGImageSourceCreateWithData(data as CFData, nil))
        XCTAssertEqual(F.colors(try XCTUnwrap(CGImageSourceCreateImageAtIndex(source, 0, nil))), "蓝蓝蓝蓝")
    }

    /// 压缩包和邮件里点开图片时，窗口的文稿仍是压缩包，不能被换成临时文件
    @MainActor func testOpeningAPictureNeverRetitlesTheWindow() async throws {
        let first = file("a.png"), second = file("b.png")
        for url in [first, second] { _ = F.write([F.quadrants(8, 8)], "public.png", to: url) }
        let document = NSDocument()
        document.fileURL = file("外层.zip")
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 200, height: 200), styleMask: [.titled], backing: .buffered, defer: true)
        window.isReleasedWhenClosed = false
        document.addWindowController(NSWindowController(window: window))
        let session = ImageSession(url: first)
        session.shell.window = window
        try await Task.sleep(for: .milliseconds(300))
        XCTAssertEqual(document.fileURL?.lastPathComponent, "外层.zip")
        // 切图时才跟着变
        session.show(second)
        try await Task.sleep(for: .milliseconds(400))
        XCTAssertEqual(document.fileURL?.lastPathComponent, "b.png")
    }
}

private extension Data {
    func replacing(_ old: String, with new: String) -> Data {
        var data = self
        while let range = data.range(of: Data(old.utf8)) { data.replaceSubrange(range, with: Data(new.utf8)) }
        return data
    }
}
