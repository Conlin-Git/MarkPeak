import AVFoundation
import ImageIO
import Photos
import PhotosUI
import UniformTypeIdentifiers

/// 解包和转换用的临时目录。用完即删，上次退出时没来得及删的在第一次使用时清掉
enum ImageScratch {
    private static let prefix = "AnyPeak-image-"
    private static let cleaned: Void = {
        let manager = FileManager.default
        for item in (try? manager.contentsOfDirectory(at: manager.temporaryDirectory, includingPropertiesForKeys: nil)) ?? [] where item.lastPathComponent.hasPrefix(prefix) {
            let owner = item.lastPathComponent.dropFirst(prefix.count).split(separator: "-").first.flatMap { pid_t($0) }
            if owner.map({ kill($0, 0) != 0 }) != false { try? manager.removeItem(at: item) }
        }
    }()

    static func folder() throws -> URL {
        _ = cleaned
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("\(prefix)\(getpid())-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        return folder
    }
}

/// 实况照片的图片和视频。来自 .livp 时解包到临时目录，用完即删
final class LivePair: Sendable {
    let still: URL
    let movie: URL
    private let folder: URL?
    static let sizeLimit = 300 << 20

    init(still: URL, movie: URL, folder: URL? = nil) { (self.still, self.movie, self.folder) = (still, movie, folder) }
    deinit { if let folder { try? FileManager.default.removeItem(at: folder) } }

    static func unpack(_ url: URL) throws -> LivePair {
        guard let zip = ZipReader(url) else { throw CocoaError(.fileReadCorruptFile) }
        // 压缩包里的路径不可信，只取扩展名，文件名由这里定
        func entry(_ types: Set<String>) -> (ZipReader.Entry, String)? {
            zip.entries.lazy.map { ($0, ($0.name as NSString).pathExtension.lowercased()) }.first { types.contains($0.1) && !$0.0.name.hasPrefix("__MACOSX") && $0.0.size <= sizeLimit }
        }
        guard let still = entry(["heic", "heif", "jpg", "jpeg", "png"]), let movie = entry(["mov", "mp4"]) else { throw CocoaError(.fileReadCorruptFile) }
        let folder = try ImageScratch.folder()
        let pair = LivePair(still: folder.appendingPathComponent("photo." + still.1), movie: folder.appendingPathComponent("photo." + movie.1), folder: folder)
        try zip.extract(still.0, to: pair.still)
        try zip.extract(movie.0, to: pair.movie)
        return pair
    }

    /// 同目录同名的视频。只看大小不读内容，避免浏览时逐个打开视频
    static func beside(_ url: URL) -> LivePair? {
        guard ["heic", "heif", "jpg", "jpeg"].contains(url.pathExtension.lowercased()) else { return nil }
        let base = url.deletingPathExtension()
        for ext in ["mov", "MOV"] {
            let movie = base.appendingPathExtension(ext)
            if let size = try? movie.resourceValues(forKeys: [.fileSizeKey]).fileSize, size > 0, size < 60 << 20 { return LivePair(still: url, movie: movie) }
        }
        return nil
    }

    /// 图片和视频写着同一个标识时才能组成系统的实况照片
    func isPaired() async -> Bool {
        guard let source = CGImageSourceCreateWithURL(still as CFURL, nil),
              let maker = (CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any])?[kCGImagePropertyMakerAppleDictionary] as? [String: Any],
              let id = maker["17"] as? String else { return false }
        let items = (try? await AVURLAsset(url: movie).load(.metadata)) ?? []
        guard let item = AVMetadataItem.metadataItems(from: items, filteredByIdentifier: .quickTimeMetadataContentIdentifier).first else { return false }
        return (try? await item.load(.stringValue)) == id
    }
}

/// 盖在照片上播放实况。优先用系统的实况视图，标识对不上时直接播放视频
@MainActor
final class LivePlayer: NSView, PHLivePhotoViewDelegate {
    let pair: LivePair
    var muted = false { didSet { system?.isMuted = muted; player?.isMuted = muted } }
    var onEnd: (() -> Void)?
    private(set) var system: PHLivePhotoView?
    private(set) var player: AVPlayer?
    private var end: NSObjectProtocol?

