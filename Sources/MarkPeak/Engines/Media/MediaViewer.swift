import AVKit
import Combine
import SwiftUI

struct MediaViewer: View {
    let url: URL
    @StateObject private var session: MediaSession

    init(url: URL) {
        self.url = url
        _session = StateObject(wrappedValue: MediaSession(url: url))
    }

    var body: some View {
        AssetShell(url: url, session: session) {
            switch session.state {
            case .loading: Color.clear
            case .failed(let reason): ExternalOnly(url: url, reason: reason)
            case .ready(let info): MediaPage(session: session, info: info)
            }
        }
        .task { await session.load() }
    }
}

private struct MediaPage: View {
    @ObservedObject var session: MediaSession
    let info: MediaInfo
    @Environment(\.isEmbeddedViewer) private var embedded

    var body: some View {
        VStack(spacing: 0) {
            ViewerBar {
                ViewerTool("gobackward.5", "后退 5 秒（←）") { session.skip(-MediaSession.skip) }
                ViewerTool(session.playing ? "pause.fill" : "play.fill", session.playing ? "暂停（空格）" : "播放（空格）") { session.togglePlay() }
                ViewerTool("goforward.5", "前进 5 秒（→）") { session.skip(MediaSession.skip) }
                if info.isVideo {
                    ViewerSeparator()
                    ViewerTool("backward.frame", "上一帧（,）") { session.step(-1) }
                    ViewerTool("forward.frame", "下一帧（.）") { session.step(1) }
                    ViewerTool("camera.viewfinder", "保存当前画面为 PNG") { session.saveFrame(besideFile: !embedded) }
                }
                ViewerSeparator()
                Picker("播放速度", selection: Binding(get: { session.rate }, set: session.setRate)) {
                    ForEach(MediaSession.rates, id: \.self) { Text(MediaInfo.number(Double($0), 2) + "×").tag($0) }
                }
                .labelsHidden().fixedSize().controlSize(.small).hint("播放速度，声音不变调")
            }
            if !info.isVideo { AudioCover(info: info, name: session.fileURL?.deletingPathExtension().lastPathComponent ?? "") }
            PlayerCanvas(session: session, isVideo: info.isVideo, focuses: !embedded).frame(maxHeight: info.isVideo ? .infinity : 120)
            Text(info.summary.joined(separator: "  ·  "))
                .font(.system(size: 11).monospacedDigit()).foregroundStyle(.secondary).lineLimit(1).textSelection(.enabled)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, 14).frame(height: 24)
                .hint(info.summary.joined(separator: "  ·  "))
        }
        .background(Color(nsColor: .markpeakPaper))
    }
}

private struct AudioCover: View {
    let info: MediaInfo
    let name: String

