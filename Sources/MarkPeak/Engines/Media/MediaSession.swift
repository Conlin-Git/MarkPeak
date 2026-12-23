import AVKit
import Combine
import SwiftUI
import UniformTypeIdentifiers

@MainActor
final class MediaSession: ViewerSession {
    enum State { case loading, ready(MediaInfo), failed(String) }
    static let rates: [Float] = [0.5, 0.75, 1, 1.25, 1.5, 1.75, 2]
    static let skip = 5.0

    let kind = FileKind.media
    let fileURL: URL?
    let shell = ShellState()
    let capabilities: ViewerCapabilities = []
    let player = AVPlayer()
    @Published private(set) var state = State.loading
    @Published private(set) var playing = false
    @Published private(set) var rate: Float = 1
    private var asset: AVURLAsset?
    private var frames: MediaFrames?
    private var watches: Set<AnyCancellable> = []
    private var itemWatches: Set<AnyCancellable> = []
    private var goal: CMTime?
    /// 正在定位，画面还没更新到最新位置
    private(set) var seeking = false

    init(url: URL) {
        fileURL = url
        player.publisher(for: \.timeControlStatus).map { $0 != .paused }.removeDuplicates().receive(on: DispatchQueue.main)
            .sink { [weak self] in self?.playing = $0 }.store(in: &watches)
    }

    func load() async {
        guard case .loading = state, asset == nil, let fileURL else { return }
        do {
            let (asset, info) = try await MediaInfo.load(fileURL)
            frames = info.isVideo ? await MediaFrames(asset) : nil
            guard !Task.isCancelled else { return }
            self.asset = asset
            let item = AVPlayerItem(asset: asset)
            item.audioTimePitchAlgorithm = .spectral // 变速不变调
            item.publisher(for: \.status).filter { $0 == .failed }.receive(on: DispatchQueue.main).sink { [weak self, weak item] _ in
                self?.fail(item?.error)
            }.store(in: &itemWatches)
            NotificationCenter.default.publisher(for: AVPlayerItem.failedToPlayToEndTimeNotification, object: item).receive(on: DispatchQueue.main).sink { [weak self] _ in
                self?.flash("后面的内容已损坏，无法继续播放")
            }.store(in: &itemWatches)
            player.replaceCurrentItem(with: item)
            seek(to: .zero) // 剪辑过的视频默认停在最近的关键帧，不是开头
            state = .ready(info)
        } catch is CancellationError {
        } catch { fail(error) }
    }

    private func fail(_ error: Error?) {
        close()
        state = .failed((error as? MediaInfo.Problem)?.errorDescription ?? "系统播放器解不开这个文件，可能是格式不支持或文件不完整。")
    }

    /// 停止播放并放掉文件和解码器
    func close() {
        player.pause()
        player.replaceCurrentItem(with: nil)
        (asset, frames, goal) = (nil, nil, nil)
        itemWatches = []
    }

    // MARK: 播放

    private var duration: CMTime { player.currentItem?.duration ?? .zero }
    private var position: CMTime { goal ?? player.currentTime() }

    func togglePlay() {
        guard player.currentItem != nil else { return }
        if player.timeControlStatus != .paused { player.pause(); return }
        guard duration.isNumeric, position >= duration else { player.play(); return }
        // 播完再播从头开始。要等回到开头再播，否则还停在末尾，会立刻又停下
        Task {
            await player.seek(to: .zero, toleranceBefore: .zero, toleranceAfter: .zero)
            player.play()
        }
    }

    func setRate(_ value: Float) {
        rate = value
        player.defaultRate = value
        if player.rate != 0 { player.rate = value }
    }

    func skip(_ seconds: Double) {
        guard player.currentItem != nil else { return }
        let target = position + CMTime(seconds: seconds, preferredTimescale: 600)
        seek(to: duration.isNumeric ? CMTimeClampToRange(target, range: CMTimeRange(start: .zero, end: duration)) : CMTimeMaximum(target, .zero))
    }

    func step(_ count: Int) {
        guard let item = player.currentItem else { return }
        player.pause()
        if let target = frames?.time(count, from: position) { seek(to: target) } else { item.step(byCount: count) }
    }

    /// 连续按键时等上一次定位显示出来再去最新的位置，否则画面要等松手才更新
    private func seek(to time: CMTime) {
        goal = time
        guard !seeking else { return }
        seeking = true
        Task {
            while let target = goal {
                _ = await player.seek(to: target, toleranceBefore: .zero, toleranceAfter: .zero)
                if goal == target { goal = nil }
            }
            seeking = false
        }
    }

    // MARK: 截帧

    func currentFrame() async throws -> (image: CGImage, time: Double) {
        guard let asset else { throw CocoaError(.fileReadUnknown) }
        let time = position
        return (try await MediaFrames.image(of: asset, at: frames?.time(0, from: time) ?? time), time.seconds)
    }

    func frameName(at seconds: Double) -> String {
        // 播放器还没就绪时给出的位置不是数字
        let milliseconds = Int((max(0, seconds.isFinite ? seconds : 0) * 1000).rounded(.down)), total = milliseconds / 1000
        let time = String(format: "%02d-%02d-%02d.%03d", total / 3600, total / 60 % 60, total % 60, milliseconds % 1000)
        return "\(fileURL?.deletingPathExtension().lastPathComponent ?? "画面") \(time).png"
    }

    func saveFrame(besideFile: Bool) {
        Task {
            do {
                let (image, time) = try await currentFrame()
                let panel = NSSavePanel()
                panel.allowedContentTypes = [.png]
                panel.nameFieldStringValue = frameName(at: time)
                if besideFile { panel.directoryURL = fileURL?.deletingLastPathComponent() }
                guard let window = shell.window ?? NSApp.keyWindow, await panel.beginSheetModal(for: window) == .OK, let target = panel.url else { return }
                try await write(image, to: target)
            } catch { shell.present(error) }
        }
    }

    func write(_ image: CGImage, to target: URL) async throws {
        try await Task.detached { try MediaFrames.png(image).write(to: target, options: .atomic) }.value
        flash("已保存「\(target.lastPathComponent)」")
    }
}