    init(_ pair: LivePair) {
        self.pair = pair
        super.init(frame: .zero)
        wantsLayer = true
        isHidden = true
    }
    required init?(coder: NSCoder) { fatalError("init(coder:) 未使用") }
    deinit { if let end { NotificationCenter.default.removeObserver(end) } }

    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    /// 返回 false 表示这段视频不是实况
    func prepare() async -> Bool {
        if system != nil || player != nil { return true }
        if await pair.isPaired(), let photo = await Self.photo(pair) {
            let view = PHLivePhotoView(frame: bounds)
            view.autoresizingMask = [.width, .height]
            view.contentMode = .aspectFit
            view.livePhoto = photo
            view.livePhotoBadgeView?.isHidden = true // 角标由左上角的 LIVE 统一显示
            view.isMuted = muted
            view.delegate = self
            addSubview(view)
            system = view
            return true
        }
        // 同名的长视频是另一段素材
        let asset = AVURLAsset(url: pair.movie)
        guard let length = try? await asset.load(.duration).seconds, length > 0, length < 10, (try? await asset.loadTracks(withMediaType: .video))?.isEmpty == false else { return false }
        let player = AVPlayer(playerItem: AVPlayerItem(asset: asset))
        player.isMuted = muted
        let video = AVPlayerLayer(player: player)
        video.frame = bounds
        video.autoresizingMask = [.layerWidthSizable, .layerHeightSizable]
        layer?.addSublayer(video)
        end = NotificationCenter.default.addObserver(forName: AVPlayerItem.didPlayToEndTimeNotification, object: player.currentItem, queue: .main) { [weak self] _ in MainActor.assumeIsolated { self?.finish() } }
        self.player = player
        return true
    }

    private static func photo(_ pair: LivePair) async -> PHLivePhoto? {
        await withCheckedContinuation { next in
            var waiting = true
            func answer(_ photo: PHLivePhoto?) {
                guard waiting else { return }
                waiting = false
                next.resume(returning: photo)
            }
            // 先回一张低清的，再回完整的
            PHLivePhoto.request(withResourceFileURLs: [pair.still, pair.movie], placeholderImage: nil, targetSize: .zero, contentMode: .aspectFit) { photo, info in
                let partial = (info[PHLivePhotoInfoIsDegradedKey] as? NSNumber)?.boolValue == true
                DispatchQueue.main.async { if !partial { answer(info[PHLivePhotoInfoErrorKey] == nil ? photo : nil) } }
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + 5) { answer(nil) }
        }
    }

    func play() {
        isHidden = false
        system?.startPlayback(with: .full)
        if let player {
            player.seek(to: .zero)
            player.play()
        }
    }

    func stop() {
        system?.stopPlayback()
        player?.pause()
        finish()
    }

    private func finish() {
        guard !isHidden else { return }
        isHidden = true
        onEnd?()
    }

    nonisolated func livePhotoView(_ view: PHLivePhotoView, didEndPlaybackWith style: PHLivePhotoViewPlaybackStyle) { MainActor.assumeIsolated { finish() } }
}

enum LiveExport {
    /// 每秒 12 帧，长边不超过 640
    static func gif(_ movie: URL, to target: URL) async throws {
        let asset = AVURLAsset(url: movie)
        let length = try await asset.load(.duration).seconds
        let generator = AVAssetImageGenerator(asset: asset)
        generator.appliesPreferredTrackTransform = true
        generator.maximumSize = CGSize(width: 640, height: 640)
        generator.requestedTimeToleranceBefore = CMTime(value: 1, timescale: 30)
        generator.requestedTimeToleranceAfter = CMTime(value: 1, timescale: 30)
        let times = stride(from: 0, to: min(length, 15), by: 1.0 / 12).map { CMTime(seconds: $0, preferredTimescale: 600) }
        var frames: [CGImage] = []
        for await result in generator.images(for: times) { if let image = try? result.image { frames.append(image) } }
        try Task.checkCancellation()
        guard !frames.isEmpty else { throw CocoaError(.fileReadCorruptFile) }
        try PictureWriter.replace(target) { temporary in
            guard let output = CGImageDestinationCreateWithURL(temporary as CFURL, UTType.gif.identifier as CFString, frames.count, nil) else { return false }
            CGImageDestinationSetProperties(output, [kCGImagePropertyGIFDictionary: [kCGImagePropertyGIFLoopCount: 0]] as CFDictionary)
            for frame in frames { CGImageDestinationAddImage(output, frame, [kCGImagePropertyGIFDictionary: [kCGImagePropertyGIFDelayTime: 1.0 / 12, kCGImagePropertyGIFUnclampedDelayTime: 1.0 / 12]] as CFDictionary) }
            return CGImageDestinationFinalize(output)
        }
    }

    /// 原样拷出视频，声音和画质不变
    static func movie(_ movie: URL, to target: URL) throws {
        try PictureWriter.replace(target) { temporary in
            try FileManager.default.copyItem(at: movie, to: temporary)
            return true
        }
    }
}