    var body: some View {
        VStack(spacing: 6) {
            Group {
                if let artwork = info.artwork.flatMap(NSImage.init(data:)) {
                    Image(nsImage: artwork).resizable().scaledToFit()
                } else {
                    Rectangle().fill(Color.primary.opacity(0.06)).aspectRatio(1, contentMode: .fit)
                        .overlay(Image(systemName: "music.note").font(.system(size: 64)).foregroundStyle(.tertiary))
                }
            }
            .clipShape(RoundedRectangle(cornerRadius: 12))
            .frame(maxWidth: 320, maxHeight: 320)
            .padding(.bottom, 12)
            Text(info.title ?? name).font(.system(size: 18, weight: .semibold))
            let credits = [info.artist, info.album].compactMap { $0 }.joined(separator: " · ")
            if !credits.isEmpty { Text(credits).font(.system(size: 13)).foregroundStyle(.secondary) }
        }
        .multilineTextAlignment(.center).lineLimit(2).textSelection(.enabled)
        .padding(24)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

private struct PaperFill: View {
    @ObservedObject private var settings = ReadingSettings.shared // 换主题后重新取色
    var body: some View { Color(nsColor: .markpeakPaper) }
}

private struct PlayerCanvas: NSViewRepresentable {
    let session: MediaSession
    let isVideo: Bool
    /// 嵌在压缩包里时不抢文件列表的键盘焦点
    let focuses: Bool

    func makeNSView(context: Context) -> PlayerView {
        let view = PlayerView()
        view.session = session
        view.focuses = focuses
        view.controlsStyle = .floating // 其他样式暂停时会给画面盖一层灰
        view.speeds = [] // 倍速只放在工具条，避免两处不一致
        view.updatesNowPlayingInfoCenter = false // 只是看一眼文件，不抢正在听的音乐的媒体键
        view.player = session.player
        // 盖住系统给音频画的占位图标
        if !isVideo, let overlay = view.contentOverlayView {
            let paper = NSHostingView(rootView: PaperFill())
            paper.frame = overlay.bounds
            paper.autoresizingMask = [.width, .height]
            overlay.addSubview(paper)
        }
        return view
    }

    func updateNSView(_ view: PlayerView, context: Context) {}

    static func dismantleNSView(_ view: PlayerView, coordinator: ()) {
        view.session?.player.pause()
        view.player = nil
    }
}

final class PlayerView: AVPlayerView {
    weak var session: MediaSession?
    var focuses = true
    private var closing: NSObjectProtocol?
    private var playing: AnyCancellable?
    private var tabs: NSKeyValueObservation?
    private var visibility: NSKeyValueObservation?
    private var keys: Any?

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        detach()
        guard let window else { session?.player.pause(); return }
        if focuses { DispatchQueue.main.async { [weak self] in _ = self.map { $0.window?.makeFirstResponder($0) } } }
        closing = NotificationCenter.default.addObserver(forName: NSWindow.willCloseNotification, object: window, queue: nil) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.player = nil
                self?.session?.close()
            }
        }
        // 开始播放时再找所在的标签页：拖动标签、在面板里预览都会换窗口
        playing = session?.$playing.sink { [weak self] in self?.watchTabs($0) }
        // 附件预览的面板关闭后只是藏起来，不会销毁。最小化和隐藏应用时继续播放
        visibility = window.observe(\.isVisible) { [weak self] window, _ in
            DispatchQueue.main.async {
                if !window.isVisible, !window.isMiniaturized, !NSApp.isHidden { self?.session?.player.pause() }
            }
        }
        // 播放器内部的子视图会自己处理方向键（逐帧），所以在分发之前拦下
        keys = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            MainActor.assumeIsolated { self?.handle(event) == true } ? nil : event
        }
    }

    /// 被别的窗口挡住时继续播放，只在切到同一窗口的其他标签页时停
    private func watchTabs(_ playing: Bool) {
        tabs = nil
        guard playing, let window else { return }
        tabs = (window.sheetParent ?? window).observe(\.tabGroup?.selectedWindow) { [weak self] host, _ in
            // 等标签组变动完再看，拖出成独立窗口时不算切走
            DispatchQueue.main.async {
                if let front = host.tabGroup?.selectedWindow, front !== host { self?.session?.player.pause() }
            }
        }
    }

    private func handle(_ event: NSEvent) -> Bool {
        guard let session, let window, event.window === window, event.modifierFlags.isDisjoint(with: [.command, .control, .option]),
              window.firstResponder === window || (window.firstResponder as? NSView)?.isDescendant(of: self) == true else { return false }
        switch event.charactersIgnoringModifiers?.unicodeScalars.first.map({ Int($0.value) }) {
        case 0x20: if !event.isARepeat { session.togglePlay() }
        case NSLeftArrowFunctionKey: session.skip(-MediaSession.skip)
        case NSRightArrowFunctionKey: session.skip(MediaSession.skip)
        case 0x2C: session.step(-1) // ,
        case 0x2E: session.step(1) // .
        default: return false
        }
        return true
    }

    private func detach() {
        closing.map(NotificationCenter.default.removeObserver)
        keys.map(NSEvent.removeMonitor)
        (closing, playing, tabs, visibility, keys) = (nil, nil, nil, nil, nil)
    }

    deinit { MainActor.assumeIsolated { detach() } }
}
