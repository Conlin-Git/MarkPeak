import SwiftUI
import UniformTypeIdentifiers

/// 非文本文件的外壳：统一的侧栏、菜单登记，以及右上角的文件信息和外部打开
struct AssetShell<Session: ViewerSession, Content: View>: View {
    let url: URL
    @ObservedObject var session: Session
    @ViewBuilder let content: Content
    /// 压缩包里的预览嵌在别的外壳里，只要内容
    @Environment(\.isEmbeddedViewer) private var embedded

    var body: some View {
        if embedded {
            content.overlay(alignment: .bottom) { ToastView(notice: session.shell.notice) }
        } else {
            WorkspaceShell(fileURL: url, shell: session.shell) { content }
                .viewer(session)
                .onAppear { DispatchQueue.main.async(execute: reveal) }
                .onReceive(NotificationCenter.default.publisher(for: OpenTarget.arrived)) { if $0.object as? URL == OpenTarget.key(url) { reveal() } }
                .toolbar {
                    ToolbarItem(placement: .primaryAction) { AssetToolbar(url: url, session: session).buttonStyle(ToolButtonStyle(size: 15)) }
                }
        }
    }
}

private extension AssetShell {
    func reveal() {
        guard let found = OpenTarget.take(for: url) else { return }
        session.reveal(found.target, query: found.query)
    }
}

private struct EmbeddedViewerKey: EnvironmentKey { static let defaultValue = false }
extension EnvironmentValues {
    var isEmbeddedViewer: Bool {
        get { self[EmbeddedViewerKey.self] }
        set { self[EmbeddedViewerKey.self] = newValue }
    }
}

private struct AssetToolbar<Session: ViewerSession>: View {
    let url: URL
    @ObservedObject var session: Session
    @State private var showsInfo = false

    var body: some View {
        HStack(spacing: 4) {
            if session.capabilities.contains(.hasOutline) {
                Button(action: session.toggleOutline) { Image(systemName: "list.bullet.indent") }
                    .keyboardShortcut("o", modifiers: [.command, .shift])
                    .accessibilityLabel("目录").hint("目录（⇧⌘O）")
            }
            if session.capabilities.contains(.convertToMD) {
                Button(action: session.convertToMarkdown) { Image(systemName: "arrow.right.doc.on.clipboard") }
                    .accessibilityLabel("转为 Markdown").hint("转为 Markdown 编辑")
            }
            Button { showsInfo.toggle() } label: { Image(systemName: "info.circle") }
                .accessibilityLabel("文件信息").hint("文件信息")
                .popover(isPresented: $showsInfo, arrowEdge: .bottom) { FileInfoView(url: url) }
            Button { Workspace.reveal(url) } label: { Image(systemName: "magnifyingglass") }
                .accessibilityLabel("在访达中显示").hint("在访达中显示")
            Menu {
                ForEach(Workspace.otherApps(for: url), id: \.self) { app in
                    Button { NSWorkspace.shared.open([url], withApplicationAt: app, configuration: .init()) } label: {
                        Label { Text(FileManager.default.displayName(atPath: app.path)) } icon: { Image(nsImage: Self.icon(app)) }
                    }
                }
            } label: { Image(systemName: "arrow.up.forward.app") }
                .menuStyle(.button).menuIndicator(.hidden).fixedSize()
                .accessibilityLabel("用其他应用打开").hint("用其他应用打开")
        }
    }

    private static func icon(_ app: URL) -> NSImage {
        let icon = NSWorkspace.shared.icon(forFile: app.path)
        icon.size = NSSize(width: 16, height: 16)
        return icon
    }
}

/// 文件的基本信息
struct FileInfoView: View {
    let url: URL

    static func rows(_ url: URL) -> [(String, String)] {
        let values = try? url.resourceValues(forKeys: [.contentTypeKey, .fileSizeKey, .totalFileSizeKey, .creationDateKey, .contentModificationDateKey])
        var rows = [("名称", url.lastPathComponent)]
        if let type = values?.contentType { rows.append(("类型", type.localizedDescription ?? type.identifier)) }
        if let size = values?.totalFileSize ?? values?.fileSize { rows.append(("大小", Int64(size).formatted(.byteCount(style: .file)))) }
        if let date = values?.creationDate { rows.append(("创建", date.formatted(date: .abbreviated, time: .shortened))) }
        if let date = values?.contentModificationDate { rows.append(("修改", date.formatted(date: .abbreviated, time: .shortened))) }
        rows.append(("位置", url.deletingLastPathComponent().path))
        return rows
    }

    var body: some View {
        Grid(alignment: .leadingFirstTextBaseline, horizontalSpacing: 12, verticalSpacing: 7) {
            ForEach(Self.rows(url), id: \.0) { name, value in
                GridRow {
                    Text(name).foregroundStyle(.secondary).gridColumnAlignment(.trailing)
                    Text(value).textSelection(.enabled).frame(maxWidth: 260, alignment: .leading)
                }
            }
        }
        .font(.system(size: 12))
        .padding(16)
    }
}
