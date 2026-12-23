import AVFoundation
import CoreGraphics
import ImageIO
import UniformTypeIdentifiers

/// 照片引擎的测试素材：四象限色块（左上红、右上绿、左下蓝、右下黄），都用系统接口生成
enum ImageFixtures {
    static func quadrants(_ width: Int, _ height: Int, alpha: Bool = false, deep: Bool = false, space: CFString = CGColorSpace.sRGB) -> CGImage {
        let info: UInt32 = (alpha ? CGImageAlphaInfo.premultipliedLast : .noneSkipLast).rawValue | (deep ? CGBitmapInfo.byteOrder16Little.rawValue : 0)
        let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: deep ? 16 : 8, bytesPerRow: 0, space: CGColorSpace(name: space)!, bitmapInfo: info)!
        let w = CGFloat(width) / 2, h = CGFloat(height) / 2
        for (x, y, r, g, b) in [(0, h, 1, 0, 0), (w, h, 0, 1, 0), (0, 0, 0, 0, 1), (w, 0, 1, 1, 0)] as [(CGFloat, CGFloat, CGFloat, CGFloat, CGFloat)] {
            context.setFillColor(CGColor(colorSpace: CGColorSpace(name: space)!, components: [r, g, b, 1])!)
            context.fill(CGRect(x: x, y: y, width: w, height: h))
        }
        if alpha { context.clear(CGRect(x: w - w / 4, y: h - h / 4, width: w / 2, height: h / 2)) }
        return context.makeImage()!
    }

    /// 四角和中心的颜色，每处取一个像素
    static func colors(_ image: CGImage) -> String {
        [(0.1, 0.1), (0.9, 0.1), (0.1, 0.9), (0.9, 0.9)].map { color(image, $0.0, $0.1) }.joined()
    }
    static func color(_ image: CGImage, _ x: Double, _ y: Double) -> String {
        let p = pixel(image, Int(x * Double(image.width)), Int(y * Double(image.height)))
        if p[3] < 128 { return "空" }
        let (r, g, b) = (p[0] > 128, p[1] > 128, p[2] > 128)
        return r && g && b ? "白" : r && g ? "黄" : r ? "红" : g ? "绿" : b ? "蓝" : "黑"
    }
    static func pixel(_ image: CGImage, _ x: Int, _ y: Int) -> [UInt8] {
        var bytes = [UInt8](repeating: 0, count: 4)
        let context = CGContext(data: &bytes, width: 1, height: 1, bitsPerComponent: 8, bytesPerRow: 4, space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        context.interpolationQuality = .none
        context.draw(image, in: CGRect(x: -x, y: y - image.height + 1, width: image.width, height: image.height))
        return bytes
    }

    @discardableResult
    static func write(_ images: [CGImage], _ type: String, to url: URL, _ properties: [CFString: Any] = [:], global: [CFString: Any] = [:], each: ((CGImageDestination) -> Void)? = nil) -> URL {
        let output = CGImageDestinationCreateWithURL(url as CFURL, type as CFString, images.count, nil)!
        if !global.isEmpty { CGImageDestinationSetProperties(output, global as CFDictionary) }
        for image in images {
            CGImageDestinationAddImage(output, image, properties as CFDictionary)
            each?(output)
        }
        precondition(CGImageDestinationFinalize(output), url.lastPathComponent)
        return url
    }

    static let camera: [CFString: Any] = [
        kCGImagePropertyExifDictionary: [kCGImagePropertyExifDateTimeOriginal: "2026:05:01 08:30:00", kCGImagePropertyExifFNumber: 1.8, kCGImagePropertyExifExposureTime: 0.004, kCGImagePropertyExifISOSpeedRatings: [64],
                                         kCGImagePropertyExifFocalLength: 6.86, kCGImagePropertyExifFocalLenIn35mmFilm: 24, kCGImagePropertyExifLensModel: "测试镜头 24mm f/1.8"] as [CFString: Any],
        kCGImagePropertyTIFFDictionary: [kCGImagePropertyTIFFMake: "Apple", kCGImagePropertyTIFFModel: "测试相机 1"],
        kCGImagePropertyGPSDictionary: [kCGImagePropertyGPSLatitude: 31.2304, kCGImagePropertyGPSLatitudeRef: "N", kCGImagePropertyGPSLongitude: 121.4737, kCGImagePropertyGPSLongitudeRef: "E", kCGImagePropertyGPSAltitude: 4.0] as [CFString: Any],
        kCGImagePropertyDPIWidth: 72, kCGImagePropertyDPIHeight: 72,
    ]

    /// 带单通道 HDR 增益图的照片。增益图也是四象限，亮度各不相同
    static func gainMap(_ width: Int, _ height: Int) -> (CGImageDestination) -> Void {
        { output in
            var bytes = [UInt8](repeating: 0, count: width * height)
            for y in 0..<height { for x in 0..<width { bytes[y * width + x] = y < height / 2 ? (x < width / 2 ? 40 : 100) : (x < width / 2 ? 160 : 220) } }
            let info: [CFString: Any] = [
                kCGImageAuxiliaryDataInfoData: Data(bytes) as CFData,
                kCGImageAuxiliaryDataInfoDataDescription: ["Width": width, "Height": height, "BytesPerRow": width, "PixelFormat": 0x4C30_3038] as CFDictionary,
            ]
            CGImageDestinationAddAuxiliaryDataInfo(output, kCGImageAuxiliaryDataTypeHDRGainMap, info as CFDictionary)
        }
    }

    /// 没有声音的短视频。给出标识时按 iPhone 的写法带上配对信息
    static func movie(_ url: URL, size: CGSize = CGSize(width: 320, height: 240), seconds: Double = 1.5, id: String? = nil) async throws {
        try? FileManager.default.removeItem(at: url)
        let writer = try AVAssetWriter(outputURL: url, fileType: .mov)
        let input = AVAssetWriterInput(mediaType: .video, outputSettings: [AVVideoCodecKey: AVVideoCodecType.h264, AVVideoWidthKey: size.width, AVVideoHeightKey: size.height])
        let pixels = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: input, sourcePixelBufferAttributes: [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA, kCVPixelBufferWidthKey as String: size.width, kCVPixelBufferHeightKey as String: size.height])
        writer.add(input)
        var marks: AVAssetWriterInputMetadataAdaptor?
        if let id {
            let item = AVMutableMetadataItem()
            (item.identifier, item.dataType, item.value) = (.quickTimeMetadataContentIdentifier, kCMMetadataBaseDataType_UTF8 as String, id as NSString)
            writer.metadata = [item]
            var format: CMFormatDescription?
            CMMetadataFormatDescriptionCreateWithMetadataSpecifications(allocator: nil, metadataType: kCMMetadataFormatType_Boxed, metadataSpecifications: [[
                kCMMetadataFormatDescriptionMetadataSpecificationKey_Identifier: "mdta/com.apple.quicktime.still-image-time", kCMMetadataFormatDescriptionMetadataSpecificationKey_DataType: kCMMetadataBaseDataType_SInt8]] as CFArray, formatDescriptionOut: &format)
            let track = AVAssetWriterInput(mediaType: .metadata, outputSettings: nil, sourceFormatHint: format)
            marks = AVAssetWriterInputMetadataAdaptor(assetWriterInput: track)
            writer.add(track)
        }
        guard writer.startWriting() else { throw writer.error! }
        writer.startSession(atSourceTime: .zero)
        if let marks {
            let item = AVMutableMetadataItem()
            (item.identifier, item.dataType, item.value) = (AVMetadataIdentifier("mdta/com.apple.quicktime.still-image-time"), kCMMetadataBaseDataType_SInt8 as String, 0 as NSNumber)
            marks.append(AVTimedMetadataGroup(items: [item], timeRange: CMTimeRange(start: CMTime(value: 15, timescale: 30), duration: CMTime(value: 1, timescale: 30))))
            marks.assetWriterInput.markAsFinished()
        }
        let count = Int(seconds * 30)
        for index in 0..<count {
            while !input.isReadyForMoreMediaData { try await Task.sleep(for: .milliseconds(2)) }
            var buffer: CVPixelBuffer?
            CVPixelBufferPoolCreatePixelBuffer(nil, pixels.pixelBufferPool!, &buffer)
            CVPixelBufferLockBaseAddress(buffer!, [])
            let context = CGContext(data: CVPixelBufferGetBaseAddress(buffer!), width: Int(size.width), height: Int(size.height), bitsPerComponent: 8, bytesPerRow: CVPixelBufferGetBytesPerRow(buffer!),
                                    space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue)!
            context.draw(quadrants(Int(size.width), Int(size.height)), in: CGRect(origin: .zero, size: size))
            context.setFillColor(CGColor(gray: 1, alpha: 1))
            context.fill(CGRect(x: (size.width - 40) * CGFloat(index) / CGFloat(count), y: size.height / 2 - 20, width: 40, height: 40))
            CVPixelBufferUnlockBaseAddress(buffer!, [])
            pixels.append(buffer!, withPresentationTime: CMTime(value: CMTimeValue(index), timescale: 30))
        }
        input.markAsFinished()
        await writer.finishWriting()
        if let error = writer.error { throw error }
    }

    /// 同一标识的照片和视频，能组成系统的实况照片
    static func livePair(_ folder: URL, _ name: String, paired: Bool = true, size: CGSize = CGSize(width: 320, height: 240)) async throws -> (still: URL, movie: URL) {
        let id = paired ? UUID().uuidString : nil
        let still = folder.appendingPathComponent(name + ".heic"), movie = folder.appendingPathComponent(name + ".mov")
        write([quadrants(Int(size.width), Int(size.height))], "public.heic", to: still, id.map { [kCGImagePropertyMakerAppleDictionary: ["17": $0]] } ?? [:])
        try await self.movie(movie, size: size, id: id)
        return (still, movie)
    }

    static func zip(_ files: [URL], to target: URL, stored: Bool) throws {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/zip")
        process.arguments = ["-q", "-j", stored ? "-0" : "-6", target.path] + files.map(\.path)
        try process.run()
        process.waitUntilExit()
    }
}
