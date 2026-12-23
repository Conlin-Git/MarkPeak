import QuickLookUI
import SwiftUI

/// 字体、邮件、日程和名片自己显示，演示文稿、iWork 文档等交给系统预览
@MainActor
final class QuickLookSession: ViewerSession {
    let kind = FileKind.quickLook
    let fileURL: URL?
    let shell = ShellState()
    let capabilities: ViewerCapabilities = []
    init(url: URL) { fileURL = url }
}

struct QuickLookViewer: View {
    let url: URL
    @StateObject private var session: QuickLookSession

    init(url: URL) {
        self.url = url
        _session = StateObject(wrappedValue: QuickLookSession(url: url))
    }

    var body: some View {
        AssetShell(url: url, session: session) {
            switch url.pathExtension.lowercased() {
            case let ext where FileKindRouter.externalMedia.contains(ext): ExternalOnly(url: url, reason: "系统播放器不支持这种视频格式，请用 IINA 或 VLC 打开。")
            case "ttf", "otf", "ttc", "woff", "woff2": ParsedFile(url: url, parse: { FontFile.open($0) }) { FontViewer(file: $0) }
            case "eml": ParsedFile(url: url, parse: { MailMessage.open($0) }) { MailViewer(mail: $0, source: url, shell: session.shell) }
            case "ics": ParsedFile(url: url, parse: { CalendarFile.open($0) }) { CalendarViewer(file: $0) }
            case "vcf": ParsedFile(url: url, parse: { ContactFile.open($0) }) { ContactViewer(file: $0) }
            default: QuickLookCanvas(url: url)
            }
        }
    }
}

struct QuickLookCanvas: NSViewRepresentable {
    let url: URL
    func makeNSView(context: Context) -> QLPreviewView {
        let view = QLPreviewView(frame: .zero, style: .normal)!
        view.shouldCloseWithWindow = false
        view.autostarts = false
        view.previewItem = url as NSURL
        return view
    }
    func updateNSView(_ view: QLPreviewView, context: Context) {
        if (view.previewItem as? NSURL) != url as NSURL { view.previewItem = url as NSURL }
    }
    static func dismantleNSView(_ view: QLPreviewView, coordinator: ()) { view.close() }
}

/// 明确不自己处理的格式：说明原因，给出能打开它的应用
struct ExternalOnly: View {
    let url: URL
    let reason: String

    var body: some View {
        VStack(spacing: 14) {
            Image(nsImage: NSWorkspace.shared.icon(forFile: url.path)).resizable().frame(width: 72, height: 72)
            Text(url.lastPathComponent).font(.system(size: 15, weight: .semibold))
            Text(reason).foregroundStyle(.secondary).multilineTextAlignment(.center)
            HStack {
                ForEach(Workspace.otherApps(for: url).prefix(3), id: \.self) { app in
                    Button("用「\(FileManager.default.displayName(atPath: app.path))」打开") {
                        NSWorkspace.shared.open([url], withApplicationAt: app, configuration: .init())
                    }
                }
                Button("在访达中显示") { Workspace.reveal(url) }
            }
        }
        .padding(40)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}
