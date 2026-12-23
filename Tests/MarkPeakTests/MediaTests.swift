import AVFoundation
import XCTest
@testable import MarkPeak

/// 素材是代码生成的无声视频：每帧底部用 8 个色块写出编号，左上角红色标方向。全程不播放
@MainActor
final class MediaTests: XCTestCase {
    private var folder: URL!

    override func setUp() async throws {
        folder = FileManager.default.temporaryDirectory.appendingPathComponent("media-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    }

    override func tearDown() async throws { try? FileManager.default.removeItem(at: folder) }

    /// 每帧时长轮流取 10、30、20、50（单位 1/600 秒），带 B 帧
    private func movie(_ name: String, frames: Int = 60, transform: CGAffineTransform = .identity) async throws -> URL {
        let url = folder.appendingPathComponent(name), (width, height) = (320, 180)
        let writer = try AVAssetWriter(outputURL: url, fileType: .mov)
        let input = AVAssetWriterInput(mediaType: .video, outputSettings: [AVVideoCodecKey: AVVideoCodecType.h264, AVVideoWidthKey: width, AVVideoHeightKey: height,
                                                                           AVVideoCompressionPropertiesKey: [AVVideoAllowFrameReorderingKey: true, AVVideoMaxKeyFrameIntervalKey: 30]])
        input.transform = transform
        input.mediaTimeScale = 600
        let adaptor = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: input, sourcePixelBufferAttributes: [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA, kCVPixelBufferWidthKey as String: width, kCVPixelBufferHeightKey as String: height])
        writer.add(input)
        XCTAssertTrue(writer.startWriting())
        writer.startSession(atSourceTime: .zero)
        var time: Int64 = 0
        for number in 0..<frames {
            while !input.isReadyForMoreMediaData { try await Task.sleep(for: .milliseconds(1)) }
            var made: CVPixelBuffer?
            CVPixelBufferPoolCreatePixelBuffer(nil, adaptor.pixelBufferPool!, &made)
            let buffer = made!
            CVPixelBufferLockBaseAddress(buffer, [])
            let context = CGContext(data: CVPixelBufferGetBaseAddress(buffer), width: width, height: height, bitsPerComponent: 8, bytesPerRow: CVPixelBufferGetBytesPerRow(buffer), space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue)!
            context.setFillColor(gray: 0.4, alpha: 1)
            context.fill(CGRect(x: 0, y: 0, width: width, height: height))
            context.setFillColor(red: 1, green: 0, blue: 0, alpha: 1)
            context.fill(CGRect(x: 0, y: 120, width: 80, height: 60))
            for bit in 0..<8 {
                context.setFillColor(gray: number >> bit & 1 == 1 ? 1 : 0, alpha: 1)
                context.fill(CGRect(x: bit * 40, y: 0, width: 40, height: 45))
            }
            CVPixelBufferUnlockBaseAddress(buffer, [])
            adaptor.append(buffer, withPresentationTime: CMTime(value: time, timescale: 600))
            time += [10, 30, 20, 50][number % 4]
        }
        input.markAsFinished()
        writer.endSession(atSourceTime: CMTime(value: time, timescale: 600))
        await writer.finishWriting()
        XCTAssertEqual(writer.status, .completed)
        return url
    }

    private func number(_ image: CGImage) -> Int {
        let bitmap = NSBitmapImageRep(cgImage: image)
        return (0..<8).reduce(0) { $0 | (bitmap.colorAt(x: $1 * 40 + 20, y: 160)!.brightnessComponent > 0.5 ? 1 << $1 : 0) }
    }

    func testStepsThroughEveryFrame() async throws {
        let (asset, info) = try await MediaInfo.load(movie("vfr.mov"))
        XCTAssertEqual(info.size, CGSize(width: 320, height: 180))
        XCTAssertEqual(info.videoCodec, "H.264")
        XCTAssertNil(info.audioCodec)
        let loaded = await MediaFrames(asset), frames = try XCTUnwrap(loaded)
        var time = CMTime.zero
        for expected in 0..<60 {
            let shown = try await MediaFrames.image(of: asset, at: time)
            XCTAssertEqual(number(shown), expected)
            time = try XCTUnwrap(frames.time(1, from: time))
        }
        // 从一帧的中间出发也不会跳过下一帧
        let middle = CMTime(value: 1200, timescale: 600), here = try await MediaFrames.image(of: asset, at: middle)
        let next = try await MediaFrames.image(of: asset, at: XCTUnwrap(frames.time(1, from: middle)))
        XCTAssertEqual(number(next), number(here) + 1)
        // 停在末尾时退一帧是倒数第二帧，到头后不再移动
        let duration = try await asset.load(.duration)
        let previous = try await MediaFrames.image(of: asset, at: XCTUnwrap(frames.time(-1, from: duration)))
        XCTAssertEqual(number(previous), 58)
        let last = try await MediaFrames.image(of: asset, at: XCTUnwrap(frames.time(5, from: duration)))
        XCTAssertEqual(number(last), 59)
        let first = try await MediaFrames.image(of: asset, at: XCTUnwrap(frames.time(-3, from: .zero)))
        XCTAssertEqual(number(first), 0)
    }

    func testRotatedFrameIsUpright() async throws {
        let url = try await movie("rotated.mov", frames: 8, transform: CGAffineTransform(a: 0, b: 1, c: -1, d: 0, tx: 180, ty: 0))
        let session = MediaSession(url: url)
        await session.load()
        guard case .ready(let info) = session.state else { return XCTFail("没有打开") }
        XCTAssertEqual(info.size, CGSize(width: 180, height: 320))
        XCTAssertFalse(session.playing)
        let (image, _) = try await session.currentFrame()
        XCTAssertEqual([image.width, image.height], [180, 320])
        let target = folder.appendingPathComponent(session.frameName(at: 0.5))
        XCTAssertEqual(target.lastPathComponent, "rotated 00-00-00.500.png")
        try await session.write(image, to: target)
        // 顺时针转 90 度后，左上角的红块到右上角
        let saved = try XCTUnwrap(NSBitmapImageRep(data: Data(contentsOf: target)))
        XCTAssertGreaterThan(saved.colorAt(x: 160, y: 30)!.redComponent, 0.7)
        XCTAssertLessThan(saved.colorAt(x: 160, y: 30)!.greenComponent, 0.4)
        XCTAssertGreaterThan(saved.colorAt(x: 90, y: 30)!.greenComponent, 0.3)
        session.close()
        XCTAssertNil(session.player.currentItem)
    }

    func testFrameNameWithoutAValidTime() {
        let session = MediaSession(url: folder.appendingPathComponent("片.mov"))
        for time in [Double.nan, .infinity, -.infinity, -1, CMTime.invalid.seconds, CMTime.indefinite.seconds] { XCTAssertEqual(session.frameName(at: time), "片 00-00-00.000.png") }
        XCTAssertEqual(session.frameName(at: 3_725.0419), "片 01-02-05.041.png")
    }

    func testAudioAndUnreadableFiles() async throws {
        let wav = folder.appendingPathComponent("silence.wav")
        do {
            let format = AVAudioFormat(standardFormatWithSampleRate: 44100, channels: 1)!, buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 44100)!
            buffer.frameLength = 44100
            try AVAudioFile(forWriting: wav, settings: [AVFormatIDKey: kAudioFormatLinearPCM, AVSampleRateKey: 44100, AVNumberOfChannelsKey: 1, AVLinearPCMBitDepthKey: 16]).write(from: buffer)
        }
        let info = try await MediaInfo.load(wav).info
        XCTAssertFalse(info.isVideo)
        XCTAssertEqual(info.summary, ["706 kbps", "0:01", "PCM 单声道 44.1 kHz"])
        // 扩展名写错时按文件头打开
        let wrong = folder.appendingPathComponent("wrong.mp4")
        try FileManager.default.copyItem(at: wav, to: wrong)
        let recovered = try await MediaInfo.load(wrong).info
        XCTAssertEqual(recovered.audioCodec, "PCM")
        let junk = folder.appendingPathComponent("junk.mp4")
        try Data(repeating: 7, count: 5000).write(to: junk)
        let session = MediaSession(url: junk)
        await session.load()
        guard case .failed = session.state else { return XCTFail("应当提示打不开") }
    }
}
