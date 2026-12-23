import AVFoundation
import ImageIO
import UniformTypeIdentifiers

/// 按文件里记录的真实帧时间逐帧定位。
/// 系统的 step(byCount:) 遇到可变帧率会跳帧，停在末尾时退一帧画面也不变
struct MediaFrames {
    private let track: AVAssetTrack
    private let segments: [CMTimeMapping]

    init?(_ asset: AVAsset) async {
        guard let track = try? await asset.loadTracks(withMediaType: .video).first,
              (try? await track.load(.canProvideSampleCursors)) == true,
              let segments = try? await track.load(.segments).filter({ !$0.isEmpty }).map(\.timeMapping), !segments.isEmpty else { return nil }
        (self.track, self.segments) = (track, segments)
    }

    /// 从 time 所在的帧移动 count 帧，返回该帧的播放时间；已经到头时停在第一帧或最后一帧
    func time(_ count: Int, from time: CMTime) -> CMTime? {
        // 游标用的是素材时间，剪辑过或含 B 帧的文件与播放时间不同，要按剪辑段换算
        let index = segments.lastIndex { $0.target.start <= time } ?? 0
        let map = segments[index]
        let inside = CMTimeClampToRange(time, range: map.target)
        guard let cursor = track.makeSampleCursor(presentationTimeStamp: CMTimeMapTimeFromRangeToRange(inside, fromRange: map.target, toRange: map.source)) else { return nil }
        cursor.stepInPresentationOrder(byCount: Int64(count))
        // 落在帧的四分之一处，避免换算时的舍入误差退到前一帧
        let shown = cursor.presentationTimeStamp + CMTimeMultiplyByFloat64(cursor.currentSampleDuration, multiplier: 0.25)
        if shown < map.source.start, count < 0, index > 0 { return segments[index - 1].target.end - CMTime(value: 1, timescale: 1000) }
        if shown >= map.source.end, count > 0 {
            return index + 1 < segments.count ? segments[index + 1].target.start : self.time(0, from: map.target.end - CMTime(value: 1, timescale: 1000))
        }
        return CMTimeMapTimeFromRangeToRange(CMTimeMaximum(shown, map.source.start), fromRange: map.source, toRange: map.target)
    }

    /// 原始分辨率、方向转正的画面
    static func image(of asset: AVAsset, at time: CMTime) async throws -> CGImage {
        let generator = AVAssetImageGenerator(asset: asset)
        generator.appliesPreferredTrackTransform = true
        generator.requestedTimeToleranceBefore = .zero
        generator.requestedTimeToleranceAfter = .zero
        return try await generator.image(at: time).image
    }

    static func png(_ image: CGImage) throws -> Data {
        let data = NSMutableData()
        guard let target = CGImageDestinationCreateWithData(data, UTType.png.identifier as CFString, 1, nil) else { throw CocoaError(.fileWriteUnknown) }
        CGImageDestinationAddImage(target, image, nil)
        guard CGImageDestinationFinalize(target) else { throw CocoaError(.fileWriteUnknown) }
        return data as Data
    }
}
